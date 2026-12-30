//! The per-profile SQLite database (docs/DATA_MODEL.md): provider catalogue (categories, items) with an FTS5
//! index for the global search, plus the user tables search ranking reads (favourites, recents).
//!
//! Rules this file keeps:
//! - Stable content keys: `live:<id>`, `movie:<id>`, `episode:<id>` for Xtream Codes-style URLs, else `url:<hash>`
//!   of the credential-free URL. User data refers to items only by key, so a re-sync never orphans favourites.
//! - No credentials on disk: stream URLs are stored with the profile's secrets replaced by `{secret0}`, `{secret1}`…
//!   (`template_secrets`); the player gets the real URL from `fill_secrets` at play time.
//! - Sync is diff + upsert inside one transaction: readers (WAL mode) see the old catalogue until it commits, rows
//!   not seen in this sync are deleted afterwards.
//!
//! Debug hints: `sqlite3 <profile>.db "select kind, count(*) from items group by kind"`; FTS problems show up as
//! "fts5: syntax error" — the query builder quotes every token, so that means a bug in `fts_query`.

use crate::m3u;
use rusqlite::{Connection, OptionalExtension, params};
use std::io::BufRead;
use std::path::{Path, PathBuf};

pub type Result<T> = rusqlite::Result<T>;

/// Item kinds as stored (the numbers are part of the schema; never renumber).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    Live = 0,
    Movie = 1,
    Episode = 2,
    Series = 3,
}

impl Kind {
    pub fn from_i64(v: i64) -> Kind {
        match v {
            1 => Kind::Movie,
            2 => Kind::Episode,
            3 => Kind::Series,
            _ => Kind::Live,
        }
    }
}

impl From<m3u::Kind> for Kind {
    fn from(k: m3u::Kind) -> Kind {
        match k {
            m3u::Kind::Live => Kind::Live,
            m3u::Kind::Movie => Kind::Movie,
            m3u::Kind::Episode => Kind::Episode,
        }
    }
}

/// The order of a list (groups, a group's items, favourites), chosen per section in the list's top bar and stored as
/// a profile setting. Each maps to a fixed ORDER BY (never built from input); provider order breaks every tie, so
/// paging stays stable. NULLs (no number, year, date or rating) go last in every order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Sort {
    #[default]
    Provider,
    NameAsc,
    NameDesc,
    Number,
    YearDesc,
    YearAsc,
    Added,
    Rating,
}

impl Sort {
    /// The setting's value; anything unknown (an older or newer app wrote it) is provider order.
    pub fn parse(s: &str) -> Sort {
        match s {
            "name_asc" => Sort::NameAsc,
            "name_desc" => Sort::NameDesc,
            "number" => Sort::Number,
            "year_desc" => Sort::YearDesc,
            "year_asc" => Sort::YearAsc,
            "added" => Sort::Added,
            "rating" => Sort::Rating,
            _ => Sort::Provider,
        }
    }

    /// ORDER BY terms for items under the table alias `a` (`folded` starts with the cleaned, accent-free name, so
    /// "DE | ARD HD" sorts under A).
    pub fn items_sql(self, a: &str) -> String {
        let terms = match self {
            Sort::Provider => "",
            Sort::NameAsc => "{a}folded, ",
            Sort::NameDesc => "{a}folded DESC, ",
            Sort::Number => "{a}number IS NULL, {a}number, ",
            Sort::YearDesc => "{a}year IS NULL, {a}year DESC, ",
            Sort::YearAsc => "{a}year IS NULL, {a}year, ",
            Sort::Added => "{a}added IS NULL, {a}added DESC, ",
            Sort::Rating => "{a}rating IS NULL, {a}rating DESC, ",
        };
        format!("{terms}{{a}}position").replace("{a}", a)
    }

    /// ORDER BY for groups (categories, alias `c`): only provider order and by name; the others keep provider order.
    pub fn groups_sql(self) -> &'static str {
        match self {
            Sort::NameAsc => "c.name COLLATE NOCASE, c.position",
            Sort::NameDesc => "c.name COLLATE NOCASE DESC, c.position",
            _ => "c.position",
        }
    }
}

/// Forward-only migrations: entry i takes the schema from version i + 1 to i + 2. The base SCHEMA is version 1.
/// Never edit a released entry; append a new one (docs/DATA_MODEL.md, "Migrations").
const MIGRATIONS: &[&str] = &[
    // 1 → 2: the container extension of Xtream Codes movies and episodes (play URLs need it: mp4, mkv …).
    "ALTER TABLE items ADD COLUMN ext TEXT NOT NULL DEFAULT ''",
    // 2 → 3: profile settings (buffer preset, adaptive mode, timeshift window …) and, per channel, a buffer override
    // and the last measured video bitrate (sizes the demuxer cache). User data: updated_at for a later hub sync.
    "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL);
     ALTER TABLE stream_prefs ADD COLUMN buffer TEXT NOT NULL DEFAULT '';
     ALTER TABLE stream_prefs ADD COLUMN bitrate INTEGER NOT NULL DEFAULT 0;",
    // 3 → 4: the TV guide (epg.rs): XMLTV channels and their display names (normalised, for matching), programmes
    // with a contentless FTS index, the sources (built-in + extra URLs), the user's manual mapping (user data) and the
    // resolved item → guide channel matches.
    "CREATE TABLE epg_channels (id TEXT PRIMARY KEY, name TEXT NOT NULL, icon TEXT NOT NULL DEFAULT '',
        source INTEGER NOT NULL);
     CREATE INDEX epg_channels_lower ON epg_channels (lower(id));
     CREATE TABLE epg_names (norm TEXT PRIMARY KEY, channel TEXT NOT NULL);
     CREATE TABLE programmes (id INTEGER PRIMARY KEY, channel TEXT NOT NULL, start INTEGER NOT NULL,
        stop INTEGER NOT NULL, title TEXT NOT NULL, sub_title TEXT NOT NULL DEFAULT '', descr TEXT NOT NULL DEFAULT '',
        category TEXT NOT NULL DEFAULT '', episode TEXT NOT NULL DEFAULT '', icon TEXT NOT NULL DEFAULT '',
        source INTEGER NOT NULL);
     CREATE INDEX programmes_by_channel ON programmes (channel, start);
     CREATE INDEX programmes_by_stop ON programmes (stop);
     CREATE VIRTUAL TABLE programmes_fts USING fts5(title, sub_title, descr, content='', contentless_delete=1,
        tokenize='unicode61 remove_diacritics 2');
     CREATE TABLE epg_sources (id INTEGER PRIMARY KEY, url TEXT NOT NULL UNIQUE, builtin INTEGER NOT NULL,
        last_fetch INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT '', channels INTEGER NOT NULL DEFAULT 0,
        programmes INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL);
     CREATE TABLE epg_map (item_key TEXT PRIMARY KEY, channel TEXT NOT NULL, updated_at INTEGER NOT NULL);
     CREATE TABLE item_epg (item_key TEXT PRIMARY KEY, channel TEXT NOT NULL);
     CREATE INDEX item_epg_by_channel ON item_epg (channel);",
    // 4 → 5: catch-up: how many days back a live channel's archive reaches (0 = none); reminders for guide programmes
    // (user data), by channel and start time, since programme ids change with every guide import.
    "ALTER TABLE items ADD COLUMN archive_days INTEGER NOT NULL DEFAULT 0;
     CREATE TABLE reminders (item_key TEXT NOT NULL, start INTEGER NOT NULL, stop INTEGER NOT NULL,
        title TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (item_key, start));",
    // 5 → 6: search in every section. `folded`: the cleaned names (plus tvg-name) lower-case and without accents, for
    // mid-word matches ("sport" → "Eurosport") by a plain scan when word matches don't fill a page; a vocabulary
    // view of the name index feeds typo matching; the last searches per section (user data). No extra full-text
    // index: each one cost about a second per 150k entries at every sync (import budget, bench gate). `reindex` fills
    // `folded` right after this step; the next sync adds the tvg-names.
    "ALTER TABLE items ADD COLUMN folded TEXT NOT NULL DEFAULT '';
     CREATE VIRTUAL TABLE items_vocab USING fts5vocab(items_fts, 'row');
     CREATE TABLE search_history (section TEXT NOT NULL, query TEXT NOT NULL, updated_at INTEGER NOT NULL,
        PRIMARY KEY (section, query));",
    // 6 → 7: continue watching: where a movie or episode was left (user data, seconds).
    "CREATE TABLE resume (key TEXT PRIMARY KEY, position INTEGER NOT NULL, duration INTEGER NOT NULL,
        updated_at INTEGER NOT NULL);",
    // 7 → 8: groups the user hid (user data): left out of the lists, search, the guide and every row.
    "CREATE TABLE hidden_groups (kind INTEGER NOT NULL, category TEXT NOT NULL, updated_at INTEGER NOT NULL,
        PRIMARY KEY (kind, category));",
    // 8 → 9: sort by "recently added" and "rating" (Xtream Codes `added` / `last_modified` and `rating`; M3U has
    // neither, so both stay NULL there). Catalogue data: the next sync fills them. And a display name may name a
    // channel in several guide sources (the match picks the one with programmes, the provider's first), so
    // `epg_names` is keyed by name and channel (derived data: copied over, rebuilt by every import).
    "ALTER TABLE items ADD COLUMN added INTEGER;
     ALTER TABLE items ADD COLUMN rating REAL;
     CREATE TABLE epg_names_new (norm TEXT NOT NULL, channel TEXT NOT NULL, PRIMARY KEY (norm, channel));
     INSERT INTO epg_names_new SELECT norm, channel FROM epg_names;
     DROP TABLE epg_names;
     ALTER TABLE epg_names_new RENAME TO epg_names;",
    // 9 → 10: guide sources: an offset of their own (the profile's stays the provider's; extra sources take it over,
    // so nothing shifts on update), what the server said about the last download (to ask for changes only) and what
    // it was imported with. Channels: whether the file has programmes for them, for the mapping suggestions.
    "ALTER TABLE epg_sources ADD COLUMN offset_hours INTEGER NOT NULL DEFAULT 0;
     ALTER TABLE epg_sources ADD COLUMN etag TEXT NOT NULL DEFAULT '';
     ALTER TABLE epg_sources ADD COLUMN last_modified TEXT NOT NULL DEFAULT '';
     ALTER TABLE epg_sources ADD COLUMN imported_with TEXT NOT NULL DEFAULT '';
     ALTER TABLE epg_channels ADD COLUMN filled INTEGER NOT NULL DEFAULT 0;
     UPDATE epg_sources SET offset_hours = coalesce((SELECT CAST(value AS INTEGER) FROM settings
        WHERE key = 'guide_offset_hours'), 0) WHERE builtin = 0;",
    // 10 → 11: movies and episodes seen to the end (user data). An unmark is stored too (watched = 0), so it wins
    // over an older mark from an import or from Simkl.
    // The user's own groups, names and group order (groups.rs, user data); removed ones stay as deleted = 1. And
    // TMDB's answers per item (tmdb.rs, a cache: kept 30 days, not exported), and episodes Simkl knows as watched
    // whose series hasn't been opened yet (watch_import.rs; applied when it is), and the recordings of this device
    // (recorder.rs; not exported: their files are here).
    "CREATE TABLE watched (key TEXT PRIMARY KEY, watched INTEGER NOT NULL, updated_at INTEGER NOT NULL);
     CREATE TABLE custom_groups (id TEXT PRIMARY KEY, kind INTEGER NOT NULL, name TEXT NOT NULL,
        position INTEGER NOT NULL, deleted INTEGER NOT NULL, updated_at INTEGER NOT NULL);
     CREATE TABLE custom_group_items (group_id TEXT NOT NULL, item_key TEXT NOT NULL, position INTEGER NOT NULL,
        deleted INTEGER NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (group_id, item_key));
     CREATE TABLE group_prefs (kind INTEGER NOT NULL, category TEXT NOT NULL, name TEXT NOT NULL DEFAULT '',
        position INTEGER, updated_at INTEGER NOT NULL, PRIMARY KEY (kind, category));
     CREATE TABLE item_prefs (key TEXT PRIMARY KEY, name TEXT NOT NULL, provider_name TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL);
     CREATE TABLE tmdb (key TEXT PRIMARY KEY, data TEXT NOT NULL, fetched_at INTEGER NOT NULL);
     CREATE TABLE waiting_watched (series TEXT NOT NULL, season INTEGER NOT NULL, episode INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, PRIMARY KEY (series, season, episode));
     CREATE TABLE recordings (id INTEGER PRIMARY KEY, item_key TEXT NOT NULL, title TEXT NOT NULL,
        start INTEGER NOT NULL, stop INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'scheduled',
        file TEXT NOT NULL DEFAULT '', message TEXT NOT NULL DEFAULT '', bytes INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL);",
    // 11 → 12: removals travel (owner decision). A favourite, hidden group, resume point, guide mapping or reminder
    // the user removed leaves a row here (its table, its key, when), so a sync with a device that still has it
    // removes it there instead of bringing it back (userdata.rs). One table beside the user tables, not a `deleted`
    // column in each: their rows really go, so no read needs a filter that could be forgotten. `k2` is the second
    // key column ('' for one-column keys): hidden_groups (kind, category), reminders (item_key, start).
    "CREATE TABLE removed (tbl TEXT NOT NULL, k1 TEXT NOT NULL, k2 TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL, PRIMARY KEY (tbl, k1, k2));",
    // 12 → 13: seconds watched per local day and item, for "Your week" (Settings → Playback). `day` is the local
    // date as days since 1970-01-01 (the app knows the time zone, the core doesn't). Stays on this device: summed
    // seconds can't merge by "newer wins", so userdata.rs leaves it out. Rows older than WATCH_DAYS go at an open.
    "CREATE TABLE watch_time (day INTEGER NOT NULL, key TEXT NOT NULL, secs INTEGER NOT NULL,
        PRIMARY KEY (day, key));",
    // 13 → 14: My list, the movies and series the user wants to watch later (UserList::Watchlist). Shaped like
    // favourites and travelling like them (userdata.rs), removals included.
    "CREATE TABLE watchlist (key TEXT PRIMARY KEY, updated_at INTEGER NOT NULL);",
    // 14 → 15: series rules: every programme of a title on a channel gets a reminder or (`record` = 1) a recording
    // (library.rs series_rule_due). Stays on this device like the recordings: a recording rule belongs to the
    // device that records, and the reminders a rule sets travel anyway.
    "CREATE TABLE series_rules (item_key TEXT NOT NULL, title TEXT NOT NULL, record INTEGER NOT NULL,
                                updated_at INTEGER NOT NULL, PRIMARY KEY (item_key, title, record));",
    // 15 → 16: a series' genres from the provider's list ("Drama, Crime"; Xtream Codes series only, '' otherwise),
    // for the library page's genre rows and chips (library.rs group_genres). The next sync fills it.
    "ALTER TABLE items ADD COLUMN genre TEXT NOT NULL DEFAULT ''",
    // 16 → 17: Sport page follows (sport.rs): a team (0), competition (1) or word (2) the user follows so matching
    // events surface first. `key` is the folded name (db::fold), so "Darts", "DARTS" and "darts" are one follow on
    // every device and one removal (`removed.k2` is the key) unfollows them all; `name` is the spelling first followed
    // here, trimmed, for display. User data that travels with removals like `hidden_groups` (userdata.rs).
    "CREATE TABLE followed (kind INTEGER NOT NULL, key TEXT NOT NULL, name TEXT NOT NULL,
        updated_at INTEGER NOT NULL, PRIMARY KEY (kind, key));",
    // 17 → 18: `show_last`: the episode last watched or started per Xtream Codes series. `resume` and `watched` name
    // only the episode, so a device that never opened the series couldn't tell which one to fetch for Continue
    // watching ([continue_watching]). `not_interested`: titles kept out of the suggestions ([UserList]). Both are user
    // data that travels (userdata.rs).
    "CREATE TABLE show_last (series TEXT PRIMARY KEY, key TEXT NOT NULL, updated_at INTEGER NOT NULL);
     INSERT INTO show_last SELECT i.category, i.key, max(w.t) FROM (
        SELECT key, updated_at t FROM watched WHERE watched = 1 UNION ALL SELECT key, updated_at FROM resume) w
        JOIN items i ON i.key = w.key AND i.kind = 2 AND i.category LIKE 'series:%' GROUP BY i.category;
     CREATE TABLE not_interested (key TEXT PRIMARY KEY, updated_at INTEGER NOT NULL);",
    // 18 → 19: a movie's versions (4K, HD, languages) as one tile. `work` is what they share ([work_of]; '' for anything
    // else), `twin` whether another version stands for this one in the lists ([mark_versions]). The next sync fills both.
    "ALTER TABLE items ADD COLUMN work TEXT NOT NULL DEFAULT '';
     ALTER TABLE items ADD COLUMN twin INTEGER NOT NULL DEFAULT 0;
     CREATE INDEX items_work ON items (work) WHERE work != '';",
    // 19 → 20: downloads for watching offline (downloads.rs) and the series whose next unwatched episodes are kept
    // downloaded. Both stay on this device: the files are here. `key` is the item's, so where it was left, its mark
    // and Trakt go on as when streamed; the rest is a copy of what the list and the title's page show, since the
    // provider may drop the title. `source`: '' the provider, 'until:<unix seconds>' a catch-up programme's end, else
    // the address another device offers it at. `auto` = 1 came by a series' rule; state 'removed' is one of those the
    // user deleted, so the rule doesn't bring it back.
    "CREATE TABLE downloads (key TEXT PRIMARY KEY, kind INTEGER NOT NULL, title TEXT NOT NULL,
        series_key TEXT NOT NULL DEFAULT '', series TEXT NOT NULL DEFAULT '', season INTEGER NOT NULL DEFAULT 0,
        episode INTEGER NOT NULL DEFAULT 0, logo TEXT NOT NULL DEFAULT '', plot TEXT NOT NULL DEFAULT '',
        source TEXT NOT NULL DEFAULT '', state TEXT NOT NULL DEFAULT 'queued', file TEXT NOT NULL DEFAULT '',
        message TEXT NOT NULL DEFAULT '', bytes INTEGER NOT NULL DEFAULT 0, size INTEGER NOT NULL DEFAULT 0,
        auto INTEGER NOT NULL DEFAULT 0, added_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
     CREATE TABLE download_rules (series_key TEXT PRIMARY KEY, series TEXT NOT NULL, updated_at INTEGER NOT NULL);",
    // 20 → 21: speed only, no data changes. Newest first is read off an index ([newest]) instead of sorting every movie
    // at each visit of Home; the groups' index also carries `twin`, so counting a kind's groups never opens a row; the
    // few channels with catch-up have their own (Home's missed films, epg.rs missed).
    "CREATE INDEX items_archive ON items (archive_days) WHERE archive_days > 0;
     CREATE INDEX items_newest ON items (kind, added DESC, position) WHERE twin = 0;
     DROP INDEX items_by_category;
     CREATE INDEX items_by_category ON items (kind, category, position, twin);",
    // 21 → 22: Mediathek titles in the user's lists (kept_shows.rs). They have no `items` row, so what their tiles show
    // is kept as JSON under the key `resume`, `watchlist` and `followed` name them by; user data that travels.
    // `known_episodes`: the episodes this device saw of each followed series (a JSON list of keys), to tell new ones.
    "CREATE TABLE kept_shows (key TEXT PRIMARY KEY, data TEXT NOT NULL, updated_at INTEGER NOT NULL);
     CREATE TABLE known_episodes (series TEXT PRIMARY KEY, episodes TEXT NOT NULL);",
];
const SCHEMA_VERSION: i64 = 1 + MIGRATIONS.len() as i64;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS categories (
    kind INTEGER NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL, position INTEGER NOT NULL,
    PRIMARY KEY (kind, id));
CREATE TABLE IF NOT EXISTS items (
    key TEXT PRIMARY KEY,
    kind INTEGER NOT NULL,
    name TEXT NOT NULL,
    category TEXT NOT NULL,
    logo TEXT NOT NULL DEFAULT '',
    epg_id TEXT NOT NULL DEFAULT '',
    number INTEGER,
    url TEXT NOT NULL DEFAULT '',
    season INTEGER, episode INTEGER, year INTEGER,
    position INTEGER NOT NULL,
    seen INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS items_by_category ON items (kind, category, position);
CREATE INDEX IF NOT EXISTS items_by_number ON items (kind, number);
-- Contentless FTS: the text lives in items; rowids match. remove_diacritics 2 folds ü→u, é→e … for search.
CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
    name, alt, content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2');
-- User data: stable keys + updated_at, so a later home hub can sync it (docs/DATA_MODEL.md).
CREATE TABLE IF NOT EXISTS favourites (key TEXT PRIMARY KEY, updated_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS recents (key TEXT PRIMARY KEY, updated_at INTEGER NOT NULL);
-- Per channel: the URL form that last worked (the watchdog's TS ↔ HLS switch).
CREATE TABLE IF NOT EXISTS stream_prefs (key TEXT PRIMARY KEY, prefer_hls INTEGER NOT NULL, updated_at INTEGER NOT NULL);
-- Every recovery the watchdog made or gave up on (Settings → Playback → Stream health, diagnostics export).
CREATE TABLE IF NOT EXISTS stream_health (
    id INTEGER PRIMARY KEY, at INTEGER NOT NULL, key TEXT NOT NULL, trigger TEXT NOT NULL,
    attempts INTEGER NOT NULL, recovered INTEGER NOT NULL, secs INTEGER NOT NULL);
";

/// Opens (creating if needed) a profile database at `path` (":memory:" for tests).
pub fn open(path: &Path) -> Result<Connection> {
    let conn = Connection::open(path)?;
    conn.pragma_update(None, "journal_mode", "WAL")?; // readers keep browsing while a sync writes
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    // 8 MB of pages kept instead of 2: a first import of 100k entries no longer reads its own index pages back.
    conn.pragma_update(None, "cache_size", CACHE_KIB)?;
    conn.execute_batch(SCHEMA)?;
    let version: Option<String> = conn
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| {
            r.get(0)
        })
        .optional()?;
    let fresh = version.is_none();
    let mut current: i64 = version.and_then(|v| v.parse().ok()).unwrap_or(1);
    if current < SCHEMA_VERSION && !fresh && path != Path::new(":memory:") {
        // Hard to undo: copy the database first (data safety rule). The WAL is checkpointed into it beforehand.
        conn.pragma_update(None, "wal_checkpoint", "TRUNCATE")?;
        let backup = path.with_extension(format!("db.bak-{}", unix_now()));
        std::fs::copy(path, &backup)
            .map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))?;
    }
    while current < SCHEMA_VERSION {
        migrate_step(&conn, current, MIGRATIONS[(current - 1) as usize])?;
        current += 1;
    }
    conn.execute(
        "DELETE FROM removed WHERE updated_at < ?1",
        [unix_now() - REMOVAL_DAYS * 86_400],
    )?;
    // A day of slack for the local date's offset from UTC.
    conn.execute(
        "DELETE FROM watch_time WHERE day < ?1",
        [unix_now() / 86_400 - WATCH_DAYS - 1],
    )?;
    if path != Path::new(":memory:") {
        prune_backups(&conn, path);
        for (at, copy) in fold_copies(path) {
            if at < unix_now() - FOLD_COPY_DAYS * 86_400 {
                let _ = std::fs::remove_file(copy); // tried again at the next open
            }
        }
    }
    Ok(conn)
}

