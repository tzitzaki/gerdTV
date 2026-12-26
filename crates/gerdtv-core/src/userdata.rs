//! Export and import of a profile's user data (Settings → Streaming → Your data): favourites, recents, where movies and
//! episodes were left (resume), hidden groups, search history, manual guide mapping, reminders, profile settings,
//! per-channel buffer choices and extra guide URLs, as one JSON file. No secrets (guide
//! URLs keep their `{secret0}` placeholders) and no catalogue or guide: a sync brings those back.
//! Import merges row by row: a row is taken when it is new or its `updated_at` is newer than ours. Removals travel
//! too (owner decision): the file carries the `removed` records (db.rs migration 12), and one newer than our row
//! removes it here, while our own newer removal keeps an older row out. Device sync uses the same merge (pairing.rs).
//! The format stays version 1: an older gerdTV reads such a file and only skips the removals (unknown fields are
//! ignored), so mixed versions keep syncing.
//! Debugging: a refused file says why ("not a gerdTV user data file", "made by a newer gerdTV"); the counts tell
//! how many rows were taken per table. A favourite that keeps coming back: look for its row in `removed` on each side
//! (`SELECT * FROM removed WHERE k1 = '<key>'`); the newer `updated_at` of the row and the removal wins.

use crate::db::UserList;
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

/// The file's marker and format version (raise `VERSION` only for changes an older gerdTV can't read).
const FORMAT: &str = "gerdtv-user-data";
const VERSION: u32 = 1;

/// Settings the app derives from the provider on every sync; not user choices, so not exported.
const DERIVED_SETTINGS: &[&str] = &[
    "xc_time_offset",
    "m3u_tvg_url",
    "account_expires",
    "account_limit",
    "synced_at",
    "simkl_since",
    "simkl_checked",
    "trakt_since",
    "trakt_checked",
];

#[derive(Debug, Serialize, Deserialize)]
struct File {
    format: String,
    version: u32,
    #[serde(default)]
    favourites: Vec<Keyed>,
    /// My list (db::UserList::Watchlist); missing in files from before it existed.
    #[serde(default)]
    watchlist: Vec<Keyed>,
    /// "Not interested" (db::UserList::NotInterested); missing in files from before it existed.
    #[serde(default)]
    not_interested: Vec<Keyed>,
    /// The last episode per series (db.rs `show_last`); missing in files from before it existed.
    #[serde(default)]
    show_last: Vec<ShowLast>,
    #[serde(default)]
    recents: Vec<Keyed>,
    #[serde(default)]
    guide_map: Vec<GuideMap>,
    #[serde(default)]
    reminders: Vec<Reminder>,
    #[serde(default)]
    settings: Vec<Setting>,
    #[serde(default)]
    channel_buffers: Vec<ChannelBuffer>,
    #[serde(default)]
    guide_urls: Vec<GuideUrl>,
    #[serde(default)]
    resume: Vec<Resume>,
    #[serde(default)]
    hidden_groups: Vec<HiddenGroup>,
    /// Sport page follows (db::Follow); missing in files from before it existed.
    #[serde(default)]
    followed: Vec<Followed>,
    /// Mediathek titles the lists name (kept_shows.rs); missing in files from before they existed.
    #[serde(default)]
    kept_shows: Vec<KeptShow>,
    #[serde(default)]
    search_history: Vec<Search>,
    #[serde(default)]
    watched: Vec<Watched>,
    #[serde(default)]
    own_groups: Vec<OwnGroup>,
    #[serde(default)]
    own_group_items: Vec<OwnGroupItem>,
    #[serde(default)]
    group_prefs: Vec<GroupPref>,
    #[serde(default)]
    item_names: Vec<ItemName>,
    /// Rows removed by the user (missing in files from before removals travelled).
    #[serde(default)]
    removed: Vec<Removed>,
}

/// A removed user-data row: its table, key (`key2` for two-column keys) and when.
#[derive(Debug, Serialize, Deserialize)]
struct Removed {
    table: String,
    key: String,
    #[serde(default)]
    key2: String,
    updated_at: i64,
}