/// One migration step with its version number, all or nothing: after a crash or an error halfway the next start finds
/// the version it left, not a half-changed schema whose ALTERs would fail a second time.
fn migrate_step(conn: &Connection, from: i64, sql: &str) -> Result<()> {
    let tx = conn.unchecked_transaction()?;
    tx.execute_batch(sql)?;
    if from == 5 {
        reindex(&tx)?; // step 5 → 6 added empty search indexes
    }
    tx.execute(
        "INSERT INTO meta (key, value) VALUES ('schema', ?1) ON CONFLICT (key) DO UPDATE SET value = ?1",
        [(from + 1).to_string()],
    )?;
    tx.commit()
}

/// The backups of the database at `path` (`<name>.db.bak-<unix seconds>`, nothing else), oldest first.
pub fn backups(path: &Path) -> Vec<PathBuf> {
    let Some(prefix) = path
        .file_name()
        .map(|n| format!("{}.bak-", n.to_string_lossy()))
    else {
        return Vec::new();
    };
    let mut found: Vec<(u64, PathBuf)> = path
        .parent()
        .and_then(|dir| std::fs::read_dir(dir).ok())
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let at = name.strip_prefix(&prefix)?;
            // Digits only: parse() alone would also take "+5".
            let digits = at.bytes().all(|b| b.is_ascii_digit());
            Some((at.parse().ok().filter(|_| digits)?, e.path()))
        })
        .collect();
    found.sort();
    found.into_iter().map(|(_, p)| p).collect()
}

/// How long a removal mark (`removed`) travels: every finished movie or episode, unfavourite, unhide and unmap leaves
/// one, and each goes with every sync, so they can't stay for good. A device offline for longer than this may bring
/// such a row back with its next sync.
const REMOVAL_DAYS: i64 = 180;

/// How long the copy of a profile folded into another stays ([fold_copies]): long enough to notice a bad merge.
const FOLD_COPY_DAYS: i64 = 30;

/// The copies of profiles folded into the database at `path` (`<name>.db.fold-<from id>-<unix seconds>`, written by
/// library.rs fold_profile), with their times. Not backups of `path` itself: [prune_backups] keeps only the newest
/// backup, which would drop a fold's copy at the next migration; these go after [FOLD_COPY_DAYS] instead.
pub fn fold_copies(path: &Path) -> Vec<(i64, PathBuf)> {
    let Some(prefix) = path
        .file_name()
        .map(|n| format!("{}.fold-", n.to_string_lossy()))
    else {
        return Vec::new();
    };
    path.parent()
        .and_then(|dir| std::fs::read_dir(dir).ok())
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let at = name.strip_prefix(&prefix)?.rsplit('-').next()?;
            let digits = !at.is_empty() && at.bytes().all(|b| b.is_ascii_digit());
            Some((at.parse().ok().filter(|_| digits)?, e.path()))
        })
        .collect()
}

/// Deletes all but the newest backup (owner decision), and only while the opened database is sound: a damaged one may
/// need an older copy. Nothing to prune costs one directory listing; the check runs only before a deletion.
fn prune_backups(conn: &Connection, path: &Path) {
    let all = backups(path);
    let Some((_newest, old)) = all.split_last().filter(|(_, old)| !old.is_empty()) else {
        return;
    };
    let sound = conn
        .query_row("PRAGMA quick_check(1)", [], |r| r.get::<_, String>(0))
        .is_ok_and(|r| r == "ok");
    if !sound {
        tracing::warn!("database check failed, all backups kept");
        return;
    }
    for p in old {
        if let Err(e) = std::fs::remove_file(p) {
            tracing::warn!("old database backup not deleted: {e}"); // tried again at the next start
        }
    }
}

/// Fills `folded` from the stored names (after migration 6); the tvg-names follow with the next sync.
fn reindex(conn: &Connection) -> Result<()> {
    let rows: Vec<(i64, String)> = conn
        .prepare("SELECT rowid, name FROM items")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<Result<_>>()?;
    let mut set = conn.prepare("UPDATE items SET folded = ?2 WHERE rowid = ?1")?;
    for (rowid, name) in rows {
        set.execute(params![rowid, fold(&clean_name(&name))])?;
    }
    Ok(())
}

/// Writes one item into the name index, replacing what was there unless the row is `fresh` (just inserted: nothing
/// to delete; the delete was a fifth of a 150k import).
fn index_item(conn: &Connection, rowid: i64, fresh: bool, name: &str, alt: &str) -> Result<()> {
    if !fresh {
        conn.prepare_cached("DELETE FROM items_fts WHERE rowid = ?1")?
            .execute([rowid])?;
    }
    conn.prepare_cached("INSERT INTO items_fts (rowid, name, alt) VALUES (?1, ?2, ?3)")?
        .execute(params![rowid, name, alt])?;
    Ok(())
}

/// Changes an item's name with its search index (the user's own name, groups.rs).
pub fn rename_item(conn: &Connection, key: &str, name: &str) -> Result<()> {
    let alt = clean_name(name);
    let rowid: i64 = conn.query_row(
        "UPDATE items SET name = ?2, folded = ?3 WHERE key = ?1 RETURNING rowid",
        params![key, name, fold(&alt)],
        |r| r.get(0),
    )?;
    index_item(conn, rowid, false, name, &alt)
}

pub(crate) fn unix_now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// FNV-1a 64: a stable hash for keys (std's hasher may change between Rust versions; keys must not).
pub fn fnv1a(s: &str) -> u64 {
    s.bytes().fold(0xcbf2_9ce4_8422_2325, |h, b| {
        (h ^ b as u64).wrapping_mul(0x0000_0100_0000_01b3)
    })
}

/// Replaces each non-empty secret with `{secretN}` (longest first, so a password containing the username stays whole).
pub fn template_secrets(url: &str, secrets: &[&str]) -> String {
    let mut order: Vec<(usize, &str)> = secrets
        .iter()
        .copied()
        .enumerate()
        .filter(|(_, s)| !s.is_empty())
        .collect();
    order.sort_by_key(|(_, s)| std::cmp::Reverse(s.len()));
    let mut out = url.to_string();
    for (i, s) in order {
        out = out.replace(s, &format!("{{secret{i}}}"));
    }
    out
}

/// The reverse of `template_secrets`, at play time only.
pub fn fill_secrets(url: &str, secrets: &[&str]) -> String {
    let mut out = url.to_string();
    for (i, s) in secrets.iter().enumerate() {
        out = out.replace(&format!("{{secret{i}}}"), s);
    }
    out
}

/// The stable key of an M3U entry: the Xtream Codes stream id when the URL has the XC path form, else a URL hash.
pub fn m3u_key(kind: Kind, templated_url: &str) -> String {
    let path = templated_url.split('?').next().unwrap_or("");
    let segs: Vec<&str> = path.split('/').collect();
    // …/<live|movie|series>/<user>/<pass>/<id>.<ext>
    if segs.len() >= 4 {
        let n = segs.len();
        if matches!(segs[n - 4], "live" | "movie" | "series") {
            let id = segs[n - 1].split('.').next().unwrap_or("");
            if !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()) {
                let prefix = match kind {
                    Kind::Live => "live",
                    Kind::Movie => "movie",
                    _ => "episode",
                };
                return format!("{prefix}:{id}");
            }
        }
    }
    format!("url:{:016x}", fnv1a(templated_url))
}

/// The searchable alternative name: without country prefixes (`DE |`, `[DE]`, `DE:`) and quality tags.
pub fn clean_name(name: &str) -> String {
    // "|DE| Name" is "DE| Name" below.
    let mut s = name.trim().trim_start_matches('|');
    // "DE | Name", "DE: Name", "[DE] Name", "DE - Name"
    if let Some(rest) = s
        .strip_prefix('[')
        .and_then(|r| r.split_once(']'))
        .map(|(_, r)| r)
    {
        s = rest.trim();
    } else if let Some((head, rest)) = s.split_once(['|', ':'])
        && head.trim().len() <= 4
    {
        s = rest.trim();
    }
    const TAGS: &[&str] = &[
        "HD", "FHD", "UHD", "4K", "8K", "SD", "HEVC", "H265", "HDR", "MULTI", "RAW",
    ];
    s.split_whitespace()
        .filter(|w| {
            !TAGS.contains(
                &w.trim_matches(['(', ')', '[', ']'])
                    .to_ascii_uppercase()
                    .as_str(),
            )
        })
        .collect::<Vec<_>>()
        .join(" ")
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct ImportStats {
    pub entries: usize,
    pub skipped: usize,
    pub removed: usize,
    pub categories: usize,
    /// M3U: the playlist's guide URL (header `url-tvg`), if any.
    pub tvg_url: Option<String>,
}

/// One catalogue row as a source delivers it (M3U entry or Xtream Codes stream).
#[derive(Debug, Clone, Default)]
pub struct NewItem {
    pub key: String,
    pub name: String,
    /// Extra searchable text (e.g. tvg-name); the cleaned name is added automatically.
    pub alt: String,
    pub category: String,
    pub logo: String,
    pub epg_id: String,
    pub number: Option<u32>,
    /// Credential-free (templated) URL; empty for Xtream Codes, whose URLs are built at play time.
    pub url: String,
    pub season: Option<u32>,
    pub episode: Option<u32>,
    pub year: Option<u32>,
    /// Xtream Codes movies/episodes: the container extension for the play URL.
    pub ext: String,
    /// Live channels: days the provider keeps for catch-up (0 = none).
    pub archive_days: u32,
    /// Xtream Codes movies and series: when the provider added it (unix seconds), for "recently added".
    pub added: Option<i64>,
    /// Xtream Codes movies and series: the provider's rating (0–10; a 0 counts as "no rating").
    pub rating: Option<f64>,
    /// Xtream Codes series: the provider's genres, normalised to "Drama, Crime" ([genre_text]); '' otherwise.
    pub genre: String,
}

/// Where the free TV groups start in the categories' order: after any provider's (no provider has a million groups).
const FREE_POSITION: i64 = 1_000_000;

/// Where a stepped write ([Sync], [import_m3u], xtream::write) gets its connection for each step: a plain connection
/// (tests, the bench) or the app's shared one (Library), locked only for one step at a time so the app's UI-thread
/// calls (favourites, progress, settings) get in between instead of waiting for a whole sync.
pub trait Steps {
    fn with<R>(&mut self, f: impl FnOnce(&mut Connection) -> R) -> R;
}

impl Steps for &mut Connection {
    fn with<R>(&mut self, f: impl FnOnce(&mut Connection) -> R) -> R {
        f(self)
    }
}

impl Steps for &Db {
    fn with<R>(&mut self, f: impl FnOnce(&mut Connection) -> R) -> R {
        f(&mut self.lock())
    }
}

/// A profile's database: one connection that writes, and [READERS] read-only ones beside it. The file is in WAL mode, so
/// a read never waits for a sync's or a guide import's writes (it sees everything committed before it, so also the
/// app's own last change). Use [Db::read] for anything that only selects, [Db::lock] for the rest: a write through a
/// reader fails with "attempt to write a readonly database". Each guard records its call site, and a wait or a hold of
/// at least [crate::diag::SLOW_LOCK] goes into the diagnostics log with both sites. A UI-thread (sync) call waiting
/// for the writer freezes the whole app, so this is the first place to look at a hang (the log's "UI stalled …
/// database lock held by <file:line>").
pub struct Db {
    writer: std::sync::Arc<std::sync::Mutex<Connection>>,
    /// Empty for an in-memory database (tests): its reads share the writer.
    readers: Vec<std::sync::Mutex<Connection>>,
    /// Settings changed while something else wrote, with their time ([Db::set_setting]).
    waiting: std::sync::Arc<std::sync::Mutex<WaitingSettings>>,
}

type WaitingSettings = std::collections::BTreeMap<String, (String, i64)>;

/// Three: Home and a search in the background may keep two busy, and the UI thread's small reads still find one free.
const READERS: usize = 3;
/// The pages a connection keeps, 8 MB (negative: KiB, not pages).
const CACHE_KIB: i64 = -8000;

/// Prepared statements kept per connection (rusqlite's own default is 16): Home alone asks more different ones than
/// that, so each visit prepared them all again.
const STATEMENTS: usize = 64;

/// A locked connection of [Db]: derefs to it; logs a slow hold when dropped.
pub struct DbGuard<'a> {
    conn: std::sync::MutexGuard<'a, Connection>,
    at: &'static std::panic::Location<'static>,
    since: std::time::Instant,
    /// Only the writer is named as the holder in a stall's log line.
    writes: bool,
}

impl Db {
    pub fn new(conn: Connection) -> Result<Db> {
        let path = conn.path().unwrap_or_default().to_string();
        conn.set_prepared_statement_cache_capacity(STATEMENTS);
        let mut readers = Vec::new();
        if !path.is_empty() {
            for _ in 0..READERS {
                let reader = Connection::open(&path)?;
                reader.pragma_update(None, "query_only", true)?;
                // As much as the writer keeps (SQLite's own 2 MB hold a fraction of a big library's index), so a page
                // read once for a list or a search is there for the next. Filled only by what is read.
                reader.pragma_update(None, "cache_size", CACHE_KIB)?;
                reader.set_prepared_statement_cache_capacity(STATEMENTS);
                readers.push(std::sync::Mutex::new(reader));
            }
        }
        Ok(Db {
            writer: std::sync::Arc::new(std::sync::Mutex::new(conn)),
            readers,
            waiting: Default::default(),
        })
    }

    /// Waits for the writing connection (a poisoned lock panics, as `lock().unwrap()` did).
    #[track_caller]
    pub fn lock(&self) -> DbGuard<'_> {
        let at = std::panic::Location::caller();
        let asked = std::time::Instant::now();
        // Who holds it as we start waiting (one global slot: with two profiles' databases open it may name the
        // other one; good enough for a log line).
        let holder = crate::diag::holder();
        let conn = self.writer.lock().unwrap();
        let since = std::time::Instant::now();
        crate::diag::set_holder(Some((at, since)));
        let waited = since - asked;
        if waited >= crate::diag::SLOW_LOCK {
            let by = holder.map_or("?".to_string(), |(p, _)| p.to_string());
            crate::diag::append(&format!(
                "database: {at} waited {} ms for {by}",
                waited.as_millis()
            ));
        }
        DbGuard {
            conn,
            at,
            since,
            writes: true,
        }
    }

    /// Whether every changed setting is in the file (tests).
    #[cfg(test)]
    pub fn settled(&self) -> bool {
        self.waiting.lock().unwrap().is_empty()
    }

    /// A profile setting, or None when never set.
    pub fn setting(&self, key: &str) -> Result<Option<String>> {
        if let Some((value, _)) = self.waiting.lock().unwrap().get(key) {
            return Ok(Some(value.clone()));
        }
        self.read()
            .query_row("SELECT value FROM settings WHERE key = ?1", [key], |r| {
                r.get(0)
            })
            .optional()
    }

    /// Changes a setting without ever waiting: the UI thread calls this on a tap, and a sync's or a guide's write in
    /// progress would freeze the app until its step is done. Then the value waits in memory, where [Db::setting]
    /// finds it at once, and a thread writes it as soon as the writer is free.
    pub fn set_setting(&self, key: &str, value: &str) -> Result<()> {
        let mut waiting = self.waiting.lock().unwrap();
        if waiting.is_empty()
            && let Ok(conn) = self.writer.try_lock()
        {
            return write_setting(&conn, key, value, unix_now());
        }
        let first = waiting.is_empty();
        waiting.insert(key.to_string(), (value.to_string(), unix_now()));
        drop(waiting);
        if first {
            let (writer, waiting) = (self.writer.clone(), self.waiting.clone());
            std::thread::spawn(move || {
                // A panic elsewhere poisoned it: every other write fails loudly then, this one has nobody to tell.
                let Ok(conn) = writer.lock() else { return };
                // Emptied only once written, so a reader finds each value in one place or the other.
                let mut waiting = waiting.lock().unwrap();
                for (key, (value, at)) in waiting.iter() {
                    if let Err(e) = write_setting(&conn, key, value, *at) {
                        crate::diag::append(&format!("database: setting {key} not saved: {e}"));
                    }
                }
                waiting.clear();
            });
        }
        Ok(())
    }

    /// A connection that only reads: whichever is free first.
    #[track_caller]
    pub fn read(&self) -> DbGuard<'_> {
        if self.readers.is_empty() {
            return self.lock();
        }
        // Asked in turn, not waiting for a fixed one: that could be the one a slow search holds.
        let conn = loop {
            let free = self.readers.iter().find_map(|r| match r.try_lock() {
                Ok(conn) => Some(conn),
                // A panic during a read leaves nothing half done.
                Err(std::sync::TryLockError::Poisoned(e)) => Some(e.into_inner()),
                Err(std::sync::TryLockError::WouldBlock) => None,
            });
            if let Some(conn) = free {
                break conn;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        };
        DbGuard {
            conn,
            at: std::panic::Location::caller(),
            since: std::time::Instant::now(),
            writes: false,
        }
    }
}

impl std::ops::Deref for DbGuard<'_> {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        &self.conn
    }
}

impl std::ops::DerefMut for DbGuard<'_> {
    fn deref_mut(&mut self) -> &mut Connection {
        &mut self.conn
    }
}

impl Drop for DbGuard<'_> {
    fn drop(&mut self) {
        let held = self.since.elapsed();
        if self.writes {
            crate::diag::set_holder(None);
        }
        if held >= crate::diag::SLOW_LOCK {
            crate::diag::append(&format!(
                "database: {} held the lock {} ms",
                self.at,
                held.as_millis()
            ));
        }
    }
}

fn write_setting(conn: &Connection, key: &str, value: &str, at: i64) -> Result<()> {
    conn.prepare_cached(
        "INSERT INTO settings (key, value, updated_at) VALUES (?1, ?2, ?3)
         ON CONFLICT (key) DO UPDATE SET value = ?2, updated_at = ?3",
    )?
    .execute(params![key, value, at])?;
    Ok(())
}

/// One sync of a profile's catalogue, written in steps of [crate::epg::IMPORT_CHUNK] rows (owner decision): each
/// step upserts its rows by key in one short transaction, and only [Sync::finish] removes what the source no longer
/// has and replaces the categories. Between the steps readers see the catalogue half-updated (new rows already, the
/// stale ones still); a failure midway keeps the upserted rows and removes nothing, and the next sync's generation
/// heals the rest. Debugging a slow sync: time the parse/fetch apart from the steps.
pub struct Sync {
    generation: i64,
    /// The first import: no row to compare with.
    empty: bool,
    position: i64,
    categories: Vec<(Kind, String, String)>,
    /// The (kind, id) pairs in `categories`: an M3U names its group on every entry.
    known: std::collections::HashSet<(i64, String)>,
    queue: Vec<(Kind, NewItem)>,
}

impl Sync {
    pub fn begin(conn: &Connection) -> Result<Sync> {
        let (generation, empty) = conn.query_row(
            "SELECT coalesce(max(seen), 0) + 1, count(*) = 0 FROM items",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        Ok(Sync {
            generation,
            empty,
            position: 0,
            categories: Vec::new(),
            known: Default::default(),
            queue: Vec::new(),
        })
    }

    /// A category in provider order (`id` = provider category id, or the group name for M3U).
    pub fn category(&mut self, kind: Kind, id: &str, name: &str) {
        if self.known.insert((kind as i64, id.to_string())) {
            self.categories
                .push((kind, id.to_string(), name.to_string()));
        }
    }

    /// Queues an item for the next step. True once a step's worth waits: write it with [Sync::step].
    pub fn item(&mut self, kind: Kind, it: NewItem) -> bool {
        self.queue.push((kind, it));
        self.queue.len() >= crate::epg::IMPORT_CHUNK
    }

    /// Writes the queued items in one transaction.
    pub fn step(&mut self, conn: &mut Connection) -> Result<()> {
        let tx = conn.transaction()?;
        self.write_queue(&tx)?;
        tx.commit()
    }

    fn write_queue(&mut self, tx: &Connection) -> Result<()> {
        for (kind, it) in std::mem::take(&mut self.queue) {
            let alt = format!("{} {}", clean_name(&it.name), clean_name(&it.alt));
            let folded = fold(&alt);
            let work = if kind == Kind::Movie {
                work_of(&it.name)
            } else {
                String::new()
            };
            // Most rows of a sync are the ones already here: those only get the new generation (and place). Writing
            // them whole, indexes and search index included, was most of a sync's work.
            let known: Option<(i64, bool)> = if self.empty {
                None
            } else {
                tx.prepare_cached(
                    "SELECT rowid, position = ?19 FROM items WHERE key = ?1 AND kind = ?2 AND name = ?3 AND category = ?4
                       AND logo = ?5 AND epg_id = ?6 AND number IS ?7 AND url = ?8 AND season IS ?9 AND episode IS ?10
                       AND year IS ?11 AND ext = ?12 AND archive_days = ?13 AND folded = ?14 AND added IS ?15
                       AND rating IS ?16 AND genre = ?17 AND work = ?18",
                )?
                .query_row(
                    params![it.key, kind as i64, it.name, it.category, it.logo, it.epg_id, it.number, it.url, it.season,
                            it.episode, it.year, it.ext, it.archive_days, folded, it.added, it.rating, it.genre, work,
                            self.position],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?
            };
            if let Some((rowid, in_place)) = known {
                if in_place {
                    tx.prepare_cached("UPDATE items SET seen = ?2 WHERE rowid = ?1")?
                        .execute([rowid, self.generation])?;
                } else {
                    tx.prepare_cached(
                        "UPDATE items SET seen = ?2, position = ?3 WHERE rowid = ?1",
                    )?
                    .execute([rowid, self.generation, self.position])?;
                }
                self.position += 1;
                continue;
            }
            // An upsert that inserts moves last_insert_rowid to the new row; one that updates leaves it alone.
            let before = tx.last_insert_rowid();
            let rowid: i64 = tx.prepare_cached(
                "INSERT INTO items (key, kind, name, category, logo, epg_id, number, url, season, episode, year, position, seen, ext,
                   archive_days, folded, added, rating, genre, work)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20)
                 ON CONFLICT (key) DO UPDATE SET kind = ?2, name = ?3, category = ?4, logo = ?5, epg_id = ?6,
                   number = ?7, url = ?8, season = ?9, episode = ?10, year = ?11, position = ?12, seen = ?13, ext = ?14,
                   archive_days = ?15, folded = ?16, added = ?17, rating = ?18, genre = ?19, work = ?20
                 RETURNING rowid",
            )?.query_row(
                params![it.key, kind as i64, it.name, it.category, it.logo, it.epg_id, it.number, it.url, it.season,
                        it.episode, it.year, self.position, self.generation, it.ext, it.archive_days, folded,
                        it.added, it.rating, it.genre, work],
                |r| r.get(0),
            )?;
            let fresh = tx.last_insert_rowid() != before && tx.last_insert_rowid() == rowid;
            index_item(tx, rowid, fresh, &it.name, &alt)?;
            self.position += 1;
        }
        // The user's own names go back on at once, so a renamed channel doesn't show the provider's name meanwhile.
        crate::groups::apply(tx)
    }

    /// Keeps every existing row of `kind` as if the source had sent it again. For a list that came back empty
    /// while the catalogue has rows of that kind: real panels answer `[]` now and then under load, and treating
    /// that as "everything was removed" would wipe the user's movies until the next sync.
    pub fn keep_kind(&self, conn: &Connection, kind: Kind) -> Result<usize> {
        conn.execute(
            "UPDATE items SET seen = ?1 WHERE kind = ?2",
            params![self.generation, kind as i64],
        )
    }

    /// The same for the groups: those of a kind the source sent none for stay (while it has rows of that kind, they
    /// would only be missing from the lists).
    pub fn keep_groups(&mut self, conn: &Connection, kind: Kind) -> Result<()> {
        let mut st = conn.prepare(
            "SELECT id, name FROM categories WHERE kind = ?1 AND id NOT LIKE 'free:%' AND id NOT LIKE 'custom:%'
             ORDER BY position",
        )?;
        for row in st.query_map([kind as i64], |r| Ok((r.get(0)?, r.get(1)?)))? {
            let (id, name): (String, String) = row?;
            self.category(kind, &id, &name);
        }
        Ok(())
    }

    /// Adds rows outside a full sync (a series' episodes, [replace_episodes]). They carry the last full sync's
    /// generation (also of one still running: its steps already carry the new one).
    pub fn add_items(conn: &mut Connection, kind: Kind, items: &[NewItem]) -> Result<()> {
        let mut s = Sync::begin(conn)?;
        s.generation -= 1;
        for it in items {
            s.item(kind, it.clone());
        }
        s.step(conn)
    }

    /// Writes the rest, removes rows the provider no longer has, replaces the categories, in one transaction. Returns
    /// rows removed. The free TV rows and groups (free.rs, keys and ids starting with `free:`) aren't the provider's:
    /// they stay.
    pub fn finish(self, conn: &mut Connection) -> Result<usize> {
        self.replace(conn, false, 0)
    }

    /// [Sync::finish] for free.rs's own write: replaces only the free rows and groups, keeping the provider's. `keep`:
    /// a key prefix whose rows stay as they are (Pluto unreachable this time). Free groups come after the provider's.
    pub fn finish_free(self, conn: &mut Connection, keep: Option<&str>) -> Result<usize> {
        if let Some(prefix) = keep {
            conn.execute(
                "UPDATE items SET seen = ?1 WHERE key LIKE ?2 || '%'",
                params![self.generation, prefix],
            )?;
        }
        self.replace(conn, true, FREE_POSITION)
    }

    /// Writes the queue, deletes the stale rows and replaces the categories of one side (the provider's or the free
    /// ones), commits.
    fn replace(mut self, conn: &mut Connection, free: bool, first_position: i64) -> Result<usize> {
        let tx = conn.transaction()?;
        self.write_queue(&tx)?;
        let g = self.generation;
        // A panel's lists never hold episodes (they come per series): the known ones stay as long as their series does,
        // else every sync would empty Continue watching of its series.
        tx.execute(
            "UPDATE items SET seen = ?1 WHERE kind = 2 AND category IN (SELECT key FROM items WHERE kind = 3 AND seen = ?1)",
            [g],
        )?;
        // "free" is 1 for the free side: `(key LIKE 'free:%') = ?2` picks that side's rows only.
        tx.execute(
            "DELETE FROM items_fts WHERE rowid IN (SELECT rowid FROM items WHERE seen < ?1 AND (key LIKE 'free:%') = ?2)",
            params![g, free],
        )?;
        let removed = tx.execute(
            "DELETE FROM items WHERE seen < ?1 AND (key LIKE 'free:%') = ?2",
            params![g, free],
        )?;
        tx.execute(
            "DELETE FROM categories WHERE (id LIKE 'free:%') = ?1",
            [free],
        )?;
        for (i, (kind, id, name)) in self.categories.iter().enumerate() {
            tx.execute(
                "INSERT OR IGNORE INTO categories (kind, id, name, position) VALUES (?1, ?2, ?3, ?4)",
                params![*kind as i64, id, name, first_position + i as i64],
            )?;
        }
        crate::groups::apply(&tx)?;
        tx.commit()?;
        Ok(removed)
    }
}

/// What the versions of one movie share: its clean title and year ("DE | Dune (2021) 4K" and "EN - Dune (2021)" are
/// "dune 2021"). '' without a year: two films of one name must not fold into one.
fn work_of(name: &str) -> String {
    match crate::tracking::clean_title(name) {
        (title, Some(year)) => format!("{} {year}", words(&fold(&title)).join(" ")),
        _ => String::new(),
    }
}

/// Decides which version of each movie stands for it in the lists (`twin`): 0 the first of all, 1 the first of its own
/// group only, 2 neither. Shown groups come before hidden ones, then the user's languages (`foreign`: an ORDER BY term,
/// lang::Foreign::order_sql on "i."), then the provider's order. Run after a sync and when a group is hidden or shown.
/// Lists of one group show twin < 2, lists across groups twin = 0.
pub fn mark_versions(conn: &mut Connection, foreign: &str) -> Result<()> {
    let hidden = if any_hidden(conn)? {
        format!("{}, ", hidden_sql("i"))
    } else {
        String::new()
    };
    let tx = conn.transaction()?;
    // Only what changes is written: hiding one group must not rewrite every movie.
    tx.execute(
        "UPDATE items SET twin = 0 WHERE twin != 0
            AND work NOT IN (SELECT work FROM items WHERE work != '' GROUP BY work HAVING count(*) > 1)",
        [],
    )?;
    tx.execute(
        &format!(
            "UPDATE items SET twin = v.t FROM (
                SELECT i.rowid r, CASE WHEN row_number() OVER (PARTITION BY work ORDER BY {hidden}{foreign}position) = 1 THEN 0
                    WHEN row_number() OVER (PARTITION BY work, category ORDER BY {hidden}{foreign}position) = 1 THEN 1
                    ELSE 2 END t
                FROM items i WHERE work IN (SELECT work FROM items WHERE work != '' GROUP BY work HAVING count(*) > 1)) v
             WHERE items.rowid = v.r AND items.twin != v.t"
        ),
        [],
    )?;
    // A version that came later takes over the marks of the others: seen (or not wanted) means the movie.
    // The newer mark wins, as in a sync of two devices.
    let others = "i JOIN items v ON v.work = i.work AND i.work != ''";
    tx.execute(
        &format!(
            "INSERT INTO watched (key, watched, updated_at) SELECT v.key, 1, max(t.updated_at)
             FROM watched t JOIN items {others} WHERE i.key = t.key AND t.watched = 1 GROUP BY v.key
             ON CONFLICT (key) DO UPDATE SET watched = 1, updated_at = excluded.updated_at
                WHERE watched = 0 AND excluded.updated_at > updated_at"
        ),
        [],
    )?;
    tx.execute(
        &format!(
            "INSERT OR IGNORE INTO not_interested (key, updated_at) SELECT v.key, max(t.updated_at)
             FROM not_interested t JOIN items {others} WHERE i.key = t.key GROUP BY v.key"
        ),
        [],
    )?;
    tx.commit()
}

/// SQL for a list across some groups (?2, a JSON list of ids): no better version of `items` in those groups. `twin`
/// alone can't tell: the version that stands for all may lie outside them, then the best one of a group here does.
pub const FIRST_OF_GROUPS_SQL: &str = "(twin = 0 OR NOT EXISTS (
    SELECT 1 FROM items d WHERE d.work = items.work AND d.work != ''
        AND (d.twin, d.position) < (items.twin, items.position)
        AND d.category IN (SELECT value FROM json_each(?2))))";

/// Every version of a movie, those in hidden groups too; just `key` for anything else.
pub fn same_work(conn: &Connection, key: &str) -> Result<Vec<String>> {
    conn.prepare_cached(
        "SELECT ?1 UNION SELECT key FROM items WHERE work != '' AND work = (SELECT work FROM items WHERE key = ?1)",
    )?
    .query_map([key], |r| r.get(0))?
    .collect()
}

/// The versions of a movie, itself included, the one left part-way first, then as the lists choose them; empty when it
/// has only one. Hidden groups are left out.
pub fn versions(conn: &Connection, key: &str) -> Result<Vec<Hit>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT {HIT_COLS} FROM items i LEFT JOIN resume r ON r.key = i.key
         WHERE i.work != '' AND i.work = (SELECT work FROM items WHERE key = ?1) {}
         ORDER BY r.updated_at IS NULL, r.updated_at DESC, i.twin, i.position",
        visible_and(conn, "i")?
    ))?;
    let hits: Vec<Hit> = st.query_map([key], hit)?.collect::<Result<_>>()?;
    Ok(if hits.len() > 1 { hits } else { Vec::new() })
}

/// The same channel elsewhere in the catalogue: another quality, another group ("DE | Sport 1 FHD" for
/// "DE | Sport 1 HD"), at most `limit` in provider order. Same clean name, and the same country where both name one; only
/// an offer for the user, since a name can still mean two channels.
pub fn same_channel(conn: &Connection, key: &str, limit: usize) -> Result<Vec<Hit>> {
    let of = |name: &str| {
        let p = crate::tracking::name_parts(name);
        (words(&fold(&p.title)).join(" "), p.country)
    };
    let Some(name) = conn
        .query_row(
            "SELECT name FROM items WHERE key = ?1 AND kind = 0",
            [key],
            |r| r.get::<_, String>(0),
        )
        .optional()?
    else {
        return Ok(Vec::new());
    };
    let (title, country) = of(&name);
    if title.is_empty() {
        return Ok(Vec::new());
    }
    let mut st = conn.prepare_cached(&format!(
        "SELECT {HIT_COLS}, coalesce(c.name, '') FROM items i LEFT JOIN categories c ON c.kind = i.kind AND c.id = i.category
         WHERE i.kind = 0 AND i.key != ?1
           AND i.rowid IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?2) {} ORDER BY i.position",
        visible_and(conn, "i")?
    ))?;
    // The word index finds the few candidates; the cleaned name decides below.
    let mut rows = st.query([Some(key.to_string()), fts_query(&title)])?;
    let mut out = Vec::new();
    while out.len() < limit
        && let Some(r) = rows.next()?
    {
        let hit = Hit {
            group: r.get(HIT_LEN)?,
            ..hit(r)?
        };
        let (t, c) = of(&hit.name);
        if t == title && (c == country || c.is_empty() || country.is_empty()) {
            out.push(hit);
        }
    }
    Ok(out)
}

/// Writes an Xtream Codes series' episodes as the panel sent them; known ones it no longer has go. An empty answer
/// changes nothing (a panel under load sends those, see [Sync::keep_kind]).
pub fn replace_episodes(conn: &mut Connection, series: &str, items: &[NewItem]) -> Result<()> {
    if items.is_empty() {
        return Ok(());
    }
    Sync::add_items(conn, Kind::Episode, items)?;
    let now: std::collections::HashSet<&str> = items.iter().map(|i| i.key.as_str()).collect();
    let tx = conn.transaction()?;
    let known: Vec<(i64, String)> = tx
        .prepare_cached("SELECT rowid, key FROM items WHERE kind = 2 AND category = ?1")?
        .query_map([series], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<Result<_>>()?;
    for (rowid, _) in known.iter().filter(|(_, k)| !now.contains(k.as_str())) {
        tx.execute("DELETE FROM items_fts WHERE rowid = ?1", [rowid])?;
        tx.execute("DELETE FROM items WHERE rowid = ?1", [rowid])?;
    }
    tx.commit()
}

/// Imports an M3U playlist as the profile's whole catalogue, in [Sync]'s steps: the playlist is parsed without the
/// connection, which is taken only for each step's write.
pub fn import_m3u(
    mut conn: impl Steps,
    input: impl BufRead,
    secrets: &[&str],
) -> std::io::Result<ImportStats> {
    let io = |e: rusqlite::Error| std::io::Error::other(e);
    let mut sync = conn.with(|c| Sync::begin(c)).map_err(io)?;
    let mut stats = ImportStats::default();
    let mut failed: Option<rusqlite::Error> = None;
    let parsed = m3u::parse(input, |e| {
        if failed.is_some() {
            return;
        }
        let kind = Kind::from(e.kind.unwrap_or(m3u::Kind::Live));
        let url = template_secrets(&e.url, secrets);
        sync.category(kind, &e.group, &e.group);
        let item = NewItem {
            key: m3u_key(kind, &url),
            alt: if e.tvg_name != e.name {
                e.tvg_name.clone()
            } else {
                String::new()
            },
            category: e.group.clone(),
            logo: e.logo.clone(),
            epg_id: e.tvg_id.clone(),
            number: e.number,
            season: e.episode.map(|x| x.0),
            episode: e.episode.map(|x| x.1),
            name: e.name,
            url,
            year: None,
            ext: String::new(),
            added: None, // M3U has no date added and no rating
            rating: None,
            genre: String::new(),
            // A catchup attribute without catchup-days says nothing about the reach: no catch-up then.
            archive_days: if e.catchup.is_empty() {
                0
            } else {
                e.catchup_days.unwrap_or(0)
            },
        };
        stats.entries += 1;
        if sync.item(kind, item)
            && let Err(err) = conn.with(|c| sync.step(c))
        {
            failed = Some(err);
        }
    })?;
    if let Some(e) = failed {
        return Err(io(e));
    }
    stats.skipped = parsed.skipped;
    stats.tvg_url = parsed.tvg_url;
    stats.categories = sync.categories.len();
    stats.removed = conn.with(|c| sync.finish(c)).map_err(io)?;
    Ok(stats)
}

/// The columns [hit] reads, in its order: `SELECT {HIT_COLS} FROM items i …`.
pub const HIT_COLS: &str =
    "i.key, i.kind, i.name, i.category, i.logo, i.number, i.archive_days, i.added, i.rating";
/// How many columns [HIT_COLS] has: a query's own columns after them start here.
pub const HIT_LEN: usize = 9;

/// A [Hit] from a row that starts with [HIT_COLS] (without the group's name).
pub fn hit(r: &rusqlite::Row) -> Result<Hit> {
    hit_at(r, 0)
}

/// A [Hit] from [HIT_COLS] starting at column `at` (after another table's columns, epg.rs).
pub fn hit_at(r: &rusqlite::Row, at: usize) -> Result<Hit> {
    Ok(Hit {
        key: r.get(at)?,
        kind: Kind::from_i64(r.get(at + 1)?),
        name: r.get(at + 2)?,
        category: r.get(at + 3)?,
        logo: r.get(at + 4)?,
        number: r.get(at + 5)?,
        archive_days: r.get(at + 6)?,
        group: String::new(),
        added: r.get(at + 7)?,
        rating: r.get(at + 8)?,
    })
}

/// One search result row.
#[derive(Debug, Clone, PartialEq)]
pub struct Hit {
    pub key: String,
    pub kind: Kind,
    pub name: String,
    pub category: String,
    pub logo: String,
    pub number: Option<u32>,
    /// Live channels: catch-up days (0 = none).
    pub archive_days: u32,
    /// The group's name, where a list shows it (favourites, continue watching); search leaves it to the app.
    pub group: String,
    /// Xtream Codes movies and series: when the provider added it (unix seconds) and its rating (0–10); the tiles'
    /// "New" and rating badges. None elsewhere.
    pub added: Option<i64>,
    pub rating: Option<f64>,
}

/// The words of user input: lower-case runs of letters and digits. Quotes, `-` or `AND` typed by the user are never
/// FTS syntax, because every word is quoted again by the query builders below.
fn words(input: &str) -> Vec<String> {
    input
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect()
}

/// The FTS5 query for user input: every word a quoted prefix (`ard sport` → `"ard"* "sport"*`). Diacritics are folded
/// by the tokenizer. Programme search uses it as is.
pub fn fts_query(input: &str) -> Option<String> {
    let w = words(input);
    (!w.is_empty()).then(|| {
        w.iter()
            .map(|w| format!("\"{w}\"*"))
            .collect::<Vec<_>>()
            .join(" ")
    })
}

/// The first visible item of `kind` (in provider order: of HD and SD twins the first) whose cleaned name
/// (tracking::clean_title) is one of `titles`, ignoring case, diacritics and punctuation, and whose year, where
/// both name one, is `year`. Matches TMDB's recommendations to the catalogue ("More like this").
/// `first` is an ORDER BY term picking among copies (lang::Foreign::order_sql: the copy in a language the user speaks).
pub fn find_title(
    conn: &Connection,
    kind: Kind,
    titles: &[&str],
    year: Option<u32>,
    first: &str,
) -> Result<Option<Hit>> {
    let norm = |s: &str| words(&fold(s)).join(" ");
    let want: Vec<String> = titles
        .iter()
        .map(|t| norm(t))
        .filter(|t| !t.is_empty())
        .collect();
    let mut st = conn.prepare_cached(&format!(
        "SELECT {HIT_COLS} FROM items i
         WHERE i.rowid IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?1) AND i.kind = ?2 {}
         ORDER BY {first}i.position LIMIT 50",
        visible_and(conn, "i")?
    ))?;
    for t in titles {
        // The FTS finds the candidates by the title's words; the cleaned name decides.
        let Some(q) = fts_query(t) else { continue };
        for h in st.query_map(params![q, kind as i64], hit)? {
            let h = h?;
            let (name, y) = crate::tracking::clean_title(&h.name);
            if want.contains(&norm(&name)) && (y.is_none() || year.is_none() || y == year) {
                return Ok(Some(h));
            }
        }
    }
    Ok(None)
}

/// Lower-case and without diacritics, the way the search tokenizers fold text (`unicode61 remove_diacritics 2`), for
/// comparing a query word with index terms (typos) and with group names. Covers Latin letters; others stay as they are.
pub fn fold(s: &str) -> String {
    s.chars()
        .flat_map(char::to_lowercase)
        .map(|c| match c {
            'à'..='å' | 'ā' | 'ă' | 'ą' => 'a',
            'ç' | 'ć' | 'č' => 'c',
            'ď' | 'đ' => 'd',
            'è'..='ë' | 'ē' | 'ė' | 'ę' | 'ě' => 'e',
            'ğ' => 'g',
            'ì'..='ï' | 'ī' | 'į' | 'ı' => 'i',
            'ł' | 'ľ' => 'l',
            'ñ' | 'ń' | 'ň' => 'n',
            'ò'..='ö' | 'ø' | 'ō' | 'ő' => 'o',
            'ř' => 'r',
            'ś' | 'š' | 'ş' => 's',
            'ť' | 'ţ' => 't',
            'ù'..='ü' | 'ū' | 'ů' | 'ű' => 'u',
            'ý' | 'ÿ' => 'y',
            'ź' | 'ż' | 'ž' => 'z',
            c => c,
        })
        .collect()
}