/// The user's own groups, their items, and own names and order (groups.rs).
#[derive(Debug, Serialize, Deserialize)]
struct OwnGroup {
    id: String,
    kind: i64,
    name: String,
    position: i64,
    deleted: bool,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct OwnGroupItem {
    group: String,
    key: String,
    position: i64,
    deleted: bool,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct GroupPref {
    kind: i64,
    category: String,
    name: String,
    position: Option<i64>,
    updated_at: i64,
}

/// Without the provider's name, which this device's catalogue knows.
#[derive(Debug, Serialize, Deserialize)]
struct ItemName {
    key: String,
    name: String,
    updated_at: i64,
}

/// A movie or episode marked as watched, or unmarked again.
#[derive(Debug, Serialize, Deserialize)]
struct Watched {
    key: String,
    watched: bool,
    updated_at: i64,
}

/// The episode last watched or started of an Xtream Codes series.
#[derive(Debug, Serialize, Deserialize)]
struct ShowLast {
    series: String,
    key: String,
    updated_at: i64,
}

/// Where a movie or episode was left (seconds).
#[derive(Debug, Serialize, Deserialize)]
struct Resume {
    key: String,
    position: i64,
    duration: i64,
    updated_at: i64,
}

/// A provider group hidden from the lists (kind as stored: 0 live, 1 movie, 2 episode, 3 series).
#[derive(Debug, Serialize, Deserialize)]
struct HiddenGroup {
    kind: i64,
    category: String,
    updated_at: i64,
}

/// What a Mediathek title's tile shows, as the core wrote it.
#[derive(Debug, Serialize, Deserialize)]
struct KeptShow {
    key: String,
    data: String,
    updated_at: i64,
}

/// A team, competition or word followed on the Sport page (kind as stored: 0 team, 1 competition, 2 word).
#[derive(Debug, Serialize, Deserialize)]
struct Followed {
    kind: i64,
    name: String,
    updated_at: i64,
}

/// A recent search, per section.
#[derive(Debug, Serialize, Deserialize)]
struct Search {
    section: String,
    query: String,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct Keyed {
    key: String,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct GuideMap {
    item_key: String,
    channel: String,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct Reminder {
    item_key: String,
    start: i64,
    stop: i64,
    title: String,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct Setting {
    key: String,
    value: String,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct ChannelBuffer {
    key: String,
    buffer: String,
    updated_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct GuideUrl {
    url: String,
    /// Missing in older exports.
    #[serde(default)]
    offset_hours: i64,
    updated_at: i64,
}

/// How many rows an import took (new or newer), in file order.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct ImportCounts {
    pub favourites: usize,
    pub watchlist: usize,
    pub not_interested: usize,
    pub show_last: usize,
    pub recents: usize,
    pub guide_map: usize,
    pub reminders: usize,
    pub settings: usize,
    pub channel_buffers: usize,
    pub guide_urls: usize,
    pub resume: usize,
    pub hidden_groups: usize,
    pub followed: usize,
    pub kept_shows: usize,
    pub search_history: usize,
    pub watched: usize,
    pub own_groups: usize,
    pub own_names: usize,
    /// Rows removed here because the other side removed them later.
    pub removed: usize,
    /// Of those, guide mappings (with `guide_map`: the derived matches need a rebuild, Library::import_user_data).
    pub guide_map_removed: usize,
}

#[derive(Debug, thiserror::Error)]
pub enum UserDataError {
    #[error("not a gerdTV user data file")]
    NotOurs,
    #[error("made by a newer gerdTV (format {0}); update this app first")]
    Newer(u32),
    #[error(transparent)]
    Db(#[from] rusqlite::Error),
}

fn rows<T>(
    conn: &Connection,
    sql: &str,
    map: impl FnMut(&rusqlite::Row) -> rusqlite::Result<T>,
) -> rusqlite::Result<Vec<T>> {
    conn.prepare(sql)?.query_map([], map)?.collect()
}

/// The profile's user data as pretty-printed JSON.
pub fn export(conn: &Connection) -> rusqlite::Result<String> {
    let keyed = |r: &rusqlite::Row| {
        Ok(Keyed {
            key: r.get(0)?,
            updated_at: r.get(1)?,
        })
    };
    let file = File {
        format: FORMAT.into(),
        version: VERSION,
        favourites: rows(
            conn,
            "SELECT key, updated_at FROM favourites ORDER BY key",
            keyed,
        )?,
        watchlist: rows(
            conn,
            "SELECT key, updated_at FROM watchlist ORDER BY key",
            keyed,
        )?,
        not_interested: rows(
            conn,
            "SELECT key, updated_at FROM not_interested ORDER BY key",
            keyed,
        )?,
        show_last: rows(
            conn,
            "SELECT series, key, updated_at FROM show_last ORDER BY series",
            |r| {
                Ok(ShowLast {
                    series: r.get(0)?,
                    key: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        recents: rows(
            conn,
            "SELECT key, updated_at FROM recents ORDER BY key",
            keyed,
        )?,
        guide_map: rows(
            conn,
            "SELECT item_key, channel, updated_at FROM epg_map ORDER BY item_key",
            |r| {
                Ok(GuideMap {
                    item_key: r.get(0)?,
                    channel: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        reminders: rows(
            conn,
            "SELECT item_key, start, stop, title, updated_at FROM reminders ORDER BY start, item_key",
            |r| {
                Ok(Reminder {
                    item_key: r.get(0)?,
                    start: r.get(1)?,
                    stop: r.get(2)?,
                    title: r.get(3)?,
                    updated_at: r.get(4)?,
                })
            },
        )?,
        settings: rows(
            conn,
            "SELECT key, value, updated_at FROM settings ORDER BY key",
            |r| {
                Ok(Setting {
                    key: r.get(0)?,
                    value: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?
        .into_iter()
        .filter(|s| !DERIVED_SETTINGS.contains(&s.key.as_str()))
        .collect(),
        channel_buffers: rows(
            conn,
            "SELECT key, buffer, updated_at FROM stream_prefs WHERE buffer != '' ORDER BY key",
            |r| {
                Ok(ChannelBuffer {
                    key: r.get(0)?,
                    buffer: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        guide_urls: rows(
            conn,
            "SELECT url, offset_hours, updated_at FROM epg_sources WHERE builtin = 0 ORDER BY url",
            |r| {
                Ok(GuideUrl {
                    url: r.get(0)?,
                    offset_hours: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        resume: rows(
            conn,
            "SELECT key, position, duration, updated_at FROM resume ORDER BY key",
            |r| {
                Ok(Resume {
                    key: r.get(0)?,
                    position: r.get(1)?,
                    duration: r.get(2)?,
                    updated_at: r.get(3)?,
                })
            },
        )?,
        hidden_groups: rows(
            conn,
            "SELECT kind, category, updated_at FROM hidden_groups ORDER BY kind, category",
            |r| {
                Ok(HiddenGroup {
                    kind: r.get(0)?,
                    category: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        kept_shows: rows(
            conn,
            "SELECT key, data, updated_at FROM kept_shows ORDER BY key",
            |r| {
                Ok(KeptShow {
                    key: r.get(0)?,
                    data: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        followed: rows(
            conn,
            "SELECT kind, name, updated_at FROM followed ORDER BY kind, name",
            |r| {
                Ok(Followed {
                    kind: r.get(0)?,
                    name: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        search_history: rows(
            conn,
            "SELECT section, query, updated_at FROM search_history ORDER BY section, query",
            |r| {
                Ok(Search {
                    section: r.get(0)?,
                    query: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        watched: rows(
            conn,
            "SELECT key, watched, updated_at FROM watched ORDER BY key",
            |r| {
                Ok(Watched {
                    key: r.get(0)?,
                    watched: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        own_groups: rows(
            conn,
            "SELECT id, kind, name, position, deleted, updated_at FROM custom_groups ORDER BY id",
            |r| {
                Ok(OwnGroup {
                    id: r.get(0)?,
                    kind: r.get(1)?,
                    name: r.get(2)?,
                    position: r.get(3)?,
                    deleted: r.get(4)?,
                    updated_at: r.get(5)?,
                })
            },
        )?,
        own_group_items: rows(
            conn,
            "SELECT group_id, item_key, position, deleted, updated_at FROM custom_group_items
             ORDER BY group_id, item_key",
            |r| {
                Ok(OwnGroupItem {
                    group: r.get(0)?,
                    key: r.get(1)?,
                    position: r.get(2)?,
                    deleted: r.get(3)?,
                    updated_at: r.get(4)?,
                })
            },
        )?,
        group_prefs: rows(
            conn,
            "SELECT kind, category, name, position, updated_at FROM group_prefs ORDER BY kind, category",
            |r| {
                Ok(GroupPref {
                    kind: r.get(0)?,
                    category: r.get(1)?,
                    name: r.get(2)?,
                    position: r.get(3)?,
                    updated_at: r.get(4)?,
                })
            },
        )?,
        item_names: rows(
            conn,
            "SELECT key, name, updated_at FROM item_prefs ORDER BY key",
            |r| {
                Ok(ItemName {
                    key: r.get(0)?,
                    name: r.get(1)?,
                    updated_at: r.get(2)?,
                })
            },
        )?,
        removed: rows(
            conn,
            "SELECT tbl, k1, k2, updated_at FROM removed ORDER BY tbl, k1, k2",
            |r| {
                Ok(Removed {
                    table: r.get(0)?,
                    key: r.get(1)?,
                    key2: r.get(2)?,
                    updated_at: r.get(3)?,
                })
            },
        )?,
    };
    Ok(serde_json::to_string_pretty(&file).expect("plain data serialises"))
}

/// Whether a row of `tbl` from the file, changed at `at`, may be taken: not when this side removed it at that time or
/// later. An older removal here is dropped (the row was set again there after it), so it isn't sent on.
fn not_removed(tx: &Connection, tbl: &str, k1: &str, k2: &str, at: i64) -> rusqlite::Result<bool> {
    let removed: Option<i64> = tx
        .query_row(
            "SELECT updated_at FROM removed WHERE tbl = ?1 AND k1 = ?2 AND k2 = ?3",
            params![tbl, k1, k2],
            |r| r.get(0),
        )
        .optional()?;
    match removed {
        Some(r) if r >= at => Ok(false),
        Some(_) => {
            crate::db::unmark_removed(tx, tbl, k1, k2)?;
            Ok(true)
        }
        None => Ok(true),
    }
}

/// Applies a removal from the file: our row goes when it is older or as old (a tie goes to the removal on both sides,
/// see [not_removed], so two devices never end up different), and the removal is kept (the newer time), so it
/// travels on to the next side. Returns how many rows went; a table this version doesn't know is skipped.
fn take_removal(tx: &Connection, r: &Removed) -> rusqlite::Result<usize> {
    // A follow's key is its folded name (db::set_followed), folded again in case a file carries another spelling, so
    // the removal kept below holds back every spelling too.
    let folded;
    let k2 = if r.table == "followed" {
        folded = crate::db::fold(r.key2.trim());
        &folded
    } else {
        &r.key2
    };
    let (k1, at) = (&r.key, r.updated_at);
    let deleted = match r.table.as_str() {
        // The user lists (db::UserList): the match names the table, never the file.
        t @ ("favourites" | "watchlist" | "not_interested") => tx.execute(
            &format!("DELETE FROM {t} WHERE key = ?1 AND updated_at <= ?2"),
            params![k1, at],
        )?,
        t @ ("resume" | "recents") => tx.execute(
            &format!("DELETE FROM {t} WHERE key = ?1 AND updated_at <= ?2"),
            params![k1, at],
        )?,
        "epg_map" => tx.execute(
            "DELETE FROM epg_map WHERE item_key = ?1 AND updated_at <= ?2",
            params![k1, at],
        )?,
        "hidden_groups" => tx.execute(
            "DELETE FROM hidden_groups WHERE kind = CAST(?1 AS INTEGER) AND category = ?2 AND updated_at <= ?3",
            params![k1, k2, at],
        )?,
        // Any kind, also one a newer version added.
        "followed" => tx.execute(
            "DELETE FROM followed WHERE kind = CAST(?1 AS INTEGER) AND key = ?2 AND updated_at <= ?3",
            params![k1, k2, at],
        )?,
        "reminders" => tx.execute(
            "DELETE FROM reminders WHERE item_key = ?1 AND start = CAST(?2 AS INTEGER) AND updated_at <= ?3",
            params![k1, k2, at],
        )?,
        _ => return Ok(0),
    };
    tx.execute(
        "INSERT INTO removed (tbl, k1, k2, updated_at) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT (tbl, k1, k2) DO UPDATE SET updated_at = max(updated_at, ?4)",
        params![r.table, k1, k2, at],
    )?;
    Ok(deleted)
}

/// Merges `json` into the profile (one transaction: a broken file changes nothing).
pub fn import(conn: &mut Connection, json: &str) -> Result<ImportCounts, UserDataError> {
    let file: File = serde_json::from_str(json).map_err(|_| UserDataError::NotOurs)?;
    if file.format != FORMAT {
        return Err(UserDataError::NotOurs);
    }
    if file.version > VERSION {
        return Err(UserDataError::Newer(file.version));
    }
    let tx = conn.transaction()?;
    let mut n = ImportCounts::default();
    // Each upsert only overwrites an older row (the WHERE on DO UPDATE); `execute` returns 0 when nothing changed.
    for (list, file_rows, count) in [
        (UserList::Favourites, &file.favourites, &mut n.favourites),
        (UserList::Watchlist, &file.watchlist, &mut n.watchlist),
        (
            UserList::NotInterested,
            &file.not_interested,
            &mut n.not_interested,
        ),
    ] {
        let tbl = list.table();
        for f in file_rows {
            if !not_removed(&tx, tbl, &f.key, "", f.updated_at)? {
                continue;
            }
            *count += tx.execute(
                &format!(
                    "INSERT INTO {tbl} (key, updated_at) VALUES (?1, ?2)
                     ON CONFLICT (key) DO UPDATE SET updated_at = ?2 WHERE ?2 > updated_at"
                ),
                params![f.key, f.updated_at],
            )?;
        }
    }
    for r in &file.recents {
        // Removed from history here later (db::forget_watched): not back.
        if !not_removed(&tx, "recents", &r.key, "", r.updated_at)? {
            continue;
        }
        n.recents += tx.execute(
            "INSERT INTO recents (key, updated_at) VALUES (?1, ?2)
             ON CONFLICT (key) DO UPDATE SET updated_at = ?2 WHERE ?2 > updated_at",
            params![r.key, r.updated_at],
        )?;
    }
    for m in &file.guide_map {
        if !not_removed(&tx, "epg_map", &m.item_key, "", m.updated_at)? {
            continue;
        }
        n.guide_map += tx.execute(
            "INSERT INTO epg_map (item_key, channel, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (item_key) DO UPDATE SET channel = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![m.item_key, m.channel, m.updated_at],
        )?;
    }
    for r in &file.reminders {
        if !not_removed(
            &tx,
            "reminders",
            &r.item_key,
            &r.start.to_string(),
            r.updated_at,
        )? {
            continue;
        }
        n.reminders += tx.execute(
            "INSERT INTO reminders (item_key, start, stop, title, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (item_key, start) DO UPDATE SET stop = ?3, title = ?4, updated_at = ?5
             WHERE ?5 > updated_at",
            params![r.item_key, r.start, r.stop, r.title, r.updated_at],
        )?;
    }
    for s in file
        .settings
        .iter()
        .filter(|s| !DERIVED_SETTINGS.contains(&s.key.as_str()))
    {
        n.settings += tx.execute(
            "INSERT INTO settings (key, value, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET value = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![s.key, s.value, s.updated_at],
        )?;
    }
    for b in &file.channel_buffers {
        // A new row starts on the TS form (the watchdog learns HLS again if needed).
        n.channel_buffers += tx.execute(
            "INSERT INTO stream_prefs (key, prefer_hls, buffer, updated_at) VALUES (?1, 0, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET buffer = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![b.key, b.buffer, b.updated_at],
        )?;
    }
    for g in &file.guide_urls {
        // Same URL = same source; the next guide refresh imports a new one.
        n.guide_urls += tx.execute(
            "INSERT INTO epg_sources (url, builtin, offset_hours, updated_at) VALUES (?1, 0, ?2, ?3) ON CONFLICT (url) DO NOTHING",
            params![g.url, g.offset_hours, g.updated_at],
        )?;
    }
    for r in &file.resume {
        if !not_removed(&tx, "resume", &r.key, "", r.updated_at)? {
            continue;
        }
        n.resume += tx.execute(
            "INSERT INTO resume (key, position, duration, updated_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (key) DO UPDATE SET position = ?2, duration = ?3, updated_at = ?4 WHERE ?4 > updated_at",
            params![r.key, r.position, r.duration, r.updated_at],
        )?;
    }
    for g in &file.hidden_groups {
        if !not_removed(
            &tx,
            "hidden_groups",
            &g.kind.to_string(),
            &g.category,
            g.updated_at,
        )? {
            continue;
        }
        n.hidden_groups += tx.execute(
            "INSERT INTO hidden_groups (kind, category, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (kind, category) DO UPDATE SET updated_at = ?3 WHERE ?3 > updated_at",
            params![g.kind, g.category, g.updated_at],
        )?;
    }
    for f in &file.followed {
        // Stored trimmed and keyed by the folded name like db::set_followed does: another spelling of a follow here
        // ("Darts" here, "darts" there) is the same follow, keeps this side's spelling and takes the newer time, and
        // a removal of any spelling (the key) holds it back. An empty name is no follow.
        let name = f.name.trim();
        let key = crate::db::fold(name);
        if key.is_empty() || !not_removed(&tx, "followed", &f.kind.to_string(), &key, f.updated_at)?
        {
            continue;
        }
        n.followed += tx.execute(
            "INSERT INTO followed (kind, key, name, updated_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (kind, key) DO UPDATE SET updated_at = ?4 WHERE ?4 > updated_at",
            params![f.kind, key, name, f.updated_at],
        )?;
    }
    for k in &file.kept_shows {
        n.kept_shows += tx.execute(
            "INSERT INTO kept_shows (key, data, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET data = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![k.key, k.data, k.updated_at],
        )?;
    }
    for h in &file.search_history {
        n.search_history += tx.execute(
            "INSERT INTO search_history (section, query, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (section, query) DO UPDATE SET updated_at = ?3 WHERE ?3 > updated_at",
            params![h.section, h.query, h.updated_at],
        )?;
    }
    for s in &file.show_last {
        n.show_last += tx.execute(
            "INSERT INTO show_last (series, key, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (series) DO UPDATE SET key = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![s.series, s.key, s.updated_at],
        )?;
    }
    for w in &file.watched {
        n.watched += tx.execute(
            "INSERT INTO watched (key, watched, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET watched = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![w.key, w.watched, w.updated_at],
        )?;
    }
    for g in &file.own_groups {
        n.own_groups += tx.execute(
            "INSERT INTO custom_groups (id, kind, name, position, deleted, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT (id) DO UPDATE SET name = ?3, position = ?4, deleted = ?5, updated_at = ?6
             WHERE ?6 > updated_at",
            params![g.id, g.kind, g.name, g.position, g.deleted, g.updated_at],
        )?;
    }
    for i in &file.own_group_items {
        n.own_groups += tx.execute(
            "INSERT INTO custom_group_items (group_id, item_key, position, deleted, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (group_id, item_key) DO UPDATE SET position = ?3, deleted = ?4, updated_at = ?5
             WHERE ?5 > updated_at",
            params![i.group, i.key, i.position, i.deleted, i.updated_at],
        )?;
    }
    for g in &file.group_prefs {
        n.own_names += tx.execute(
            "INSERT INTO group_prefs (kind, category, name, position, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (kind, category) DO UPDATE SET name = ?3, position = ?4, updated_at = ?5
             WHERE ?5 > updated_at",
            params![g.kind, g.category, g.name, g.position, g.updated_at],
        )?;
    }
    for i in &file.item_names {
        n.own_names += tx.execute(
            "INSERT INTO item_prefs (key, name, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET name = ?2, updated_at = ?3 WHERE ?3 > updated_at",
            params![i.key, i.name, i.updated_at],
        )?;
    }
    // After the rows: a removal newer than a row the file itself brought takes it away again.
    for r in &file.removed {
        let taken = take_removal(&tx, r)?;
        n.removed += taken;
        if r.table == "epg_map" {
            n.guide_map_removed += taken;
        }
    }
    crate::groups::apply(&tx)?; // imported names and order show at once (an undone name with the next sync)
    // The app keeps the newest 20 searches per section (db::record_search); an import must not grow past that.
    tx.execute(
        "DELETE FROM search_history WHERE rowid NOT IN (SELECT rowid FROM (SELECT rowid, row_number() OVER
           (PARTITION BY section ORDER BY updated_at DESC, rowid DESC) AS n FROM search_history) WHERE n <= 20)",
        [],
    )?;
    tx.commit()?;
    Ok(n)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db() -> Connection {
        crate::db::open(std::path::Path::new(":memory:")).unwrap()
    }

    fn seed(c: &Connection) {
        c.execute_batch(
            "INSERT INTO favourites VALUES ('live:1', 100), ('movie:7', 100);
             INSERT INTO watchlist VALUES ('series:4', 105);
             INSERT INTO not_interested VALUES ('movie:9', 107);
             INSERT INTO show_last VALUES ('series:4', 'episode:41', 108);
             INSERT INTO recents VALUES ('live:1', 150);
             INSERT INTO epg_map VALUES ('live:2', 'Das Erste.de', 120);
             INSERT INTO reminders VALUES ('live:1', 5000, 8600, 'News', 130);
             INSERT INTO settings VALUES ('buffer_preset', 'smooth', 140), ('xc_time_offset', '3600', 140);
             INSERT INTO stream_prefs (key, prefer_hls, buffer, updated_at) VALUES ('live:1', 1, 'max', 160),
                ('live:3', 1, '', 160);
             INSERT INTO epg_sources (url, builtin, updated_at) VALUES ('http://example.invalid/a.xml', 0, 110),
                ('builtin', 1, 110);
             INSERT INTO resume VALUES ('movie:7', 1200, 5400, 170);
             INSERT INTO hidden_groups VALUES (0, '12', 180);
             INSERT INTO followed VALUES (0, 'fc beispielstadt', 'FC Beispielstadt', 185);
             INSERT INTO kept_shows VALUES ('mediathek:ard:video:A', '{}', 187);
             INSERT INTO search_history VALUES ('live', 'sport', 190);
             INSERT INTO watched VALUES ('movie:7', 1, 200), ('movie:8', 0, 210);
             INSERT INTO custom_groups VALUES ('ab', 0, 'Mine', 0, 0, 220);
             INSERT INTO custom_group_items VALUES ('ab', 'live:1', 0, 0, 230), ('ab', 'live:2', 1, 1, 240);
             INSERT INTO group_prefs VALUES (0, '12', 'News', NULL, 250);
             INSERT INTO item_prefs VALUES ('live:1', 'One', '', 260);
             INSERT INTO removed VALUES ('favourites', 'live:5', '', 270);",
        )
        .unwrap();
    }

    /// Everything user-chosen goes out; derived settings, the built-in guide and channels without own buffer don't.
    #[test]
    fn export_then_import_into_an_empty_profile_restores_it() {
        let a = db();
        seed(&a);
        // Watch time stays on the device (summed seconds can't merge by "newer wins").
        crate::db::add_watch_time(&a, 20_000, "live:3", 60).unwrap();
        let json = export(&a).unwrap();
        assert!(
            !json.contains("xc_time_offset")
                && !json.contains("builtin")
                && !json.contains("live:3")
        );
        let mut b = db();
        let n = import(&mut b, &json).unwrap();
        let want = ImportCounts {
            favourites: 2,
            watchlist: 1,
            not_interested: 1,
            show_last: 1,
            recents: 1,
            guide_map: 1,
            reminders: 1,
            settings: 1,
            channel_buffers: 1,
            guide_urls: 1,
            resume: 1,
            hidden_groups: 1,
            followed: 1,
            kept_shows: 1,
            search_history: 1,
            watched: 2,
            own_groups: 3,
            own_names: 2,
            removed: 0, // a removal of a row b never had takes nothing (but is kept)
            guide_map_removed: 0,
        };
        assert_eq!(n, want);
        assert_eq!(export(&b).unwrap(), json, "a round trip is lossless");
        // Importing the same file again takes nothing.
        assert_eq!(import(&mut b, &json).unwrap(), ImportCounts::default());
    }

    /// Row by row the newer `updated_at` wins; rows only one side has are kept (unless a newer removal came, see
    /// removals_travel_newer_wins).
    #[test]
    fn import_merges_by_updated_at() {
        let mut ours = db();
        ours.execute_batch(
            "INSERT INTO settings VALUES ('buffer_preset', 'fast', 200), ('timeshift_secs', '600', 50);
             INSERT INTO favourites VALUES ('live:9', 10);",
        )
        .unwrap();
        let theirs = db();
        seed(&theirs);
        theirs
            .execute(
                "INSERT INTO settings VALUES ('timeshift_secs', '1800', 60)",
                [],
            )
            .unwrap();
        let n = import(&mut ours, &export(&theirs).unwrap()).unwrap();
        assert_eq!(n.settings, 1, "only timeshift_secs is newer there");
        let get = |k: &str| -> String {
            ours.query_row("SELECT value FROM settings WHERE key = ?1", [k], |r| {
                r.get(0)
            })
            .unwrap()
        };
        assert_eq!(get("buffer_preset"), "fast", "ours is newer");
        assert_eq!(get("timeshift_secs"), "1800", "theirs is newer");
        let favs: i64 = ours
            .query_row("SELECT count(*) FROM favourites", [], |r| r.get(0))
            .unwrap();
        assert_eq!(favs, 3, "ours stays, theirs added");
    }

    /// Removals travel (owner decision): a row removed there later is removed here, a row removed here later isn't
    /// brought back, a row added again after the removal comes back; and the removal goes on to the next side.
    #[test]
    fn removals_travel_newer_wins() {
        let mut ours = db();
        ours.execute_batch(
            "INSERT INTO favourites VALUES ('live:9', 10), ('live:8', 50), ('live:6', 40);
             INSERT INTO watchlist VALUES ('movie:5', 10);
             INSERT INTO hidden_groups VALUES (0, '12', 10);
             INSERT INTO followed VALUES (0, 'fc beispielstadt', 'FC Beispielstadt', 10), (2, 'tennis', 'Tennis', 10);
             INSERT INTO reminders VALUES ('live:1', 6000, 8600, 'News', 10);
             INSERT INTO removed VALUES ('favourites', 'movie:7', '', 150), ('resume', 'movie:7', '', 100),
                ('recents', 'live:1', '', 200);",
        )
        .unwrap();
        let theirs = db();
        seed(&theirs); // favourite movie:7 at 100, resume movie:7 at 170, hidden (0, '12') at 180
        theirs
            .execute_batch(
                "INSERT INTO removed VALUES ('favourites', 'live:9', '', 20), ('favourites', 'live:8', '', 40),
                    ('favourites', 'live:6', '', 40), ('reminders', 'live:1', '6000', 30),
                    ('watchlist', 'movie:5', '', 20),
                    ('followed', '2', 'Tennis', 25),
                    ('a_table_from_later', 'x', '', 99);",
            )
            .unwrap();
        let n = import(&mut ours, &export(&theirs).unwrap()).unwrap();
        let has = |sql: &str| -> bool {
            ours.query_row(&format!("SELECT EXISTS ({sql})"), [], |r| r.get(0))
                .unwrap()
        };
        assert!(
            !has("SELECT 1 FROM favourites WHERE key = 'live:9'"),
            "removed there later"
        );
        assert!(
            has("SELECT 1 FROM favourites WHERE key = 'live:8'"),
            "added here after their removal"
        );
        assert!(
            !has("SELECT 1 FROM watchlist WHERE key = 'movie:5'"),
            "My list travels like the favourites"
        );
        assert!(
            !has("SELECT 1 FROM favourites WHERE key = 'movie:7'"),
            "removed here later: not back"
        );
        assert!(
            !has("SELECT 1 FROM recents WHERE key = 'live:1'"),
            "a recent channel removed from history here later: not back"
        );
        assert!(
            has("SELECT 1 FROM resume WHERE key = 'movie:7'"),
            "set there after our removal"
        );
        assert!(
            !has("SELECT 1 FROM removed WHERE tbl = 'resume'"),
            "an outdated removal goes"
        );
        assert!(!has("SELECT 1 FROM reminders WHERE start = 6000"));
        assert!(
            has("SELECT 1 FROM reminders WHERE start = 5000"),
            "theirs, never removed"
        );
        assert!(has("SELECT 1 FROM hidden_groups WHERE updated_at = 180"));
        assert!(has(
            "SELECT 1 FROM followed WHERE kind = 0 AND name = 'FC Beispielstadt' AND updated_at = 185"
        ));
        assert!(
            !has("SELECT 1 FROM followed WHERE kind = 2 AND name = 'Tennis'"),
            "removed there later"
        );
        // A tie goes to the removal, on both sides (take_removal and not_removed), so two devices never differ.
        assert!(
            !has("SELECT 1 FROM favourites WHERE key = 'live:6'"),
            "added and removed at the same second: removed"
        );
        let mut back = db();
        back.execute_batch("INSERT INTO removed VALUES ('favourites', 'live:6', '', 40);")
            .unwrap();
        let added = db();
        added
            .execute_batch("INSERT INTO favourites VALUES ('live:6', 40);")
            .unwrap();
        import(&mut back, &export(&added).unwrap()).unwrap();
        let back_has: bool = back
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM favourites WHERE key = 'live:6')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(!back_has, "the other direction doesn't bring it back");
        assert_eq!(
            n.removed, 5,
            "live:9, live:6, the reminder, My list's movie:5 and followed Tennis"
        );
        // The removals are kept here, so a third side that still has the rows loses them too.
        let mut third = db();
        third
            .execute_batch(
                "INSERT INTO favourites VALUES ('live:9', 10);
                 INSERT INTO reminders VALUES ('live:1', 6000, 8600, 'News', 10);",
            )
            .unwrap();
        import(&mut third, &export(&ours).unwrap()).unwrap();
        let left: i64 = third
            .query_row(
                "SELECT (SELECT count(*) FROM favourites WHERE key = 'live:9')
                    + (SELECT count(*) FROM reminders WHERE start = 6000)",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(left, 0);
        // Removing by hand records it; adding again drops the record.
        crate::db::set_listed(&ours, crate::db::UserList::Favourites, "live:8", false).unwrap();
        assert!(has(
            "SELECT 1 FROM removed WHERE tbl = 'favourites' AND k1 = 'live:8'"
        ));
        crate::db::set_listed(&ours, crate::db::UserList::Favourites, "live:8", true).unwrap();
        assert!(!has(
            "SELECT 1 FROM removed WHERE tbl = 'favourites' AND k1 = 'live:8'"
        ));
        crate::db::set_followed(&ours, crate::db::Follow::Team, "FC Beispielstadt", false).unwrap();
        assert!(has(
            "SELECT 1 FROM removed WHERE tbl = 'followed' AND k1 = '0' AND k2 = 'fc beispielstadt'"
        ));
        crate::db::set_followed(&ours, crate::db::Follow::Team, "  FC Beispielstadt  ", true)
            .unwrap();
        assert!(!has(
            "SELECT 1 FROM removed WHERE tbl = 'followed' AND k1 = '0' AND k2 = 'fc beispielstadt'"
        ));
        // Empty trimmed names are ignored; `followed` orders by kind, then name (case-insensitive).
        crate::db::set_followed(&ours, crate::db::Follow::Word, "   ", true).unwrap();
        crate::db::set_followed(&ours, crate::db::Follow::Competition, "Bundesliga", true).unwrap();
        crate::db::set_followed(&ours, crate::db::Follow::Team, "alpha", true).unwrap();
        assert_eq!(
            crate::db::followed(&ours).unwrap(),
            [
                (crate::db::Follow::Team, "alpha".to_string()),
                (crate::db::Follow::Team, "FC Beispielstadt".to_string()),
                (crate::db::Follow::Competition, "Bundesliga".to_string()),
            ]
        );
        // Spellings that fold alike are one follow: following "BUNDESLIGA" adds nothing, and unfollowing either
        // spelling removes it, so a fixture's menu can always unfollow.
        ours.execute(
            "UPDATE followed SET updated_at = 5 WHERE key = 'bundesliga'",
            [],
        )
        .unwrap();
        crate::db::set_followed(&ours, crate::db::Follow::Competition, "BUNDESLIGA", true).unwrap();
        assert_eq!(crate::db::followed(&ours).unwrap().len(), 3);
        // Following again moves its time on, so an older removal elsewhere doesn't take it.
        let at: i64 = ours
            .query_row(
                "SELECT updated_at FROM followed WHERE key = 'bundesliga'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(at > 5);
        assert!(crate::db::follows(&ours, crate::db::Follow::Competition, "bundesliga").unwrap());
        crate::db::set_followed(&ours, crate::db::Follow::Competition, "BUNDESLIGA", false)
            .unwrap();
        assert_eq!(crate::db::followed(&ours).unwrap().len(), 2);
        // A file's names are stored trimmed, as the app stores them (else it couldn't unfollow them), and an empty
        // one is no follow.
        let follow = |db: &Connection, kind: i64, name: &str, at: i64| {
            db.execute(
                "INSERT INTO followed VALUES (?1, ?2, ?3, ?4)",
                params![kind, crate::db::fold(name.trim()), name, at],
            )
            .unwrap();
        };
        let theirs = db();
        follow(&theirs, 2, " Darts ", 10);
        follow(&theirs, 2, "  ", 10);
        import(&mut ours, &export(&theirs).unwrap()).unwrap();
        let now = crate::db::followed(&ours).unwrap();
        assert!(now.contains(&(crate::db::Follow::Word, "Darts".to_string())));
        assert_eq!(now.len(), 3);
        // Spellings across devices: their "darts" is the follow this side has as "Darts" (no second one, this
        // side's spelling) but brings its newer time, so a removal between the two times doesn't take it.
        let theirs = db();
        follow(&theirs, 2, "darts", 50);
        import(&mut ours, &export(&theirs).unwrap()).unwrap();
        let removal = |table: &str, k1: &str, k2: &str, at: i64| {
            let theirs = db();
            theirs
                .execute(
                    "INSERT INTO removed VALUES (?1, ?2, ?3, ?4)",
                    params![table, k1, k2, at],
                )
                .unwrap();
            export(&theirs).unwrap()
        };
        import(&mut ours, &removal("followed", "2", "darts", 30)).unwrap();
        assert!(
            crate::db::followed(&ours)
                .unwrap()
                .contains(&(crate::db::Follow::Word, "Darts".to_string()))
        );
        // A later removal of any spelling removes it, and holds back an older follow of another spelling.
        import(&mut ours, &removal("followed", "2", " DARTS ", 60)).unwrap();
        assert_eq!(crate::db::followed(&ours).unwrap().len(), 2);
        let theirs = db();
        follow(&theirs, 2, "DARTS", 55);
        import(&mut ours, &export(&theirs).unwrap()).unwrap();
        assert_eq!(crate::db::followed(&ours).unwrap().len(), 2);
        // Following again in another spelling clears the removal, so it can't take the new follow elsewhere.
        crate::db::set_followed(&ours, crate::db::Follow::Word, "Darts", true).unwrap();
        crate::db::set_followed(&ours, crate::db::Follow::Word, "dårts", false).unwrap();
        crate::db::set_followed(&ours, crate::db::Follow::Word, "DARTS", true).unwrap();
        let kept: i64 = ours
            .query_row(
                "SELECT count(*) FROM removed WHERE tbl = 'followed' AND k2 = 'darts'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(kept, 0);
        // A kind a newer version added travels and goes like the others.
        let theirs = db();
        follow(&theirs, 3, "F1", 10);
        import(&mut ours, &export(&theirs).unwrap()).unwrap();
        import(&mut ours, &removal("followed", "3", "f1", 20)).unwrap();
        assert!(!export(&ours).unwrap().contains("F1"));
    }

    /// Search history stays at the newest 20 per section, as the app keeps it, however many a file brings.
    #[test]
    fn imported_search_history_keeps_the_newest_20_per_section() {
        let theirs = db();
        for i in 0..25 {
            theirs
                .execute(
                    "INSERT INTO search_history VALUES ('live', ?1, ?2)",
                    params![format!("q{i}"), 100 + i],
                )
                .unwrap();
        }
        theirs
            .execute("INSERT INTO search_history VALUES ('movie', 'old', 1)", [])
            .unwrap();
        let mut ours = db();
        import(&mut ours, &export(&theirs).unwrap()).unwrap();
        let count = |section: &str| -> i64 {
            ours.query_row(
                "SELECT count(*) FROM search_history WHERE section = ?1",
                [section],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!((count("live"), count("movie")), (20, 1));
        let oldest: String = ours
            .query_row("SELECT query FROM search_history WHERE section = 'live' ORDER BY updated_at LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(oldest, "q5", "q0..q4 were the oldest");
    }

    /// Foreign or future files are refused before anything is written.
    #[test]
    fn refuses_foreign_and_newer_files() {
        let mut c = db();
        for (json, want) in [
            ("not json", "not a gerdTV user data file"),
            (
                r#"{"format":"other","version":1}"#,
                "not a gerdTV user data file",
            ),
            (
                r#"{"format":"gerdtv-user-data","version":2}"#,
                "made by a newer gerdTV (format 2)",
            ),
        ] {
            let err = import(&mut c, json).unwrap_err().to_string();
            assert!(err.starts_with(want), "{json}: {err}");
        }
    }
}