/// Edit distance with swapped neighbours counting once (optimal string alignment): "dzan" → "dazn" is 1.
fn osa(a: &[char], b: &[char]) -> usize {
    let mut d = vec![vec![0usize; b.len() + 1]; a.len() + 1];
    for (i, row) in d.iter_mut().enumerate() {
        row[0] = i;
    }
    for (j, cell) in d[0].iter_mut().enumerate() {
        *cell = j;
    }
    for i in 1..=a.len() {
        for j in 1..=b.len() {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            d[i][j] = (d[i - 1][j] + 1)
                .min(d[i][j - 1] + 1)
                .min(d[i - 1][j - 1] + cost);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                d[i][j] = d[i][j].min(d[i - 2][j - 2] + 1);
            }
        }
    }
    d[a.len()][b.len()]
}

/// How many typos a query word may have (owner decision): none below 4 letters (too many short words look alike),
/// 1 from 4 letters, 2 from 7.
fn typo_budget(len: usize) -> usize {
    match len {
        0..=3 => 0,
        4..=6 => 1,
        _ => 2,
    }
}

/// Whether two words are the same but for a typo (within the budget of the shorter one).
pub fn is_typo(a: &str, b: &str) -> bool {
    let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    a == b || osa(&a, &b) <= typo_budget(a.len().min(b.len()))
}

/// The index terms a word could be a typo of: within its budget of the word, compared with the term's start too (the
/// user may still be typing: "bundesliag" → "bundesliga…", "dazm" → "dazn1"). Terms the word already prefixes are left out (those match
/// anyway). The first letter must be right, or the first two swapped: that keeps the vocabulary lookup to two short
/// ranges instead of a full scan. At most 20 terms, closest and most common first.
fn typo_terms(conn: &Connection, word: &str) -> Result<Vec<String>> {
    let w: Vec<char> = fold(word).chars().collect();
    let max = typo_budget(w.len());
    if max == 0 {
        return Ok(vec![]);
    }
    let mut starts = vec![w[0].to_string()];
    if w[1] != w[0] {
        starts.push(w[1].to_string());
    }
    let mut found: Vec<(usize, i64, String)> = Vec::new();
    let mut st = conn.prepare_cached(
        "SELECT term, doc FROM items_vocab WHERE term >= ?1 AND term < ?1 || char(1114111)",
    )?;
    for start in starts {
        let rows = st.query_map([start], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
        })?;
        for row in rows {
            let (term, docs) = row?;
            let t: Vec<char> = term.chars().collect();
            if t.starts_with(&w) {
                continue;
            }
            // Term starts at least as long as the word: a shorter one would let "plain" match "plan(et)".
            let best = (w.len()..=w.len() + max)
                .filter(|&k| k <= t.len())
                .map(|k| osa(&w, &t[..k]))
                .min();
            if let Some(d) = best.filter(|&d| d <= max) {
                found.push((d, -docs, term));
            }
        }
    }
    found.sort();
    found.dedup_by(|a, b| a.2 == b.2);
    Ok(found.into_iter().take(20).map(|f| f.2).collect())
}

/// One match tier of a query: a set of item rowids as SQL, its parameters numbered from `?1`.
struct Arm {
    set: String,
    params: Vec<rusqlite::types::Value>,
}

/// The match tiers of a query, best first, each built only when reached (the typo tier reads the vocabulary):
/// 0 every word starts a word of the name (or the input is a channel number), 1 the words found in name and group
/// together (a channel of the "DE | DAZN" group; needs a word of 3+ letters, "s" would add every channel of every
/// group with an s-word), 2 mid-word in the name (trigram over the cleaned names, words of 3+ letters; shorter words
/// must still start a word), 3 with typos.
fn arm(conn: &Connection, input: &str, k: usize) -> Result<Option<Arm>> {
    use rusqlite::types::Value::{Integer, Null, Text};
    let w = words(input);
    if w.is_empty() {
        return Ok(None);
    }
    let join = |f: &dyn Fn(&String) -> String, ws: &[&String]| {
        ws.iter().map(|w| f(w)).collect::<Vec<_>>().join(" ")
    };
    let all: Vec<&String> = w.iter().collect();
    let long: Vec<&String> = w.iter().filter(|w| w.chars().count() >= 3).collect();
    let short: Vec<&String> = w.iter().filter(|w| w.chars().count() < 3).collect();
    let prefix = |ws: &[&String]| join(&|w| format!("\"{w}\"*"), ws);
    const FTS: &str = "SELECT rowid FROM items_fts WHERE items_fts MATCH";
    Ok(match k {
        0 => Some(Arm {
            set: format!("{FTS} ?1 UNION SELECT rowid FROM items WHERE kind = 0 AND number = ?2"),
            params: vec![
                Text(prefix(&all)),
                input.trim().parse::<i64>().map_or(Null, Integer),
            ],
        }),
        // Each word in the name or in the group's name. The groups are few: matched here, their items fetched
        // by the category index. Nothing to add when no group name has any of the words.
        1 if !long.is_empty() => {
            let groups: Vec<(i64, String)> = conn
                .prepare_cached("SELECT rowid, name FROM categories")?
                .query_map([], |r| Ok((r.get(0)?, fold(&r.get::<_, String>(1)?))))?
                .collect::<Result<_>>()?;
            let per_word: Vec<Vec<i64>> = all
                .iter()
                .map(|w| {
                    let w = fold(w);
                    groups
                        .iter()
                        .filter(|(_, name)| {
                            name.split(|c: char| !c.is_alphanumeric())
                                .any(|t| t.starts_with(&w))
                        })
                        .map(|(id, _)| *id)
                        .collect()
                })
                .collect();
            if per_word.iter().all(Vec::is_empty) {
                None
            } else {
                // Each word's UNION in its own subquery: compound operators bind left to right.
                let set = (0..all.len())
                    .map(|i| {
                        format!(
                            "SELECT rowid FROM ({FTS} ?{a} UNION SELECT i.rowid FROM categories c
                               JOIN items i ON i.kind = c.kind AND i.category = c.id
                               WHERE c.rowid IN (SELECT value FROM json_each(?{b})))",
                            a = 2 * i + 1,
                            b = 2 * i + 2
                        )
                    })
                    .collect::<Vec<_>>()
                    .join(" INTERSECT ");
                let mut params = Vec::new();
                for (w, ids) in all.iter().zip(&per_word) {
                    params.push(Text(format!("\"{w}\"*")));
                    params.push(Text(format!("{ids:?}")));
                }
                Some(Arm { set, params })
            }
        }
        // Mid-word: each long word inside the folded names (a scan, run only when better tiers don't fill a page);
        // short words must still start a word.
        2 if !long.is_empty() => {
            let mut set = format!(
                "SELECT rowid FROM items WHERE {}",
                (1..=long.len())
                    .map(|i| format!("instr(folded, ?{i}) > 0"))
                    .collect::<Vec<_>>()
                    .join(" AND ")
            );
            let mut params: Vec<_> = long.iter().map(|w| Text(fold(w))).collect();
            if !short.is_empty() {
                params.push(Text(prefix(&short)));
                set += &format!(" INTERSECT {FTS} ?{}", params.len());
            }
            Some(Arm { set, params })
        }
        3 => {
            let mut any = false;
            let mut groups = Vec::new();
            for word in &w {
                let terms = typo_terms(conn, word)?;
                any |= !terms.is_empty();
                // A single word needs only its typo terms (its prefix matches are tier 0 already).
                let own = (w.len() > 1).then(|| format!("\"{word}\"*"));
                let alts: Vec<String> = own
                    .into_iter()
                    .chain(terms.iter().map(|t| format!("\"{t}\"")))
                    .collect();
                if !alts.is_empty() {
                    groups.push(format!("({})", alts.join(" OR ")));
                }
            }
            (any && groups.len() == w.len()).then(|| Arm {
                set: format!("{FTS} ?1"),
                params: vec![Text(groups.join(" AND "))],
            })
        }
        _ => None,
    })
}

/// The tiers of a query: 4, some of them empty (None) for this input.
const ARMS: usize = 4;

/// `AND NOT <hidden>` for a WHERE clause, or nothing when no group is hidden.
pub fn visible_and(conn: &Connection, i: &str) -> Result<String> {
    Ok(if any_hidden(conn)? {
        format!("AND NOT {}", hidden_sql(i))
    } else {
        String::new()
    })
}

/// A bit per kind for `kinds` (empty = every kind), for `(mask >> kind) & 1` in SQL.
fn kind_mask(kinds: &[Kind]) -> i64 {
    if kinds.is_empty() {
        return 0b1111;
    }
    kinds.iter().fold(0, |m, k| m | 1 << *k as i64)
}

/// SQL for a search: one version per movie, the best one ([mark_versions]) of those that match (`set`, [Arm]), since
/// the one that stands for all may lack the words ("4K"). In one group (`grouped`) only its own versions compare.
/// `visible`: [visible_and] for "d". The `+` keeps SQLite on items_work: it looked every found row up again for each
/// movie with versions otherwise (0.2 s for "s" on 25k entries).
fn once_sql(set: &str, grouped: bool, visible: &str) -> String {
    let (first, same) = if grouped {
        ("i.twin < 2", "AND d.category = i.category")
    } else {
        ("i.twin = 0", "")
    };
    format!(
        "({first} OR NOT EXISTS (SELECT 1 FROM items d WHERE d.work = i.work AND d.work != '' {same}
            AND (d.twin, d.position) < (i.twin, i.position) AND +d.rowid IN ({set}) {visible}))"
    )
}

/// Renumbers an arm's `?n` parameters to start after `base` (arms are combined into one statement).
fn shift(sql: &str, base: usize) -> String {
    let mut out = String::new();
    let mut chars = sql.chars().peekable();
    while let Some(c) = chars.next() {
        out.push(c);
        if c == '?' {
            let mut n = String::new();
            while let Some(d) = chars.peek().filter(|d| d.is_ascii_digit()) {
                n.push(*d);
                chars.next();
            }
            out.push_str(&(n.parse::<usize>().unwrap() + base).to_string());
        }
    }
    out
}

/// Searches the catalogue, tier by tier (`arm`): each tier's rows that no better tier has, ordered like this:
/// favourites, then recently watched, then an exact channel number, then names starting with the query, then
/// provider order. A tier is only queried once the better ones can't fill the page: most searches are answered by
/// word starts alone, as fast as a plain word search (bench gate: within 20 % of the search before the tiers).
/// `kinds` narrows to a section (empty = all), `category` to one group of it.
pub fn search(
    conn: &Connection,
    input: &str,
    kinds: &[Kind],
    category: Option<&str>,
    limit: usize,
    offset: usize,
) -> Result<Vec<Hit>> {
    let visible = visible_and(conn, "i")?;
    let others_visible = visible_and(conn, "d")?;
    let mut out: Vec<Hit> = Vec::new();
    let mut skip = offset;
    let mut better: Vec<Arm> = Vec::new();
    for k in 0..ARMS {
        let Some(a) = arm(conn, input, k)? else {
            continue;
        };
        // Rows of this tier that no better tier has, inside the filters.
        let mut params = a.params.clone();
        let mut excl = String::new();
        for b in &better {
            excl += &format!(" AND i.rowid NOT IN ({})", shift(&b.set, params.len()));
            params.extend(b.params.iter().cloned());
        }
        let n = params.len();
        params.extend([
            rusqlite::types::Value::Integer(kind_mask(kinds)),
            category.map_or(rusqlite::types::Value::Null, |c| {
                rusqlite::types::Value::Text(c.into())
            }),
            rusqlite::types::Value::Text(format!("{}%", input.trim())),
            input.trim().parse::<i64>().map_or(
                rusqlite::types::Value::Null,
                rusqlite::types::Value::Integer,
            ),
        ]);
        let from = format!(
            "FROM items i LEFT JOIN favourites f ON f.key = i.key LEFT JOIN recents r ON r.key = i.key
             WHERE i.rowid IN ({}){excl} AND (?{m} >> i.kind) & 1 AND (?{g} IS NULL OR i.category = ?{g}) AND {once} {visible}",
            a.set,
            m = n + 1,
            g = n + 2,
            once = once_sql(&a.set, category.is_some(), &others_visible),
        );
        let need = limit - out.len();
        // No group name here: even a lookup for the 50 rows shown cost a sixth of a short search (bench gate); the
        // app knows the section's groups already (section_search.dart).
        let sql = format!(
            "SELECT i.key, i.kind, i.name, i.category, i.logo, i.number, i.archive_days, i.added, i.rating {from}
             ORDER BY f.key IS NULL, r.updated_at IS NULL, r.updated_at DESC,
                      CASE WHEN ?{num} IS NOT NULL AND i.number = ?{num} THEN 0 ELSE 1 END,
                      i.name NOT LIKE ?{p}, i.position
             LIMIT {need} OFFSET {skip}",
            num = n + 4,
            p = n + 3,
        );
        let rows: Vec<Hit> = conn
            .prepare_cached(&sql)?
            .query_map(rusqlite::params_from_iter(params.iter()), hit)?
            .collect::<Result<_>>()?;
        // How many rows the tier has, as far as it matters: it lay wholly before the page (skip by its size), it
        // reached into the page, or it is empty (then later tiers needn't exclude it: the mid-word scan twice
        // doubled a typo search).
        let mut empty = rows.is_empty();
        if rows.is_empty() && skip > 0 {
            let c: i64 = conn.query_row(
                &format!("SELECT count(*) {from}"),
                rusqlite::params_from_iter(params[..n + 2].iter()),
                |r| r.get(0),
            )?;
            skip -= (c as usize).min(skip);
            empty = c == 0;
        } else {
            skip = 0;
        }
        out.extend(rows);
        if out.len() == limit {
            break;
        }
        if !empty {
            better.push(a);
        }
    }
    Ok(out)
}

/// Result counts per kind over the whole catalogue (word starts and channel number, tier 0): the "All groups" chip
/// and the "Also in" hint line. Group-name, mid-word and typo hits aren't counted, to keep this as fast as before.
pub fn search_counts(conn: &Connection, input: &str) -> Result<Vec<(Kind, usize)>> {
    let Some(a) = arm(conn, input, 0)? else {
        return Ok(vec![]);
    };
    let sql = format!(
        "SELECT i.kind, count(*) FROM items i WHERE i.rowid IN ({}) AND {} {} GROUP BY i.kind ORDER BY i.kind",
        a.set,
        once_sql(&a.set, false, &visible_and(conn, "d")?),
        visible_and(conn, "i")?
    );
    let mut st = conn.prepare_cached(&sql)?;
    let rows = st.query_map(rusqlite::params_from_iter(a.params.iter()), |r| {
        Ok((Kind::from_i64(r.get(0)?), r.get::<_, i64>(1)? as usize))
    })?;
    rows.collect()
}

/// A group whose name matches a search, shown above the items (one tap opens it).
#[derive(Debug, Clone, PartialEq)]
pub struct GroupHit {
    pub kind: Kind,
    pub id: String,
    pub name: String,
    pub count: usize,
}

/// Groups of `kinds` whose name contains every query word (anywhere, diacritics folded), in provider order, at most
/// `limit`. Empty groups are left out, as in the browse lists. Categories are few, so they are compared in Rust.
pub fn search_groups(
    conn: &Connection,
    input: &str,
    kinds: &[Kind],
    limit: usize,
) -> Result<Vec<GroupHit>> {
    let w: Vec<String> = words(input).iter().map(|w| fold(w)).collect();
    if w.is_empty() {
        return Ok(vec![]);
    }
    // Names first, counts only for the matches: counting every group's items on each keystroke cost 16 ms on 150k
    // entries (the count is one indexed lookup per matching group, items_by_category).
    let mut st = conn.prepare_cached(
        "SELECT kind, id, name FROM categories c WHERE (?1 >> kind) & 1
           AND NOT EXISTS (SELECT 1 FROM hidden_groups h WHERE h.kind = c.kind AND h.category = c.id)
         ORDER BY position",
    )?;
    let rows = st.query_map([kind_mask(kinds)], |r| {
        Ok((
            Kind::from_i64(r.get(0)?),
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
        ))
    })?;
    let mut count =
        conn.prepare_cached("SELECT count(*) FROM items WHERE kind = ?1 AND category = ?2")?;
    let mut out = Vec::new();
    for row in rows {
        let (kind, id, name) = row?;
        let folded = fold(&name);
        if !w.iter().all(|w| folded.contains(w.as_str())) {
            continue;
        }
        let n: i64 = count.query_row(params![kind as i64, id], |r| r.get(0))?;
        if n == 0 {
            continue; // empty groups are hidden, as in the browse lists
        }
        out.push(GroupHit {
            kind,
            id,
            name,
            count: n as usize,
        });
        if out.len() == limit {
            break;
        }
    }
    Ok(out)
}

/// Deletes one user-data row the user removed (`sql` takes the key as ?1, and `k2` as ?2 for two-column keys) and, when
/// there was one, records the
/// removal so it travels with the next sync (migration 12, userdata.rs). Pruning by age (old reminders) deletes without
/// this: every device prunes by itself.
pub fn remove_user_row(
    conn: &Connection,
    sql: &str,
    tbl: &str,
    k1: &str,
    k2: Option<&str>,
) -> Result<()> {
    let deleted = match k2 {
        None => conn.execute(sql, [k1])?,
        Some(k2) => conn.execute(sql, [k1, k2])?,
    };
    if deleted > 0 {
        conn.execute(
            "INSERT INTO removed (tbl, k1, k2, updated_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (tbl, k1, k2) DO UPDATE SET updated_at = max(updated_at, ?4)",
            params![tbl, k1, k2.unwrap_or(""), unix_now()],
        )?;
    }
    Ok(())
}

/// A user-data row added (again) here: an older removal of it no longer applies, and isn't sent on.
pub fn unmark_removed(conn: &Connection, tbl: &str, k1: &str, k2: &str) -> Result<()> {
    conn.execute(
        "DELETE FROM removed WHERE tbl = ?1 AND k1 = ?2 AND k2 = ?3",
        params![tbl, k1, k2],
    )?;
    Ok(())
}

/// Remembers a search the user acted on (opened a result) for a section ("live", "movies", "series", "guide").
/// User data with `updated_at`; only the newest 20 per section are kept.
pub fn record_search(conn: &Connection, section: &str, query: &str) -> Result<()> {
    let query = query.trim();
    if query.is_empty() {
        return Ok(());
    }
    // Delete + insert rather than an upsert: the new rowid orders searches made within the same second.
    conn.execute(
        "DELETE FROM search_history WHERE section = ?1 AND query = ?2",
        params![section, query],
    )?;
    conn.execute(
        "INSERT INTO search_history (section, query, updated_at) VALUES (?1, ?2, ?3)",
        params![section, query, unix_now()],
    )?;
    conn.execute(
        "DELETE FROM search_history WHERE section = ?1 AND query NOT IN
           (SELECT query FROM search_history WHERE section = ?1 ORDER BY updated_at DESC LIMIT 20)",
        [section],
    )?;
    Ok(())
}

/// The user's own lists of items by stable key: the favourites (a star), My list (to watch later) and what the
/// suggestions leave out ("Not interested": spotlight, dice, picks, trending and similar titles). Same shape, same sync (userdata.rs), so one set of functions serves both; the table name is the list's only difference.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UserList {
    Favourites,
    Watchlist,
    NotInterested,
}

impl UserList {
    /// Its table, which is also its name in `removed` (userdata.rs take_removal).
    pub fn table(self) -> &'static str {
        match self {
            UserList::Favourites => "favourites",
            UserList::Watchlist => "watchlist",
            UserList::NotInterested => "not_interested",
        }
    }
}

/// Puts (`on`) an item on a list or takes it off. User data by stable key with `updated_at`: an item the provider
/// drops for a while comes back on the list with the item.
pub fn set_listed(conn: &Connection, list: UserList, key: &str, on: bool) -> Result<()> {
    let tbl = list.table();
    if on {
        conn.execute(
            &format!(
                "INSERT INTO {tbl} (key, updated_at) VALUES (?1, ?2)
                 ON CONFLICT (key) DO UPDATE SET updated_at = ?2"
            ),
            params![key, unix_now()],
        )?;
        unmark_removed(conn, tbl, key, "")?;
    } else {
        remove_user_row(
            conn,
            &format!("DELETE FROM {tbl} WHERE key = ?1"),
            tbl,
            key,
            None,
        )?;
    }
    Ok(())
}

/// A list's items of `kinds` (empty = all) in the section's item order (provider order by default, so channel numbers
/// stay in order; zapping follows the favourites), with their group's name; ones the catalogue doesn't have right now
/// are left out.
///
/// CROSS JOIN here and in the user's other short lists (recents, continue watching, followed series): SQLite then reads
/// the list and looks its few items up. Free to choose, it walked the whole catalogue looking for them.
pub fn listed(conn: &Connection, list: UserList, kinds: &[Kind], sort: Sort) -> Result<Vec<Hit>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT i.key, i.kind, i.name, i.category, i.logo, i.number, i.archive_days, i.added, i.rating, coalesce(c.name, '')
         FROM {} f CROSS JOIN items i ON i.key = f.key
         LEFT JOIN categories c ON c.kind = i.kind AND c.id = i.category
         WHERE (?1 >> i.kind) & 1 {} ORDER BY i.kind, {}",
        list.table(),
        visible_and(conn, "i")?,
        sort.items_sql("i.")
    ))?;
    let rows = st.query_map([kind_mask(kinds)], |r| {
        Ok(Hit {
            group: r.get(HIT_LEN)?,
            ..hit(r)?
        })
    })?;
    rows.collect()
}

/// SQL: true when the item `i` sits in a hidden group. Xtream Codes episodes name their series as category, so an
/// episode is also hidden with its series' group. Callers add it only when something is hidden (`any_hidden`): the
/// probe runs per row, and search sorts tens of thousands.
pub fn hidden_sql(i: &str) -> String {
    format!(
        "EXISTS (SELECT 1 FROM hidden_groups h WHERE (h.kind = {i}.kind AND h.category = {i}.category)
            OR ({i}.kind = 2 AND (h.kind, h.category) = (SELECT s.kind, s.category FROM items s WHERE s.key = {i}.category)))"
    )
}

/// Whether the user hid any group (most never do: the queries skip the probe then).
pub fn any_hidden(conn: &Connection) -> Result<bool> {
    conn.query_row("SELECT EXISTS (SELECT 1 FROM hidden_groups)", [], |r| {
        r.get(0)
    })
}

/// Hides or shows a group (Settings → Hidden groups).
pub fn set_group_hidden(conn: &Connection, kind: Kind, category: &str, hidden: bool) -> Result<()> {
    if hidden {
        conn.execute(
            "INSERT INTO hidden_groups (kind, category, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (kind, category) DO UPDATE SET updated_at = ?3",
            params![kind as i64, category, unix_now()],
        )?;
        unmark_removed(conn, "hidden_groups", &(kind as i64).to_string(), category)?;
    } else {
        remove_user_row(
            conn,
            "DELETE FROM hidden_groups WHERE kind = CAST(?1 AS INTEGER) AND category = ?2",
            "hidden_groups",
            &(kind as i64).to_string(),
            Some(category),
        )?;
    }
    Ok(())
}

/// What a Sport page follow entry matches (the codes are part of the schema; never renumber).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Follow {
    Team,
    Competition,
    Word,
    /// A series, by its item key: new episodes are told (kept_shows.rs).
    Series,
    /// A Mediathek search shown as a row, by its text.
    Search,
}

impl Follow {
    /// Stored integer code for `followed.kind` (and `removed.k1` as text).
    pub fn code(self) -> i64 {
        match self {
            Follow::Team => 0,
            Follow::Competition => 1,
            Follow::Word => 2,
            Follow::Series => 3,
            Follow::Search => 4,
        }
    }

    /// Reads back a stored code; None for kinds from a newer app version.
    pub fn from_code(v: i64) -> Option<Self> {
        match v {
            0 => Some(Follow::Team),
            1 => Some(Follow::Competition),
            2 => Some(Follow::Word),
            3 => Some(Follow::Series),
            4 => Some(Follow::Search),
            _ => None,
        }
    }
}

/// Follows (`on`) or unfollows a team, competition or word on the Sport page. `name` is stored trimmed as the user
/// saw or typed it, keyed by its folded form as matching folds it (sport.rs): following "BUNDESLIGA" when
/// "Bundesliga" is followed adds nothing, and unfollowing either spelling removes the follow (so a fixture's menu can
/// unfollow what an all-caps guide title followed). An empty name is ignored.
pub fn set_followed(conn: &Connection, kind: Follow, name: &str, on: bool) -> Result<()> {
    let name = name.trim();
    let key = fold(name);
    if key.is_empty() {
        return Ok(());
    }
    let k1 = kind.code().to_string();
    if on {
        // Already followed in another spelling: that name stays, the time moves on (newer-wins in a sync, as
        // set_listed does).
        conn.execute(
            "INSERT INTO followed (kind, key, name, updated_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (kind, key) DO UPDATE SET updated_at = ?4",
            params![kind.code(), key, name, unix_now()],
        )?;
        unmark_removed(conn, "followed", &k1, &key)?;
    } else {
        remove_user_row(
            conn,
            "DELETE FROM followed WHERE kind = CAST(?1 AS INTEGER) AND key = ?2",
            "followed",
            &k1,
            Some(&key),
        )?;
    }
    Ok(())
}

/// Whether `name`, in any spelling that folds alike, is followed as `kind` (the Sport page's Follow/Unfollow).
pub fn follows(conn: &Connection, kind: Follow, name: &str) -> Result<bool> {
    conn.prepare_cached("SELECT 1 FROM followed WHERE kind = ?1 AND key = ?2")?
        .exists(params![kind.code(), fold(name.trim())])
}

/// Every team, competition or word followed on the Sport page, ordered by kind and name (case-insensitive).
pub fn followed(conn: &Connection) -> Result<Vec<(Follow, String)>> {
    let mut st =
        conn.prepare_cached("SELECT kind, name FROM followed ORDER BY kind, name COLLATE NOCASE")?;
    let rows = st.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
    let mut out = Vec::new();
    for row in rows {
        let (code, name) = row?;
        if let Some(kind) = Follow::from_code(code) {
            out.push((kind, name));
        }
    }
    Ok(out)
}

/// Counts as started after this many seconds (owner decision: 2 min).
pub const RESUME_FROM_SECS: u32 = 120;

/// Whether a movie or episode left at `position` is finished (owner decision): from 30 s before its end credits, as
/// people stop when the story ends and the databases' times are a few seconds off; without a credits time from 90 %.
/// The one rule for Continue watching, the watched marks and what Simkl and Trakt are told.
/// Debugging an episode that stays: its credits are in `tmdb` under `segments:<key>` (segments.rs).
pub fn is_finished(conn: &Connection, key: &str, position: u32, duration: u32) -> Result<bool> {
    let (at, length) = (position as f64, duration as f64);
    if duration == 0 {
        return Ok(false);
    }
    let credits: Option<f64> = conn
        .prepare_cached(
            "SELECT json_extract(data, '$.credits_ms') / 1000.0 FROM tmdb WHERE key = 'segments:' || ?1",
        )?
        .query_row([key], |r| r.get(0))
        .optional()?
        .flatten();
    Ok(at
        >= match credits {
            // Strangers enter these times: credits before 80 % would cut the story short, so they don't count.
            Some(c) if c >= length * 0.8 => (c - 30.0).min(length * 0.95),
            _ => length * 0.9,
        })
}

/// Takes a finished movie or episode out of Continue watching and marks it as watched.
fn finish(conn: &Connection, key: &str) -> Result<()> {
    forget_resume(conn, key)?;
    set_watched(conn, key, true)
}

pub fn forget_resume(conn: &Connection, key: &str) -> Result<()> {
    remove_user_row(
        conn,
        "DELETE FROM resume WHERE key = ?1",
        "resume",
        key,
        None,
    )
}

/// Finishes what was left where it counts as finished but is still kept as started: by an earlier version, by a
/// device that doesn't know the credits, or paused there in another app (Simkl, Trakt). It keeps the time it was left
/// at (or a newer mark's), and one marked as not watched since then stays.
pub fn settle_finished(conn: &Connection) -> Result<()> {
    let left: Vec<(String, u32, u32, i64)> = conn
        .prepare(
            "SELECT key, position, duration, updated_at FROM resume r WHERE position >= duration * 0.8 - 30 AND NOT EXISTS
                (SELECT 1 FROM watched w WHERE w.key = r.key AND w.watched = 0 AND w.updated_at >= r.updated_at)",
        )?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
        .collect::<Result<_>>()?;
    for (key, position, duration, at) in left {
        if is_finished(conn, &key, position, duration)? {
            let mut marks = Vec::new();
            for k in same_work(conn, &key)? {
                let marked: i64 = conn.query_row(
                    "SELECT coalesce(max(updated_at), 0) FROM watched WHERE key = ?1 AND watched = 1",
                    [&k],
                    |r| r.get(0),
                )?;
                marks.push((k, at.max(marked)));
            }
            finish(conn, &key)?;
            for (k, at) in marks {
                conn.execute(
                    "UPDATE watched SET updated_at = ?2 WHERE key = ?1",
                    params![k, at],
                )?;
            }
        }
    }
    Ok(())
}

/// Remembers how far a movie or episode played. Under 2 min nothing is kept (zapping through isn't "started"); once
/// finished ([is_finished]) it leaves continue watching and is marked as watched.
pub fn save_progress(conn: &Connection, key: &str, position: u32, duration: u32) -> Result<bool> {
    let finished = is_finished(conn, key, position, duration)?;
    if finished {
        finish(conn, key)?;
    } else if position >= RESUME_FROM_SECS {
        conn.execute(
            "INSERT INTO resume (key, position, duration, updated_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (key) DO UPDATE SET position = ?2, duration = ?3, updated_at = ?4",
            params![key, position, duration, unix_now()],
        )?;
        unmark_removed(conn, "resume", key, "")?;
        note_show(conn, key)?;
    }
    Ok(finished)
}

/// Remembers an Xtream Codes episode as its series' last one (`show_last`); anything else: nothing to do.
fn note_show(conn: &Connection, key: &str) -> Result<()> {
    conn.execute(
        "INSERT INTO show_last (series, key, updated_at)
         SELECT category, key, ?2 FROM items WHERE key = ?1 AND kind = 2 AND category LIKE 'series:%'
         ON CONFLICT (series) DO UPDATE SET key = excluded.key, updated_at = excluded.updated_at",
        params![key, unix_now()],
    )?;
    Ok(())
}

/// Marks a movie or episode as watched or not (by hand, or once finished). An Xtream Codes episode also updates its
/// series' finished mark ([refresh_finished]).
pub fn set_watched(conn: &Connection, key: &str, watched: bool) -> Result<()> {
    // A movie's other versions too: the lists show one of them for all.
    for k in same_work(conn, key)? {
        write_watched(conn, &k, watched)?;
    }
    if watched {
        note_show(conn, key)?;
    } else {
        // Finishing it took it out of Continue watching; to be watched again, it may be the next one there.
        unmark_removed(conn, "resume", key, "")?;
    }
    refresh_finished_of(conn, key)
}

/// [refresh_finished] for the series of the Xtream Codes episode `key` (anything else: nothing to do).
pub fn refresh_finished_of(conn: &Connection, key: &str) -> Result<()> {
    let series: Option<String> = conn
        .query_row(
            "SELECT category FROM items WHERE key = ?1 AND kind = 2 AND category LIKE 'series:%'",
            [key],
            |r| r.get(0),
        )
        .optional()?;
    match series {
        Some(s) => refresh_finished(conn, &s),
        None => Ok(()),
    }
}

fn write_watched(conn: &Connection, key: &str, watched: bool) -> Result<()> {
    conn.execute(
        "INSERT INTO watched (key, watched, updated_at) VALUES (?1, ?2, ?3)
         ON CONFLICT (key) DO UPDATE SET watched = ?2, updated_at = ?3",
        params![key, watched, unix_now()],
    )?;
    Ok(())
}

/// A series is finished when its last known episode is watched (owner request: finished series stay in the lists
/// but show it). Stored as a watched mark on the series' own key, so it outlives the episodes (every sync drops
/// Xtream Codes episodes until the series opens again) and travels with the other marks (userdata.rs). Called when
/// an episode's mark changes (by hand, once finished, from Simkl or Trakt) and when a series' episodes arrive; a newer
/// episode makes it unfinished again. The last episode may come in several copies (qualities): any one watched
/// counts. Writes only on a change, and a 0 only over an existing 1, so opening a series leaves no row behind.
/// Debugging: a series without the mark although watched to the end: is its last episode in `items`?
pub fn refresh_finished(conn: &Connection, series: &str) -> Result<()> {
    let last: Option<bool> = conn
        .query_row(
            "SELECT max(EXISTS (SELECT 1 FROM watched w WHERE w.key = i.key AND w.watched = 1)) FROM items i
             WHERE i.kind = 2 AND i.category = ?1
               AND (i.season, i.episode) IS (SELECT season, episode FROM items WHERE kind = 2 AND category = ?1
                                            ORDER BY season DESC, episode DESC LIMIT 1)
             HAVING count(*) > 0",
            [series],
            |r| r.get(0),
        )
        .optional()?;
    let Some(finished) = last else {
        return Ok(()); // no episodes known: nothing to judge
    };
    let marked: Option<bool> = conn
        .query_row(
            "SELECT watched FROM watched WHERE key = ?1",
            [series],
            |r| r.get(0),
        )
        .optional()?;
    if finished != marked.unwrap_or(false) {
        write_watched(conn, series, finished)?;
    }
    Ok(())
}

/// The provider's genre text normalised for storage and matching: "Drama,Crime / Mystery" → "Drama, Crime, Mystery".
/// A genre named twice counts once.
pub fn genre_text(raw: &str) -> String {
    let mut out: Vec<&str> = Vec::new();
    for g in raw.split([',', '/']).map(str::trim) {
        if !g.is_empty() && !out.contains(&g) {
            out.push(g);
        }
    }
    out.join(", ")
}

/// Every watched item's key (the lists' check marks).
pub fn watched_keys(conn: &Connection) -> Result<Vec<String>> {
    let mut st = conn.prepare_cached("SELECT key FROM watched WHERE watched = 1")?;
    let rows = st.query_map([], |r| r.get(0))?;
    rows.collect()
}

/// The episode after `key`: the next season and episode number of its series, skipping the same episode in another
/// quality. Xtream Codes episodes share their series' key as category; an M3U group may hold several shows, so there
/// the name before "S01E02" has to match too. None: the last one, or not a numbered episode.
pub fn next_episode(conn: &Connection, key: &str) -> Result<Option<Hit>> {
    let mut st = conn.prepare_cached(
        "SELECT e.key, e.kind, e.name, e.category, e.logo, e.number, e.archive_days, e.added, e.rating, cur.name
         FROM items cur JOIN items e ON e.kind = 2 AND e.category = cur.category
         WHERE cur.key = ?1 AND cur.kind = 2 AND (e.season, e.episode) > (cur.season, cur.episode)
         ORDER BY e.season, e.episode, e.position",
    )?;
    let mut rows = st.query([key])?;
    while let Some(r) = rows.next()? {
        let hit = hit(r)?;
        let current: String = r.get(HIT_LEN)?;
        if hit.category.starts_with("series:") || show_of(&hit.name) == show_of(&current) {
            return Ok(Some(hit));
        }
    }
    Ok(None)
}

/// "DE | Dark S01E02 HD" → "dark": what two episodes of one show share in an M3U group.
fn show_of(name: &str) -> String {
    fold(&clean_name(m3u::before_episode(name)))
}

/// Where to resume an item (seconds), if it was left part-way.
pub fn resume_position(conn: &Connection, key: &str) -> Result<Option<u32>> {
    conn.query_row("SELECT position FROM resume WHERE key = ?1", [key], |r| {
        r.get(0)
    })
    .optional()
}

/// Started, unfinished entries whose key starts with `prefix` ("premiumize:": cloud files, which have no `items`
/// row), last watched first: (key, position, duration) in seconds.
pub fn resume_with_prefix(conn: &Connection, prefix: &str) -> Result<Vec<(String, u32, u32)>> {
    let mut st = conn.prepare_cached(
        "SELECT key, position, duration FROM resume WHERE substr(key, 1, length(?1)) = ?1
         ORDER BY updated_at DESC, rowid DESC",
    )?;
    let rows = st.query_map([prefix], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    rows.collect()
}

/// A tile of [continue_watching]: what plays on, where it was left (seconds; 0 and 0: the next episode, not started).
#[derive(Debug, Clone, PartialEq)]
pub struct Continued {
    pub hit: Hit,
    pub position: u32,
    pub duration: u32,
    /// An episode's series by its clean name ('' for a movie), its season and number (0: not known).
    pub show: String,
    pub season: u32,
    pub episode: u32,
    /// The next episode starts a season after the one finished last.
    pub new_season: bool,
}

/// How long after its last watched episode a series still offers the next one in [continue_watching]: a series left
/// for longer, or a whole history imported from Trakt or Simkl, shouldn't fill the row.
const NEXT_UP_SECS: i64 = 90 * 86_400;

/// Continue watching, last watched first, at most `limit`, with (position, duration) in seconds: started movies, and
/// one tile per series (owner request: back to it the next evening): its started episode, else the first unwatched one
/// after the episode finished last (position 0), until the user removes it ([forget_watched]).
/// Debugging a series that is missing: are its episodes in `items`, and is there a `removed` row for the next one?
pub fn continue_watching(
    conn: &Connection,
    kinds: &[Kind],
    limit: usize,
) -> Result<Vec<Continued>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT i.key, i.kind, i.name, i.category, i.logo, i.number, i.archive_days, i.added, i.rating, coalesce(c.name, ''),
                p.position, p.duration, p.at
         FROM (SELECT key, position, duration, updated_at at, rowid n FROM resume
               UNION ALL SELECT w.key, NULL, NULL, w.updated_at, 0 FROM watched w
                 WHERE w.watched = 1 AND w.updated_at > ?2 AND w.key NOT IN (SELECT key FROM resume)) p
         CROSS JOIN items i ON i.key = p.key AND (p.position IS NOT NULL OR i.kind = 2)
         LEFT JOIN categories c ON c.kind = i.kind AND c.id = i.category
         WHERE (?1 >> i.kind) & 1 {}
         ORDER BY p.at DESC, p.n DESC, i.season DESC, i.episode DESC",
        visible_and(conn, "i")?
    ))?;
    let mut rows = st.query(params![kind_mask(kinds), unix_now() - NEXT_UP_SECS])?;
    let mut shows = std::collections::HashSet::new();
    let mut out = Vec::new();
    let of = |hit| Continued {
        hit,
        position: 0,
        duration: 0,
        show: String::new(), // these from [as_series]
        season: 0,
        episode: 0,
        new_season: false,
    };
    while out.len() < limit
        && let Some(r) = rows.next()?
    {
        let hit = Hit {
            group: r.get(HIT_LEN)?,
            ..hit(r)?
        };
        if hit.kind == Kind::Episode {
            // An M3U group may hold several shows ([next_episode]).
            let show = if hit.category.starts_with("series:") {
                String::new()
            } else {
                show_of(&hit.name)
            };
            if !shows.insert((hit.category.clone(), show)) {
                continue; // an older episode of a series already decided
            }
        }
        match r.get::<_, Option<u32>>(HIT_LEN + 1)? {
            Some(position) => out.push(Continued {
                position,
                duration: r.get(HIT_LEN + 2)?,
                ..of(hit)
            }),
            None => {
                if let Some(next) = next_up(conn, &hit.key, r.get(HIT_LEN + 3)?)? {
                    let group = hit.group;
                    // Started before the one ahead of it was finished: its place counts.
                    let (position, duration) = conn
                        .prepare_cached("SELECT position, duration FROM resume WHERE key = ?1")?
                        .query_row([&next.key], |r| Ok((r.get(0)?, r.get(1)?)))
                        .optional()?
                        .unwrap_or_default();
                    let new_season = conn
                        .prepare_cached(
                            "SELECT n.season > d.season FROM items n JOIN items d ON d.key = ?2 WHERE n.key = ?1",
                        )?
                        .query_row([&next.key, &hit.key], |r| r.get::<_, Option<bool>>(0))?
                        .unwrap_or(false);
                    out.push(Continued {
                        position,
                        duration,
                        new_season,
                        ..of(Hit { group, ..next })
                    });
                }
            }
        }
    }
    for c in &mut out {
        as_series(conn, c)?;
    }
    Ok(out)
}

/// An episode as its series' tile: the series' clean name with the season and number, for an Xtream Codes one also the
/// series' name where the episode's lacks it (panels also send just "Episode 2"), and its cover where the episode has
/// no picture.
fn as_series(conn: &Connection, c: &mut Continued) -> Result<()> {
    let found: Option<(String, String)> = conn
        .prepare_cached(
            "SELECT coalesce(s.name, ''), coalesce(s.logo, ''), coalesce(e.season, 0), coalesce(e.episode, 0)
             FROM items e LEFT JOIN items s ON s.key = e.category AND s.kind = 3 WHERE e.key = ?1 AND e.kind = 2",
        )?
        .query_row([&c.hit.key], |r| {
            (c.season, c.episode) = (r.get(2)?, r.get(3)?);
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()?;
    let Some((series, cover)) = found else {
        return Ok(()); // a movie
    };
    let hit = &mut c.hit;
    if series.is_empty() {
        // A playlist has no series of its own: the name before "S01E02".
        c.show = crate::tracking::clean_title(m3u::before_episode(&hit.name)).0;
        return Ok(());
    }
    c.show = crate::tracking::clean_title(&series).0;
    if hit.logo.is_empty() {
        hit.logo = cover;
    }
    if !fold(&hit.name).contains(&fold(&c.show)) && c.season > 0 && c.episode > 0 {
        hit.name = format!("{series} S{:02}E{:02}", c.season, c.episode);
    }
    Ok(())
}

/// The first unwatched episode after `key`, finished at `at`; None at the end of the series or when the user removed
/// that one from Continue watching since. A mark taken back later beats the removal, which another device may still
/// send.
fn next_up(conn: &Connection, key: &str, at: i64) -> Result<Option<Hit>> {
    let mut key = key.to_string();
    while let Some(next) = next_episode(conn, &key)? {
        let (watched, removed): (bool, bool) = conn
            .prepare_cached(
                "SELECT EXISTS (SELECT 1 FROM watched WHERE key = ?1 AND watched = 1),
                    EXISTS (SELECT 1 FROM removed WHERE tbl = 'resume' AND k1 = ?1 AND updated_at >=
                            max(?2, coalesce((SELECT updated_at FROM watched WHERE key = ?1 AND watched = 0), 0)))",
            )?
            .query_row(params![next.key, at], |r| Ok((r.get(0)?, r.get(1)?)))?;
        if !watched {
            return Ok((!removed).then_some(next));
        }
        key = next.key;
    }
    Ok(None)
}

/// Marks an item as watched just now (search ranks recently watched items first).
pub fn touch_recent(conn: &Connection, key: &str) -> Result<()> {
    conn.execute(
        "INSERT INTO recents (key, updated_at) VALUES (?1, ?2) ON CONFLICT (key) DO UPDATE SET updated_at = ?2",
        params![key, unix_now()],
    )?;
    Ok(())
}

/// The live channels played last, newest first (hidden groups left out), for the Android TV home screen.
pub fn recent_channels(conn: &Connection, limit: usize) -> Result<Vec<Hit>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT i.key, i.kind, i.name, i.category, i.logo, i.number, i.archive_days, i.added, i.rating
         FROM recents r CROSS JOIN items i ON i.key = r.key
         WHERE i.kind = 0 {} ORDER BY r.updated_at DESC, r.rowid DESC LIMIT ?1",
        visible_and(conn, "i")?
    ))?;
    let rows = st.query_map([limit as i64], hit)?;
    rows.collect()
}

/// A mood for "What should I watch?" ([picks]): each maps to German and English words looked up case-insensitively
/// in a title's `items.genre` or its category's name.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Mood {
    #[default]
    Any,
    Funny,
    Exciting,
    Scary,
    Heart,
    Family,
    Real,
}

impl Mood {
    /// Lowercase German and English substrings that place a title in this mood (empty for [Mood::Any]).
    const fn words(self) -> &'static [&'static str] {
        match self {
            Mood::Any => &[],
            Mood::Funny => &["comedy", "komödie", "komodie", "humor"],
            Mood::Exciting => &[
                "action",
                "thriller",
                "krimi",
                "crime",
                "abenteuer",
                "adventure",
            ],
            Mood::Scary => &["horror", "grusel", "mystery"],
            Mood::Heart => &["romance", "romantik", "liebe", "drama"],
            Mood::Family => &["family", "familie", "kinder", "kids", "animation"],
            Mood::Real => &["documentary", "dokument", "doku"],
        }
    }
}

/// "What should I watch?": up to `limit` random unseen movies or series (hidden groups left out), leaning toward the
/// provider's better ratings (a random number times the rating, so a 9 wins about twice as often as a 4; no rating
/// counts as 5). A specific [Mood] keeps only titles whose `items.genre` or category name contains one of its words.
/// Movies and series only.
pub fn picks(conn: &Connection, kind: Kind, mood: Mood, limit: usize) -> Result<Vec<Hit>> {
    if !matches!(kind, Kind::Movie | Kind::Series) || limit == 0 {
        return Ok(Vec::new());
    }
    let mood_sql = match mood.words() {
        [] => String::new(),
        words => {
            // SQLite's lower() is ASCII-only; fold German uppercase umlauts too so "KOMÖDIE" matches "komödie".
            let hay = "replace(replace(replace(lower(i.genre || ' ' || coalesce(c.name, '')), 'Ä', 'ä'), 'Ö', 'ö'), 'Ü', 'ü')";
            let checks = words
                .iter()
                .map(|w| format!("instr({hay}, '{w}') > 0"))
                .collect::<Vec<_>>()
                .join(" OR ");
            format!("AND ({checks})")
        }
    };
    let mut st = conn.prepare(&format!(
        "SELECT {HIT_COLS} FROM items i
         LEFT JOIN categories c ON c.kind = i.kind AND c.id = i.category
         WHERE i.kind = ?1 AND {} {mood_sql} {}
         ORDER BY (abs(random()) % 1000) * (5 + coalesce(nullif(i.rating, 0), 5)) DESC
         LIMIT ?2",
        unseen_sql(kind),
        visible_and(conn, "i")?
    ))?;
    let rows = st.query_map(params![kind as i64, limit as i64], hit)?;
    rows.collect()
}

/// "Surprise me": one random movie or series the user hasn't watched or started ([picks]), or a channel: one whose
/// programme still runs for 10 min at `now` if the guide knows any, favourites first (hidden groups left out). None
/// when nothing is left.
pub fn surprise(conn: &Connection, kind: Kind, now: i64) -> Result<Option<Hit>> {
    if kind != Kind::Live {
        return Ok(picks(conn, kind, Mood::Any, 1)?.into_iter().next());
    }
    conn.prepare(&format!(
        "SELECT {HIT_COLS} FROM items i WHERE i.kind = 0 {}
         ORDER BY EXISTS (SELECT 1 FROM item_epg m JOIN programmes p ON p.channel = m.channel
                          WHERE m.item_key = i.key AND p.start BETWEEN ?1 - 86400 AND ?1 AND p.stop > ?1 + 600) DESC,
                  (i.key IN (SELECT key FROM favourites)) DESC, random() LIMIT 1",
        visible_and(conn, "i")?
    ))?
    .query_row([now], hit)
    .optional()
}

/// SQL: the movie or series `i` (of `kind`) wasn't watched, started or marked "Not interested"; a series none of whose
/// known episodes was (only episodes of series opened before are known). Of a movie's versions the one that stands for
/// them. Surprise me and Home's spotlight.
fn unseen_sql(kind: Kind) -> String {
    let unseen = "i.twin = 0 AND NOT EXISTS (SELECT 1 FROM not_interested n WHERE n.key = i.key)
                  AND NOT EXISTS (SELECT 1 FROM watched w WHERE w.key = i.key AND w.watched = 1)
                  AND NOT EXISTS (SELECT 1 FROM resume r WHERE r.key = i.key)
                  AND i.work NOT IN (SELECT v.work FROM resume r CROSS JOIN items v ON v.key = r.key WHERE v.work != '')";
    match kind {
        Kind::Series => format!(
            "NOT EXISTS (SELECT 1 FROM items e WHERE e.kind = 2 AND e.category = i.key AND
               (e.key IN (SELECT key FROM watched WHERE watched = 1) OR e.key IN (SELECT key FROM resume)))
             AND {unseen}"
        ),
        _ => unseen.to_string(),
    }
}

/// Home's spotlight for the local `day` (days since 1970-01-01 of the local date, from the app): among the 40 newest
/// movies and series (the provider's order without dates), the five best rated the user hasn't watched or started,
/// one of them per day in turn. The same all day, so the banner doesn't change at every visit. None when nothing is
/// left (hidden groups left out).
/// `first` is an ORDER BY term that sinks titles before the 40 newest are counted (lang::Foreign::order_sql).
pub fn spotlight(conn: &Connection, day: i64, first: &str) -> Result<Option<Hit>> {
    // Hidden groups, other versions and Not interested leave before the 40 are counted, so they can't empty the banner.
    let wanted = "AND i.key NOT IN (SELECT key FROM not_interested)";
    let mut new = newest(conn, Kind::Movie, 40, first, wanted)?;
    new.extend(newest(conn, Kind::Series, 40, first, wanted)?);
    // Both newest first (undated last, then the provider's order), titles that sink after all others.
    new.sort_by_key(|n| (n.sunk, std::cmp::Reverse(n.added), n.position));
    let new: Vec<i64> = new.iter().take(40).map(|n| n.rowid).collect();
    let mut st = conn.prepare_cached(&format!(
        "SELECT {HIT_COLS} FROM json_each(?1) n CROSS JOIN items i ON i.rowid = n.value
         WHERE ((i.kind = 1 AND {}) OR (i.kind = 3 AND {}))
         ORDER BY {first}coalesce(i.rating, 0) DESC, i.position LIMIT 5",
        unseen_sql(Kind::Movie),
        unseen_sql(Kind::Series),
    ))?;
    let mut picks: Vec<Hit> = st
        .query_map([format!("{new:?}")], hit)?
        .collect::<Result<_>>()?;
    if picks.is_empty() {
        return Ok(None);
    }
    let i = day.rem_euclid(picks.len() as i64) as usize;
    Ok(Some(picks.swap_remove(i)))
}

/// How many days of watch time are kept: a full year plus slack for "Your year" (and "Your week").
pub const WATCH_DAYS: i64 = 400;

/// Adds `secs` of watching `key` on the local `day` (days since 1970-01-01 of the local date; the app's 10 s tick).
pub fn add_watch_time(conn: &Connection, day: i64, key: &str, secs: i64) -> Result<()> {
    conn.prepare_cached(
        "INSERT INTO watch_time (day, key, secs) VALUES (?1, ?2, ?3)
         ON CONFLICT (day, key) DO UPDATE SET secs = secs + ?3",
    )?
    .execute(params![day, key, secs])?;
    Ok(())
}

/// Seconds per day (7, oldest first), the top channels and the top titles with their seconds (watch_week).
pub type Week = (Vec<i64>, Vec<(Hit, i64)>, Vec<(Hit, i64)>);

/// "Your year": a calendar year's watch time, monthly totals, counts, highlights and top channels/titles.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Year {
    pub total_secs: i64,
    /// Seconds per calendar month (matching the 13 month-start boundaries passed to [watch_year]).
    pub months: Vec<i64>,
    /// Distinct movies with at least 10 minutes watched in the year.
    pub movies: u32,
    /// Distinct series (episodes summed) with at least 10 minutes watched in the year.
    pub series: u32,
    /// The busiest local day and its seconds; None when nothing was watched.
    pub busiest: Option<(i64, i64)>,
    /// Longest run of consecutive days with anything watched.
    pub streak: u32,
    pub channels: Vec<(Hit, i64)>,
    pub titles: Vec<(Hit, i64)>,
}

/// Top live channels (`live = true`) or titles (`live = false`: movies, and series with their episodes summed)
/// watched most in the half-open local-day range `[from, to)` (hidden groups left out), with their seconds.
/// Shared by [watch_week] and [watch_year].
fn top_watched(
    conn: &Connection,
    from: i64,
    to: i64,
    top: usize,
    live: bool,
) -> Result<Vec<(Hit, i64)>> {
    // `e` is what played, `i` what it counts for: an episode's series (its category is the series' key).
    let mut st = conn.prepare_cached(&format!(
        "SELECT {HIT_COLS}, sum(w.secs) FROM watch_time w JOIN items e ON e.key = w.key
         JOIN items i ON i.key = CASE WHEN e.kind = 2 THEN e.category ELSE e.key END
         WHERE w.day >= ?1 AND w.day < ?2 AND (e.kind = 0) = ?4 {}
         GROUP BY i.key ORDER BY sum(w.secs) DESC, i.position LIMIT ?3",
        visible_and(conn, "i")?
    ))?;
    let rows = st.query_map(params![from, to, top as i64, live], |r| {
        Ok((hit(r)?, r.get(HIT_LEN)?))
    })?;
    rows.collect()
}

/// "Your week": seconds watched on each of the 7 local days up to `today` (oldest first, a gone item still counts),
/// and the channels and the titles (movies, and series with their episodes summed) watched most in them (hidden
/// groups left out), with their seconds.
pub fn watch_week(conn: &Connection, today: i64, top: usize) -> Result<Week> {
    let (from, to) = (today - 6, today + 1);
    let mut days = vec![0; 7];
    let mut st = conn.prepare_cached(
        "SELECT day, sum(secs) FROM watch_time WHERE day >= ?1 AND day < ?2 GROUP BY day",
    )?;
    let mut rows = st.query(params![from, to])?;
    while let Some(r) = rows.next()? {
        let day: i64 = r.get(0)?;
        days[(day - from) as usize] = r.get(1)?;
    }
    Ok((
        days,
        top_watched(conn, from, to, top, true)?,
        top_watched(conn, from, to, top, false)?,
    ))
}

/// "Your year": watch time across the calendar year bounded by `months` (13 local-day boundaries: Jan 1 .. Jan 1
/// next year, half-open per month). A gone item still counts toward totals, monthly bars, busiest day and streak;
/// movies and series count once they reach at least 10 minutes (600 s). Top channels and titles share [top_watched].
pub fn watch_year(conn: &Connection, months: &[i64], top: usize) -> Result<Year> {
    if months.len() < 2 {
        return Ok(Year::default());
    }
    let (from, to) = (months[0], *months.last().unwrap());
    let mut per_month = vec![0i64; months.len() - 1];
    let mut total_secs = 0i64;
    let mut busiest: Option<(i64, i64)> = None;
    let (mut streak, mut run, mut prev) = (0u32, 0u32, None::<i64>);
    let mut st = conn.prepare_cached(
        "SELECT day, sum(secs) FROM watch_time WHERE day >= ?1 AND day < ?2 GROUP BY day ORDER BY day",
    )?;
    let mut rows = st.query(params![from, to])?;
    while let Some(r) = rows.next()? {
        let (day, secs): (i64, i64) = (r.get(0)?, r.get(1)?);
        if secs <= 0 {
            continue;
        }
        total_secs += secs;
        let m = months.partition_point(|&b| b <= day).saturating_sub(1);
        if m < per_month.len() {
            per_month[m] += secs;
        }
        if busiest.is_none_or(|(_, best)| secs > best) {
            busiest = Some((day, secs));
        }
        run = if prev == Some(day - 1) { run + 1 } else { 1 };
        prev = Some(day);
        streak = streak.max(run);
    }
    // Distinct movies and series (summing episodes) watched for at least 10 minutes in the year.
    let mut st = conn.prepare_cached(
        "SELECT kind, count(*) FROM (
            SELECT i.kind FROM watch_time w JOIN items e ON e.key = w.key
            JOIN items i ON i.key = CASE WHEN e.kind = 2 THEN e.category ELSE e.key END
            WHERE w.day >= ?1 AND w.day < ?2 AND i.kind IN (1, 3)
            GROUP BY i.key HAVING sum(w.secs) >= 600
        ) GROUP BY kind",
    )?;
    let (mut movies, mut series) = (0u32, 0u32);
    let mut rows = st.query(params![from, to])?;
    while let Some(r) = rows.next()? {
        let (kind, n): (i64, u32) = (r.get(0)?, r.get(1)?);
        if kind == Kind::Movie as i64 {
            movies = n;
        } else if kind == Kind::Series as i64 {
            series = n;
        }
    }
    Ok(Year {
        total_secs,
        months: per_month,
        movies,
        series,
        busiest,
        streak,
        channels: top_watched(conn, from, to, top, true)?,
        titles: top_watched(conn, from, to, top, false)?,
    })
}

/// Removes an item from what was watched (Your week's "Remove from history"): its watch time, its place in Continue
/// watching and in the recent channels; a series' with all its episodes'. The watched marks stay (they are a choice,
/// not history). Continue watching and recents remember the removal for the sync.
pub fn forget_watched(conn: &Connection, key: &str) -> Result<()> {
    let mut keys = vec![key.to_string()];
    let mut st = conn.prepare_cached("SELECT key FROM items WHERE kind = 2 AND category = ?1")?;
    for k in st.query_map([key], |r| r.get::<_, String>(0))? {
        keys.push(k?);
    }
    for k in &keys {
        conn.execute("DELETE FROM watch_time WHERE key = ?1", [k])?;
        for tbl in ["resume", "recents"] {
            remove_user_row(
                conn,
                &format!("DELETE FROM {tbl} WHERE key = ?1"),
                tbl,
                k,
                None,
            )?;
        }
    }
    // A series' next episode in Continue watching has no row to delete: the removal alone keeps it away ([next_up]).
    // Given the series itself (Your week), that episode is looked up as [continue_watching] does: from the episode
    // finished last (`show_last` may name one whose mark was taken back).
    let last: Option<(String, i64)> = conn
        .query_row(
            "SELECT w.key, w.updated_at FROM watched w JOIN items i ON i.key = w.key
             WHERE i.kind = 2 AND i.category = ?1 AND w.watched = 1
             ORDER BY w.updated_at DESC, i.season DESC, i.episode DESC LIMIT 1",
            [key],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let next = match last {
        Some((last, at)) => next_up(conn, &last, at)?.map(|h| h.key),
        None => None,
    };
    conn.execute(
        "INSERT INTO removed (tbl, k1, k2, updated_at) SELECT 'resume', key, '', ?2 FROM items WHERE key = ?1 AND kind = 2
         ON CONFLICT (tbl, k1, k2) DO UPDATE SET updated_at = ?2",
        params![next.as_deref().unwrap_or(key), unix_now()],
    )?;
    Ok(())
}

/// A section's newest titles by the provider's date added, across groups (hidden ones left out), for the Android
/// TV rows' "Recently added". Items without a date (M3U) never show.
/// `first`: an ORDER BY term that sinks titles (lang::Foreign::order_sql), "" for plain newest first.
pub fn recently_added(
    conn: &Connection,
    kind: Kind,
    limit: usize,
    first: &str,
) -> Result<Vec<Hit>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT {HIT_COLS} FROM items i WHERE i.rowid = ?1"
    ))?;
    newest(conn, kind, limit, first, "AND i.added IS NOT NULL")?
        .iter()
        // A sync may have removed one since.
        .filter_map(|n| st.query_row([n.rowid], hit).optional().transpose())
        .collect()
}

/// A row of [newest], with what its order is made of (`added` None: undated).
struct Newest {
    rowid: i64,
    sunk: bool,
    added: Option<i64>,
    position: i64,
}

/// The `limit` newest shown titles of `kind` (hidden groups and other versions left out), undated ones last, those
/// `first` sinks after all others; `also` narrows further. Read off the index items_newest, which is in this order
/// already: the titles that don't sink first, and the others only when those don't fill the list. Sorting by `first`
/// instead read every movie of the catalogue at each visit of Home.
fn newest(
    conn: &Connection,
    kind: Kind,
    limit: usize,
    first: &str,
    also: &str,
) -> Result<Vec<Newest>> {
    let visible = visible_and(conn, "i")?;
    // `first` is "(<condition>), " (lang::Foreign::order_sql), or "" when nothing sinks.
    let sinks = first.trim_end_matches(", ");
    let passes = if sinks.is_empty() {
        vec![(false, String::new())]
    } else {
        vec![
            (false, format!("AND NOT {sinks}")),
            (true, format!("AND {sinks}")),
        ]
    };
    let mut out = Vec::new();
    for (sunk, sink) in passes {
        let mut st = conn.prepare_cached(&format!(
            "SELECT i.rowid, i.added, i.position FROM items i INDEXED BY items_newest
             WHERE i.kind = ?1 AND i.twin = 0 {also} {sink} {visible}
             ORDER BY i.added DESC, i.position LIMIT ?2"
        ))?;
        let rows = st.query_map(params![kind as i64, (limit - out.len()) as i64], |r| {
            Ok(Newest {
                rowid: r.get(0)?,
                sunk,
                added: r.get(1)?,
                position: r.get(2)?,
            })
        })?;
        for row in rows {
            out.push(row?);
        }
        if out.len() == limit {
            break;
        }
    }
    Ok(out)
}

/// Every key on a list (the stars, the pages' My list buttons).
pub fn listed_keys(conn: &Connection, list: UserList) -> Result<Vec<String>> {
    let mut st = conn.prepare_cached(&format!("SELECT key FROM {}", list.table()))?;
    let rows = st.query_map([], |r| r.get(0))?;
    rows.collect()
}

/// The newest searches of a section, newest first.
pub fn recent_searches(conn: &Connection, section: &str, limit: usize) -> Result<Vec<String>> {
    let mut st = conn.prepare_cached(
        "SELECT query FROM search_history WHERE section = ?1 ORDER BY updated_at DESC, rowid DESC LIMIT ?2",
    )?;
    let rows = st.query_map(params![section, limit as i64], |r| r.get(0))?;
    rows.collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const PLAYLIST: &str = "#EXTM3U
#EXTINF:-1 tvg-id=\"ard\" tvg-chno=\"1\" group-title=\"DE | Vollprogramm\",DE | ARD Sportschau HD
http://h.example.invalid/live/alice/s3cret/101.ts
#EXTINF:-1 tvg-chno=\"7\" group-title=\"DE | Regional\",BR München FHD
http://h.example.invalid/live/alice/s3cret/102.ts
#EXTINF:-1 group-title=\"VOD DE\",Die Reise (2019)
http://h.example.invalid/movie/alice/s3cret/201.mkv
#EXTINF:-1 group-title=\"Serien\",Planet Wissen S01E02
http://h.example.invalid/series/alice/s3cret/301.mp4
#EXTINF:-1 group-title=\"Other\",Plain Stream
http://other.example.invalid/stream?token=s3cret
";

    fn db() -> Connection {
        let mut c = open(Path::new(":memory:")).unwrap();
        import_m3u(&mut c, PLAYLIST.as_bytes(), &["alice", "s3cret"]).unwrap();
        c
    }

    fn names(hits: &[Hit]) -> Vec<&str> {
        hits.iter().map(|h| h.name.as_str()).collect()
    }

    #[test]
    fn import_keys_and_no_credentials_on_disk() {
        let c = db();
        let keys: Vec<String> = c
            .prepare("SELECT key FROM items ORDER BY position")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(
            &keys[..4],
            ["live:101", "live:102", "movie:201", "episode:301"]
        );
        assert!(keys[4].starts_with("url:"));
        let leaked: i64 = c
            .query_row(
                "SELECT count(*) FROM items WHERE url LIKE '%alice%' OR url LIKE '%s3cret%'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(leaked, 0, "credentials must be templated before storing");
        let url: String = c
            .query_row("SELECT url FROM items WHERE key = 'live:101'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(
            fill_secrets(&url, &["alice", "s3cret"]),
            "http://h.example.invalid/live/alice/s3cret/101.ts"
        );
    }

    #[test]
    fn resync_upserts_by_key_and_removes_stale_rows() {
        let mut c = db();
        c.execute("INSERT INTO favourites VALUES ('live:102', 1)", [])
            .unwrap();
        let changed = PLAYLIST
            .replace("BR München FHD", "BR München HD")
            .replace("Plain Stream", "Gone");
        let changed = changed.replace("#EXTINF:-1 group-title=\"Other\",Gone\nhttp://other.example.invalid/stream?token=s3cret\n", "");
        let stats = import_m3u(&mut c, changed.as_bytes(), &["alice", "s3cret"]).unwrap();
        assert_eq!((stats.entries, stats.removed), (4, 1));
        // The favourite survives the re-sync and the renamed channel is found by its new name only.
        assert_eq!(
            names(&search(&c, "br munchen", &[], None, 10, 0).unwrap()),
            ["BR München HD"]
        );
        assert!(search(&c, "plain", &[], None, 10, 0).unwrap().is_empty());
        let fav: i64 = c
            .query_row(
                "SELECT count(*) FROM favourites f JOIN items i USING (key)",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(fav, 1);
        // Rows that only moved are not written again, but take their new place (the provider sorted its list anew).
        let (head, rows) = changed.split_once('\n').unwrap();
        let (first, rest) = rows.split_at(rows.find("#EXTINF:-1 tvg-chno=\"7\"").unwrap());
        let moved = format!("{head}\n{rest}{first}");
        let stats = import_m3u(&mut c, moved.as_bytes(), &["alice", "s3cret"]).unwrap();
        assert_eq!((stats.entries, stats.removed), (4, 0));
        let order: Vec<String> = c
            .prepare("SELECT key FROM items WHERE kind = 0 ORDER BY position")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(order, ["live:102", "live:101"]);
        // Written in steps (Library's way): between the steps the stale rows are still listed and a renamed channel
        // keeps the user's name; only finish removes what the source no longer has.
        c.execute(
            "INSERT INTO item_prefs (key, name, updated_at) VALUES ('live:102', 'Mein BR', 1)",
            [],
        )
        .unwrap();
        let mut s = Sync::begin(&c).unwrap();
        s.item(
            Kind::Live,
            NewItem {
                key: "live:102".into(),
                name: "BR Neu".into(),
                category: "DE | Regional".into(),
                ..NewItem::default()
            },
        );
        s.step(&mut c).unwrap();
        let name = |c: &Connection, key: &str| {
            c.query_row("SELECT name FROM items WHERE key = ?1", [key], |r| {
                r.get::<_, String>(0)
            })
            .optional()
            .unwrap()
        };
        assert_eq!(name(&c, "live:102").as_deref(), Some("Mein BR"));
        assert!(
            name(&c, "live:101").is_some(),
            "stale rows stay until finish"
        );
        assert_eq!(s.finish(&mut c).unwrap(), 3);
        assert!(name(&c, "live:101").is_none());
    }

    #[test]
    fn search_matches_prefixes_diacritics_numbers_groups_mid_words_and_typos() {
        let mut c = open(Path::new(":memory:")).unwrap();
        let extra = "#EXTINF:-1 group-title=\"DE | DAZN\",DAZN 1 HD
http://h.example.invalid/live/alice/s3cret/401.ts
#EXTINF:-1 group-title=\"DE | DAZN\",Bundesliga Konferenz
http://h.example.invalid/live/alice/s3cret/402.ts
#EXTINF:-1 group-title=\"DE | Sport\",Eurosport 1
http://h.example.invalid/live/alice/s3cret/403.ts
#EXTINF:-1 group-title=\"UK\",TNT Sports 4 HD UK
http://h.example.invalid/live/alice/s3cret/404.ts
";
        import_m3u(
            &mut c,
            format!("{PLAYLIST}{extra}").as_bytes(),
            &["alice", "s3cret"],
        )
        .unwrap();
        // (query, expected names in order)
        let table: &[(&str, &[&str])] = &[
            ("ard sport", &["DE | ARD Sportschau HD"]),
            ("sportsch", &["DE | ARD Sportschau HD"]),
            ("munchen", &["BR München FHD"]),
            ("MÜNCHEN", &["BR München FHD"]),
            ("7", &["BR München FHD"]),
            ("tnt 4", &["TNT Sports 4 HD UK"]), // a short word and a number
            ("reise 2019", &["Die Reise (2019)"]),
            ("planet", &["Planet Wissen S01E02"]),
            // The group counts, after the name hits: every channel of "DE | DAZN".
            ("dazn", &["DAZN 1 HD", "Bundesliga Konferenz"]),
            // Word start first, then via the group "DE | Sport" (Eurosport's own match is only mid-word).
            (
                "sport",
                &[
                    "DE | ARD Sportschau HD",
                    "TNT Sports 4 HD UK",
                    "Eurosport 1",
                ],
            ),
            (
                "port",
                &[
                    "DE | ARD Sportschau HD",
                    "Eurosport 1",
                    "TNT Sports 4 HD UK",
                ],
            ), // mid-word only
            ("dazm", &["DAZN 1 HD"]),         // 1 typo in 4 letters
            ("munchne", &["BR München FHD"]), // swapped letters
            ("dzn", &[]),                     // 3 letters: no typos
            ("\"ard\" OR -x", &[]), // user-typed FTS syntax is just words: "ard" "or" "x" → no match
            ("", &[]),
            ("zzz", &[]),
        ];
        for (q, expected) in table {
            assert_eq!(
                names(&search(&c, q, &[], None, 10, 0).unwrap()),
                *expected,
                "query {q:?}"
            );
        }
        assert_eq!(
            search_counts(&c, "e").unwrap(),
            [(Kind::Live, 1)],
            "a single letter only prefixes words starting with it (Eurosport)"
        );
        assert_eq!(
            search(&c, "planet", &[Kind::Live], None, 10, 0)
                .unwrap()
                .len(),
            0
        );
        assert_eq!(
            search(&c, "planet", &[Kind::Episode], None, 10, 0)
                .unwrap()
                .len(),
            1
        );
        let in_group = search(&c, "1", &[Kind::Live], Some("DE | DAZN"), 10, 0).unwrap();
        assert_eq!(names(&in_group), ["DAZN 1 HD"], "one group only");
        let groups: Vec<String> = search_groups(&c, "DAZN", &[Kind::Live], 5)
            .unwrap()
            .into_iter()
            .map(|g| format!("{} {}", g.name, g.count))
            .collect();
        assert_eq!(groups, ["DE | DAZN 2"]);
        assert!(
            search_groups(&c, "dazn", &[Kind::Movie], 5)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn ranking_match_tiers_with_favourites_then_recents_first_in_each() {
        let mut c = open(Path::new(":memory:")).unwrap();
        let pl = "#EXTINF:-1,Kino Welt\nhttp://h/live/u/p/1.ts\n#EXTINF:-1,Das Kino\nhttp://h/live/u/p/2.ts\n#EXTINF:-1,Kino Plus\nhttp://h/live/u/p/3.ts\n#EXTINF:-1,Mein Kino\nhttp://h/live/u/p/4.ts\n\
            #EXTINF:-1,Kimo TV\nhttp://h/live/u/p/5.ts\n#EXTINF:-1,Superkino\nhttp://h/live/u/p/6.ts\n\
            #EXTINF:-1 group-title=\"Kino Sender\",Film Eins\nhttp://h/live/u/p/7.ts\n#EXTINF:-1,Kinowelt Extra\nhttp://h/live/u/p/8.ts\n";
        import_m3u(&mut c, pl.as_bytes(), &[]).unwrap();
        // Word starts (names starting with the query first, then provider order), via the group, mid-word, typo.
        let tiers = ["Film Eins", "Superkino", "Kimo TV"];
        let words = [
            "Kino Welt",
            "Kino Plus",
            "Kinowelt Extra",
            "Das Kino",
            "Mein Kino",
        ];
        assert_eq!(
            names(&search(&c, "kino", &[], None, 10, 0).unwrap()),
            [&words[..], &tiers].concat()
        );
        assert_eq!(
            names(&search(&c, "kino", &[], None, 3, 4).unwrap()),
            ["Mein Kino", "Film Eins", "Superkino"],
            "a page across tiers"
        );
        assert_eq!(
            names(&search(&c, "kino", &[], None, 5, 6).unwrap()),
            ["Superkino", "Kimo TV"],
            "a page that starts in a later tier skips the earlier ones by their size"
        );
        // Favourites and recently watched first within their tier.
        c.execute("INSERT INTO favourites VALUES ('live:4', 1)", [])
            .unwrap();
        c.execute("INSERT INTO recents VALUES ('live:2', 5)", [])
            .unwrap();
        assert_eq!(
            names(&search(&c, "kino", &[], None, 10, 0).unwrap()),
            [
                &[
                    "Mein Kino",
                    "Das Kino",
                    "Kino Welt",
                    "Kino Plus",
                    "Kinowelt Extra"
                ][..],
                &tiers
            ]
            .concat()
        );
        assert_eq!(
            names(&search(&c, "kino", &[], None, 2, 2).unwrap()),
            ["Kino Welt", "Kino Plus"],
            "paging"
        );
    }

    #[test]
    fn every_sort_orders_with_missing_values_last_and_provider_order_on_ties() {
        let mut c = open(Path::new(":memory:")).unwrap();
        let mut s = Sync::begin(&c).unwrap();
        s.category(Kind::Movie, "b", "beta");
        s.category(Kind::Movie, "a", "Alpha");
        // (name, year, added, rating) in provider order.
        let rows = [
            ("Zorro (1998)", Some(1998), Some(300), Some(6.0)),
            ("Ärger (2020)", Some(2020), None, Some(8.5)),
            ("DE | Bambi", None, Some(500), None),
            ("Casablanca (1942)", Some(1942), Some(100), Some(8.5)),
        ];
        for (i, (name, year, added, rating)) in rows.into_iter().enumerate() {
            let it = NewItem {
                key: format!("movie:{i}"),
                name: name.into(),
                category: "a".into(),
                year,
                added,
                rating,
                ..NewItem::default()
            };
            s.item(Kind::Movie, it);
        }
        let b = NewItem {
            key: "movie:9".into(),
            name: "Other".into(),
            category: "b".into(),
            ..NewItem::default()
        };
        s.item(Kind::Movie, b);
        s.finish(&mut c).unwrap();
        // Recently added: across groups, newest first, undated ones left out.
        let newest: Vec<_> = recently_added(&c, Kind::Movie, 2, "")
            .unwrap()
            .into_iter()
            .map(|h| h.key)
            .collect();
        assert_eq!(newest, ["movie:2", "movie:0"]);
        let order = |sort: Sort| -> Vec<String> {
            c.prepare(&format!(
                "SELECT name FROM items WHERE category = 'a' ORDER BY {}",
                sort.items_sql("")
            ))
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
        };
        let (z, a, b, cb) = (
            "Zorro (1998)",
            "Ärger (2020)",
            "DE | Bambi",
            "Casablanca (1942)",
        );
        for (sort, want) in [
            (Sort::Provider, [z, a, b, cb]),
            (Sort::NameAsc, [a, b, cb, z]), // accents folded, "DE |" prefix ignored
            (Sort::NameDesc, [z, cb, b, a]),
            (Sort::YearDesc, [a, z, cb, b]), // no year last
            (Sort::YearAsc, [cb, z, a, b]),
            (Sort::Added, [b, z, cb, a]),
            (Sort::Rating, [a, cb, z, b]), // the tie at 8.5 keeps provider order
            (Sort::Number, [z, a, b, cb]), // no numbers at all: provider order
        ] {
            assert_eq!(order(sort), want, "{sort:?}");
        }
        // Groups sort by name or keep provider order; favourites follow the items' sort.
        let groups = |sort: Sort| -> Vec<String> {
            c.prepare(&format!(
                "SELECT c.name FROM categories c WHERE kind = 1 ORDER BY {}",
                sort.groups_sql()
            ))
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
        };
        assert_eq!(groups(Sort::Provider), ["beta", "Alpha"]);
        assert_eq!(groups(Sort::NameAsc), ["Alpha", "beta"]);
        assert_eq!(groups(Sort::NameDesc), ["beta", "Alpha"]);
        assert_eq!(
            groups(Sort::Rating),
            ["beta", "Alpha"],
            "items-only orders keep provider order"
        );
        set_listed(&c, UserList::Favourites, "movie:0", true).unwrap();
        set_listed(&c, UserList::Favourites, "movie:3", true).unwrap();
        assert_eq!(
            names(&listed(&c, UserList::Favourites, &[Kind::Movie], Sort::NameAsc).unwrap()),
            [cb, z]
        );
        assert_eq!(
            names(&listed(&c, UserList::Favourites, &[Kind::Movie], Sort::Provider).unwrap()),
            [z, cb]
        );
        for (raw, sort) in [
            ("name_desc", Sort::NameDesc),
            ("rating", Sort::Rating),
            ("", Sort::Provider),
            ("bogus", Sort::Provider),
        ] {
            assert_eq!(Sort::parse(raw), sort, "{raw}");
        }
    }

    #[test]
    fn user_lists_survive_a_resync_and_list_in_provider_order() {
        // The favourites and My list share their functions (UserList): one table of checks for both.
        for list in [UserList::Favourites, UserList::Watchlist] {
            let mut c = db();
            set_listed(&c, list, "live:102", true).unwrap();
            set_listed(&c, list, "live:101", true).unwrap();
            set_listed(&c, list, "movie:201", true).unwrap();
            assert_eq!(
                names(&listed(&c, list, &[Kind::Live], Sort::Provider).unwrap()),
                ["DE | ARD Sportschau HD", "BR München FHD"]
            );
            assert_eq!(
                listed(&c, list, &[Kind::Live], Sort::Provider).unwrap()[0].group,
                "DE | Vollprogramm"
            );
            // The provider drops a channel for one sync: it is not listed, but comes back with it.
            let without = PLAYLIST.replace("#EXTINF:-1 tvg-chno=\"7\" group-title=\"DE | Regional\",BR München FHD\nhttp://h.example.invalid/live/alice/s3cret/102.ts\n", "");
            import_m3u(&mut c, without.as_bytes(), &["alice", "s3cret"]).unwrap();
            assert_eq!(
                listed(&c, list, &[Kind::Live], Sort::Provider)
                    .unwrap()
                    .len(),
                1
            );
            import_m3u(&mut c, PLAYLIST.as_bytes(), &["alice", "s3cret"]).unwrap();
            assert_eq!(
                listed(&c, list, &[Kind::Live], Sort::Provider)
                    .unwrap()
                    .len(),
                2
            );
            set_listed(&c, list, "live:101", false).unwrap();
            let mut keys = listed_keys(&c, list).unwrap();
            keys.sort();
            assert_eq!(keys, ["live:102", "movie:201"], "{list:?}");
        }
    }

    #[test]
    fn progress_counts_from_two_minutes_until_finished() {
        let c = db();
        // (position, duration, kept afterwards)
        for (pos, dur, kept) in [
            (60, 6000, None),         // under 2 min: not started
            (600, 6000, Some(600)),   // started
            (1200, 6000, Some(1200)), // moved on
            (5350, 6000, Some(5350)), // 89 %
            (5400, 6000, None),       // 90 %: finished, leaves the row
            (300, 0, Some(300)),      // unknown duration (a stream without one): kept
        ] {
            save_progress(&c, "movie:201", pos, dur).unwrap();
            assert_eq!(
                resume_position(&c, "movie:201").unwrap(),
                kept,
                "{pos}/{dur}"
            );
        }
        assert_eq!(watched_keys(&c).unwrap(), ["movie:201"], "and is marked");
        // Extended: a cloud file (no items row) keeps its place too and lists under its prefix.
        save_progress(&c, "premiumize:f1", 600, 6000).unwrap();
        save_progress(&c, "movie:202", 600, 6000).unwrap();
        assert_eq!(
            resume_with_prefix(&c, "premiumize:").unwrap(),
            [("premiumize:f1".to_string(), 600, 6000)]
        );
        // Extended: no prefix lists every started item, the tiles' bar and "Stopped at" (newest first).
        let keys: Vec<_> = resume_with_prefix(&c, "")
            .unwrap()
            .into_iter()
            .map(|r| r.0)
            .collect();
        assert_eq!(keys, ["movie:202", "premiumize:f1", "movie:201"]);
        set_watched(&c, "movie:201", false).unwrap();
        assert!(watched_keys(&c).unwrap().is_empty());
        // Extended: a series is finished once its last known episode is watched (by hand or played); a newer episode
        // arriving makes it unfinished again, and opening an unwatched series leaves no mark. Either copy of the last
        // episode (another quality) counts.
        c.execute_batch(
            "INSERT INTO items (key, kind, name, category, season, episode, position, seen) VALUES
                ('series:9', 3, 'Show', 's', NULL, NULL, 90, 1),
                ('episode:91', 2, 'Show E1', 'series:9', 1, 1, 91, 1),
                ('episode:92', 2, 'Show E2', 'series:9', 1, 2, 92, 1),
                ('episode:192', 2, 'Show E2 4K', 'series:9', 1, 2, 192, 1);",
        )
        .unwrap();
        refresh_finished(&c, "series:9").unwrap();
        assert!(
            watched_keys(&c).unwrap().is_empty(),
            "nothing watched: no mark"
        );
        set_watched(&c, "episode:91", true).unwrap();
        assert_eq!(
            watched_keys(&c).unwrap(),
            ["episode:91"],
            "not the last one"
        );
        save_progress(&c, "episode:92", 2600, 2700).unwrap();
        let mut keys = watched_keys(&c).unwrap();
        keys.sort();
        assert_eq!(keys, ["episode:91", "episode:92", "series:9"]);
        c.execute_batch(
            "INSERT INTO items (key, kind, name, category, season, episode, position, seen)
             VALUES ('episode:101', 2, 'Show S2E1', 'series:9', 2, 1, 93, 1);",
        )
        .unwrap();
        refresh_finished(&c, "series:9").unwrap();
        assert!(
            !watched_keys(&c).unwrap().contains(&"series:9".to_string()),
            "a new season"
        );
        c.execute_batch("DELETE FROM watched; DELETE FROM items WHERE category = 'series:9' OR key = 'series:9';")
            .unwrap();
        save_progress(&c, "episode:301", 900, 2700).unwrap();
        let row = continue_watching(&c, &[Kind::Movie, Kind::Episode], 10).unwrap();
        assert_eq!(
            names(&row.iter().map(|r| r.hit.clone()).collect::<Vec<_>>()),
            ["Planet Wissen S01E02", "Die Reise (2019)"]
        );
        assert_eq!((row[0].position, row[0].duration), (900, 2700));
        // The tile names the series and the episode apart; a movie has neither.
        let of = |c: &Continued| (c.show.clone(), c.season, c.episode);
        assert_eq!(of(&row[0]), ("Planet Wissen".into(), 1, 2));
        assert_eq!(of(&row[1]), (String::new(), 0, 0));
        assert!(continue_watching(&c, &[Kind::Live], 10).unwrap().is_empty());
    }

    /// The next episode stays in its show, and the same episode in another quality is not the next one.
    #[test]
    fn next_episode_follows_the_numbers_of_its_show() {
        let mut c = db();
        let list = "#EXTM3U
#EXTINF:-1 group-title=\"S\",DE | Dark S01E01 HD\nhttp://h.example.invalid/series/a/b/1.mkv
#EXTINF:-1 group-title=\"S\",DE | Dark S01E01 4K\nhttp://h.example.invalid/series/a/b/2.mkv
#EXTINF:-1 group-title=\"S\",Other S01E02\nhttp://h.example.invalid/series/a/b/3.mkv
#EXTINF:-1 group-title=\"S\",DE | Dark S01E02 HD\nhttp://h.example.invalid/series/a/b/4.mkv
#EXTINF:-1 group-title=\"S\",DE | Dark S02E01 HD\nhttp://h.example.invalid/series/a/b/5.mkv
";
        import_m3u(&mut c, list.as_bytes(), &["a", "b"]).unwrap();
        for (from, want) in [
            (1, Some(4)),
            (2, Some(4)),
            (4, Some(5)),
            (5, None), // the last one
            (3, None), // another show's episodes follow it in the group
        ] {
            assert_eq!(
                next_episode(&c, &format!("episode:{from}"))
                    .unwrap()
                    .map(|h| h.key),
                want.map(|n| format!("episode:{n}")),
                "after {from}"
            );
        }
        assert!(next_episode(&c, "movie:201").unwrap().is_none());
    }

    /// A movie in several versions is one tile per list, and its page knows them all; another film of that name (another
    /// year, or no year to tell) stays apart. The same channel in another quality is found for a dead one.
    #[test]
    fn versions_share_a_tile_and_channels_know_their_twins() {
        let mut c = db();
        let list = "#EXTM3U
#EXTINF:-1 group-title=\"EN\",EN | Dune (2021)\nhttp://h.example.invalid/movie/a/b/1.mkv
#EXTINF:-1 group-title=\"DE\",DE | Dune (2021) HD\nhttp://h.example.invalid/movie/a/b/2.mkv
#EXTINF:-1 group-title=\"DE\",DE | Dune (2021) 4K\nhttp://h.example.invalid/movie/a/b/3.mkv
#EXTINF:-1 group-title=\"DE\",DE | Dune (1984)\nhttp://h.example.invalid/movie/a/b/4.mkv
#EXTINF:-1 group-title=\"DE\",DE | Dune\nhttp://h.example.invalid/movie/a/b/5.mkv
#EXTINF:-1 group-title=\"TV\",DE | Sport 1 HD\nhttp://h.example.invalid/live/a/b/11.ts
#EXTINF:-1 group-title=\"TV\",DE | Sport 2 HD\nhttp://h.example.invalid/live/a/b/12.ts
#EXTINF:-1 group-title=\"UK\",UK | Sport 1 HD\nhttp://h.example.invalid/live/a/b/13.ts
#EXTINF:-1 group-title=\"4K\",DE | SPORT 1 4K\nhttp://h.example.invalid/live/a/b/14.ts
";
        import_m3u(&mut c, list.as_bytes(), &["a", "b"]).unwrap();
        let keys = |hits: Vec<Hit>| hits.into_iter().map(|h| h.key).collect::<Vec<_>>();
        let found = |c: &Connection, group| {
            let mut k = keys(search(c, "dune", &[Kind::Movie], group, 10, 0).unwrap());
            k.sort();
            k
        };
        // German first, as the app would ask for a German user.
        mark_versions(&mut c, "i.category != 'DE', ").unwrap();
        assert_eq!(found(&c, None), ["movie:2", "movie:4", "movie:5"]);
        assert_eq!(found(&c, Some("EN")), ["movie:1"], "a group shows its own");
        // Words only another version has ("4K") find that one.
        let only_4k = search(&c, "dune 4k", &[Kind::Movie], None, 10, 0).unwrap();
        assert_eq!(only_4k[0].key, "movie:3");
        let counted = search_counts(&c, "dune 4k").unwrap();
        assert_eq!(counted, [(Kind::Movie, 1)]);
        // A genre's list across groups: once, whichever of its versions lie in them.
        let across = |groups: &str| -> Vec<String> {
            c.prepare(&format!(
                "SELECT key FROM items WHERE kind = ?1 AND work = 'dune 2021'
                    AND category IN (SELECT value FROM json_each(?2)) AND {FIRST_OF_GROUPS_SQL}"
            ))
            .unwrap()
            .query_map(params![Kind::Movie as i64, groups], |r| r.get(0))
            .unwrap()
            .collect::<Result<_>>()
            .unwrap()
        };
        assert_eq!(across(r#"["EN","DE"]"#), ["movie:2"]);
        assert_eq!(across(r#"["EN"]"#), ["movie:1"]);
        // Their group hidden: the version in a shown group stands for them.
        set_group_hidden(&c, Kind::Movie, "DE", true).unwrap();
        mark_versions(&mut c, "i.category != 'DE', ").unwrap();
        assert_eq!(found(&c, None), ["movie:1"]);
        set_group_hidden(&c, Kind::Movie, "DE", false).unwrap();
        mark_versions(&mut c, "").unwrap();

        assert!(versions(&c, "movie:4").unwrap().is_empty());
        save_progress(&c, "movie:3", 600, 6000).unwrap();
        assert_eq!(
            keys(versions(&c, "movie:1").unwrap()),
            ["movie:3", "movie:1", "movie:2"],
            "the one left part-way first"
        );
        set_watched(&c, "movie:3", true).unwrap();
        assert_eq!(watched_keys(&c).unwrap().len(), 3, "watched in any version");
        // A version that comes later is as watched and as unwanted as the others; one marked as not watched stays so.
        c.execute_batch(
            "DELETE FROM watched WHERE key = 'movie:1'; UPDATE watched SET watched = 0 WHERE key = 'movie:2';
             INSERT INTO watched VALUES ('movie:9', 0, 1);
             INSERT INTO items (key, kind, name, category, position, seen, work) VALUES
                ('movie:9', 1, 'Dune 8K', 'DE', 99, 1, 'dune 2021');
             INSERT INTO not_interested VALUES ('movie:3', 1);",
        )
        .unwrap();
        mark_versions(&mut c, "").unwrap();
        let mut watched = watched_keys(&c).unwrap();
        watched.sort();
        assert_eq!(watched, ["movie:1", "movie:3", "movie:9"], "the newer mark");
        assert_eq!(listed_keys(&c, UserList::NotInterested).unwrap().len(), 4);

        assert_eq!(keys(same_channel(&c, "live:11", 5).unwrap()), ["live:14"]);
        assert!(same_channel(&c, "live:12", 5).unwrap().is_empty());
    }

    #[test]
    fn hidden_groups_leave_search_favourites_and_their_episodes() {
        let mut c = db();
        // An Xtream Codes-style series in group "Kids" with an episode whose category is the series' key.
        // (Added outside a full sync, like opened episodes: a full sync here would drop the playlist's rows.)
        let series = NewItem {
            key: "series:9".into(),
            name: "Maus Show".into(),
            category: "k".into(),
            ..Default::default()
        };
        Sync::add_items(&mut c, Kind::Series, &[series]).unwrap();
        let ep = NewItem {
            key: "episode:91".into(),
            name: "Maus Show S01E01".into(),
            category: "series:9".into(),
            ..Default::default()
        };
        Sync::add_items(&mut c, Kind::Episode, &[ep]).unwrap();
        set_listed(&c, UserList::Favourites, "live:102", true).unwrap();
        assert_eq!(search(&c, "maus", &[], None, 10, 0).unwrap().len(), 2);
        for key in ["live:101", "live:102", "movie:201"] {
            touch_recent(&c, key).unwrap();
        }
        let recent = |c: &Connection| -> Vec<String> {
            let hits = recent_channels(c, 10).unwrap();
            hits.into_iter().map(|h| h.key).collect()
        };
        assert_eq!(recent(&c), ["live:102", "live:101"], "channels only");
        // Surprise me: the favourite channel; an unwatched movie or series, none once watched or started.
        let surprise = |c: &Connection, kind| surprise(c, kind, 1_000).unwrap().map(|h| h.key);
        assert_eq!(surprise(&c, Kind::Live).as_deref(), Some("live:102"));
        // With a guide: a channel whose programme still runs a while, before a favourite that shows nothing.
        c.execute_batch(
            "INSERT INTO item_epg (item_key, channel) VALUES ('live:101', 'a'), ('live:102', 'b');
             INSERT INTO programmes (channel, start, stop, title, source) VALUES
                ('a', 0, 5000, 'Film', 0), ('b', 0, 1100, 'About to end', 0);",
        )
        .unwrap();
        assert_eq!(surprise(&c, Kind::Live).as_deref(), Some("live:101"));
        assert_eq!(surprise(&c, Kind::Movie).as_deref(), Some("movie:201"));
        set_listed(&c, UserList::NotInterested, "movie:201", true).unwrap();
        assert_eq!(surprise(&c, Kind::Movie), None, "not interested");
        set_listed(&c, UserList::NotInterested, "movie:201", false).unwrap();
        assert_eq!(surprise(&c, Kind::Series).as_deref(), Some("series:9"));
        // Mood picks: matched in items.genre or categories.name (case-insensitive, German umlauts folded); live
        // returns none.
        c.execute_batch(
            "INSERT INTO categories (kind, id, name, position) VALUES
                (1, 'g_fun', 'DE | KOMÖDIE', 10), (1, 'g_doc', 'Dokumentation', 11);
             INSERT INTO items (key, kind, name, category, position, seen, genre) VALUES
                ('movie:202', 1, 'Laugh', 'g_fun', 202, 1, ''),
                ('movie:203', 1, 'Facts', 'g_doc', 203, 1, ''),
                ('series:10', 3, 'Dark Case', 'k', 10, 1, 'Krimi, Drama');",
        )
        .unwrap();
        let pick_keys = |c: &Connection, kind, mood| -> Vec<String> {
            let mut ks: Vec<_> = picks(c, kind, mood, 10)
                .unwrap()
                .into_iter()
                .map(|h| h.key)
                .collect();
            ks.sort();
            ks
        };
        assert_eq!(pick_keys(&c, Kind::Live, Mood::Any), Vec::<String>::new());
        assert_eq!(pick_keys(&c, Kind::Movie, Mood::Funny), ["movie:202"]);
        assert_eq!(pick_keys(&c, Kind::Movie, Mood::Real), ["movie:203"]);
        assert_eq!(
            pick_keys(&c, Kind::Movie, Mood::Scary),
            Vec::<String>::new()
        );
        assert_eq!(pick_keys(&c, Kind::Series, Mood::Exciting), ["series:10"]);
        assert_eq!(pick_keys(&c, Kind::Series, Mood::Heart), ["series:10"]);
        // Clean up the extra mood titles before spotlight/watched checks below.
        c.execute_batch(
            "DELETE FROM items WHERE key IN ('movie:202', 'movie:203', 'series:10');
             DELETE FROM categories WHERE id IN ('g_fun', 'g_doc');",
        )
        .unwrap();
        // Home's spotlight: the same unseen titles, one per day in turn.
        let spot = |day| spotlight(&c, day, "").unwrap().map(|h| h.key);
        let days: std::collections::BTreeSet<_> = (0..4).map(spot).collect();
        assert_eq!(
            days,
            [Some("movie:201".to_string()), Some("series:9".to_string())].into()
        );
        assert_eq!(spot(7), spot(7), "the same all day");
        set_watched(&c, "movie:201", true).unwrap();
        set_watched(&c, "episode:91", true).unwrap();
        assert_eq!(spot(0), None, "nothing unseen left");
        assert_eq!(surprise(&c, Kind::Movie), None);
        assert_eq!(surprise(&c, Kind::Series), None, "its episode was watched");
        set_group_hidden(&c, Kind::Live, "DE | Regional", true).unwrap();
        assert_eq!(recent(&c), ["live:101"]);
        assert_ne!(
            surprise(&c, Kind::Live).as_deref(),
            Some("live:102"),
            "never from a hidden group"
        );
        set_group_hidden(&c, Kind::Series, "k", true).unwrap();
        assert!(
            search(&c, "munchen", &[], None, 10, 0).unwrap().is_empty(),
            "the channel is hidden"
        );
        assert!(
            search(&c, "maus", &[], None, 10, 0).unwrap().is_empty(),
            "the series and its episode"
        );
        assert!(search_counts(&c, "maus").unwrap().is_empty());
        assert!(
            listed(&c, UserList::Favourites, &[], Sort::Provider)
                .unwrap()
                .is_empty()
        );
        assert!(search_groups(&c, "regional", &[], 5).unwrap().is_empty());
        set_group_hidden(&c, Kind::Live, "DE | Regional", false).unwrap();
        assert_eq!(
            names(&search(&c, "munchen", &[], None, 10, 0).unwrap()),
            ["BR München FHD"]
        );
    }

    #[test]
    fn search_history_keeps_the_newest_per_section() {
        let c = open(Path::new(":memory:")).unwrap();
        for i in 0..25 {
            record_search(&c, "live", &format!("q{i}")).unwrap();
        }
        record_search(&c, "live", " q3 ").unwrap(); // again: moves to the top, trimmed
        record_search(&c, "movies", "film").unwrap();
        record_search(&c, "live", "  ").unwrap(); // blank: ignored
        assert_eq!(
            recent_searches(&c, "live", 3).unwrap(),
            ["q3", "q24", "q23"]
        );
        assert_eq!(recent_searches(&c, "movies", 5).unwrap(), ["film"]);
        let kept: i64 = c
            .query_row(
                "SELECT count(*) FROM search_history WHERE section = 'live'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(kept, 20);
    }

    /// 9 → 10: extra guide sources take over the profile's offset (the provider's stays in the setting), mappings stay.
    #[test]
    fn guide_offsets_move_to_the_sources() {
        let dir = std::env::temp_dir().join(format!("gerdtv-migrate10-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("p.db");
        {
            let c = Connection::open(&path).unwrap();
            c.execute_batch(SCHEMA).unwrap();
            for m in &MIGRATIONS[..8] {
                c.execute_batch(m).unwrap();
            }
            c.execute_batch(
                "INSERT INTO meta VALUES ('schema', '9');
                 INSERT INTO settings VALUES ('guide_offset_hours', '-2', 0);
                 INSERT INTO epg_map VALUES ('live:1', 'x', 0);
                 INSERT INTO epg_sources (url, builtin, updated_at) VALUES ('builtin', 1, 0), ('http://example.invalid/g', 0, 0);",
            )
            .unwrap();
        }
        let c = open(&path).unwrap();
        let offsets: Vec<i64> = c
            .prepare("SELECT offset_hours FROM epg_sources ORDER BY id")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_>>()
            .unwrap();
        assert_eq!(offsets, [0, -2]);
        let kept: (i64, String) = c
            .query_row(
                "SELECT (SELECT count(*) FROM epg_map), (SELECT value FROM settings)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(kept, (1, "-2".to_string()));
        let backup = std::fs::read_dir(&dir)
            .unwrap()
            .any(|e| e.unwrap().file_name().to_string_lossy().contains(".bak-"));
        assert!(backup);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A version-1 database on disk gets the new column, a backup copy, and keeps its rows.
    /// "Your week": the app's ticks add up per day and item; the week is the 7 days up to today, oldest first; the
    /// top channels and top titles (a series sums its episodes) each most watched first, hidden groups left out.
    /// Remove from history takes a series with its episodes out of the week and Continue watching.
    #[test]
    fn watch_time_adds_up_per_day_with_the_top_channels_and_titles() {
        let c = db();
        c.execute_batch(
            "INSERT INTO items (key, kind, name, category, position, seen) VALUES
                ('series:9', 3, 'Show', 's', 90, 1), ('episode:91', 2, 'Show E1', 'series:9', 91, 1),
                ('episode:92', 2, 'Show E2', 'series:9', 92, 1);",
        )
        .unwrap();
        let today = 20_000;
        for (day, key, secs) in [
            (today, "live:101", 10),
            (today, "live:101", 10),
            (today, "live:102", 30),
            (today - 6, "movie:201", 600),
            (today - 1, "episode:91", 400),
            (today - 1, "episode:92", 400),
            (today - 7, "live:101", 999), // a day before the week
        ] {
            add_watch_time(&c, day, key, secs).unwrap();
        }
        let (days, top, titles) = watch_week(&c, today, 5).unwrap();
        assert_eq!(days, [600, 0, 0, 0, 0, 800, 50]);
        let keys = |t: &[(Hit, i64)]| -> Vec<(String, i64)> {
            t.iter().map(|(h, s)| (h.key.clone(), *s)).collect()
        };
        assert_eq!(
            keys(&top),
            [("live:102".into(), 30), ("live:101".into(), 20)]
        );
        assert_eq!(
            keys(&titles),
            [("series:9".into(), 800), ("movie:201".into(), 600)]
        );
        save_progress(&c, "episode:92", 600, 2400).unwrap();
        forget_watched(&c, "series:9").unwrap();
        let (days, _, titles) = watch_week(&c, today, 5).unwrap();
        assert_eq!(days[5], 0);
        assert_eq!(keys(&titles), [("movie:201".into(), 600)]);
        let resumed: i64 = c
            .query_row("SELECT count(*) FROM resume", [], |r| r.get(0))
            .unwrap();
        assert_eq!(resumed, 0, "out of Continue watching too");
        set_group_hidden(&c, Kind::Live, "DE | Regional", true).unwrap();
        let (_, top, _) = watch_week(&c, today, 5).unwrap();
        assert_eq!(top.len(), 1, "the hidden group's channel is left out");

        // Your year: totals, monthly buckets, 10-min threshold for distinct films/series, busiest day, longest streak,
        // and the shared top-channels/top-titles query (hidden groups still left out).
        c.execute_batch(
            "INSERT INTO items (key, kind, name, category, position, seen) VALUES
                ('movie:202', 1, 'Short Peek', 'm', 202, 1);",
        )
        .unwrap();
        // 13 boundaries for 12 30-day months starting at `jan1` (today sits inside month 4).
        let jan1 = today - 100;
        let months: Vec<i64> = (0..=12).map(|m| jan1 + m * 30).collect();
        // Month 0: 3-day streak (days 0, 1, 2) with a 300 s movie peek (too short to count) and live watching.
        add_watch_time(&c, jan1, "movie:202", 300).unwrap();
        add_watch_time(&c, jan1 + 1, "live:101", 900).unwrap();
        add_watch_time(&c, jan1 + 2, "episode:91", 700).unwrap();
        // Before the year: must be ignored.
        add_watch_time(&c, jan1 - 1, "live:101", 5000).unwrap();
        let y = watch_year(&c, &months, 5).unwrap();
        // Existing rows still in the year: today-7 (live:101, 999), today-6 (movie:201, 600), today (live:101 20 + live:102 30 = 50).
        // (episode:91/92 from today-1 were removed by forget_watched above.)
        assert_eq!(y.total_secs, 300 + 900 + 700 + 999 + 600 + 50);
        assert_eq!(y.months[0], 300 + 900 + 700);
        assert_eq!(y.months[3], 999 + 600 + 50); // today-7=jan1+93, today-6=jan1+94, today=jan1+100 (all in [90, 120))
        assert_eq!(y.movies, 1, "only movie:201 reached 10 minutes");
        assert_eq!(y.series, 1, "series:9 reached 10 minutes via episode:91");
        assert_eq!(y.busiest, Some((today - 7, 999)));
        assert_eq!(
            y.streak, 3,
            "jan1..=jan1+2 is longer than today-7..=today-6"
        );
        assert_eq!(keys(&y.channels), [("live:101".into(), 900 + 999 + 20)]);
        assert_eq!(
            keys(&y.titles),
            [
                ("series:9".into(), 700),
                ("movie:201".into(), 600),
                ("movie:202".into(), 300)
            ]
        );
    }

    #[test]
    fn migrates_forward_with_a_backup() {
        let dir = std::env::temp_dir().join(format!("gerdtv-migrate-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("p.db");
        {
            // A schema-1 fixture: the base schema and one row, as release 0.261121.9 wrote it.
            let c = Connection::open(&path).unwrap();
            c.execute_batch(SCHEMA).unwrap();
            c.execute("INSERT INTO meta VALUES ('schema', '1')", [])
                .unwrap();
            c.execute("INSERT INTO items (key, kind, name, category, position, seen) VALUES ('live:1', 0, 'Arte', 'g', 0, 1)", []).unwrap();
            c.execute("INSERT INTO categories VALUES (0, 'g', 'Kultur', 0)", [])
                .unwrap();
            c.execute("INSERT INTO favourites VALUES ('live:1', 5)", [])
                .unwrap();
        }
        let c = open(&path).unwrap();
        // Version 12 records removals beside the user tables, which keep their rows and shape.
        let (favs, removed): (i64, i64) = c
            .query_row(
                "SELECT (SELECT count(*) FROM favourites), (SELECT count(*) FROM removed)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((favs, removed), (1, 0));
        // Version 6 rebuilt the search indexes from the stored rows: by name, mid-word and by group name.
        for q in ["arte", "rte", "kultur"] {
            assert_eq!(
                names(&search(&c, q, &[], None, 5, 0).unwrap()),
                ["Arte"],
                "{q}"
            );
        }
        let settings: i64 = c
            .query_row("SELECT count(*) FROM settings", [], |r| r.get(0))
            .unwrap();
        assert_eq!(settings, 0, "version 3 adds the settings table");
        let (name, ext): (String, String) = c
            .query_row("SELECT name, ext FROM items", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        assert_eq!((name.as_str(), ext.as_str()), ("Arte", ""));
        let v: String = c
            .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(v, SCHEMA_VERSION.to_string());
        let backups = std::fs::read_dir(&dir)
            .unwrap()
            .filter(|e| {
                e.as_ref()
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .contains(".bak-")
            })
            .count();
        assert_eq!(backups, 1);
        drop(c);
        // Opening again migrates nothing, makes no new backup, and clears the profile's older ones (earlier
        // migrations'), but nothing that isn't exactly one of its backups.
        for other in [
            "p.db.bak-100",
            "p.db.bak-99",
            "q.db.bak-100",
            "p.db.bak-mine",
        ] {
            std::fs::write(dir.join(other), "x").unwrap();
        }
        // Removal marks older than REMOVAL_DAYS go at an open (they'd travel with every sync for good); newer stay.
        let recent = unix_now() - (REMOVAL_DAYS - 1) * 86_400;
        Connection::open(&path)
            .unwrap()
            .execute(
                "INSERT INTO removed (tbl, k1, k2, updated_at) VALUES ('resume', 'movie:1', '', 5), ('resume', 'movie:2', '', ?1)",
                [recent],
            )
            .unwrap();
        // Watch time older than WATCH_DAYS goes too (version 13's table).
        let today = unix_now() / 86_400;
        Connection::open(&path)
            .unwrap()
            .execute(
                "INSERT INTO watch_time (day, key, secs) VALUES (5, 'live:1', 60), (?1, 'live:1', 60)",
                [today],
            )
            .unwrap();
        let c = open(&path).unwrap();
        let days: Vec<i64> = c
            .prepare("SELECT day FROM watch_time")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_>>()
            .unwrap();
        assert_eq!(days, [today]);
        let kept: Vec<String> = c
            .prepare("SELECT k1 FROM removed")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_>>()
            .unwrap();
        assert_eq!(kept, ["movie:2"]);
        drop(c);
        assert!(!dir.join("p.db.bak-100").exists() && !dir.join("p.db.bak-99").exists());
        assert!(dir.join("q.db.bak-100").exists() && dir.join("p.db.bak-mine").exists());
        std::fs::remove_file(dir.join("q.db.bak-100")).unwrap();
        std::fs::remove_file(dir.join("p.db.bak-mine")).unwrap();
        let backups = std::fs::read_dir(&dir)
            .unwrap()
            .filter(|e| {
                e.as_ref()
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .contains(".bak-")
            })
            .count();
        assert_eq!(backups, 1);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A migration that fails halfway leaves the version and tables as they were, so the next start runs it again.
    #[test]
    fn a_failed_migration_changes_nothing() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c.execute("INSERT INTO meta VALUES ('schema', '1')", [])
            .unwrap();
        assert!(
            migrate_step(
                &c,
                1,
                "CREATE TABLE half (a); ALTER TABLE missing ADD COLUMN b;"
            )
            .is_err()
        );
        let (tables, version): (i64, String) = c
            .query_row(
                "SELECT (SELECT count(*) FROM sqlite_master WHERE name = 'half'),
                    (SELECT value FROM meta WHERE key = 'schema')",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((tables, version.as_str()), (0, "1"));
    }

    #[test]
    fn clean_names() {
        for (raw, clean) in [
            ("DE | ARD HD", "ARD"),
            ("[DE] ZDF FHD", "ZDF"),
            ("UK: BBC One 4K", "BBC One"),
            ("Sky Cinema (HEVC)", "Sky Cinema"),
            ("Arte", "Arte"),
            ("Disney Channel: Kids", "Disney Channel: Kids"),
            ("|DE| 3sat HD", "3sat"),
        ] {
            assert_eq!(clean_name(raw), clean, "{raw}");
        }
    }

    #[test]
    fn secrets_template_longest_first() {
        assert_eq!(
            template_secrets("http://h/live/bob/bobby/1.ts", &["bob", "bobby"]),
            "http://h/live/{secret0}/{secret1}/1.ts"
        );
        assert_eq!(
            fill_secrets("http://h/live/{secret0}/{secret1}/1.ts", &["bob", "bobby"]),
            "http://h/live/bob/bobby/1.ts"
        );
    }
}
