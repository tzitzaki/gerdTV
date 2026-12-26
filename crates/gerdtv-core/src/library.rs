//! Profiles and the per-profile library the app talks to (through gerdtv-api).
//!
//! - A profile's non-secret settings live in `<app-support>/profiles.json`; its catalogue in
//!   `<app-support>/profiles/<id>.db`. Secrets (Xtream Codes username/password, an M3U URL with credentials) never
//!   touch disk here: the app keeps them in the platform's secure storage and hands them to `Library::open`.
//! - `Library::sync` downloads without holding the database (the UI keeps browsing the cache), then writes in one
//!   short transaction. Opening a library is instant: it reads the cached catalogue (cache-first start).
//!
//! Debug hints: a profile that "has no channels" after a sync: check `last_sync` in the returned stats and the
//! log for "list came back empty"; a profile missing from the list: profiles.json is rewritten atomically
//! (write to .tmp, rename), so a crash mid-save leaves the previous file.

use crate::db::{self, Hit, ImportStats, Kind, Sort, UserList};
use crate::epg;
use crate::groups;
use crate::segments::{self, Segments, SegmentsClient};
use crate::tmdb;
use crate::xtream::{self, Account, XcError, Xtream};
use rusqlite::{OptionalExtension, params, types::Null};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SourceKind {
    /// Xtream Codes: `server` is the panel URL; the secrets are [username, password].
    Xtream,
    /// M3U by URL: the secrets are [playlist URL] (it usually carries the credentials).
    M3uUrl,
    /// M3U from a local file: `server` is the file path; no secrets.
    M3uFile,
    /// No provider yet (setup skipped): Settings works, sync has nothing to fetch; Settings → Streaming adds one.
    None,
}

/// One recording as the list shows it; `state`: scheduled, recording, done, refused, failed or skipped.
#[derive(Debug, Clone, PartialEq)]
pub struct RecordingRow {
    pub id: i64,
    pub item_key: String,
    pub title: String,
    pub start: i64,
    pub stop: i64,
    pub state: String,
    /// Where it was written: a path, or (Android) the document's content URI.
    pub file: String,
    /// Why it ended early, if it did.
    pub message: String,
    pub bytes: u64,
}

/// One download as the list shows it and as the app adds it. `state`: queued, running, paused (by the user), done,
/// refused or failed.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct DownloadRow {
    pub key: String,
    /// An episode (else a movie or a catch-up programme).
    pub episode_of: Option<EpisodeOf>,
    pub title: String,
    pub logo: String,
    pub plot: String,
    /// '' the provider; `until:<unix seconds>` a catch-up programme's end; else another device's address.
    pub source: String,
    pub state: String,
    /// Its file: a name in the app's own folder, or a path (desktop).
    pub file: String,
    pub message: String,
    pub bytes: u64,
    /// 0 while unknown.
    pub size: u64,
    /// Waits for the line.
    pub waiting: bool,
    /// Added by the series' rule.
    pub auto: bool,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct EpisodeOf {
    pub series_key: String,
    pub series: String,
    pub season: u32,
    pub episode: u32,
}

/// How many unwatched episodes a series' rule keeps downloaded (owner decision).
pub const KEPT_EPISODES: usize = 3;

/// A profile's non-secret settings (one provider).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Profile {
    pub id: String,
    pub name: String,
    pub source: SourceKind,
    #[serde(default)]
    pub server: String,
    #[serde(default)]
    pub user_agent: String,
    /// M3U only: the provider's connection limit (Xtream Codes reports it itself).
    #[serde(default)]
    pub max_connections: Option<u32>,
    #[serde(default)]
    pub updated_at: i64,
    /// Which provider account this is ([account_key]; "" until it was opened with its login once): the same account on
    /// two devices is one profile (owner decision), whatever its id. A hash, so profiles.json holds no username.
    #[serde(default)]
    pub account: String,
    /// When it was removed (0: it wasn't). A removed profile stays in profiles.json as this mark only, so the removal
    /// travels with every sync (pairing.rs) instead of the next one bringing it back; [load_profiles] skips it.
    #[serde(default)]
    pub removed_at: i64,
}

#[derive(Debug, thiserror::Error)]
pub enum LibraryError {
    #[error(transparent)]
    Xtream(#[from] XcError),
    #[error("database error: {0}")]
    Db(#[from] rusqlite::Error),
    #[error("file error: {0}")]
    Io(#[from] std::io::Error),
    #[error("no profile {0}")]
    NoProfile(String),
    #[error(transparent)]
    Track(#[from] crate::tracking::TrackError),
    #[error(transparent)]
    Cast(#[from] crate::cast::CastError),
    #[error("this profile needs {0} secret(s)")]
    Secrets(usize),
    #[error(transparent)]
    Free(#[from] crate::free::FreeError),
    #[error(transparent)]
    Tmdb(#[from] tmdb::TmdbError),
    #[error(transparent)]
    Catalogue(#[from] crate::catalogue::CatError),
}

pub type Result<T> = std::result::Result<T, LibraryError>;

pub(crate) fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

// ---- profile store ----

/// A JSON file in `dir`, or its default when there is none yet (profiles.json, app.json).
fn load_json<V: serde::de::DeserializeOwned + Default>(dir: &Path, name: &str) -> Result<V> {
    match std::fs::read(dir.join(name)) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes).map_err(std::io::Error::other)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(V::default()),
        Err(e) => Err(e.into()),
    }
}

/// Changes the JSON file `name` in `dir`: `f` gets its contents. The read, the change and the write happen under an
/// exclusive lock on `<name>.lock` (flock, released when the file closes, also when the process dies): a sync (a Rust
/// thread) and the app (Dart's thread), or the host's CLI and its service (two processes), may change it at the same
/// moment, and without the lock one of the two changes was lost. Each opening of the file is its own lock, so threads
/// of one process wait for each other too. Debugging a hang here: something holds the lock (`fuser <name>.lock`).
fn edit_json<V, T>(dir: &Path, name: &str, f: impl FnOnce(&mut V) -> T) -> Result<T>
where
    V: Serialize + serde::de::DeserializeOwned + Default,
{
    std::fs::create_dir_all(dir)?;
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("{name}.lock")))?;
    lock.lock()?;
    let mut all = load_json(dir, name)?;
    let out = f(&mut all);
    // A name of its own per write: another process (the host's CLI beside its service) never writes into this one.
    let tmp = dir.join(format!("{name}.tmp-{}", std::process::id()));
    std::fs::write(
        &tmp,
        serde_json::to_vec_pretty(&all).map_err(std::io::Error::other)?,
    )?;
    std::fs::rename(tmp, dir.join(name))?; // atomic on the same filesystem
    Ok(out)
}

/// Every entry, the removal marks included.
fn load_all(dir: &Path) -> Result<Vec<Profile>> {
    load_json(dir, "profiles.json")
}

/// The profiles (removed ones are left out).
pub fn load_profiles(dir: &Path) -> Result<Vec<Profile>> {
    Ok(load_all(dir)?
        .into_iter()
        .filter(|p| p.removed_at == 0)
        .collect())
}

/// The removal marks: profiles removed here or on a device this one synced with.
pub fn removed_profiles(dir: &Path) -> Result<Vec<Profile>> {
    Ok(load_all(dir)?
        .into_iter()
        .filter(|p| p.removed_at != 0)
        .collect())
}

/// Changes profiles.json: `f` gets every entry, removal marks included (under its lock, [edit_json]).
fn edit_profiles<T>(dir: &Path, f: impl FnOnce(&mut Vec<Profile>) -> T) -> Result<T> {
    edit_json(dir, "profiles.json", f)
}

/// Adds or replaces `p` by id (a removal mark of that id too).
fn upsert(all: &mut Vec<Profile>, p: &Profile) {
    match all.iter_mut().find(|x| x.id == p.id) {
        Some(x) => *x = p.clone(),
        None => all.push(p.clone()),
    }
}

/// Which provider account a profile with this login is (owner decision: the same provider is one account on every
/// device): Xtream Codes by its normalised server and username, an M3U by its normalised URL; "" for an M3U file
/// (a path on one device) and no provider. Hashed: it is stored in profiles.json beside the server.
/// Debugging: two profiles of one provider that don't merge differ here; compare `account` in profiles.json.
pub fn account_key(p: &Profile, login: &[String]) -> String {
    let first = login.first().map(|s| s.trim()).filter(|s| !s.is_empty());
    let key = match (p.source, first) {
        (SourceKind::Xtream, Some(user)) => format!("xtream\n{}\n{user}", normal_url(&p.server)),
        (SourceKind::M3uUrl, Some(url)) => format!("m3u\n{}", normal_url(url)),
        _ => return String::new(),
    };
    use sha2::Digest;
    crate::pairing::hex(&sha2::Sha256::digest(key.as_bytes())[..16])
}

/// One spelling per address: scheme and host lower case, no default port, no trailing slash ("HTTP://Panel.example:80/"
/// and "http://panel.example" are one server). The path and query stay as they are (an M3U URL's login is in them).
fn normal_url(u: &str) -> String {
    let Ok(url) = reqwest::Url::parse(u.trim()) else {
        return u.trim().trim_end_matches('/').to_ascii_lowercase();
    };
    let port = url.port().map(|p| format!(":{p}")).unwrap_or_default();
    let query = url.query().map(|q| format!("?{q}")).unwrap_or_default();
    format!(
        "{}://{}{port}{}{query}",
        url.scheme(),
        url.host_str().unwrap_or(""),
        url.path().trim_end_matches('/')
    )
}

// ---- app settings ----
// App-wide (not per-profile) settings, e.g. `app_logo`: a flat string map in `<app-support>/app.json`, changed under
// a lock like profiles.json ([edit_json]). They exist before any profile does (the logo shows on the setup screen).
// Some travel with a sync (owner decision: everything syncs but the device's own): [SYNCED_APP_SETTINGS], each with
// its own change time (`settings_at.<key>`, like the services' `service_at.<id>.<service>`), so the newer value wins
// per setting ([merge_synced_app_settings]). Not one time for the whole set: a device that only opened a profile
// (writing `last_profile`) would then hand over its older look too, and wipe the theme, logo and relay everywhere.

/// The app settings that travel, by their app.json name (their owners: app/lib/services/session.dart for the look,
/// the logo, the banner, the last and the always-opened profile; platform/menu_bar.dart, services/casting.dart's
/// cast notice, services/devices.dart's typed relay; the test `synced_app_settings_have_their_dart_owner` checks
/// each name is still spelled there). Everything else stays on its device: its id, the pairing list, the recordings
/// folder (a local path), the window sizes, the keys' and services' times. The list modes and the other per-profile
/// settings travel with the profile's user data instead (userdata.rs).
pub const SYNCED_APP_SETTINGS: &[&str] = &[
    "always_profile",
    "app_logo",
    "cast_noted",
    "last_profile",
    "menu_bar",
    "overlay_translucency",
    "relay_web",
    "theme_accent",
    "theme_black",
    "theme_mode",
    "theme_sections",
    "theme_tinted",
];

/// The newest change time of any of [SYNCED_APP_SETTINGS] here (unix seconds). Not used to merge: the app's
/// auto-sync fingerprints it (devices.dart `settingSettingsUpdatedAt`), so a changed look is sent soon.
const SETTINGS_UPDATED_AT: &str = "settings_updated_at";

/// The app.json key holding a synced setting's change time (missing = never: set before settings had times; such a
/// value only fills a gap on the other side and loses to any timed one).
fn setting_at_key(key: &str) -> String {
    format!("settings_at.{key}")
}

/// An app-wide setting, or None when never set.
pub fn app_setting(dir: &Path, key: &str) -> Result<Option<String>> {
    Ok(load_json::<BTreeMap<String, String>>(dir, "app.json")?.remove(key))
}

/// Stores an app-wide setting; one that travels and changed gets the time, so it wins at the next sync.
pub fn set_app_setting(dir: &Path, key: &str, value: &str) -> Result<()> {
    edit_json(dir, "app.json", |all: &mut BTreeMap<String, String>| {
        let old = all.insert(key.to_string(), value.to_string());
        if SYNCED_APP_SETTINGS.contains(&key) && old.as_deref() != Some(value) {
            let t = now().to_string();
            all.insert(setting_at_key(key), t.clone());
            all.insert(SETTINGS_UPDATED_AT.into(), t);
        }
    })
}

/// The app settings that travel ([SYNCED_APP_SETTINGS]) as set here, and the change time of each that has one.
pub fn synced_app_settings(
    dir: &Path,
) -> Result<(BTreeMap<String, String>, BTreeMap<String, i64>)> {
    let all: BTreeMap<String, String> = load_json(dir, "app.json")?;
    let mut set = BTreeMap::new();
    let mut at = BTreeMap::new();
    for key in SYNCED_APP_SETTINGS {
        if let Some(v) = all.get(*key) {
            set.insert(key.to_string(), v.clone());
        }
        if let Some(t) = all.get(&setting_at_key(key)).and_then(|t| t.parse().ok()) {
            at.insert(key.to_string(), t);
        }
    }
    Ok((set, at))
}

/// Merges the other side's synced app settings into app.json (pairing.rs apply): per setting, theirs is taken when
/// this side has none, or theirs changed later; at the same (known) time the larger value wins, so both sides of one
/// exchange end alike. This device's own settings and anything else that came stay as they are. The read, the merge
/// and the write happen under app.json's one lock ([edit_json]): a setting the app changes meanwhile (Dart's thread)
/// can't be overwritten with an older one. True when something changed here.
pub fn merge_synced_app_settings(
    dir: &Path,
    theirs: &BTreeMap<String, String>,
    their_at: &BTreeMap<String, i64>,
) -> Result<bool> {
    edit_json(dir, "app.json", |all: &mut BTreeMap<String, String>| {
        let mut changed = false;
        for (k, v) in theirs {
            if !SYNCED_APP_SETTINGS.contains(&k.as_str()) {
                continue;
            }
            let t = their_at.get(k).copied().unwrap_or(0);
            let at_key = setting_at_key(k);
            let mine = all.get(k);
            let m: i64 = all.get(&at_key).and_then(|t| t.parse().ok()).unwrap_or(0);
            let take = match mine {
                None => true,
                Some(mine) => t > m || (t == m && t > 0 && v > mine),
            };
            if !take || (mine == Some(v) && t == m) {
                continue;
            }
            all.insert(k.clone(), v.clone());
            if t > 0 {
                all.insert(at_key, t.to_string());
                let newest = all
                    .get(SETTINGS_UPDATED_AT)
                    .and_then(|t| t.parse().ok())
                    .unwrap_or(0);
                all.insert(SETTINGS_UPDATED_AT.into(), newest.max(t).to_string());
            }
            changed = true;
        }
        changed
    })
}

/// Adds or replaces a profile (by id); an empty id gets a new one. Returns the stored profile.
pub fn save_profile(dir: &Path, mut p: Profile) -> Result<Profile> {
    if p.id.is_empty() {
        p.id = format!(
            "p{:x}",
            db::fnv1a(&format!("{}{}{}", p.name, p.server, now())) & 0xffff_ffff
        );
    }
    // Sent as an HTTP header: printable ASCII only, or the clients could not be built from it.
    p.user_agent.retain(|c| (' '..='~').contains(&c));
    p.user_agent = p.user_agent.trim().to_string();
    p.updated_at = now();
    p.removed_at = 0;
    edit_profiles(dir, |all| {
        // The app doesn't know the account (it needs the login, which Library::open sees): keep the one stored.
        if p.account.is_empty() {
            let old = all.iter().find(|x| x.id == p.id);
            p.account = old.map(|x| x.account.clone()).unwrap_or_default();
        }
        upsert(all, &p);
    })?;
    Ok(p)
}

/// Adds or replaces a profile exactly as given, `updated_at` included: a profile from another device (pairing.rs)
/// keeps its time, so the next sync between the two compares the real edit times and doesn't bounce back and forth.
pub fn put_profile(dir: &Path, p: &Profile) -> Result<()> {
    edit_profiles(dir, |all| upsert(all, p))
}

/// Removes a profile, its database and the database's backups (inside the app's own folder; the app confirms first).
/// A profile with a provider leaves its removal mark (now), so the removal travels; see [remove_profile_at].
pub fn delete_profile(dir: &Path, id: &str) -> Result<()> {
    remove_profile_at(dir, id, now())
}

/// [delete_profile] with the removal's time: a removal that came from another device keeps that device's time.
pub fn remove_profile_at(dir: &Path, id: &str, at: i64) -> Result<()> {
    edit_profiles(dir, |all| {
        for p in all.iter_mut().filter(|p| p.id == id) {
            p.removed_at = at.max(p.removed_at);
        }
        // Nobody else has a profile without provider (it never travels): no mark needed.
        all.retain(|p| !(p.id == id && p.source == SourceKind::None));
    })?;
    remove_db_files(dir, id);
    Ok(())
}

/// Removes a profile that never reached another device (its first sync failed, so it never synced: the app's add
/// form), its database and backups, without a removal mark. A mark would carry the account to every device and remove
/// its copies there (the same login under a typo'd password still has the same account key), data and all.
pub fn discard_profile(dir: &Path, id: &str) -> Result<()> {
    edit_profiles(dir, |all| all.retain(|p| p.id != id))?;
    remove_db_files(dir, id);
    Ok(())
}

/// Keeps a removal mark that came from another device (and has nothing here to remove), so it travels on.
pub fn note_removed(dir: &Path, mark: &Profile) -> Result<()> {
    edit_profiles(dir, |all| match all.iter_mut().find(|x| x.id == mark.id) {
        Some(x) if x.removed_at != 0 => x.removed_at = x.removed_at.max(mark.removed_at),
        Some(_) => {} // a live profile here: the caller compares times and removes it when the mark is newer
        None => all.push(mark.clone()),
    })
}

/// Stores a profile's account once its login is known (opening it, a sync), without touching `updated_at`.
fn set_account(dir: &Path, id: &str, account: &str) -> Result<()> {
    edit_profiles(dir, |all| {
        for p in all.iter_mut().filter(|p| p.id == id) {
            p.account = account.to_string();
        }
    })
}

fn remove_db_files(dir: &Path, id: &str) {
    for suffix in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(db_path(dir, id).with_extension(format!("db{suffix}")));
    }
    for backup in db::backups(&db_path(dir, id)) {
        let _ = std::fs::remove_file(backup);
    }
    for (_, copy) in db::fold_copies(&db_path(dir, id)) {
        let _ = std::fs::remove_file(copy);
    }
}

/// Folds profile `from` into `into`, the same account under two ids (a sync, pairing.rs; or [fold_duplicates]): the
/// user data of `from` moves into `into`'s database, then `from` goes without a removal mark (that would remove the
/// account itself on the other devices). When `into` has no database yet, `from`'s is copied whole (catalogue, guide
/// and user data: nothing to fetch again); else only its user data is merged in, and `from`'s database is first copied
/// to `profiles/<into>.db.fold-<from>-<time>` (data safety; kept 30 days, db.rs fold_copies). Not a `.bak-` backup:
/// `into` may migrate as it opens here (its first start after an update), and only its newest backup is kept, so the
/// migration's copy would replace `from`'s. `into` opens (and so migrates) before the copy is written, and the copy's
/// name holds `from`, so two folds within a second don't collide. Nothing else of `from` stays: its own backups go too,
/// since `from` never opens again to prune them. `into`'s entry in profiles.json is the caller's to write first.
pub fn fold_profile(dir: &Path, from: &str, into: &str) -> Result<()> {
    let (src_path, dst_path) = (db_path(dir, from), db_path(dir, into));
    if src_path.exists() {
        let src = db::open(&src_path)?;
        if dst_path.exists() {
            let mut dst = db::open(&dst_path)?; // migrates first, so its own backup is written before the copy
            let copy = dst_path.with_extension(format!("db.fold-{from}-{}", now()));
            src.execute("VACUUM INTO ?1", [copy.to_string_lossy()])?;
            crate::userdata::import(&mut dst, &crate::userdata::export(&src)?)
                .map_err(std::io::Error::other)?;
        } else {
            // VACUUM INTO writes a consistent copy, the WAL included, while the app may still have `from` open.
            src.execute("VACUUM INTO ?1", [dst_path.to_string_lossy()])?;
        }
    }
    discard_profile(dir, from)
}

/// Self-heal at start: profiles of one account under several ids (made before accounts were matched, or two set up on
/// one device) become one. `logins` are the app's stored logins by profile id (they give the account of a profile
/// never opened since). The smallest id survives, as in a sync (pairing.rs `apply`), with the newest settings; the
/// others are folded into it ([fold_profile]). Returns (from, into, newest) per folded profile, for the app to move
/// its secrets: `newest` when `from` gave the settings, so its login goes with them (one account, but the password
/// may have been changed on that copy only; the old one would be refused). Debugging: nothing folds while `account`
/// stays "" (no login stored for that profile). A fold that fails is logged and left for the next start, and the
/// others still go ahead and are returned: the app must move the secrets of every fold that happened.
pub fn fold_duplicates(
    dir: &Path,
    logins: &std::collections::BTreeMap<String, Vec<String>>,
) -> Result<Vec<(String, String, bool)>> {
    let mut profiles = load_profiles(dir)?;
    for p in profiles.iter_mut() {
        let account = logins.get(&p.id).map(|l| account_key(p, l));
        if let Some(a) = account.filter(|a| !a.is_empty() && *a != p.account) {
            set_account(dir, &p.id, &a)?;
            p.account = a;
        }
    }
    let mut folded = Vec::new();
    let mut accounts: Vec<String> = profiles
        .iter()
        .map(|p| p.account.clone())
        .filter(|a| !a.is_empty())
        .collect();
    accounts.sort();
    accounts.dedup();
    for account in accounts {
        let mut same: Vec<&Profile> = profiles.iter().filter(|p| p.account == account).collect();
        if same.len() < 2 {
            continue;
        }
        same.sort_by(|x, y| x.id.cmp(&y.id));
        let into = same[0].id.clone();
        // The newest settings; on a tie `into`'s own (max_by_key takes the last maximum, so search from the end).
        let newest = (*same.iter().rev().max_by_key(|p| p.updated_at).unwrap()).clone();
        let mut kept = newest.clone();
        kept.id = into.clone();
        put_profile(dir, &kept)?;
        for p in &same[1..] {
            match fold_profile(dir, &p.id, &into) {
                Ok(()) => folded.push((p.id.clone(), into.clone(), p.id == newest.id)),
                Err(e) => tracing::warn!("profile {} not folded into {into}: {e}", p.id),
            }
        }
    }
    Ok(folded)
}

/// Tests a login before it replaces a profile's working one (Settings → Streaming → Edit): Xtream Codes asks for the
/// account info (a refused or expired login fails), an M3U URL must answer with a playlist (only its first bytes are
/// read, so a big list costs nothing here; the sync after saving downloads it). Nothing is stored.
pub async fn check_login(p: &Profile, secrets: &[String]) -> Result<()> {
    let need = match p.source {
        SourceKind::Xtream => 2,
        SourceKind::M3uUrl => 1,
        SourceKind::M3uFile | SourceKind::None => 0,
    };
    if secrets.len() < need {
        return Err(LibraryError::Secrets(need));
    }
    match p.source {
        SourceKind::Xtream => {
            let ua = Some(p.user_agent.as_str());
            Xtream::new(&p.server, &secrets[0], &secrets[1], ua)
                .account()
                .await?;
        }
        SourceKind::M3uUrl => {
            let net = |e: reqwest::Error| XcError::Network(crate::net::error_text(e));
            let ua = if p.user_agent.is_empty() {
                "gerdTV"
            } else {
                &p.user_agent
            };
            let client = crate::net::client_builder()
                .user_agent(ua)
                .connect_timeout(CONNECT_TIMEOUT)
                .read_timeout(READ_TIMEOUT)
                .build()
                .map_err(net)?;
            let mut res = client.get(&secrets[0]).send().await.map_err(net)?;
            if !res.status().is_success() {
                return Err(XcError::Http(res.status().as_u16()).into());
            }
            // The first chunk is enough: every M3U starts with "#EXTM3U" (after an optional UTF-8 BOM).
            let head = res.chunk().await.map_err(net)?.unwrap_or_default();
            let head = head.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&head);
            if !head.trim_ascii_start().starts_with(b"#EXTM3U") {
                return Err(XcError::Parse("playlist").into());
            }
        }
        SourceKind::M3uFile => {
            std::fs::metadata(&p.server)?;
        }
        SourceKind::None => {}
    }
    Ok(())
}

fn db_path(dir: &Path, id: &str) -> PathBuf {
    dir.join("profiles").join(format!("{id}.db"))
}

// ---- the library ----

#[derive(Debug, Clone, PartialEq)]
pub struct Category {
    pub id: String,
    pub name: String,
    pub count: usize,
}

#[derive(Debug, Clone, Default)]
pub struct SyncResult {
    pub stats: ImportStats,
    /// Xtream Codes only.
    pub account: Option<Account>,
}

/// One page of hits plus per-kind totals and matching groups (both only on the first page).
pub type SearchResult = (Vec<Hit>, Vec<(Kind, usize)>, Vec<db::GroupHit>);

/// Groups shown above a section's search results: enough for "DE | DAZN", "UK | DAZN" …, few enough not to push the
/// channels out of view.
pub const GROUP_HITS: usize = 5;

/// One open profile: its database and, for Xtream Codes, its client.
pub struct Library {
    profile: Profile,
    pub(crate) conn: db::Db,
    /// Running recordings by id (recorder.rs); each holds a provider connection.
    recording: Mutex<std::collections::HashMap<i64, crate::recorder::Recording>>,
    /// The running download and its item: one at a time, for the account's sake.
    download: Mutex<Option<(String, Arc<crate::downloads::Download>)>>,
    /// The one that finished last: its address goes on for a player that began while it ran.
    played: Mutex<Option<(String, Arc<crate::downloads::Download>)>>,
    /// Starting, pausing and deleting downloads take turns, so there is never a second provider connection.
    download_turn: tokio::sync::Mutex<()>,
    secrets: Vec<String>,
    xc: Option<Xtream>,
    /// The languages the user speaks (lang.rs; the app sets them on open): titles in others sink in ranked rows.
    preferred: Mutex<Vec<String>>,
    /// The last episodes (`show_last`) whose series [Library::fetch_shows] asked for already.
    shows_asked: Mutex<std::collections::HashSet<String>>,
}

impl Library {
    pub fn open(dir: &Path, profile_id: &str, secrets: Vec<String>) -> Result<Library> {
        let profile = load_profiles(dir)?
            .into_iter()
            .find(|p| p.id == profile_id)
            .ok_or_else(|| LibraryError::NoProfile(profile_id.to_string()))?;
        let need = match profile.source {
            SourceKind::Xtream => 2,
            SourceKind::M3uUrl => 1,
            SourceKind::M3uFile | SourceKind::None => 0,
        };
        if secrets.len() < need {
            return Err(LibraryError::Secrets(need));
        }
        // The account is known from the login, which only reaches the core here (and in a sync).
        let account = account_key(&profile, &secrets);
        if !account.is_empty() && account != profile.account {
            set_account(dir, profile_id, &account)?;
        }
        let path = db_path(dir, profile_id);
        std::fs::create_dir_all(path.parent().unwrap())?;
        let conn = db::open(&path)?;
        db::settle_finished(&conn)?;
        let ua = Some(profile.user_agent.as_str());
        let xc = (profile.source == SourceKind::Xtream)
            .then(|| Xtream::new(&profile.server, &secrets[0], &secrets[1], ua));
        let lib = Library {
            profile,
            conn: db::Db::new(conn)?,
            recording: Mutex::default(),
            download: Mutex::default(),
            played: Mutex::default(),
            download_turn: Default::default(),
            shows_asked: Mutex::default(),
            secrets,
            xc,
            preferred: Mutex::default(),
        };
        // From now on the diagnostics log hides this profile's login: the same values stored URLs template (an M3U
        // URL's own username and password too, not only the URL as a whole).
        let refs: Vec<String> = lib.secret_refs().into_iter().map(str::to_owned).collect();
        crate::diag::set_secrets(&refs);
        Ok(lib)
    }

    pub fn profile(&self) -> &Profile {
        &self.profile
    }

    /// The languages the user speaks (ISO 639-1, "de", "en"): the device's plus English, from the app.
    pub fn set_preferred_languages(&self, languages: Vec<String>) {
        tracing::info!("preferred languages: {languages:?}");
        *self.preferred.lock().unwrap() = languages;
    }

    /// What counts as foreign now (lang::Foreign), from the preferred languages and the movie and series groups.
    /// Built per query: a few dozen groups, and a sync or a language change needs no invalidation.
    fn foreign(&self, conn: &rusqlite::Connection) -> rusqlite::Result<crate::lang::Foreign> {
        let prefer = self.preferred.lock().unwrap().clone();
        if prefer.is_empty() {
            return Ok(crate::lang::Foreign::default());
        }
        let mut st =
            conn.prepare_cached("SELECT kind, id, name FROM categories WHERE kind IN (1, 3)")?;
        let groups: Vec<(i64, String, String)> = st
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect::<rusqlite::Result<_>>()?;
        Ok(crate::lang::Foreign::new(&prefer, &groups))
    }

    /// The ORDER BY term that sinks foreign titles for the sorts that rank (newest, rating, year); "" for the others
    /// (A–Z, provider order and number keep their order).
    fn sink_sql(&self, conn: &rusqlite::Connection, sort: Sort) -> rusqlite::Result<String> {
        Ok(match sort {
            Sort::Added | Sort::Rating | Sort::YearDesc | Sort::YearAsc => {
                self.foreign(conn)?.order_sql("")
            }
            _ => String::new(),
        })
    }

    fn secret_refs(&self) -> Vec<&str> {
        // For M3U-by-URL, template the URL's own credentials: the username/password query values.
        let mut v: Vec<&str> = self.secrets.iter().map(String::as_str).collect();
        if self.profile.source == SourceKind::M3uUrl {
            for (k, val) in self.secrets[0]
                .split('?')
                .nth(1)
                .unwrap_or("")
                .split('&')
                .filter_map(|kv| kv.split_once('='))
            {
                if k == "username" || k == "password" {
                    v.push(val);
                }
            }
            v.remove(0); // the whole URL itself never appears inside stream URLs
        }
        v
    }

    /// Downloads `url` to a temp file (streamed), so a big playlist or guide never sits in memory and the current data
    /// stays usable until the download is complete. The caller removes the file.
    async fn download(&self, url: &str, name: &str) -> Result<PathBuf> {
        match self.download_if_changed(url, name, "", "").await? {
            Some(d) => Ok(d.file),
            // Only a conditional request may be answered with 304.
            None => Err(XcError::Http(304).into()),
        }
    }

    /// [download], asking only for a file that changed since the answer with this ETag and date (both empty: any);
    /// None: unchanged.
    async fn download_if_changed(
        &self,
        url: &str,
        name: &str,
        etag: &str,
        modified: &str,
    ) -> Result<Option<Download>> {
        let net = |e: reqwest::Error| XcError::Network(crate::net::error_text(e));
        let ua = if self.profile.user_agent.is_empty() {
            "gerdTV"
        } else {
            &self.profile.user_agent
        };
        let client = crate::net::client_builder()
            .user_agent(ua)
            // A server that hangs must not hold the guide refresh (or sync) forever; no total limit: big files are fine.
            .connect_timeout(CONNECT_TIMEOUT)
            .read_timeout(READ_TIMEOUT)
            .build()
            .map_err(net)?;
        let mut req = client.get(url);
        if !etag.is_empty() {
            req = req.header("If-None-Match", etag);
        }
        if !modified.is_empty() {
            req = req.header("If-Modified-Since", modified);
        }
        let mut res = req.send().await.map_err(net)?;
        if res.status().as_u16() == 304 {
            return Ok(None);
        }
        let header = |n: &str| {
            let v = res.headers().get(n).and_then(|v| v.to_str().ok());
            v.unwrap_or("").to_string()
        };
        let (etag, modified) = (header("etag"), header("last-modified"));
        if !res.status().is_success() {
            return Err(XcError::Http(res.status().as_u16()).into());
        }
        // Next to the profile database, never the system temp folder: on Android Rust picks /data/local/tmp, which an app
        // may not write ("Permission denied (os error 13)"). The app's data folder is always writable.
        let db = self.conn.lock().path().unwrap_or_default().to_string();
        let tmp = Path::new(&db)
            .with_file_name("downloads")
            .join(format!("{}-{name}", self.profile.id));
        std::fs::create_dir_all(tmp.parent().unwrap())?;
        use std::io::Write;
        let mut f = std::io::BufWriter::new(std::fs::File::create(&tmp)?);
        let mut size = 0;
        while let Some(chunk) = res.chunk().await.map_err(net)? {
            size += chunk.len() as u64;
            if size > MAX_DOWNLOAD {
                drop(f);
                let _ = std::fs::remove_file(&tmp);
                return Err(std::io::Error::other("the file is too big").into());
            }
            f.write_all(&chunk)?;
        }
        f.flush()?;
        Ok(Some(Download {
            file: tmp,
            etag,
            modified,
        }))
    }

    /// Downloads and writes the catalogue (the database locked only for each of db::Sync's write steps), then
    /// re-matches the channels to the guide, since items may have changed.
    pub async fn sync(&self) -> Result<SyncResult> {
        let r = self.sync_catalogue().await?;
        // Free TV joins every provider's catalogue (a profile without provider shows no TV section, so not there):
        // the public channels here, Pluto's list by [sync_pluto] (network; the app calls it after this).
        if self.profile.source != SourceKind::None {
            crate::free::write(&mut self.conn.lock(), None)?;
        }
        // Groups that are new since the last sync, of a country the user switched off, stay out too.
        self.hide_countries()?;
        // Before the episodes' requests: a version that went may have stood for the others.
        self.mark_versions()?;
        // The followed series' episodes again (Xtream Codes fetches them per series): "New episodes" sees what came.
        if self.xc.is_some() {
            self.fetch_episodes(self.followed_series(20)?).await;
        }
        epg::rebuild_matches(&mut self.conn.lock(), now())?;
        self.set_setting(SETTING_SYNCED_AT, &now().to_string())?;
        Ok(r)
    }

    /// Whether the catalogue is due for a sync (owner decision: 6 h): the last complete one is older, never happened,
    /// or lies in the future (the clock was set back).
    pub fn sync_due(&self) -> Result<bool> {
        let last: i64 = self
            .setting(SETTING_SYNCED_AT)?
            .and_then(|v| v.parse().ok())
            .unwrap_or(0);
        Ok(!(0..SYNC_EVERY_SECS).contains(&(now() - last)))
    }

    /// db::mark_versions in the user's languages.
    fn mark_versions(&self) -> rusqlite::Result<()> {
        let mut conn = self.conn.lock();
        let foreign = self.foreign(&conn)?.order_sql("i.");
        db::mark_versions(&mut conn, &foreign)
    }

    /// Fetches the episodes of series watched on another device (their user data came with a sync, their episodes
    /// didn't), so they show in Continue watching here. Nothing to fetch costs no request.
    pub async fn fetch_shows(&self) -> Result<()> {
        if self.xc.is_none() {
            return Ok(());
        }
        let missing: Vec<(String, String)> = self
            .conn
            .read()
            .prepare_cached(
                "SELECT l.series, l.key FROM show_last l JOIN items s ON s.key = l.series
                 WHERE NOT EXISTS (SELECT 1 FROM items e WHERE e.key = l.key) ORDER BY l.updated_at DESC",
            )?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        // An answered episode once per run: one the provider no longer has would be asked for at every device sync.
        let missing: Vec<_> = {
            let asked = self.shows_asked.lock().unwrap();
            let new = missing.into_iter().filter(|(_, key)| !asked.contains(key));
            new.take(20).collect()
        };
        for (series, key) in missing {
            match self.episodes(&series).await {
                Ok(_) => _ = self.shows_asked.lock().unwrap().insert(key),
                Err(e) => tracing::warn!("episodes of {series}: {e}"),
            }
        }
        Ok(())
    }

    async fn fetch_episodes(&self, series: Vec<String>) {
        for s in series {
            if let Err(e) = self.episodes(&s).await {
                tracing::warn!("episodes of {s}: {e}");
            }
        }
    }

    async fn sync_catalogue(&self) -> Result<SyncResult> {
        match self.profile.source {
            SourceKind::Xtream => {
                let (account, stats) = xtream::sync(&self.conn, self.xc.as_ref().unwrap()).await?;
                // Catch-up URLs name the start in the server's local time.
                self.set_setting(SETTING_XC_OFFSET, &account.time_offset.to_string())?;
                let expires = account.expires.map(|e| e.to_string());
                self.set_setting(SETTING_ACCOUNT_EXPIRES, &expires.unwrap_or_default())?;
                self.set_setting(SETTING_ACCOUNT_LIMIT, &account.max_connections.to_string())?;
                Ok(SyncResult {
                    stats,
                    account: Some(account),
                })
            }
            SourceKind::M3uUrl => {
                // Download first (the old catalogue stays usable meanwhile), then parse.
                let tmp = self
                    .download(&self.secrets[0].clone(), "playlist.m3u")
                    .await?;
                let r = std::io::BufReader::new(std::fs::File::open(&tmp)?);
                let stats = db::import_m3u(&self.conn, r, &self.secret_refs());
                let _ = std::fs::remove_file(&tmp);
                let stats = stats?;
                // Remember the playlist's own guide URL (credentials templated out) for the guide refresh.
                if let Some(u) = &stats.tvg_url {
                    self.set_setting(
                        SETTING_M3U_TVG,
                        &db::template_secrets(u, &self.secret_refs()),
                    )?;
                }
                Ok(SyncResult {
                    stats,
                    account: None,
                })
            }
            SourceKind::M3uFile => {
                let r = std::io::BufReader::new(std::fs::File::open(&self.profile.server)?);
                Ok(SyncResult {
                    stats: db::import_m3u(&self.conn, r, &[])?,
                    account: None,
                })
            }
            // Nothing to fetch; the app doesn't ask either (Session.sync), this only keeps a stray call harmless.
            SourceKind::None => Ok(SyncResult::default()),
        }
    }

    /// The user's own groups in their order, then the categories of a kind in `sort` order (provider order or by
    /// name), with their item counts (of the provider's, empty ones and the ones the user hid left out).
    pub fn categories(&self, kind: Kind, sort: Sort) -> Result<Vec<Category>> {
        let own = groups::list(&self.conn.read(), kind)?;
        let mut provider: Vec<Category> = self
            .all_categories(kind, sort)?
            .into_iter()
            .filter(|(_, h)| !h)
            .map(|(c, _)| c)
            .collect();
        // Groups named after a language the user doesn't speak go last (stable: their order otherwise stays), in the
        // provider's order only: sorted by name, or put in order by the user, the groups stay as they are.
        let conn = self.conn.read();
        let ordered: bool = conn.query_row(
            "SELECT EXISTS (SELECT 1 FROM group_prefs WHERE kind = ?1 AND position IS NOT NULL)",
            [kind as i64],
            |r| r.get(0),
        )?;
        if sort == Sort::Provider && !ordered {
            let foreign = self.foreign(&conn)?;
            provider.sort_by_key(|c| foreign.group(kind as i64, &c.id));
        }
        drop(conn);
        Ok(own
            .into_iter()
            .map(|(id, name, count)| Category { id, name, count })
            .chain(provider)
            .collect())
    }

    pub fn create_group(&self, kind: Kind, name: &str) -> Result<String> {
        Ok(groups::create(&self.conn.lock(), kind, name)?)
    }

    pub fn delete_group(&self, category: &str) -> Result<()> {
        Ok(groups::delete(&self.conn.lock(), category)?)
    }

    pub fn rename_group(&self, kind: Kind, category: &str, name: &str) -> Result<()> {
        let conn = self.conn.lock();
        Ok(groups::rename_group(&conn, kind, category, name)?)
    }

    pub fn rename_item(&self, key: &str, name: &str) -> Result<()> {
        let mut conn = self.conn.lock();
        Ok(groups::rename_item(&mut conn, key, name)?)
    }

    pub fn set_group_order(&self, kind: Kind, ids: &[String]) -> Result<()> {
        let mut conn = self.conn.lock();
        Ok(groups::set_group_order(&mut conn, kind, ids)?)
    }

    pub fn set_group_member(&self, category: &str, key: &str, member: bool) -> Result<()> {
        let conn = self.conn.lock();
        Ok(groups::set_member(&conn, category, key, member)?)
    }

    pub fn set_item_order(&self, category: &str, keys: &[String]) -> Result<()> {
        let mut conn = self.conn.lock();
        Ok(groups::set_item_order(&mut conn, category, keys)?)
    }

    /// Every non-empty category of a kind with whether the user hid it (Settings → Hidden groups).
    pub fn all_categories(&self, kind: Kind, sort: Sort) -> Result<Vec<(Category, bool)>> {
        let conn = self.conn.read();
        let mut stmt = conn.prepare_cached(&format!(
            // Counted on the index items_by_category alone, no row is opened.
            "SELECT c.id, c.name, n.count,
                    EXISTS (SELECT 1 FROM hidden_groups h WHERE h.kind = c.kind AND h.category = c.id)
             FROM (SELECT category, count(*) AS count FROM items INDEXED BY items_by_category
                   WHERE kind = ?1 AND twin < 2 GROUP BY category) n
             CROSS JOIN categories c ON c.kind = ?1 AND c.id = n.category
             ORDER BY {}",
            sort.groups_sql()
        ))?;
        let rows = stmt.query_map([kind as i64], |r| {
            Ok((
                Category {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    count: r.get::<_, i64>(2)? as usize,
                },
                r.get(3)?,
            ))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn set_group_hidden(&self, kind: Kind, category: &str, hidden: bool) -> Result<()> {
        db::set_group_hidden(&self.conn.lock(), kind, category, hidden)?;
        // A movie's shown version may have been in that group.
        if kind == Kind::Movie {
            self.mark_versions()?;
        }
        Ok(())
    }

    /// The countries the provider's groups name ("VOD AT | Drama": AT, tracking::group_parts) across TV, Movies and
    /// Series, A–Z, with their number of groups and whether the user switched them off (Settings → Content countries).
    /// Groups without a country are always shown, so they aren't listed.
    pub fn countries(&self) -> Result<Vec<(String, usize, bool)>> {
        let off = self.hidden_countries()?;
        let mut all: BTreeMap<String, usize> = BTreeMap::new();
        for (_, _, country) in self.country_groups()? {
            *all.entry(country).or_default() += 1;
        }
        Ok(all
            .into_iter()
            .map(|(c, n)| {
                let hidden = off.contains(&c);
                (c, n, hidden)
            })
            .collect())
    }

    /// Switches a country's groups off (hidden like Settings → Hidden groups, so lists, rows, search, Home and the
    /// guide leave them out, and the next syncs hide its new groups too) or on again (every group of it shown, also one
    /// hidden by hand before). Kept as the profile setting [SETTING_HIDDEN_COUNTRIES].
    pub fn set_country_hidden(&self, country: &str, hidden: bool) -> Result<()> {
        let mut off = self.hidden_countries()?;
        off.retain(|c| c != country);
        if hidden {
            off.push(country.to_string());
        }
        self.set_setting(SETTING_HIDDEN_COUNTRIES, &off.join(","))?;
        for (kind, id, c) in self.country_groups()? {
            if c == country {
                db::set_group_hidden(&self.conn.lock(), kind, &id, hidden)?;
            }
        }
        // Hidden versions no longer stand for shown ones ([set_group_hidden]).
        Ok(self.mark_versions()?)
    }

    /// The countries switched off, as stored ("AT,UK"; none when never set).
    fn hidden_countries(&self) -> Result<Vec<String>> {
        Ok(self
            .setting(SETTING_HIDDEN_COUNTRIES)?
            .unwrap_or_default()
            .split(',')
            .filter(|c| !c.is_empty())
            .map(str::to_string)
            .collect())
    }

    /// Hides the groups of a switched-off country that came new (after a sync). A group already hidden, or shown again
    /// by hand (here or on a synced device: its removal is recorded), is left alone, so the user's choice and its time
    /// stay as they are.
    fn hide_countries(&self) -> Result<()> {
        let off = self.hidden_countries()?;
        if off.is_empty() {
            return Ok(());
        }
        for (kind, id, c) in self.country_groups()? {
            let known: bool = self.conn.lock().query_row(
                "SELECT EXISTS (SELECT 1 FROM hidden_groups WHERE kind = ?1 AND category = ?2)
                     OR EXISTS (SELECT 1 FROM removed WHERE tbl = 'hidden_groups' AND k1 = CAST(?1 AS TEXT) AND k2 = ?2)",
                params![kind as i64, id],
                |r| r.get(0),
            )?;
            if off.contains(&c) && !known {
                db::set_group_hidden(&self.conn.lock(), kind, &id, true)?;
            }
        }
        Ok(())
    }

    /// Every provider group of TV, Movies and Series that names a country: (kind, id, country). Categories are few
    /// (hundreds), so the names are taken apart in Rust.
    fn country_groups(&self) -> Result<Vec<(Kind, String, String)>> {
        let conn = self.conn.read();
        let mut st =
            conn.prepare_cached("SELECT kind, id, name FROM categories WHERE kind != ?1")?;
        let rows = st.query_map([Kind::Episode as i64], |r| {
            Ok((
                Kind::from_i64(r.get(0)?),
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        let mut out = Vec::new();
        for row in rows {
            let (kind, id, name) = row?;
            let (_, country) = crate::tracking::group_parts(&name);
            if !country.is_empty() {
                out.push((kind, id, country));
            }
        }
        Ok(out)
    }

    /// One item by its key (a reminder names its channel by key); None when it is gone from the catalogue.
    pub fn item(&self, key: &str) -> Result<Option<Hit>> {
        Ok(self
            .conn
            .read()
            .query_row(
                "SELECT key, kind, name, category, logo, number, archive_days, added, rating FROM items WHERE key = ?1",
                [key],
                db::hit,
            )
            .optional()?)
    }

    /// One page of a category's items in `sort` order (provider order by default).
    /// The genres of a section: a clean group name ("VOD AT | Drama" and "VOD DE | Drama": Drama) that at least two
    /// of its shown groups share, as one group across them (id [GENRE] + the name; [Library::items] lists it), in
    /// the order the provider first names them. Providers sort films by country and genre this way; a group of its own
    /// ("Netflix") stays a group.
    pub fn genres(&self, kind: Kind) -> Result<Vec<Category>> {
        let mut out: Vec<(Category, usize)> = Vec::new();
        for (c, hidden) in self.all_categories(kind, Sort::Provider)? {
            if hidden {
                continue;
            }
            let (title, _) = crate::tracking::group_parts(&c.name);
            match out.iter_mut().find(|(g, _)| g.name == title) {
                Some((g, n)) => {
                    g.count += c.count;
                    *n += 1;
                }
                None => out.push((
                    Category {
                        id: format!("{GENRE}{title}"),
                        name: title,
                        count: c.count,
                    },
                    1,
                )),
            }
        }
        Ok(out
            .into_iter()
            .filter(|(_, n)| *n > 1)
            .map(|(g, _)| g)
            .collect())
    }

    /// The shown provider groups of `kind` a genre ([Library::genres]) spans.
    fn genre_groups(&self, kind: Kind, genre: &str) -> Result<Vec<String>> {
        // Not [Library::all_categories]: every page of a genre's list asks this, and needs no counts.
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(
            "SELECT id, name FROM categories c WHERE kind = ?1
               AND NOT EXISTS (SELECT 1 FROM hidden_groups h WHERE h.kind = c.kind AND h.category = c.id)",
        )?;
        let groups: Vec<(String, String)> = st
            .query_map([kind as i64], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        Ok(groups
            .into_iter()
            .filter(|(_, name)| crate::tracking::group_parts(name).0 == genre)
            .map(|(id, _)| id)
            .collect())
    }

    pub fn items(
        &self,
        kind: Kind,
        category: &str,
        sort: Sort,
        limit: usize,
        offset: usize,
    ) -> Result<Vec<Hit>> {
        if let Some(genre) = category.strip_prefix(GENRE) {
            let ids = serde_json::json!(self.genre_groups(kind, genre)?).to_string();
            let conn = self.conn.read();
            let mut stmt = conn.prepare_cached(&format!(
                "SELECT key, kind, name, category, logo, number, archive_days, added, rating FROM items
                 WHERE kind = ?1 AND category IN (SELECT value FROM json_each(?2)) AND {} ORDER BY {}{} LIMIT ?3 OFFSET ?4",
                db::FIRST_OF_GROUPS_SQL,
                self.sink_sql(&conn, sort)?,
                sort.items_sql("")
            ))?;
            let rows = stmt.query_map(
                params![kind as i64, ids, limit as i64, offset as i64],
                db::hit,
            )?;
            return Ok(rows.collect::<rusqlite::Result<_>>()?);
        }
        let conn = self.conn.read();
        if category.starts_with(groups::CUSTOM) {
            return Ok(groups::items(&conn, category, sort, limit, offset)?);
        }
        let (facet, category) = Facet::parse(category);
        let (genre, decade) = facet.sql_params();
        let mut stmt = conn.prepare_cached(&format!(
            "SELECT key, kind, name, category, logo, number, archive_days, added, rating FROM items
             WHERE kind = ?1 AND category = ?2 AND twin < 2 AND {FACET_SQL} ORDER BY {}{} LIMIT ?3 OFFSET ?4",
            self.sink_sql(&conn, sort)?,
            sort.items_sql("")
        ))?;
        let rows = stmt.query_map(
            params![
                kind as i64,
                category,
                limit as i64,
                offset as i64,
                genre,
                decade
            ],
            db::hit,
        )?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The library page's genre rows: the genres of one provider group's titles (Xtream Codes series name them)
    /// with at least `min` titles, most titles first (ties by name). Movies and M3U lists have none.
    pub fn group_genres(
        &self,
        kind: Kind,
        category: &str,
        min: usize,
    ) -> Result<Vec<(String, usize)>> {
        let conn = self.conn.read();
        let mut stmt = conn.prepare_cached(
            "SELECT genre FROM items WHERE kind = ?1 AND category = ?2 AND genre != ''",
        )?;
        let mut counts: std::collections::HashMap<String, usize> = Default::default();
        for g in stmt.query_map(params![kind as i64, category], |r| r.get::<_, String>(0))? {
            for one in g?.split(", ") {
                *counts.entry(one.to_string()).or_default() += 1;
            }
        }
        let mut out: Vec<_> = counts.into_iter().filter(|(_, n)| *n >= min).collect();
        out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        Ok(out)
    }

    /// The library page's decade rows (movies, which carry no genre): decades of one group's titles with at least
    /// `min` titles, newest first. The year comes from the name ("Title (1994)").
    pub fn group_decades(
        &self,
        kind: Kind,
        category: &str,
        min: usize,
    ) -> Result<Vec<(u32, usize)>> {
        let conn = self.conn.read();
        let mut stmt = conn.prepare_cached(
            "SELECT year / 10 * 10 AS d, count(*) FROM items WHERE kind = ?1 AND category = ?2 AND year IS NOT NULL AND twin < 2
             GROUP BY d HAVING count(*) >= ?3 ORDER BY d DESC",
        )?;
        let rows = stmt.query_map(params![kind as i64, category, min as i64], |r| {
            Ok((r.get(0)?, r.get::<_, i64>(1)? as usize))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The A–Z rail: each first letter of a group's (or facet's) titles sorted by name, with how many titles come
    /// before it (the offset [Library::items] starts at with [Sort::NameAsc]). `folded` is the cleaned, accent-free,
    /// lower-case name, so this follows that sort exactly; digits and signs come first as "#".
    pub fn group_letters(&self, kind: Kind, category: &str) -> Result<Vec<(String, usize)>> {
        let conn = self.conn.read();
        let (facet, category) = Facet::parse(category);
        let (genre, decade) = facet.sql_params();
        let mut stmt = conn.prepare_cached(&format!(
            "SELECT substr(folded, 1, 1) AS l, count(*) FROM items WHERE kind = ?1 AND category = ?2 AND twin < 2
               AND {FACET_SQL} GROUP BY l ORDER BY l"
        ))?;
        // ?3 and ?4 (items' limit and offset) aren't used here; FACET_SQL numbers its own from ?5.
        let rows = stmt.query_map(
            params![kind as i64, category, Null, Null, genre, decade],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? as usize)),
        )?;
        let mut out: Vec<(String, usize)> = Vec::new();
        let mut before = 0;
        for row in rows {
            let (l, n) = row?;
            let letter = match l.chars().next() {
                Some(c) if c.is_alphabetic() => c.to_uppercase().collect(),
                _ => "#".to_string(),
            };
            // Signs and digits all fall under one "#", which starts where the first of them does (signs sorting
            // after "z" are reached by scrolling on from Z).
            if !out.iter().any(|(prev, _)| *prev == letter) {
                out.push((letter, before));
            }
            before += n;
        }
        Ok(out)
    }

    /// One page of a section's search (`kinds`), or of one group's (`category`). The first page also carries the
    /// per-kind totals and, for a whole section, the matching groups (at most [`GROUP_HITS`]).
    pub fn search(
        &self,
        query: &str,
        kinds: &[Kind],
        category: Option<&str>,
        limit: usize,
        offset: usize,
    ) -> Result<SearchResult> {
        let conn = self.conn.read();
        let hits = db::search(&conn, query, kinds, category, limit, offset)?;
        if offset > 0 {
            return Ok((hits, vec![], vec![]));
        }
        let counts = db::search_counts(&conn, query)?;
        let groups = if category.is_none() {
            db::search_groups(&conn, query, kinds, GROUP_HITS)?
        } else {
            vec![]
        };
        Ok((hits, counts, groups))
    }

    /// Remembers a search the user opened a result of (the field's recent searches).
    pub fn record_search(&self, section: &str, query: &str) -> Result<()> {
        Ok(db::record_search(&self.conn.lock(), section, query)?)
    }

    /// The favourites and My list (db::UserList).
    pub fn set_listed(&self, list: UserList, key: &str, on: bool) -> Result<()> {
        let conn = self.conn.lock();
        // Not interested means the movie, not one of its versions.
        if list == UserList::NotInterested {
            for k in db::same_work(&conn, key)? {
                db::set_listed(&conn, list, &k, on)?;
            }
        } else {
            db::set_listed(&conn, list, key, on)?;
        }
        Ok(())
    }

    pub fn listed(&self, list: UserList, kinds: &[Kind], sort: Sort) -> Result<Vec<Hit>> {
        Ok(db::listed(&self.conn.read(), list, kinds, sort)?)
    }

    /// The service's (Simkl's or Trakt's) watched marks and paused positions since the last import (watch_import.rs),
    /// at most every 30 minutes (Simkl's polling rule for apps, kept for Trakt too; `force` for the user's button).
    /// None: not due, or nothing changed there. Each service keeps its own times (`<service>_since`, `_checked`).
    pub async fn watch_import(
        &self,
        c: &crate::tracking::Client,
        t: &crate::tracking::Token,
        force: bool,
    ) -> Result<Option<crate::watch_import::Imported>> {
        let id = match c.service {
            crate::tracking::Service::Simkl => "simkl",
            crate::tracking::Service::Trakt => "trakt",
        };
        let (since_key, checked_key) = (format!("{id}_since"), format!("{id}_checked"));
        let last: i64 = self
            .setting(&checked_key)?
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        if !force && now() - last < 1800 {
            return Ok(None);
        }
        let since = self.setting(&since_key)?.unwrap_or_default();
        let changes = crate::tracking::changes(c, t, &since).await?;
        self.set_setting(&checked_key, &now().to_string())?;
        let Some(changes) = changes else {
            return Ok(None);
        };
        let n = crate::watch_import::apply(&mut self.conn.lock(), &changes)?;
        // Saved only after everything applied: a failure fetches the same slice again next time (Simkl's advice).
        self.set_setting(&since_key, &changes.all)?;
        Ok(Some(n))
    }

    /// Every download, episodes by series and number, the rest by when they were added; the running one as it is now.
    pub fn downloads(&self) -> Result<Vec<DownloadRow>> {
        let running = self.download.lock().unwrap().clone();
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(
            "SELECT key, series_key, series, season, episode, title, logo, plot, source, state, file, message, bytes,
                    size, auto, kind FROM downloads WHERE state != 'removed'
             ORDER BY series, season, episode, added_at, key",
        )?;
        let rows = st.query_map([], |r| {
            Ok(DownloadRow {
                key: r.get(0)?,
                episode_of: (r.get::<_, i64>(15)? == Kind::Episode as i64).then_some(EpisodeOf {
                    series_key: r.get(1)?,
                    series: r.get(2)?,
                    season: r.get(3)?,
                    episode: r.get(4)?,
                }),
                title: r.get(5)?,
                logo: r.get(6)?,
                plot: r.get(7)?,
                source: r.get(8)?,
                state: r.get(9)?,
                file: r.get(10)?,
                message: r.get(11)?,
                bytes: r.get::<_, i64>(12)? as u64,
                size: r.get::<_, i64>(13)? as u64,
                waiting: false,
                auto: r.get(14)?,
            })
        })?;
        let mut out: Vec<DownloadRow> = rows.collect::<rusqlite::Result<_>>()?;
        if let Some((key, d)) = running
            && let Some(row) = out.iter_mut().find(|r| r.key == key)
        {
            let s = d.status();
            row.state = "running".into();
            (row.bytes, row.size, row.waiting) = (s.bytes, s.size, s.waiting);
        }
        Ok(out)
    }

    /// Puts a title on the list; one that is there and not finished is tried again (from `source`), keeping what it
    /// has. A title the rule may not bring back may still be added by hand.
    pub fn add_download(&self, d: &DownloadRow) -> Result<()> {
        let e = d.episode_of.clone().unwrap_or_default();
        let kind = if d.episode_of.is_some() {
            Kind::Episode
        } else {
            Kind::Movie
        };
        let t = now();
        self.conn.lock().execute(
            "INSERT INTO downloads (key, kind, title, series_key, series, season, episode, logo, plot, source, auto,
                                    added_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?12)
             ON CONFLICT (key) DO UPDATE SET state = 'queued', message = '', source = ?10, auto = ?11,
                added_at = CASE state WHEN 'removed' THEN ?12 ELSE added_at END, updated_at = ?12
             WHERE state != 'done' AND (?11 = 0 OR state != 'removed')",
            params![
                d.key,
                kind as i64,
                d.title,
                e.series_key,
                e.series,
                e.season,
                e.episode,
                d.logo,
                d.plot,
                d.source,
                d.auto,
                t
            ],
        )?;
        Ok(())
    }

    /// Where a download comes from. Holds the login: never logged.
    fn download_url(&self, key: &str, source: &str) -> Result<String> {
        let Some(stop) = source.strip_prefix("until:") else {
            return if source.is_empty() {
                self.stream_url(key, "ts")
            } else {
                Ok(source.to_string())
            };
        };
        // catchup:<channel key>:<start>, as the app names an archive programme (Session.playCatchup).
        key.strip_prefix("catchup:")
            .and_then(|k| k.rsplit_once(':'))
            .zip(stop.parse().ok())
            .and_then(|((channel, start), stop)| Some((channel, start.parse().ok()?, stop)))
            .and_then(|(channel, start, stop)| self.catchup_url(channel, start, stop).transpose())
            .unwrap_or_else(|| Err(LibraryError::NoProfile(key.to_string())))
    }

    /// The address of a download and its file's usual ending, for a downloader outside the core (iOS).
    pub fn download_source(&self, key: &str) -> Result<(String, String)> {
        let source: String = self.conn.read().query_row(
            "SELECT source FROM downloads WHERE key = ?1",
            [key],
            |r| r.get(0),
        )?;
        let url = self.download_url(key, &source)?;
        // The item's own container also for a copy from another device, whose address has no ending (a Mediathek film's
        // own address has one).
        let named = if source.starts_with("http") && !key.starts_with(crate::kept_shows::PREFIX) {
            self.stream_url(key, "ts").unwrap_or_default()
        } else {
            url.clone()
        };
        let ending = named
            .split(['?', '#'])
            .next()
            .and_then(|p| p.rsplit('/').next()?.rsplit_once('.'))
            .map(|(_, e)| e.to_ascii_lowercase())
            .filter(|e| (2..=4).contains(&e.len()) && e.chars().all(|c| c.is_ascii_alphanumeric()))
            .unwrap_or_else(|| {
                if key.starts_with("catchup:") {
                    "ts"
                } else if key.starts_with(crate::kept_shows::PREFIX) {
                    "mp4"
                } else {
                    "mkv"
                }
                .into()
            });
        Ok((url, ending))
    }

    /// Starts (or goes on with) a download into `path`, noted as `file`; whatever else ran pauses. An error is noted
    /// too: a refusal, or that nothing answers (then it stays queued).
    pub async fn start_download(&self, key: &str, path: &Path, file: &str) -> Result<()> {
        let _turn = self.download_turn.lock().await;
        self.stop_download(None).await?;
        let (url, _) = self.download_source(key)?;
        self.conn.lock().execute(
            "UPDATE downloads SET file = ?2, message = '', updated_at = ?3 WHERE key = ?1",
            params![key, file, now()],
        )?;
        let ua = match self.profile.user_agent.as_str() {
            "" => "libmpv",
            ua => ua,
        };
        match crate::downloads::Download::start(url, ua, path.into()).await {
            Ok(d) => {
                *self.download.lock().unwrap() = Some((key.to_string(), Arc::new(d)));
                Ok(())
            }
            Err(e) => {
                self.conn.lock().execute(
                    "UPDATE downloads SET message = ?2, updated_at = ?3 WHERE key = ?1",
                    params![key, e.to_string(), now()],
                )?;
                Err(e.into())
            }
        }
    }

    /// Lets go of the provider connection; the download stays queued with what it has.
    pub async fn pause_download(&self) -> Result<()> {
        let _turn = self.download_turn.lock().await;
        self.stop_download(None).await
    }

    /// Ends the running download (`only`: if it is this one), within the caller's turn.
    async fn stop_download(&self, only: Option<&str>) -> Result<()> {
        let running = self
            .download
            .lock()
            .unwrap()
            .take_if(|(k, _)| only.is_none_or(|o| o == k));
        if let Some((key, d)) = running {
            self.note_download(&key, &d.stop().await)?;
        }
        Ok(())
    }

    fn note_download(&self, key: &str, s: &crate::downloads::Status) -> Result<()> {
        use crate::downloads::Ended;
        let (state, message) = match &s.ended {
            // Changed: the app deletes the part and it starts over.
            Ended::Running | Ended::Changed => ("queued", String::new()),
            Ended::Done => ("done", String::new()),
            Ended::Refused(code) => ("refused", crate::hls::refusal_message(*code)),
            Ended::Failed(why) => ("failed", why.clone()),
        };
        self.conn.lock().execute(
            "UPDATE downloads SET state = ?2, message = ?3, bytes = ?4, size = ?5, updated_at = ?6 WHERE key = ?1",
            params![key, state, message, s.bytes as i64, s.size as i64, now()],
        )?;
        Ok(())
    }

    /// Notes a download that ended; the key of the one still running. `path_of` finds a row's file (the app knows
    /// its folder) to drop a part that no longer fits.
    pub async fn check_download(&self, folder: &Path) -> Result<Option<String>> {
        use crate::downloads::Ended;
        let _turn = self.download_turn.lock().await;
        let Some((key, d)) = self.download.lock().unwrap().clone() else {
            return Ok(None);
        };
        let s = d.status();
        if s.ended == Ended::Running {
            return Ok(Some(key));
        }
        *self.download.lock().unwrap() = None;
        if s.ended == Ended::Done && d.is_served().await {
            *self.played.lock().unwrap() = Some((key.clone(), d));
        } else {
            d.stop().await;
        }
        self.note_download(&key, &s)?;
        if s.ended == Ended::Changed {
            let file: String = self.conn.read().query_row(
                "SELECT file FROM downloads WHERE key = ?1",
                [&key],
                |r| r.get(0),
            )?;
            crate::downloads::delete(&folder.join(file)); // join keeps an absolute path as it is
        }
        Ok(None)
    }

    /// The address that plays the running download of `key`; None when it isn't running or can't play early.
    pub async fn play_download(&self, key: &str) -> Result<Option<String>> {
        let _turn = self.download_turn.lock().await;
        let running = self.download.lock().unwrap().clone();
        match running {
            Some((k, d)) if k == key => Ok(d.serve().await?),
            _ => Ok(None),
        }
    }

    /// How much of the running download (0–1) lies on disk right after what the player read.
    pub fn download_ahead(&self) -> f64 {
        let running = self.download.lock().unwrap();
        running.as_ref().map_or(0.0, |(_, d)| d.ahead())
    }

    /// The user pauses a download (`paused`) or lets it go on (`queued`, also after a failure), or a downloader
    /// outside the core is done with it (`done`) or failed.
    pub async fn set_download(
        &self,
        key: &str,
        state: &str,
        message: &str,
        bytes: u64,
    ) -> Result<()> {
        let _turn = self.download_turn.lock().await;
        self.stop_download(Some(key)).await?;
        self.conn.lock().execute(
            "UPDATE downloads SET state = ?2, message = ?3, bytes = max(bytes, ?4),
                size = CASE ?2 WHEN 'done' THEN ?4 ELSE size END, updated_at = ?5 WHERE key = ?1",
            params![key, state, message, bytes as i64, now()],
        )?;
        Ok(())
    }

    /// Deletes a download and its file. One of a series' rule deleted by the user (`by_user`) is remembered, so the
    /// rule takes the next episode instead of this one again.
    pub async fn delete_download(&self, key: &str, folder: &Path, by_user: bool) -> Result<()> {
        let _turn = self.download_turn.lock().await;
        self.stop_download(Some(key)).await?;
        let played = self.played.lock().unwrap().take_if(|(k, _)| k == key);
        if let Some((_, d)) = played {
            d.stop().await;
        }
        let conn = self.conn.lock();
        let row: Option<(String, bool)> = conn
            .query_row(
                "SELECT file, auto AND series_key IN (SELECT series_key FROM download_rules) FROM downloads
                 WHERE key = ?1",
                [key],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((file, ruled)) = row else {
            return Ok(());
        };
        if !file.is_empty() {
            crate::downloads::delete(&folder.join(file));
        }
        if ruled && by_user {
            conn.execute(
                "UPDATE downloads SET state = 'removed', file = '', bytes = 0, updated_at = ?2 WHERE key = ?1",
                params![key, now()],
            )?;
        } else {
            conn.execute("DELETE FROM downloads WHERE key = ?1", [key])?;
        }
        Ok(())
    }

    /// Finished downloads watched to the end since they were added (owner decision: they go by themselves). One
    /// downloaded to be seen again stays until it was.
    pub fn watched_downloads(&self) -> Result<Vec<String>> {
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(
            "SELECT d.key FROM downloads d JOIN watched w ON w.key = d.key AND w.watched = 1
             WHERE d.state = 'done' AND w.updated_at > d.added_at",
        )?;
        let rows = st.query_map([], |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Keeps the next unwatched episodes of a series downloaded, or no longer (what is there stays).
    pub fn set_download_rule(&self, series_key: &str, series: &str, on: bool) -> Result<()> {
        let conn = self.conn.lock();
        if on {
            conn.execute(
                "INSERT INTO download_rules VALUES (?1, ?2, ?3) ON CONFLICT DO NOTHING",
                params![series_key, series, now()],
            )?;
        } else {
            conn.execute(
                "DELETE FROM download_rules WHERE series_key = ?1",
                [series_key],
            )?;
            conn.execute(
                "DELETE FROM downloads WHERE series_key = ?1 AND state = 'removed'",
                [series_key],
            )?;
        }
        Ok(())
    }

    /// The series with a rule: key and name.
    pub fn download_rules(&self) -> Result<Vec<(String, String)>> {
        let conn = self.conn.read();
        let mut st =
            conn.prepare_cached("SELECT series_key, series FROM download_rules ORDER BY series")?;
        let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Adds what the rules ask for: per series the first [KEPT_EPISODES] unwatched episodes after the last one
    /// watched or started (from the first one before any), without those the user deleted. The provider is asked for
    /// the episodes; without an answer the stored ones count.
    pub async fn fill_download_rules(&self) -> Result<()> {
        for (series_key, series) in self.download_rules()? {
            if let Err(e) = self.episodes(&series_key).await {
                tracing::warn!("keeping episodes downloaded: {e}");
            }
            for d in self.episodes_to_keep(&series_key, &series)? {
                self.add_download(&d)?;
            }
        }
        Ok(())
    }

    fn episodes_to_keep(&self, series_key: &str, series: &str) -> Result<Vec<DownloadRow>> {
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(
            "SELECT i.key, i.name, i.logo, coalesce(i.season, 0), coalesce(i.episode, 0),
                    coalesce(w.watched, 0), max(coalesce(w.watched * w.updated_at, 0), coalesce(r.updated_at, 0)),
                    coalesce(d.state, '')
             FROM items i LEFT JOIN watched w ON w.key = i.key LEFT JOIN resume r ON r.key = i.key
                LEFT JOIN downloads d ON d.key = i.key
             WHERE i.kind = 2 AND i.category = ?1 ORDER BY i.season, i.episode, i.position",
        )?;
        let rows = st.query_map([series_key], |r| {
            let row = DownloadRow {
                key: r.get(0)?,
                title: db::clean_name(&r.get::<_, String>(1)?),
                logo: r.get(2)?,
                episode_of: Some(EpisodeOf {
                    series_key: series_key.into(),
                    series: series.into(),
                    season: r.get(3)?,
                    episode: r.get(4)?,
                }),
                auto: true,
                ..DownloadRow::default()
            };
            Ok((
                row,
                r.get::<_, bool>(5)?,
                r.get::<_, i64>(6)?,
                r.get::<_, String>(7)?,
            ))
        })?;
        let all: Vec<_> = rows.collect::<rusqlite::Result<_>>()?;
        // The last one touched; of several at the same second the furthest.
        let from = (0..all.len())
            .filter(|i| all[*i].2 > 0)
            .max_by_key(|i| all[*i].2);
        Ok(all
            .into_iter()
            .skip(from.unwrap_or(0))
            .filter(|(_, watched, _, state)| !watched && state != "removed")
            .take(KEPT_EPISODES)
            .filter(|(_, _, _, state)| state.is_empty()) // on the list already
            .map(|(row, ..)| row)
            .collect())
    }

    /// Plans a recording of a channel from `start` to `stop` (UTC seconds, lead and lag already added); its id.
    pub fn schedule_recording(
        &self,
        item_key: &str,
        title: &str,
        start: i64,
        stop: i64,
    ) -> Result<i64> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO recordings (item_key, title, start, stop, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![item_key, title, start, stop, now()],
        )?;
        Ok(conn.last_insert_rowid())
    }

    /// Every recording, newest start first; a running one with its bytes so far.
    pub fn recordings(&self) -> Result<Vec<RecordingRow>> {
        let running = self.recording.lock().unwrap();
        let conn = self.conn.read();
        let mut st = conn.prepare(
            "SELECT id, item_key, title, start, stop, state, file, message, bytes FROM recordings
             ORDER BY start DESC, id DESC",
        )?;
        let rows = st.query_map([], |r| {
            Ok(RecordingRow {
                id: r.get(0)?,
                item_key: r.get(1)?,
                title: r.get(2)?,
                start: r.get(3)?,
                stop: r.get(4)?,
                state: r.get(5)?,
                file: r.get(6)?,
                message: r.get(7)?,
                bytes: r.get::<_, i64>(8)? as u64,
            })
        })?;
        let mut out: Vec<RecordingRow> = rows.collect::<rusqlite::Result<_>>()?;
        for row in &mut out {
            if let Some(r) = running.get(&row.id) {
                row.bytes = r.status().bytes;
            }
        }
        Ok(out)
    }

    /// Starts recording `id` into `file` (created by the app: a path, or an Android file descriptor) until its stop.
    /// `place`: what to show and play later (the path, or the document's content URI).
    pub async fn start_recording(&self, id: i64, file: std::fs::File, place: &str) -> Result<()> {
        let (key, stop): (String, i64) = self.conn.read().query_row(
            "SELECT item_key, stop FROM recordings WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        self.prepare_stream(&key).await?;
        let url = self.stream_url(&key, "ts")?;
        let rec = crate::recorder::Recording::start(url, &self.profile.user_agent, file, stop)?;
        self.recording.lock().unwrap().insert(id, rec);
        self.conn.lock().execute(
            "UPDATE recordings SET state = 'recording', file = ?2, updated_at = ?3 WHERE id = ?1",
            params![id, place, now()],
        )?;
        Ok(())
    }

    /// Notes recordings that ended by themselves (stop time, refused, disk full); call now and then. Returns how many
    /// still run (the app keeps its process alive meanwhile).
    pub fn check_recordings(&self) -> Result<usize> {
        let mut running = self.recording.lock().unwrap();
        let ended: Vec<(i64, crate::recorder::Status)> = running
            .iter()
            .map(|(id, r)| (*id, r.status()))
            .filter(|(_, s)| s.ended != crate::recorder::Ended::Running)
            .collect();
        for (id, s) in ended {
            running.remove(&id);
            self.note_ended(id, &s)?;
        }
        Ok(running.len())
    }

    fn note_ended(&self, id: i64, s: &crate::recorder::Status) -> Result<()> {
        use crate::recorder::Ended;
        let (state, message) = match &s.ended {
            Ended::Done | Ended::Running => ("done", String::new()),
            Ended::Refused(code) => ("refused", crate::hls::refusal_message(*code)),
            Ended::Failed(why) => ("failed", why.clone()),
        };
        self.conn.lock().execute(
            "UPDATE recordings SET state = ?2, message = ?3, bytes = ?4, updated_at = ?5 WHERE id = ?1",
            params![id, state, message, s.bytes as i64, now()],
        )?;
        Ok(())
    }

    /// Stops a running recording now (the file keeps what it has), or marks a planned one skipped.
    pub async fn stop_recording(&self, id: i64) -> Result<()> {
        let rec = self.recording.lock().unwrap().remove(&id);
        match rec {
            Some(r) => {
                let s = r.stop().await;
                self.note_ended(id, &s)?;
            }
            None => {
                self.conn.lock().execute(
                    "UPDATE recordings SET state = 'skipped', updated_at = ?2 WHERE id = ?1 AND state = 'scheduled'",
                    params![id, now()],
                )?;
            }
        }
        Ok(())
    }

    /// Forgets a recording (its file is the app's to delete: it may be a document of the system's picker).
    pub async fn delete_recording(&self, id: i64) -> Result<()> {
        // Taken out first: the map's lock must not be held while the recording winds down.
        let rec = self.recording.lock().unwrap().remove(&id);
        if let Some(r) = rec {
            r.stop().await;
        }
        // Its removal is kept (item, start), so a series rule doesn't plan the same programme again (series_rule_due);
        // other devices skip this table's removals (recordings stay per device).
        let conn = self.conn.lock();
        let row: Option<(String, i64)> = conn
            .query_row(
                "SELECT item_key, start FROM recordings WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((key, start)) = row {
            db::remove_user_row(
                &conn,
                "DELETE FROM recordings WHERE item_key = ?1 AND start = CAST(?2 AS INTEGER)",
                "recordings",
                &key,
                Some(&start.to_string()),
            )?;
        }
        Ok(())
    }

    /// Casts a channel, movie or episode (cast.rs): the provider's address first, gerdTV's own HLS for live TV the
    /// device doesn't play from there.
    pub async fn cast_start(
        &self,
        d: &crate::cast::Device,
        key: &str,
        title: &str,
        cache_dir: &Path,
    ) -> Result<crate::cast::Casting> {
        let item = self.item(key)?.ok_or_else(|| {
            crate::cast::CastError::Refused("it isn't in the catalogue any more".into())
        })?;
        let live = item.kind == Kind::Live;
        self.prepare_stream(key).await?;
        let provider_hls = if live {
            let url = self.stream_url(key, "m3u8")?;
            url.split('?')
                .next()
                .unwrap_or("")
                .ends_with(".m3u8")
                .then_some(url)
        } else {
            None
        };
        let file = self.stream_url(key, "ts")?;
        Ok(crate::cast::start(
            d,
            live,
            provider_hls,
            file,
            title,
            &self.profile.user_agent,
            cache_dir,
        )
        .await?)
    }

    pub fn set_watched(&self, key: &str, watched: bool) -> Result<()> {
        Ok(db::set_watched(&self.conn.lock(), key, watched)?)
    }

    pub fn watched_keys(&self) -> Result<Vec<String>> {
        Ok(db::watched_keys(&self.conn.read())?)
    }

    /// The episode after `key` (db::next_episode). An Xtream Codes series is asked first: its episodes are dropped by
    /// every sync and new ones may be out; without an answer the stored ones count.
    pub async fn next_episode(&self, key: &str) -> Result<Option<Hit>> {
        let series: Option<String> = self
            .conn
            .read()
            .query_row(
                "SELECT category FROM items WHERE key = ?1 AND kind = 2",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(series) = series.filter(|s| s.starts_with("series:"))
            && let Err(e) = self.episodes(&series).await
        {
            tracing::warn!("next episode: {e}");
        }
        Ok(db::next_episode(&self.conn.read(), key)?)
    }

    pub fn save_progress(&self, key: &str, position: u32, duration: u32) -> Result<bool> {
        Ok(db::save_progress(
            &self.conn.lock(),
            key,
            position,
            duration,
        )?)
    }

    pub fn resume_position(&self, key: &str) -> Result<Option<u32>> {
        Ok(db::resume_position(&self.conn.read(), key)?)
    }

    pub fn continue_watching(&self, kinds: &[Kind], limit: usize) -> Result<Vec<db::Continued>> {
        Ok(db::continue_watching(&self.conn.read(), kinds, limit)?)
    }

    pub fn touch_recent(&self, key: &str) -> Result<()> {
        Ok(db::touch_recent(&self.conn.lock(), key)?)
    }

    pub fn recent_channels(&self, limit: usize) -> Result<Vec<Hit>> {
        Ok(db::recent_channels(&self.conn.read(), limit)?)
    }

    pub fn recently_added(&self, kind: Kind, limit: usize) -> Result<Vec<Hit>> {
        let conn = self.conn.read();
        Ok(db::recently_added(
            &conn,
            kind,
            limit,
            &self.foreign(&conn)?.order_sql("i."),
        )?)
    }

    /// Adds watched seconds (db::add_watch_time; the app's tick while something plays).
    pub fn add_watch_time(&self, day: i64, key: &str, secs: i64) -> Result<()> {
        Ok(db::add_watch_time(&self.conn.lock(), day, key, secs)?)
    }

    /// Your week's "Remove from history" (db::forget_watched).
    pub fn forget_watched(&self, key: &str) -> Result<()> {
        Ok(db::forget_watched(&self.conn.lock(), key)?)
    }

    /// "Your week" (db::watch_week).
    pub fn watch_week(&self, today: i64, top: usize) -> Result<db::Week> {
        Ok(db::watch_week(&self.conn.read(), today, top)?)
    }

    /// "Your year" (db::watch_year): watch time across a calendar year's 13 month-start boundaries.
    pub fn watch_year(&self, months: &[i64], top: usize) -> Result<db::Year> {
        Ok(db::watch_year(&self.conn.read(), months, top)?)
    }

    pub fn listed_keys(&self, list: UserList) -> Result<Vec<String>> {
        Ok(db::listed_keys(&self.conn.read(), list)?)
    }

    pub fn recent_searches(&self, section: &str, limit: usize) -> Result<Vec<String>> {
        Ok(db::recent_searches(&self.conn.read(), section, limit)?)
    }

    /// A series' episodes in season/episode order. Xtream Codes fetches them now (and caches them until the next
    /// sync); for M3U the episodes are already in the catalogue under their group.
    pub async fn episodes(&self, series_key: &str) -> Result<Vec<Hit>> {
        if let (Some(xc), Some(id)) = (
            &self.xc,
            series_key
                .strip_prefix("series:")
                .and_then(|i| i.parse().ok()),
        ) {
            let items = xc.episodes(id).await?;
            let mut conn = self.conn.lock();
            db::replace_episodes(&mut conn, series_key, &items)?;
            crate::watch_import::apply_waiting(&conn, series_key)?;
            // A newer episode makes a finished series unfinished; marks Simkl or Trakt brought may finish it.
            db::refresh_finished(&conn, series_key)?;
        }
        let conn = self.conn.read();
        let mut stmt = conn.prepare_cached(
            "SELECT key, kind, name, category, logo, number, archive_days, added, rating FROM items
             WHERE kind = 2 AND category = ?1 ORDER BY season, episode, position",
        )?;
        let rows = stmt.query_map([series_key], db::hit)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// A series' page: its episodes ([Library::episodes]) with season and number, where each was left (seconds, 0
    /// when not started or finished) and, with TMDB, each one's name, plot and still from its season's answer (asked
    /// once per season and 30 days, only for a series whose page matched TMDB; a season TMDB can't give stays
    /// without, the list still shows).
    pub async fn episode_guide(
        &self,
        series_key: &str,
        tmdb: Option<&tmdb::Tmdb>,
    ) -> Result<Vec<Episode>> {
        self.episodes(series_key).await?;
        let (mut out, id) = {
            let conn = self.conn.read();
            let mut stmt = conn.prepare_cached(&format!(
                "SELECT {}, coalesce(i.season, 0), coalesce(i.episode, 0), coalesce(r.position, 0),
                        coalesce(r.duration, 0)
                 FROM items i LEFT JOIN resume r ON r.key = i.key
                 WHERE i.kind = 2 AND i.category = ?1 ORDER BY i.season, i.episode, i.position",
                db::HIT_COLS
            ))?;
            let rows = stmt.query_map([series_key], |r| {
                let n = db::HIT_LEN;
                Ok(Episode {
                    hit: db::hit(r)?,
                    season: r.get(n)?,
                    number: r.get(n + 1)?,
                    position: r.get(n + 2)?,
                    duration: r.get(n + 3)?,
                    facts: tmdb::EpisodeFacts::default(),
                })
            })?;
            let out = rows.collect::<rusqlite::Result<Vec<_>>>()?;
            let id: Option<u64> = conn
                .query_row(
                    "SELECT json_extract(data, '$.id') FROM tmdb WHERE key = ?1",
                    [series_key],
                    |r| r.get::<_, Option<i64>>(0),
                )
                .optional()?
                .flatten()
                .map(|i| i as u64);
            (out, id)
        };
        if let (Some(t), Some(id)) = (tmdb, id) {
            let mut seasons: Vec<u32> = out.iter().map(|e| e.season).collect();
            seasons.dedup();
            for n in seasons {
                let Ok(v) = t.season(&self.conn, id, n).await else {
                    continue;
                };
                let facts = tmdb::season_episodes(&v);
                for e in out.iter_mut().filter(|e| e.season == n) {
                    if let Some(f) = facts.iter().find(|f| f.number == e.number) {
                        e.facts = f.clone();
                    }
                }
            }
        }
        Ok(out)
    }

    /// What a tracking service is told instead of `action` at `position` (seconds), with the progress in %. A stop
    /// marks a title as watched there from 80 %, which isn't our rule (db::is_finished): one left before that is told
    /// as a pause (the service keeps the place), a finished one with at least 80 %.
    pub fn track_step(
        &self,
        key: &str,
        action: crate::tracking::Action,
        position: u32,
        duration: u32,
    ) -> Result<(crate::tracking::Action, f64)> {
        use crate::tracking::{Action, WATCHED_FROM};
        let progress = match duration {
            0 => 0.0,
            d => position as f64 * 100.0 / d as f64,
        };
        if action != Action::Stop {
            return Ok((action, progress));
        }
        Ok(
            if db::is_finished(&self.conn.read(), key, position, duration)? {
                (Action::Stop, progress.max(WATCHED_FROM))
            } else if progress >= WATCHED_FROM {
                (Action::Pause, progress)
            } else {
                (Action::Stop, progress)
            },
        )
    }

    /// What watch tracking sends for a movie or episode; None for other kinds and unknown keys. An episode's show is its series' name (`category` is the series key).
    pub fn track_info(&self, key: &str) -> Result<Option<crate::tracking::TrackInfo>> {
        let conn = self.conn.read();
        Ok(conn
            .query_row(
                "SELECT i.kind, i.name, i.year, coalesce(s.name, ''), coalesce(i.season, 0), coalesce(i.episode, 0),
                    (SELECT json_extract(t.data, '$.id') FROM tmdb t
                     WHERE t.key = CASE i.kind WHEN 1 THEN i.key ELSE i.category END)
                 FROM items i LEFT JOIN items s ON s.key = i.category WHERE i.key = ?1 AND i.kind IN (1, 2)",
                [key],
                |r| {
                    Ok(crate::tracking::TrackInfo {
                        movie: r.get::<_, i64>(0)? == 1,
                        name: r.get(1)?,
                        year: r.get(2)?,
                        show: r.get(3)?,
                        season: r.get(4)?,
                        number: r.get(5)?,
                        tmdb: r.get::<_, Option<i64>>(6)?.map(|i| i as u64),
                    })
                },
            )
            .optional()?)
    }

    /// Skip segments (recap, intro, end credits) for an episode, cached in the `tmdb` table under
    /// `segments:<item key>` (30 days when anything was found, 1 day when empty because contributors keep adding).
    /// Non-episodes, episodes without season/number, zero duration, missing series TMDB id or an upstream outage
    /// return an empty [Segments] without caching.
    pub async fn segments(
        &self,
        key: &str,
        duration_ms: u64,
        client: &SegmentsClient,
        tmdb: Option<&tmdb::Tmdb>,
    ) -> Result<Segments> {
        if duration_ms == 0 {
            return Ok(Segments::default());
        }
        let Some(info) = self.track_info(key)? else {
            return Ok(Segments::default());
        };
        if info.movie || info.season == 0 || info.number == 0 {
            return Ok(Segments::default());
        }
        let cache_key = format!("segments:{key}");
        // Hits stay fresh for KEEP_SECS; empty answers re-check after LIST_SECS.
        if let Some(v) = tmdb::cached_for(&self.conn, &cache_key, tmdb::KEEP_SECS)?
            && let Ok(s) = serde_json::from_value::<Segments>(v)
            && (!s.is_empty()
                || tmdb::cached_for(&self.conn, &cache_key, tmdb::LIST_SECS)?.is_some())
        {
            return Ok(s);
        }
        // Series TMDB id: already cached in `tmdb`, else ask `details` (the panel's own id works without a key).
        let tmdb_id = match info.tmdb {
            Some(id) => id,
            None => {
                let Some(series_key) = self.item(key)?.map(|h| h.category) else {
                    return Ok(Segments::default());
                };
                match self.details(&series_key, tmdb).await {
                    Ok(d) => match d.tmdb_id {
                        Some(id) => id,
                        None => return Ok(Segments::default()),
                    },
                    Err(e) => {
                        tracing::warn!("segments: {e}");
                        return Ok(Segments::default());
                    }
                }
            }
        };
        let imdb = match tmdb {
            Some(t) => match t.imdb_id(&self.conn, tmdb_id).await {
                Ok(id) => id,
                Err(e) => {
                    tracing::warn!("segments: {e}");
                    None
                }
            },
            None => None,
        };
        let ep = segments::Episode {
            tmdb: tmdb_id,
            imdb: imdb.as_deref(),
            season: info.season,
            number: info.number,
            duration_ms,
        };
        let Some(seg) = client.fetch(&ep).await else {
            return Ok(Segments::default());
        };
        if let Ok(v) = serde_json::to_value(&seg) {
            tmdb::store(&self.conn, &cache_key, &v)?;
        }
        Ok(seg)
    }

    /// What OpenSubtitles is asked for an item: TMDB's id when known, else the cleaned title and year; an episode
    /// as its show with season and number. None for anything but a movie or episode.
    pub fn subtitle_search(
        &self,
        key: &str,
        languages: &str,
    ) -> Result<Option<crate::opensubtitles::Search>> {
        Ok(self.track_info(key)?.map(|t| {
            let (title, year) =
                crate::tracking::clean_title(if t.movie { &t.name } else { &t.show });
            crate::opensubtitles::Search {
                tmdb: t.tmdb,
                title,
                year: t.year.or(year),
                episode: (!t.movie).then_some((t.season, t.number)),
                languages: languages.to_string(),
            }
        }))
    }

    /// Xtream Codes: the streams the account plays right now and how many it may (the panel's `active_cons` and
    /// `max_connections`, asked fresh); None for M3U, which reports neither. The web player asks when a stream won't
    /// play, to tell "the connection is busy" from "not playable here".
    pub async fn connections(&self) -> Result<Option<(u32, u32)>> {
        let Some(xc) = &self.xc else { return Ok(None) };
        let a = xc.account().await?;
        Ok(Some((a.active_connections, a.max_connections)))
    }

    /// A movie's or series' details for its page, asked from the panel each time the page opens (not stored); empty
    /// for other kinds and for M3U sources, which have none.
    pub async fn details(&self, key: &str, tmdb: Option<&tmdb::Tmdb>) -> Result<xtream::Details> {
        let id = |prefix| key.strip_prefix(prefix).and_then(|i| i.parse::<u64>().ok());
        let panel = match (&self.xc, id("movie:"), id("series:")) {
            (Some(xc), Some(id), _) => xc.vod_details(id).await?,
            (Some(xc), _, Some(id)) => xc.series_details(id).await?,
            _ => xtream::Details::default(),
        };
        // TMDB fills what the panel left empty (M3U profiles: everything). Its failure leaves the panel's page.
        let Some(t) = tmdb else { return Ok(panel) };
        let Some(item) = self
            .item(key)?
            .filter(|i| matches!(i.kind, Kind::Movie | Kind::Series))
        else {
            return Ok(panel);
        };
        let wanted = tmdb::Wanted {
            key,
            name: &item.name,
            series: item.kind == Kind::Series,
            id: panel.tmdb_id,
            release: false,
        };
        match t.details(&self.conn, &wanted).await {
            Ok(more) => Ok(tmdb::merge(panel, more)),
            Err(e) => {
                tracing::warn!("{e}");
                Ok(panel)
            }
        }
    }

    /// "More like this": TMDB's recommendations for a movie or series that the catalogue has, at most `limit`, from
    /// the answer `details` cached (none before the page asked TMDB, or without a key).
    pub fn similar(&self, key: &str, limit: usize) -> Result<Vec<Hit>> {
        let Some(item) = self.item(key)? else {
            return Ok(Vec::new());
        };
        let conn = self.conn.read();
        let data: Option<String> = conn
            .query_row("SELECT data FROM tmdb WHERE key = ?1", [key], |r| r.get(0))
            .optional()?;
        let Some(v) = data.and_then(|d| serde_json::from_str(&d).ok()) else {
            return Ok(Vec::new());
        };
        let refs = tmdb::recommendations(&v, item.kind == Kind::Series);
        let foreign = self.foreign(&conn)?;
        Ok(sink(
            &conn,
            &foreign,
            in_catalogue(&conn, &foreign, refs, key, usize::MAX)?,
            limit,
        )?)
    }

    /// A movie's other versions (db::versions), for its page.
    pub fn versions(&self, key: &str) -> Result<Vec<Hit>> {
        Ok(db::versions(&self.conn.read(), key)?)
    }

    /// The same channel elsewhere in the catalogue (db::same_channel), for a stream that stays dead.
    pub fn same_channel(&self, key: &str, limit: usize) -> Result<Vec<Hit>> {
        Ok(db::same_channel(&self.conn.read(), key, limit)?)
    }

    /// Where to watch a movie or series in `region` (tmdb::watch_providers) from the answer `details` cached: TMDB's
    /// watch page and the services. None before the page asked TMDB, without a key, or when the region lists none.
    pub fn watch(&self, key: &str, region: &str) -> Result<Option<(String, Vec<tmdb::Service>)>> {
        let data: Option<String> = self
            .conn
            .read()
            .query_row("SELECT data FROM tmdb WHERE key = ?1", [key], |r| r.get(0))
            .optional()?;
        Ok(data
            .and_then(|d| serde_json::from_str(&d).ok())
            .and_then(|v| tmdb::watch_providers(&v, region)))
    }

    /// The collection a movie belongs to (TMDB's `belongs_to_collection` in the answer `details` cached): its name
    /// and its films that the catalogue has, in release order, this one included (the page marks it "You're here").
    /// None without a cached answer or a collection, or when the catalogue has no other part.
    pub async fn collection(
        &self,
        key: &str,
        tmdb: &tmdb::Tmdb,
    ) -> Result<Option<(String, Vec<Hit>)>> {
        let data: Option<String> = self
            .conn
            .read()
            .query_row("SELECT data FROM tmdb WHERE key = ?1", [key], |r| r.get(0))
            .optional()?;
        let Some((id, name)) = data
            .and_then(|d| serde_json::from_str(&d).ok())
            .and_then(|v| tmdb::collection_of(&v))
        else {
            return Ok(None);
        };
        let v = tmdb.collection(&self.conn, id).await?;
        let conn = self.conn.read();
        let parts = in_catalogue(
            &conn,
            &self.foreign(&conn)?,
            tmdb::collection_parts(&v),
            "",
            40,
        )?;
        Ok(parts.iter().any(|p| p.key != key).then_some((name, parts)))
    }

    /// The series the user follows: one with an episode watched or started, the most recent first, at most `limit`.
    /// Not those of hidden groups: no rows for them on Home, and no episode requests on each sync.
    fn followed_series(&self, limit: usize) -> Result<Vec<String>> {
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(&format!(
            "SELECT s.key FROM (SELECT i.category series, w.t FROM (SELECT key, updated_at t FROM watched WHERE watched = 1
                                                                   UNION ALL SELECT key, updated_at FROM resume) w
                                CROSS JOIN items i ON i.key = w.key AND i.kind = 2
                                UNION ALL SELECT series, updated_at FROM show_last) l
             CROSS JOIN items s ON s.key = l.series AND s.kind = 3 {}
             GROUP BY s.key ORDER BY max(l.t) DESC LIMIT ?1",
            db::visible_and(&conn, "s")?
        ))?;
        let rows = st.query_map([limit as i64], |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Home's "New episodes": per followed series, the episode after the furthest one watched, when the provider
    /// added it after that one was watched and it isn't watched or started yet (those are in Continue watching).
    /// Needs the episodes' dates: Xtream Codes only; [Library::sync] fetches the followed series' episodes again.
    pub fn new_episodes(&self, limit: usize) -> Result<Vec<Hit>> {
        let mut out = Vec::new();
        for series in self.followed_series(20)? {
            let conn = self.conn.read();
            let last: Option<(String, i64)> = conn
                .query_row(
                    "SELECT i.key, w.updated_at FROM watched w JOIN items i ON i.key = w.key
                     WHERE w.watched = 1 AND i.kind = 2 AND i.category = ?1
                     ORDER BY i.season DESC, i.episode DESC LIMIT 1",
                    [&series],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let Some((key, seen_at)) = last else { continue };
            let Some(next) = db::next_episode(&conn, &key)? else {
                continue;
            };
            let fresh: bool = conn.query_row(
                "SELECT ?2 < coalesce(added, 0)
                    AND NOT EXISTS (SELECT 1 FROM watched WHERE key = ?1 AND watched = 1)
                    AND NOT EXISTS (SELECT 1 FROM resume WHERE key = ?1)
                 FROM items WHERE key = ?1",
                params![next.key, seen_at],
                |r| r.get(0),
            )?;
            if fresh {
                out.push(next);
            }
            if out.len() == limit {
                break;
            }
        }
        Ok(out)
    }

    /// Home's "Coming up": the followed series whose next episode TMDB dates (its `next_episode_to_air`, asked once
    /// a day per series): the series, the air date ("2026-12-14"), season and number. Only series whose page
    /// matched TMDB before (its cached answer names the id); one TMDB can't answer is left out.
    pub async fn coming_up(&self, tmdb: &tmdb::Tmdb) -> Result<Vec<(Hit, String, u32, u32)>> {
        let mut out = Vec::new();
        for series in self.followed_series(20)? {
            let id: Option<i64> = self
                .conn
                .read()
                .query_row(
                    "SELECT json_extract(data, '$.id') FROM tmdb WHERE key = ?1",
                    [&series],
                    |r| r.get(0),
                )
                .optional()?
                .flatten();
            let (Some(id), Some(hit)) = (id, self.item(&series)?) else {
                continue;
            };
            let Ok(v) = tmdb.tv(&self.conn, id as u64).await else {
                continue;
            };
            let n = &v["next_episode_to_air"];
            if let Some(date) = n["air_date"].as_str().filter(|d| !d.is_empty()) {
                let num = |k: &str| n[k].as_u64().unwrap_or(0) as u32;
                out.push((
                    hit,
                    date.to_string(),
                    num("season_number"),
                    num("episode_number"),
                ));
            }
        }
        out.sort_by(|a, b| a.1.cmp(&b.1));
        Ok(out)
    }

    /// Home's "Because you watched X": the movie or series watched to the end last (an episode counts for its
    /// series), and TMDB's recommendations for it that the catalogue has (its page's answer, asked now when it was
    /// never opened). None when nothing was finished or nothing matches.
    pub async fn because(
        &self,
        tmdb: &tmdb::Tmdb,
        limit: usize,
    ) -> Result<Option<(Hit, Vec<Hit>)>> {
        let last: Option<String> = self
            .conn
            .read()
            .query_row(
                "SELECT CASE i.kind WHEN 2 THEN i.category ELSE i.key END
                 FROM watched w JOIN items i ON i.key = w.key
                 WHERE w.watched = 1 AND (i.kind = 1 OR (i.kind = 2 AND i.category LIKE 'series:%'))
                 ORDER BY w.updated_at DESC LIMIT 1",
                [],
                |r| r.get(0),
            )
            .optional()?;
        let Some(title) = last.map(|k| self.item(&k)).transpose()?.flatten() else {
            return Ok(None);
        };
        if let Err(e) = self.details(&title.key, Some(tmdb)).await {
            tracing::warn!("because you watched: {e}");
        }
        let similar = self.similar(&title.key, limit)?;
        Ok((!similar.is_empty()).then_some((title, similar)))
    }

    /// Home's "Trending this week": TMDB's trending films and series that the catalogue has, TMDB's order (hidden
    /// groups left out, each title once), at most `limit`.
    pub async fn trending(
        &self,
        tmdb: &tmdb::Tmdb,
        language: &str,
        limit: usize,
    ) -> Result<Vec<Hit>> {
        let v = tmdb.trending(&self.conn, language).await?;
        let refs = tmdb::listed(&v, false)
            .into_iter()
            .map(|l| l.title)
            .collect();
        let conn = self.conn.read();
        let foreign = self.foreign(&conn)?;
        Ok(sink(
            &conn,
            &foreign,
            in_catalogue(&conn, &foreign, refs, "", usize::MAX)?,
            limit,
        )?)
    }

    /// Discover: TMDB's popular films or [series] of a genre (None: this week's trending of that kind), each with the
    /// catalogue's title when it has one (hidden groups left out).
    pub async fn discover(
        &self,
        tmdb: &tmdb::Tmdb,
        series: bool,
        genre: Option<u32>,
        language: &str,
    ) -> Result<Vec<(tmdb::Listed, Option<Hit>)>> {
        let list = match genre {
            Some(_) => tmdb::listed(
                &tmdb.discover(&self.conn, series, genre, language).await?,
                series,
            ),
            None => tmdb::listed(&tmdb.trending(&self.conn, language).await?, series)
                .into_iter()
                .filter(|l| l.title.series == series)
                .collect(),
        };
        let conn = self.conn.read();
        let foreign = self.foreign(&conn)?;
        let first = foreign.order_sql("i.");
        let mut out = list
            .into_iter()
            .map(|l| {
                let kind = if series { Kind::Series } else { Kind::Movie };
                let hit = db::find_title(
                    &conn,
                    kind,
                    &[&l.title.title, &l.title.original],
                    l.title.year,
                    &first,
                )?;
                Ok((l, hit))
            })
            .collect::<Result<Vec<_>>>()?;
        // Titles the catalogue has only in a foreign language go after the rest, TMDB's order otherwise.
        out.sort_by_key(|(_, h)| {
            h.as_ref()
                .is_some_and(|h| foreign.title(h.kind as i64, &h.category, &h.name))
        });
        Ok(out)
    }

    /// TMDB's genres of films or [series] for Discover's chips: (id, name in `language`).
    pub async fn tmdb_genres(
        &self,
        tmdb: &tmdb::Tmdb,
        series: bool,
        language: &str,
    ) -> Result<Vec<(u32, String)>> {
        Ok(tmdb::genre_list(
            &tmdb.genres(&self.conn, series, language).await?,
        ))
    }

    /// Where a title the catalogue may not have streams in `region`, by its TMDB id (tmdb::watch_providers).
    pub async fn watch_by_id(
        &self,
        tmdb: &tmdb::Tmdb,
        series: bool,
        id: u64,
        region: &str,
    ) -> Result<Option<(String, Vec<tmdb::Service>)>> {
        let v = tmdb.providers(&self.conn, series, id).await?;
        Ok(tmdb::watch_providers(&v, region))
    }

    /// The start page's service tiles: per group name, the logo of the streaming service it is named after in
    /// `region` (tmdb::service_logo), '' when none.
    pub async fn service_logos(
        &self,
        tmdb: &tmdb::Tmdb,
        region: &str,
        groups: &[String],
    ) -> Result<Vec<String>> {
        let v = tmdb.services(&self.conn, region).await?;
        Ok(groups
            .iter()
            .map(|g| tmdb::service_logo(&v, g).unwrap_or_default())
            .collect())
    }

    /// A person's page (a name on a movie's or series' page): their films and series that the catalogue has, newest
    /// first, at most `limit`. Asks TMDB once per 30 days per person (tmdb::Tmdb::person).
    pub async fn person(&self, id: u64, tmdb: &tmdb::Tmdb, limit: usize) -> Result<Vec<Hit>> {
        let v = tmdb.person(&self.conn, id).await?;
        let refs = tmdb::person_titles(&v);
        let conn = self.conn.read();
        Ok(in_catalogue(&conn, &self.foreign(&conn)?, refs, "", limit)?)
    }

    /// The URL to play an item (live: `.ts` by default, `m3u8` when the watchdog asks; VOD: its container).
    /// The catch-up URL for a programme of a live channel (from `start` to `stop`, UTC seconds), or None: no
    /// archive on this channel, the programme lies beyond its reach or hasn't started, or the provider isn't Xtream
    /// Codes (M3U catch-up templates are not supported yet). Holds credentials: straight to the player, never logged.
    pub fn catchup_url(&self, key: &str, start: i64, stop: i64) -> Result<Option<String>> {
        let Some(xc) = &self.xc else { return Ok(None) };
        let Some(id) = key
            .strip_prefix("live:")
            .and_then(|i| i.parse::<u64>().ok())
        else {
            return Ok(None);
        };
        let days: u32 = self
            .conn
            .read()
            .query_row(
                "SELECT archive_days FROM items WHERE key = ?1",
                [key],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let t = now();
        if days == 0 || start >= t || start < t - days as i64 * 86_400 {
            return Ok(None);
        }
        let offset = self
            .setting(SETTING_XC_OFFSET)?
            .and_then(|v| v.parse().ok())
            .unwrap_or(0);
        // Whole minutes, at least one; a programme still running is asked for up to now.
        let minutes = ((stop.min(t) - start + 59) / 60).max(1) as u32;
        Ok(Some(xc.catchup_url(id, start, minutes, offset)))
    }

    /// Reminders still to come (with the channel), soonest first; past ones are dropped on the way.
    pub fn reminders(&self) -> Result<Vec<Reminder>> {
        let conn = self.conn.lock();
        // Every device prunes by itself, so past ones aren't recorded as removed; their old removals go too.
        conn.execute("DELETE FROM reminders WHERE start < ?1", [now() - 3600])?;
        conn.execute(
            "DELETE FROM removed WHERE tbl = 'reminders' AND CAST(k2 AS INTEGER) < ?1",
            [now() - 3600],
        )?;
        let mut st = conn.prepare_cached(
            "SELECT item_key, start, stop, title FROM reminders WHERE start >= ?1 ORDER BY start",
        )?;
        let rows = st.query_map([now() - 3600], |r| {
            Ok(Reminder {
                item_key: r.get(0)?,
                start: r.get(1)?,
                stop: r.get(2)?,
                title: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Sets (or with `on` false, clears) a reminder for a programme of a live channel.
    pub fn set_reminder(&self, r: &Reminder, on: bool) -> Result<()> {
        let conn = self.conn.lock();
        if on {
            conn.execute(
                "INSERT INTO reminders (item_key, start, stop, title, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT (item_key, start) DO UPDATE SET stop = ?3, title = ?4, updated_at = ?5",
                params![r.item_key, r.start, r.stop, r.title, now()],
            )?;
            db::unmark_removed(&conn, "reminders", &r.item_key, &r.start.to_string())?;
        } else {
            db::remove_user_row(
                &conn,
                "DELETE FROM reminders WHERE item_key = ?1 AND start = CAST(?2 AS INTEGER)",
                "reminders",
                &r.item_key,
                Some(&r.start.to_string()),
            )?;
        }
        Ok(())
    }

    /// The series rules (the TV section's Every episode list), by channel and title.
    pub fn series_rules(&self) -> Result<Vec<SeriesRule>> {
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(
            "SELECT item_key, title, record FROM series_rules ORDER BY title COLLATE NOCASE, item_key, record",
        )?;
        let rows = st.query_map([], |r| {
            Ok(SeriesRule {
                item_key: r.get(0)?,
                title: r.get(1)?,
                record: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The series rules as [Library::series_rules] lists them, each with its channel as [Library::item] reads it (None
    /// when gone from the catalogue): one query for the whole list instead of one item lookup per rule.
    pub fn series_rules_with_channels(&self) -> Result<Vec<(SeriesRule, Option<Hit>)>> {
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(&format!(
            "SELECT r.item_key, r.title, r.record, {} FROM series_rules r LEFT JOIN items i ON i.key = r.item_key
             ORDER BY r.title COLLATE NOCASE, r.item_key, r.record",
            db::HIT_COLS
        ))?;
        let rows = st.query_map([], |r| {
            let rule = SeriesRule {
                item_key: r.get(0)?,
                title: r.get(1)?,
                record: r.get(2)?,
            };
            // The LEFT JOIN leaves the item's columns NULL when the channel is gone (its key is never NULL otherwise).
            let channel = match r.get::<_, Option<String>>(3)? {
                Some(_) => Some(db::hit_at(r, 3)?),
                None => None,
            };
            Ok((rule, channel))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Adds (or with `on` false, removes) a series rule. Removing keeps what it already set (the reminders and
    /// planned recordings stay, each removable by itself).
    pub fn set_series_rule(&self, r: &SeriesRule, on: bool) -> Result<()> {
        let conn = self.conn.lock();
        if on {
            conn.execute(
                "INSERT OR REPLACE INTO series_rules (item_key, title, record, updated_at) VALUES (?1, ?2, ?3, ?4)",
                params![r.item_key, r.title, r.record, now()],
            )?;
        } else {
            conn.execute(
                "DELETE FROM series_rules WHERE item_key = ?1 AND title = ?2 AND record = ?3",
                params![r.item_key, r.title, r.record],
            )?;
        }
        Ok(())
    }

    /// The rules' programmes starting in the next `horizon` seconds that still need their reminder or recording:
    /// the app sets them through its usual paths (notifications, alarms, lead and lag). A reminder the user turned
    /// off stays off (its removal record); a recording counts as planned by its start with the lead (`lead`
    /// seconds earlier), in any state, so a skipped one isn't planned again.
    pub fn series_rule_due(
        &self,
        lead: i64,
        horizon: i64,
    ) -> Result<Vec<(SeriesRule, epg::Programme)>> {
        let rules = self.series_rules()?;
        let conn = self.conn.read();
        let t = now();
        let mut out = Vec::new();
        for rule in rules {
            for p in epg::titled(&conn, &rule.item_key, &rule.title, t, t + horizon)? {
                let start = p.start.to_string();
                let done: bool = if rule.record {
                    conn.query_row(
                        "SELECT EXISTS (SELECT 1 FROM recordings WHERE item_key = ?1 AND start = ?2)
                             OR EXISTS (SELECT 1 FROM removed WHERE tbl = 'recordings' AND k1 = ?1 AND k2 = ?3)",
                        params![rule.item_key, p.start - lead, (p.start - lead).to_string()],
                        |r| r.get(0),
                    )?
                } else {
                    conn.query_row(
                        "SELECT EXISTS (SELECT 1 FROM reminders WHERE item_key = ?1 AND start = ?2)
                             OR EXISTS (SELECT 1 FROM removed WHERE tbl = 'reminders' AND k1 = ?1 AND k2 = ?3)",
                        params![rule.item_key, p.start, start],
                        |r| r.get(0),
                    )?
                };
                if !done {
                    out.push((rule.clone(), p));
                }
            }
        }
        Ok(out)
    }

    /// Fetches Pluto TV's channels into the catalogue (free.rs); Pluto unreachable keeps the previous ones (logged).
    /// Separate from [sync] so a provider sync never waits for Pluto, and tests of the sync stay off the network.
    pub async fn sync_pluto(&self) -> Result<()> {
        if self.profile.source != SourceKind::None {
            crate::free::sync(&self.conn).await?;
            epg::rebuild_matches(&mut self.conn.lock(), now())?;
        }
        Ok(())
    }

    /// Makes [stream_url] ready for `key`: a Pluto channel needs a session (free.rs); call before playing, recording or
    /// casting. Nothing to do for any other item.
    pub async fn prepare_stream(&self, key: &str) -> Result<()> {
        Ok(crate::free::prepare(key).await?)
    }

    pub fn stream_url(&self, key: &str, live_ext: &str) -> Result<String> {
        // Free TV first: its keys aren't the provider's (an Xtream Codes profile would read them as stream ids).
        if key.starts_with("free:pluto:") {
            return Ok(crate::free::pluto_url(key)?);
        }
        if key.starts_with(crate::free::PREFIX) {
            let conn = self.conn.read();
            return Ok(conn.query_row("SELECT url FROM items WHERE key = ?1", [key], |r| r.get(0))?);
        }
        if let Some(xc) = &self.xc {
            let (prefix, id) = key.split_once(':').unwrap_or(("", ""));
            let id: u64 = id
                .parse()
                .map_err(|_| LibraryError::NoProfile(key.to_string()))?;
            if prefix == "live" {
                return Ok(xc.stream_url(Kind::Live, id, live_ext));
            }
            // Movies and episodes use their own container (mp4, mkv …); fall back to the panel's usual default.
            let ext: String = self
                .conn
                .read()
                .query_row("SELECT ext FROM items WHERE key = ?1", [key], |r| r.get(0))
                .optional()?
                .filter(|e: &String| !e.is_empty())
                .unwrap_or_else(|| {
                    if prefix == "movie" {
                        "mkv".into()
                    } else {
                        "mp4".into()
                    }
                });
            let kind = if prefix == "movie" {
                Kind::Movie
            } else {
                Kind::Episode
            };
            return Ok(xc.stream_url(kind, id, &ext));
        }
        let conn = self.conn.read();
        let url: String =
            conn.query_row("SELECT url FROM items WHERE key = ?1", [key], |r| r.get(0))?;
        Ok(db::fill_secrets(&url, &self.secret_refs()))
    }
}

/// Profile settings keys (values are strings).
pub const SETTING_BUFFER: &str = "buffer_preset";
pub const SETTING_ADAPTIVE: &str = "adaptive_buffer";
pub const SETTING_TIMESHIFT: &str = "timeshift_secs";
/// Hours added to the times of the provider's guide (some providers send local time as UTC); Settings → Guide.
pub const SETTING_GUIDE_OFFSET: &str = "guide_offset_hours";
/// M3U profiles: the playlist header's guide URL (templated).
pub const SETTING_M3U_TVG: &str = "m3u_tvg_url";
/// Xtream Codes: the server's clock against UTC in seconds (from the last sync), for catch-up URLs.
pub const SETTING_XC_OFFSET: &str = "xc_time_offset";
/// Xtream Codes: when the account ends (unix seconds, empty = never) and how many streams it may play at once, as the
/// last sync read them, so Settings can show them before the next one.
pub const SETTING_ACCOUNT_EXPIRES: &str = "account_expires";
pub const SETTING_ACCOUNT_LIMIT: &str = "account_limit";
/// When the last sync finished (unix seconds), and how old it may get ([Library::sync_due]).
const SETTING_SYNCED_AT: &str = "synced_at";
const SYNC_EVERY_SECS: i64 = 6 * 3600;

/// One episode on a series' page ([Library::episode_guide]).
#[derive(Debug, Clone)]
pub struct Episode {
    pub hit: Hit,
    pub season: u32,
    pub number: u32,
    /// Where it was left and its length (seconds); 0 when not started or finished.
    pub position: u32,
    pub duration: u32,
    /// TMDB's name, plot and still; empty without TMDB.
    pub facts: tmdb::EpisodeFacts,
}

/// A genre's group id prefix ([Library::genres]): "genre:Drama".
pub const GENRE: &str = "genre:";

/// A provider group narrowed to one genre or decade (the library page's rows and the All titles chips), passed
/// around as a group id so every list that takes a group (ItemsScreen, paging, sort) takes it too:
/// `facet:genre␟<Genre>␟<group id>` or `facet:decade␟<1990>␟<group id>`, split by [FACET_SEP] (ASCII's unit
/// separator), which neither a genre nor an M3U group name (the playlist's text) holds, unlike a colon.
pub const FACET: &str = "facet:";
pub const FACET_SEP: char = '\u{1f}';

#[derive(Debug, PartialEq)]
pub enum Facet<'a> {
    All,
    Genre(&'a str),
    Decade(u32),
}

/// WHERE terms for a facet: ?5 a genre ('' = any; found as a whole item of the ", " list, so "Drama" doesn't
/// match "Docudrama"; instr, not LIKE: exact case, no wildcards), ?6 a decade's first year (0 = any).
const FACET_SQL: &str = "(?5 = '' OR instr(', ' || genre || ',', ', ' || ?5 || ',') > 0)
     AND (?6 = 0 OR (year >= ?6 AND year < ?6 + 10))";

impl<'a> Facet<'a> {
    /// Splits a (maybe faceted) group id into the facet and the plain group id; an unknown form is a plain id.
    pub fn parse(id: &'a str) -> (Facet<'a>, &'a str) {
        let Some(rest) = id.strip_prefix(FACET) else {
            return (Facet::All, id);
        };
        let mut parts = rest.splitn(3, FACET_SEP);
        match (parts.next(), parts.next(), parts.next()) {
            (Some("genre"), Some(g), Some(c)) => (Facet::Genre(g), c),
            (Some("decade"), Some(d), Some(c)) => match d.parse() {
                Ok(d) => (Facet::Decade(d), c),
                Err(_) => (Facet::All, id),
            },
            _ => (Facet::All, id),
        }
    }

    fn sql_params(&self) -> (&'a str, u32) {
        match *self {
            Facet::All => ("", 0),
            Facet::Genre(g) => (g, 0),
            Facet::Decade(d) => ("", d),
        }
    }
}
/// The content countries the user switched off, comma-separated ([Library::set_country_hidden]).
pub const SETTING_HIDDEN_COUNTRIES: &str = "hidden_countries";

/// One guide source as Settings → Guide shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct GuideSource {
    pub id: i64,
    /// The URL for extra sources (credentials templated out); empty for the provider's built-in guide.
    pub url: String,
    pub builtin: bool,
    pub last_fetch: i64,
    /// Empty when the last import worked, else what went wrong.
    pub status: String,
    pub channels: u32,
    pub programmes: u32,
    /// How many of the profile's channels show this source's programmes.
    pub matched: u32,
    /// Hours added to this source's times (the provider's: [SETTING_GUIDE_OFFSET]).
    pub offset_hours: i64,
}

/// What [Library::download_if_changed] fetched: the temp file and the server's two change markers.
struct Download {
    file: PathBuf,
    etag: String,
    modified: String,
}

const CONNECT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(20);
/// Between two pieces of a download.
const READ_TIMEOUT: std::time::Duration =
    std::time::Duration::from_secs(if cfg!(test) { 2 } else { 60 });
/// Bytes over the wire (the biggest known guide is 20 MB packed).
const MAX_DOWNLOAD: u64 = 500 << 20;
/// A guide is refreshed when it is this old; the streaming services' files reach a day or less ahead.
const GUIDE_MAX_AGE: i64 = 12 * 3600;
const GUIDE_MAX_AGE_SHORT: i64 = 6 * 3600;

/// The built-in guide's row in epg_sources (its real URL holds the login and is built when needed).
const BUILTIN: &str = "builtin";

/// A reminder for a guide programme (user data): the channel, start and stop (UTC seconds) and the title.
#[derive(Debug, Clone, PartialEq)]
pub struct Reminder {
    pub item_key: String,
    pub start: i64,
    pub stop: i64,
    pub title: String,
}

/// A series rule (user data, this device): every programme titled `title` on channel `item_key` gets a reminder,
/// or with `record` a recording.
#[derive(Debug, Clone, PartialEq)]
pub struct SeriesRule {
    pub item_key: String,
    pub title: String,
    pub record: bool,
}

/// One stream_health row.
#[derive(Debug, Clone, PartialEq)]
pub struct HealthEntry {
    pub at: i64,
    pub key: String,
    pub name: String,
    pub trigger: String,
    pub attempts: u32,
    pub recovered: bool,
    pub secs: u32,
}

/// How many stream_health rows are kept (older ones are pruned on insert).
const HEALTH_KEEP: i64 = 2000;

fn due(s: &GuideSource) -> bool {
    let max = if s.url.contains("//i.mjh.nz/") {
        GUIDE_MAX_AGE_SHORT
    } else {
        GUIDE_MAX_AGE
    };
    now() - s.last_fetch >= max
}

impl Library {
    /// The provider's own guide URL: Xtream Codes xmltv.php, or the M3U header's url-tvg; None for M3U files without.
    fn builtin_guide_url(&self) -> Result<Option<String>> {
        if let Some(xc) = &self.xc {
            return Ok(Some(xc.xmltv_url()));
        }
        Ok(self
            .setting(SETTING_M3U_TVG)?
            .map(|u| db::fill_secrets(&u, &self.secret_refs())))
    }

    /// The guide sources, the provider's first (its row is created as soon as the provider offers a guide).
    pub fn guide_sources(&self) -> Result<Vec<GuideSource>> {
        let provider = self
            .setting(SETTING_GUIDE_OFFSET)?
            .and_then(|h| h.parse().ok())
            .unwrap_or(0);
        if self.builtin_guide_url()?.is_some() {
            self.conn.lock().execute(
                "INSERT OR IGNORE INTO epg_sources (url, builtin, updated_at) VALUES (?1, 1, ?2)",
                params![BUILTIN, now()],
            )?;
        }
        let conn = self.conn.read();
        let mut st = conn.prepare_cached(
            // matched: a channel's programmes come from one source, so any one of them names it.
            "SELECT s.id, s.url, s.builtin, s.last_fetch, s.status, s.channels, s.programmes, coalesce(m.n, 0), s.offset_hours
             FROM epg_sources s LEFT JOIN (
               SELECT (SELECT p.source FROM programmes p WHERE p.channel = e.channel ORDER BY p.start DESC LIMIT 1) src,
                 count(*) n FROM item_epg e GROUP BY src) m ON m.src = s.id
             ORDER BY s.builtin DESC, s.id",
        )?;
        let rows = st.query_map([], |r| {
            let builtin: bool = r.get(2)?;
            Ok(GuideSource {
                id: r.get(0)?,
                url: if builtin { String::new() } else { r.get(1)? },
                builtin,
                last_fetch: r.get(3)?,
                status: r.get(4)?,
                channels: r.get(5)?,
                programmes: r.get(6)?,
                matched: r.get(7)?,
                offset_hours: if builtin { provider } else { r.get(8)? },
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Adds an extra XMLTV URL (imported on the next refresh). Credentials in it are templated out on disk.
    pub fn add_guide_url(&self, url: &str) -> Result<()> {
        self.conn.lock().execute(
            "INSERT OR IGNORE INTO epg_sources (url, builtin, updated_at) VALUES (?1, 0, ?2)",
            params![db::template_secrets(url.trim(), &self.secret_refs()), now()],
        )?;
        Ok(())
    }

    /// An extra source's own time offset in hours (applied by the next refresh).
    pub fn set_guide_offset(&self, id: i64, hours: i64) -> Result<()> {
        self.conn.lock().execute(
            "UPDATE epg_sources SET offset_hours = ?2, updated_at = ?3 WHERE id = ?1 AND builtin = 0",
            params![id, hours, now()],
        )?;
        Ok(())
    }

    /// Removes an extra source and its programmes (the provider's built-in guide can't be removed).
    pub fn remove_guide_source(&self, id: i64) -> Result<()> {
        let mut conn = self.conn.lock();
        conn.execute("DELETE FROM programmes_fts WHERE rowid IN (SELECT id FROM programmes WHERE source = ?1)", [id])?;
        conn.execute("DELETE FROM programmes WHERE source = ?1", [id])?;
        conn.execute("DELETE FROM epg_names WHERE channel IN (SELECT id FROM epg_channels WHERE source = ?1)", [id])?;
        conn.execute("DELETE FROM epg_channels WHERE source = ?1", [id])?;
        conn.execute(
            "DELETE FROM epg_sources WHERE id = ?1 AND builtin = 0",
            [id],
        )?;
        epg::rebuild_matches(&mut conn, now())?;
        Ok(())
    }

    /// Downloads and imports the guide sources that are due, or with `force` every one (the provider's first), keeps
    /// `days_ahead` days (and 2 back), prunes, and rebuilds the channel matches. A failing source keeps its previous
    /// data and records the error.
    pub async fn refresh_guide(&self, days_ahead: i64, force: bool) -> Result<Vec<GuideSource>> {
        let sources = self.guide_sources()?;
        // What a source's stored rows depend on besides its file: while this is the same as at its last import, an
        // unchanged file needs no new import. The day is in it because the kept window moves.
        let with = format!(
            "{} {days_ahead} {} {:?}",
            now() / 86_400,
            epg::wanted_hash(&self.conn.lock())?,
            sources.iter().map(|s| s.id).collect::<Vec<_>>()
        );
        for src in &sources {
            if !force && !due(src) {
                continue;
            }
            let url = if src.builtin {
                self.builtin_guide_url()?.unwrap_or_default()
            } else {
                db::fill_secrets(&src.url, &self.secret_refs())
            };
            let with = format!("{with} {}", src.offset_hours);
            let (etag, modified): (String, String) = self.conn.lock().query_row(
                "SELECT etag, last_modified FROM epg_sources WHERE id = ?1 AND imported_with = ?2
                 UNION ALL SELECT '', '' LIMIT 1",
                params![src.id, with],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?;
            let name = format!("guide-{}.xml", src.id);
            let outcome = match self
                .download_if_changed(&url, &name, &etag, &modified)
                .await
            {
                Ok(None) => Ok(None),
                Ok(Some(d)) => {
                    let r = std::fs::File::open(&d.file)
                        .map_err(LibraryError::from)
                        .and_then(|f| self.import_guide(src.id, f, days_ahead, src.offset_hours));
                    let _ = std::fs::remove_file(&d.file);
                    r.map(|st| Some((st, d)))
                }
                Err(e) => Err(e),
            };
            let conn = self.conn.lock();
            match outcome {
                Ok(None) => conn.execute(
                    "UPDATE epg_sources SET last_fetch = ?2, status = '', updated_at = ?2 WHERE id = ?1",
                    params![src.id, now()],
                )?,
                Ok(Some((st, d))) => conn.execute(
                    "UPDATE epg_sources SET last_fetch = ?2, status = '', channels = ?3, programmes = ?4, updated_at = ?2,
                       etag = ?5, last_modified = ?6, imported_with = ?7 WHERE id = ?1",
                    params![src.id, now(), st.channels as i64, st.programmes as i64, d.etag, d.modified, with],
                )?,
                Err(e) => conn.execute(
                    "UPDATE epg_sources SET status = ?2, updated_at = ?3 WHERE id = ?1",
                    params![src.id, e.to_string(), now()],
                )?,
            };
        }
        {
            let mut conn = self.conn.lock();
            epg::prune(&conn, now(), 2)?;
            epg::rebuild_matches(&mut conn, now())?;
        }
        self.guide_sources()
    }

    /// Imports one downloaded guide file (epg::import's steps), holding the database lock only for the first read and
    /// for each write step, never while parsing: the app's sync calls (settings, now/next) run on its UI thread and
    /// waited for whole imports before, which froze a TV box for many seconds. Between the steps the guide is
    /// half-updated (owner decision). Debugging a slow import: time the parse and the write steps separately.
    fn import_guide(
        &self,
        source: i64,
        file: std::fs::File,
        days_ahead: i64,
        offset_hours: i64,
    ) -> Result<epg::ImportStats> {
        let (plan, path) = {
            let conn = self.conn.lock();
            let path = conn.path().unwrap_or_default().to_string();
            (epg::ImportPlan::read(&conn, source, now())?, path)
        };
        let mut guide = plan.parse(file, 2, days_ahead, offset_hours * 3600)?;
        epg::pause_checkpoints(&self.conn.lock(), true)?;
        let written = (|| {
            while !guide.write_step(&mut self.conn.lock())? {}
            Ok::<_, LibraryError>(())
        })();
        epg::pause_checkpoints(&self.conn.lock(), false)?;
        // The one checkpoint after the steps (epg::pause_checkpoints) on a connection of its own, so it doesn't hold
        // the app's lock either; PASSIVE copies what it can without waiting for anyone. Failing is harmless: the
        // next commit's automatic checkpoint catches up.
        if !path.is_empty()
            && let Ok(c) = rusqlite::Connection::open(&path)
        {
            let _ = c.pragma_update(None, "wal_checkpoint", "PASSIVE");
        }
        written.map(|()| guide.stats)
    }

    /// Whether a guide source was never imported or is too old (the app checks hourly and after each sync).
    pub fn guide_due(&self) -> Result<bool> {
        Ok(self.guide_sources()?.iter().any(due))
    }

    /// Guide channels that an unmatched item may be (epg::suggest).
    pub fn suggest_guide_channels(&self, key: &str, limit: usize) -> Result<Vec<(String, String)>> {
        Ok(epg::suggest(&self.conn.read(), key, limit)?)
    }

    /// The items mapped by hand: key, name, guide channel's name.
    pub fn mapped_channels(&self) -> Result<Vec<(String, String, String)>> {
        Ok(epg::mapped(&self.conn.read())?)
    }

    pub fn now_next(
        &self,
        keys: &[String],
    ) -> Result<Vec<(Option<epg::Programme>, Option<epg::Programme>)>> {
        Ok(epg::now_next(&self.conn.read(), keys, now())?)
    }

    /// What runs at `at` on the live channels, favourites first (epg::on_at): Home's "on now" rows.
    pub fn on_at(
        &self,
        at: i64,
        genre: Option<epg::Genre>,
        limit: usize,
    ) -> Result<Vec<(epg::Programme, db::Hit)>> {
        Ok(epg::on_at(&self.conn.read(), at, genre, limit)?)
    }

    /// Films of the last days on channels with catch-up (epg::missed): Home's "Missed it?".
    pub fn missed(&self, limit: usize) -> Result<Vec<(epg::Programme, db::Hit)>> {
        Ok(epg::missed(&self.conn.read(), now(), limit)?)
    }

    /// The Sport page (sport::listing): what is on now and in the next `days`, with the fixtures of the free lists
    /// (fixtures.rs; football-data.org only with the user's `football_data` token) placed on the channels whose guide
    /// names both teams. The fixtures are fetched before the database is locked, so a slow API never blocks it.
    pub async fn sport(
        &self,
        football_data: Option<&str>,
        days: i64,
    ) -> Result<Vec<crate::sport::Event>> {
        let now = now();
        let to = now + days * 86_400;
        // From 2 h back: a match that kicked off then may still run (sport::listing keeps it until kick-off + 2 h).
        let fixtures = crate::fixtures::upcoming(
            crate::fixtures::OPENLIGADB,
            crate::fixtures::FOOTBALL_DATA,
            football_data,
            now,
            now - 2 * 3600,
            to,
        )
        .await;
        let conn = self.conn.read();
        let follow = db::followed(&conn)?;
        Ok(crate::sport::listing(&conn, now, to, &fixtures, &follow)?)
    }

    /// Follows (`on`) or unfollows a team, competition or word on the Sport page (db::set_followed).
    pub fn set_followed(&self, kind: db::Follow, name: &str, on: bool) -> Result<()> {
        Ok(db::set_followed(&self.conn.lock(), kind, name, on)?)
    }

    /// Whether `name` (in any spelling that folds alike) is followed as `kind`: the Sport page's Follow/Unfollow.
    pub fn follows(&self, kind: db::Follow, name: &str) -> Result<bool> {
        Ok(db::follows(&self.conn.read(), kind, name)?)
    }

    /// What the user follows on the Sport page, by kind and name (db::followed).
    pub fn followed(&self) -> Result<Vec<(db::Follow, String)>> {
        Ok(db::followed(&self.conn.read())?
            .into_iter()
            .filter(|(k, _)| !matches!(k, db::Follow::Series | db::Follow::Search))
            .collect())
    }

    /// A random unwatched pick of `kind` leaning to the better rated (db::surprise): "Surprise me".
    pub fn surprise(&self, kind: db::Kind) -> Result<Option<db::Hit>> {
        Ok(db::surprise(&self.conn.read(), kind, now())?)
    }

    /// "What should I watch?": up to `count` unseen movies or series matching `mood`. When `max_minutes` is set for
    /// movies, checks each candidate's runtime via [Self::details] (cached TMDB / panel answers) one after another
    /// and stops as soon as `count` fit; titles with unknown runtime or failed details only fill in at the end.
    /// Without `max_minutes` (or for series, which ignore it) no network is asked.
    pub async fn pick(
        &self,
        kind: db::Kind,
        mood: db::Mood,
        max_minutes: Option<u32>,
        tmdb: Option<&tmdb::Tmdb>,
        count: usize,
    ) -> Result<Vec<(Hit, Option<u32>)>> {
        if !matches!(kind, Kind::Movie | Kind::Series) || count == 0 {
            return Ok(Vec::new());
        }
        let max_secs = if kind == Kind::Movie {
            max_minutes.map(|m| m.saturating_mul(60))
        } else {
            None
        };
        let Some(limit_secs) = max_secs else {
            let hits = db::picks(&self.conn.read(), kind, mood, count)?;
            return Ok(hits.into_iter().map(|h| (h, None)).collect());
        };
        // Draw ~12 candidates and drop the DB guard before awaiting details.
        let candidates = db::picks(&self.conn.read(), kind, mood, count.max(12))?;
        let mut fits = Vec::with_capacity(count);
        let mut unknown = Vec::new();
        for hit in candidates {
            let duration = self
                .details(&hit.key, tmdb)
                .await
                .ok()
                .and_then(|d| d.duration_secs)
                .filter(|&s| s >= 60);
            match duration {
                Some(secs) if secs <= limit_secs => {
                    fits.push((hit, Some(secs)));
                    if fits.len() >= count {
                        break;
                    }
                }
                Some(_) => {} // known to be longer than the limit: skip
                None => unknown.push((hit, None)),
            }
        }
        if fits.len() < count {
            fits.extend(unknown.into_iter().take(count - fits.len()));
        }
        Ok(fits)
    }

    /// The Premiumize cloud as a library (premiumize::library), titles in a language the user doesn't speak (by
    /// their letters: cloud files have no group) marked and after the others, newest first otherwise.
    pub fn cloud_library(
        &self,
        files: &[crate::premiumize::CloudFile],
    ) -> Result<crate::premiumize::CloudLibrary> {
        let mut lib = crate::premiumize::library(files);
        let foreign = self.foreign(&self.conn.read())?;
        for m in &mut lib.movies {
            m.foreign = foreign.title(-1, "", &m.title);
        }
        for s in &mut lib.shows {
            s.foreign = foreign.title(-1, "", &s.title);
        }
        lib.movies.sort_by_key(|m| m.foreign);
        lib.shows.sort_by_key(|s| s.foreign);
        Ok(lib)
    }

    /// A cloud title's poster, backdrop and plot from TMDB by its release title and year, cached like a page's
    /// answer (30 days) under `release:movie:<title>:<year>` / `release:series:<title>`; empty without a match.
    pub async fn cloud_art(
        &self,
        tmdb: &tmdb::Tmdb,
        title: &str,
        year: Option<u32>,
        series: bool,
    ) -> Result<(String, String, String)> {
        let folded = db::fold(title);
        let key = match (series, year) {
            (true, _) => format!("release:series:{folded}"),
            (false, Some(y)) => format!("release:movie:{folded}:{y}"),
            (false, None) => format!("release:movie:{folded}:"),
        };
        // details() cleans the name like a provider's: "Title (Year)" hands it the year.
        let name = match year {
            Some(y) => format!("{title} ({y})"),
            None => title.to_string(),
        };
        let w = tmdb::Wanted {
            key: &key,
            name: &name,
            series,
            id: None,
            release: true,
        };
        let d = tmdb.details(&self.conn, &w).await?;
        let data: Option<String> = self
            .conn
            .read()
            .query_row("SELECT data FROM tmdb WHERE key = ?1", [&key], |r| r.get(0))
            .optional()?;
        let poster = data
            .and_then(|d| serde_json::from_str(&d).ok())
            .map(|v| tmdb::poster(&v))
            .unwrap_or_default();
        Ok((poster, d.backdrop, d.plot))
    }

    /// Started, unfinished items whose key starts with `prefix` ("premiumize:": cloud files; "": everything), last
    /// watched first, with (position, duration).
    pub fn resumes(&self, prefix: &str) -> Result<Vec<(String, u32, u32)>> {
        Ok(db::resume_with_prefix(&self.conn.read(), prefix)?)
    }

    /// Home's spotlight for the local `day` (db::spotlight).
    pub fn spotlight(&self, day: i64) -> Result<Option<db::Hit>> {
        let conn = self.conn.read();
        Ok(db::spotlight(
            &conn,
            day,
            &self.foreign(&conn)?.order_sql("i."),
        )?)
    }

    pub fn guide_window(&self, keys: &[String], from: i64, to: i64) -> Result<Vec<epg::GuideRow>> {
        Ok(epg::window(&self.conn.read(), keys, from, to)?)
    }

    pub fn programme(&self, id: i64) -> Result<Option<epg::Programme>> {
        Ok(epg::programme(&self.conn.read(), id)?)
    }

    pub fn search_programmes(
        &self,
        query: &str,
        limit: usize,
        when: epg::When,
        category: Option<&str>,
    ) -> Result<Vec<(epg::Programme, Hit)>> {
        Ok(epg::search(
            &self.conn.read(),
            query,
            now(),
            limit,
            when,
            category,
        )?)
    }

    pub fn unmatched_channels(
        &self,
        limit: usize,
        offset: usize,
        query: &str,
    ) -> Result<Vec<(String, String)>> {
        Ok(epg::unmatched(&self.conn.read(), limit, offset, query)?)
    }

    pub fn find_guide_channels(&self, query: &str, limit: usize) -> Result<Vec<(String, String)>> {
        Ok(epg::find_channels(&self.conn.read(), query, limit)?)
    }

    pub fn map_channel(&self, item_key: &str, channel: Option<&str>) -> Result<()> {
        Ok(epg::map_channel(
            &mut self.conn.lock(),
            item_key,
            channel,
            now(),
        )?)
    }

    /// Logs one recovery episode (from the watchdog's Health command).
    pub fn record_health(
        &self,
        key: &str,
        trigger: &str,
        attempts: u32,
        recovered: bool,
        secs: u32,
    ) -> Result<()> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO stream_health (at, key, trigger, attempts, recovered, secs) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![now(), key, trigger, attempts, recovered, secs],
        )?;
        conn.execute(
            "DELETE FROM stream_health WHERE id <= (SELECT max(id) FROM stream_health) - ?1",
            [HEALTH_KEEP],
        )?;
        Ok(())
    }

    /// The newest stream_health rows first, with the item's current name.
    pub fn health(&self, limit: usize) -> Result<Vec<HealthEntry>> {
        let conn = self.conn.read();
        let mut stmt = conn.prepare_cached(
            "SELECT h.at, h.key, coalesce(i.name, h.key), h.trigger, h.attempts, h.recovered, h.secs
             FROM stream_health h LEFT JOIN items i ON i.key = h.key ORDER BY h.id DESC LIMIT ?1",
        )?;
        let rows = stmt.query_map([limit as i64], |r| {
            Ok(HealthEntry {
                at: r.get(0)?,
                key: r.get(1)?,
                name: r.get(2)?,
                trigger: r.get(3)?,
                attempts: r.get(4)?,
                recovered: r.get(5)?,
                secs: r.get(6)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// A number that moves with every row written to the profile's database (SQLite's own counters: this connection's
    /// changes, and the commits of any other, as a second program on the same file). Auto-sync asks it every 20 s and
    /// exports the user data only when it moved. Only good for comparing while this Library is open.
    pub fn changes(&self) -> Result<i64> {
        let conn = self.conn.lock();
        Ok(conn.query_row(
            "SELECT total_changes() + (SELECT data_version FROM pragma_data_version)",
            [],
            |r| r.get(0),
        )?)
    }

    /// The profile's user data as JSON (Settings → Streaming → Your data; crate::userdata).
    pub fn export_user_data(&self) -> Result<String> {
        Ok(crate::userdata::export(&self.conn.read())?)
    }

    /// Merges an exported file into this profile (newer rows win, a newer recorded removal removes a row). A guide
    /// mapping that came or went rebuilds the guide's matches (item_epg, what the guide, the player and the host's web
    /// API read), as map_channel does; else the old match showed until the next guide refresh.
    pub fn import_user_data(
        &self,
        json: &str,
    ) -> std::result::Result<crate::userdata::ImportCounts, crate::userdata::UserDataError> {
        let mut conn = self.conn.lock();
        let n = crate::userdata::import(&mut conn, json)?;
        if n.guide_map > 0 || n.guide_map_removed > 0 {
            epg::rebuild_matches(&mut conn, now())?;
        }
        db::settle_finished(&conn)?;
        drop(conn);
        self.mark_versions()?; // hidden groups may have come along
        Ok(n)
    }

    /// A profile setting, or None when never set.
    pub fn setting(&self, key: &str) -> Result<Option<String>> {
        Ok(self.conn.setting(key)?)
    }

    /// Never waits for a write in progress ([db::Db::set_setting]).
    pub fn set_setting(&self, key: &str, value: &str) -> Result<()> {
        Ok(self.conn.set_setting(key, value)?)
    }

    /// The buffer preset for an item: its own override, else the profile's preset, else Balanced.
    pub fn buffer_for(&self, key: &str) -> Result<crate::playback::BufferPreset> {
        let own: Option<String> = self
            .conn
            .read()
            .query_row(
                "SELECT buffer FROM stream_prefs WHERE key = ?1 AND buffer != ''",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        let preset = own.or(self.setting(SETTING_BUFFER)?).unwrap_or_default();
        Ok(crate::playback::BufferPreset::parse(&preset))
    }

    /// The item's own buffer override, if it has one.
    pub fn channel_buffer(&self, key: &str) -> Result<Option<crate::playback::BufferPreset>> {
        let own: Option<String> = self
            .conn
            .read()
            .query_row(
                "SELECT buffer FROM stream_prefs WHERE key = ?1 AND buffer != ''",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        Ok(own.map(|k| crate::playback::BufferPreset::parse(&k)))
    }

    /// Sets (Some) or clears (None: use the profile's preset) an item's buffer override.
    pub fn set_channel_buffer(
        &self,
        key: &str,
        preset: Option<crate::playback::BufferPreset>,
    ) -> Result<()> {
        self.conn.lock().execute(
            "INSERT INTO stream_prefs (key, prefer_hls, updated_at, buffer) VALUES (?1, 0, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET buffer = ?3, updated_at = ?2",
            params![key, now(), preset.map(|p| p.key()).unwrap_or_default()],
        )?;
        Ok(())
    }

    /// Adaptive mode: raises this item's buffer one step (stored as its override) and returns the new preset.
    pub fn raise_buffer(&self, key: &str) -> Result<crate::playback::BufferPreset> {
        let next = self.buffer_for(key)?.step_up();
        self.set_channel_buffer(key, Some(next))?;
        Ok(next)
    }

    /// The channel's last measured video bitrate in bit/s (0 = unknown).
    pub fn bitrate(&self, key: &str) -> Result<u64> {
        let v: Option<i64> = self
            .conn
            .read()
            .query_row(
                "SELECT bitrate FROM stream_prefs WHERE key = ?1",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        Ok(v.unwrap_or(0).max(0) as u64)
    }

    pub fn set_bitrate(&self, key: &str, bps: u64) -> Result<()> {
        self.conn.lock().execute(
            "INSERT INTO stream_prefs (key, prefer_hls, updated_at, bitrate) VALUES (?1, 0, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET bitrate = ?3, updated_at = ?2",
            params![key, now(), bps as i64],
        )?;
        Ok(())
    }

    /// Whether this channel last worked as HLS (false = TS, the default).
    pub fn prefer_hls(&self, key: &str) -> Result<bool> {
        let conn = self.conn.read();
        let v: Option<bool> = conn
            .query_row(
                "SELECT prefer_hls FROM stream_prefs WHERE key = ?1",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        Ok(v.unwrap_or(false))
    }

    pub fn set_prefer_hls(&self, key: &str, hls: bool) -> Result<()> {
        self.conn.lock().execute(
            "INSERT INTO stream_prefs (key, prefer_hls, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT (key) DO UPDATE SET prefer_hls = ?2, updated_at = ?3",
            params![key, hls, now()],
        )?;
        Ok(())
    }
}

/// The catalogue's items for titles TMDB named (recommendations, a person's credits), in their order, each once and
/// never `skip` (the page's own item), at most `limit`; matched by cleaned title and year (db::find_title), hidden
/// groups left out. Of several copies the one in a language the user speaks wins (`foreign`).
fn in_catalogue(
    conn: &rusqlite::Connection,
    foreign: &crate::lang::Foreign,
    refs: Vec<tmdb::TitleRef>,
    skip: &str,
    limit: usize,
) -> rusqlite::Result<Vec<Hit>> {
    let mut out: Vec<Hit> = Vec::new();
    for r in refs {
        if out.len() >= limit {
            break;
        }
        let kind = if r.series { Kind::Series } else { Kind::Movie };
        if let Some(h) = db::find_title(
            conn,
            kind,
            &[&r.title, &r.original],
            r.year,
            &foreign.order_sql("i."),
        )? && h.key != skip
            && !out.iter().any(|o| o.key == h.key)
        {
            out.push(h);
        }
    }
    Ok(out)
}

/// Foreign titles (lang.rs) after the others, the order otherwise kept, then the first `limit`: TMDB-ranked rows (all
/// matches first, so foreign ones early in TMDB's list can't crowd out spoken ones later in it). What the user marked
/// "Not interested" is left out.
fn sink(
    conn: &rusqlite::Connection,
    foreign: &crate::lang::Foreign,
    mut hits: Vec<Hit>,
    limit: usize,
) -> rusqlite::Result<Vec<Hit>> {
    let out: Vec<String> = db::listed_keys(conn, UserList::NotInterested)?;
    hits.retain(|h| !out.contains(&h.key));
    hits.sort_by_key(|h| foreign.title(h.kind as i64, &h.category, &h.name));
    hits.truncate(limit);
    Ok(hits)
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_xc::{MockXc, PASS, USER};

    fn tempdir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("gerdtv-lib-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    fn profile(source: SourceKind, server: &str) -> Profile {
        Profile {
            id: String::new(),
            name: "Test".into(),
            source,
            server: server.into(),
            user_agent: String::new(),
            max_connections: None,
            updated_at: 0,
            account: String::new(),
            removed_at: 0,
        }
    }

    /// The next Mediathek episode, over a season's end, named with its series and kept; none after the last or for a
    /// title without a series. The chain works from what the last answer kept, as autoplay goes on.
    #[tokio::test]
    async fn mediathek_episodes_follow_each_other() {
        use crate::catalogue::{Bases, series};
        let mock = gerdtv_testkit::mock_catalogue::MockCatalogue::start().await;
        let bases = Bases {
            ard: mock.ard(),
            arte: mock.arte(),
            zdf_site: mock.zdf_site(),
            zdf_api: mock.zdf_api(),
        };
        let dir = tempdir("next-show");
        let p = save_profile(&dir, profile(SourceKind::None, "")).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        let page = series(&bases, "ard:series:ard-ser-1").await.unwrap();
        let all: Vec<_> = page.seasons.iter().flat_map(|s| &s.episodes).collect();
        lib.keep_show(all[0]).unwrap();
        let mut at = format!("mediathek:{}", all[0].key);
        let mut seen = Vec::new();
        while let Some(next) = lib.next_show(&bases, &at).await.unwrap() {
            at = format!("mediathek:{}", next.key);
            seen.push(next.title);
        }
        assert_eq!(
            seen,
            [
                "Nordkrimi: Im Nebel".to_string(),
                "Nordkrimi: Sturmflut".to_string()
            ]
        );
        let film = crate::catalogue::Show {
            key: "ard:video:ard-vid-1".into(),
            ..Default::default()
        };
        lib.keep_show(&film).unwrap();
        for key in ["mediathek:ard:video:ard-vid-1", "mediathek:ard:video:no"] {
            assert_eq!(lib.next_show(&bases, key).await.unwrap(), None);
        }
    }

    /// Setup skipped: the profile opens without secrets (Settings works) and a sync fetches nothing.
    #[tokio::test]
    async fn a_profile_without_provider_opens_and_syncs_nothing() {
        let dir = tempdir("none");
        let p = save_profile(&dir, profile(SourceKind::None, "")).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        assert_eq!(lib.sync().await.unwrap().stats.entries, 0);
        assert!(
            lib.categories(Kind::Live, Sort::Provider)
                .unwrap()
                .is_empty()
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// The app's sync calls (favourites, progress, settings) run on its UI thread and share the one connection, so a
    /// catalogue sync must not hold the lock for the whole write (a TV box froze for seconds after every start):
    /// a reader running beside the sync gets in between its steps and sees a part of the catalogue. Fails when the
    /// write is one long locked transaction again (the reader then sees only "nothing" or "everything").
    #[test]
    fn a_catalogue_sync_lets_readers_in_between_its_steps() {
        let dir = tempdir("steps");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        gerdtv_testkit::generate::write_m3u(
            &mut std::io::BufWriter::new(std::fs::File::create(&list).unwrap()),
            4 * epg::IMPORT_CHUNK + 1,
            7,
        )
        .unwrap();
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        let done = std::sync::atomic::AtomicBool::new(false);
        let (started, ready) = std::sync::mpsc::channel();
        let (n, seen) = std::thread::scope(|s| {
            let reader = s.spawn(|| {
                let mut seen = Vec::new();
                started.send(()).unwrap();
                // A cheap read (the newest rowid: rows come in key order, so it counts the rows written so far; the
                // free rows come after the sync, above n), then a yield: std's Mutex isn't fair, and a reader that
                // locks again at once can keep a waiting writer out for good (the UI doesn't call in a tight loop).
                while !done.load(std::sync::atomic::Ordering::Relaxed) {
                    let count: i64 = lib
                        .conn
                        .lock()
                        .query_row("SELECT coalesce(max(rowid), 0) FROM items", [], |r| {
                            r.get(0)
                        })
                        .unwrap();
                    seen.push(count);
                    std::thread::yield_now();
                }
                seen
            });
            ready.recv().unwrap();
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            let synced = rt.block_on(lib.sync());
            done.store(true, std::sync::atomic::Ordering::Relaxed); // before any unwrap: the reader must end
            (synced.unwrap().stats.entries as i64, reader.join().unwrap())
        });
        assert!(
            seen.iter().any(|&c| c > 0 && c < n),
            "no intermediate count seen: {:?}",
            seen.iter().collect::<std::collections::BTreeSet<_>>()
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Reading and changing a setting go on while something writes: a screen opened during a sync or a guide import must not wait for the
    /// write in progress. On one shared connection the read below only comes back once the writer lets go.
    #[test]
    fn reads_and_settings_do_not_wait_for_a_write_in_progress() {
        let dir = tempdir("readers");
        let p = save_profile(&dir, profile(SourceKind::None, "")).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        lib.set_setting("a", "1").unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::scope(|s| {
            let writer = lib.conn.lock();
            writer
                .execute_batch("BEGIN IMMEDIATE; UPDATE settings SET value = '2';")
                .unwrap();
            s.spawn(|| tx.send(lib.setting("a").unwrap()).unwrap());
            let seen = rx.recv_timeout(std::time::Duration::from_secs(5));
            assert_eq!(seen.unwrap().as_deref(), Some("1")); // what was committed, not the half-done change
            // A tap in the settings doesn't wait either (this thread holds the writer: waiting would never end), and
            // reads back what it set.
            lib.set_setting("b", "x").unwrap();
            lib.set_setting("b", "y").unwrap();
            assert_eq!(lib.setting("b").unwrap().as_deref(), Some("y"));
            writer.execute_batch("COMMIT").unwrap();
            drop(writer);
        });
        assert_eq!(lib.setting("a").unwrap().as_deref(), Some("2")); // and the change right after its commit
        // The waiting setting reaches the file: gone from memory, still read. Its thread takes the writer in its turn.
        while !lib.conn.settled() {
            std::thread::yield_now();
        }
        assert_eq!(lib.setting("b").unwrap().as_deref(), Some("y"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// New, because nothing owns content countries: switching a country off hides its groups (and only them) in every
    /// section, a later sync hides its new groups too, switching it on shows them all again.
    #[test]
    fn content_countries_hide_their_groups_across_syncs() {
        let dir = tempdir("countries");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        let write = |groups: &[(&str, &str)]| {
            let mut m3u = String::from("#EXTM3U\n");
            for (i, (group, path)) in groups.iter().enumerate() {
                m3u += &format!(
                    "#EXTINF:-1 group-title=\"{group}\",Title {i}\nhttp://example.invalid/{path}/u/p/{i}.mkv\n"
                );
            }
            std::fs::write(&list, m3u).unwrap();
        };
        write(&[
            ("VOD AT | Drama", "movie"),
            ("AT | Sport", "live"),
            ("DE | Sport", "live"),
            ("Kids", "movie"),
        ]);
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(lib.sync()).unwrap();
        let shown = |kind| -> Vec<String> {
            lib.categories(kind, Sort::Provider)
                .unwrap()
                .into_iter()
                .map(|c| c.name)
                .collect()
        };
        assert_eq!(
            lib.countries().unwrap(),
            [("AT".to_string(), 2, false), ("DE".to_string(), 1, false)],
            "groups without a country aren't listed"
        );
        lib.set_country_hidden("AT", true).unwrap();
        assert_eq!(shown(Kind::Movie), ["Kids"]);
        assert!(!shown(Kind::Live).contains(&"AT | Sport".to_string()));
        assert!(shown(Kind::Live).contains(&"DE | Sport".to_string()));
        assert!(lib.countries().unwrap()[0].2, "AT is off");
        // A new AT group from the provider stays out after the next sync.
        write(&[
            ("VOD AT | Drama", "movie"),
            ("VOD AT | Krimi", "movie"),
            ("Kids", "movie"),
        ]);
        rt.block_on(lib.sync()).unwrap();
        assert_eq!(shown(Kind::Movie), ["Kids"]);
        // One shown again by hand stays shown through the next sync (only new groups are hidden by the country).
        let drama: String = lib
            .conn
            .lock()
            .query_row(
                "SELECT id FROM categories WHERE name = 'VOD AT | Drama'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        lib.set_group_hidden(Kind::Movie, &drama, false).unwrap();
        rt.block_on(lib.sync()).unwrap();
        assert_eq!(shown(Kind::Movie), ["VOD AT | Drama", "Kids"]);
        lib.set_country_hidden("AT", false).unwrap();
        assert_eq!(
            shown(Kind::Movie),
            ["VOD AT | Drama", "VOD AT | Krimi", "Kids"]
        );
    }

    /// New, because nothing owns genres: a clean group name that several shown groups share becomes one group across
    /// them (a lone name and a hidden group don't count), listed in the section's sort.
    #[test]
    fn genres_span_the_groups_of_one_name() {
        let dir = tempdir("genres");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        let films = [
            ("VOD AT | Drama", "B Film"),
            ("Netflix", "C Film"),
            ("VOD DE | Drama", "A Film"),
            ("VOD CH | Drama", "D Film"),
        ];
        let mut m3u = String::from("#EXTM3U\n");
        for (i, (group, name)) in films.iter().enumerate() {
            m3u += &format!(
                "#EXTINF:-1 group-title=\"{group}\",{name}\nhttp://example.invalid/movie/u/p/{i}.mkv\n"
            );
        }
        std::fs::write(&list, m3u).unwrap();
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(lib.sync())
            .unwrap();
        lib.set_group_hidden(Kind::Movie, "VOD CH | Drama", true)
            .unwrap();
        let genres = lib.genres(Kind::Movie).unwrap();
        assert_eq!(
            genres
                .iter()
                .map(|g| (g.id.as_str(), g.name.as_str(), g.count))
                .collect::<Vec<_>>(),
            [("genre:Drama", "Drama", 2)]
        );
        let names: Vec<String> = lib
            .items(Kind::Movie, &genres[0].id, Sort::NameAsc, 10, 0)
            .unwrap()
            .into_iter()
            .map(|h| h.name)
            .collect();
        assert_eq!(names, ["A Film", "B Film"]);
    }

    /// New, because nothing owns the library page's facets: a group's genre rows (by size, from a minimum), its
    /// decades, one genre or decade as a group id that lists, sorts and pages like the group, and the A–Z rail's
    /// letters with the offset each starts at in name order.
    /// New, because nothing owns language ranking at the library level: groups named after a language the user
    /// doesn't speak go last, their titles and names with its letters sink in Newest, Recently added and the
    /// spotlight; A–Z keeps its order; the preferred set decides; nothing is hidden.
    #[test]
    fn foreign_content_sinks_but_stays() {
        let dir = tempdir("foreign");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        // (group, name, added): the Polish title in Netflix is the newest of all.
        let films = [
            ("Netflix", "Alpha", 3),
            ("Netflix", "Piękni", 5),
            ("Movie: Poland", "Gamma", 4),
            ("Movie: German", "Delta", 1),
        ];
        let mut m3u = String::from("#EXTM3U\n");
        for (i, (group, name, _)) in films.iter().enumerate() {
            m3u += &format!(
                "#EXTINF:-1 group-title=\"{group}\",{name}\nhttp://example.invalid/movie/u/p/{i}.mkv\n"
            );
        }
        std::fs::write(&list, m3u).unwrap();
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(lib.sync())
            .unwrap();
        for (_, name, added) in films {
            lib.conn
                .lock()
                .execute(
                    "UPDATE items SET added = ?2 WHERE name = ?1",
                    params![name, added],
                )
                .unwrap();
        }
        let names = |hits: Vec<Hit>| -> Vec<String> { hits.into_iter().map(|h| h.name).collect() };
        let newest = || names(lib.recently_added(Kind::Movie, 10).unwrap());
        let groups = || -> Vec<String> {
            lib.categories(Kind::Movie, Sort::Provider)
                .unwrap()
                .into_iter()
                .map(|c| c.name)
                .collect()
        };
        assert_eq!(
            newest(),
            ["Piękni", "Gamma", "Alpha", "Delta"],
            "no languages named yet"
        );
        assert_eq!(groups(), ["Netflix", "Movie: Poland", "Movie: German"]);

        lib.set_preferred_languages(vec!["de".into(), "en".into()]);
        assert_eq!(newest(), ["Alpha", "Delta", "Piękni", "Gamma"]);
        assert_eq!(groups(), ["Netflix", "Movie: German", "Movie: Poland"]);
        assert_eq!(
            names(
                lib.items(Kind::Movie, "Netflix", Sort::Added, 10, 0)
                    .unwrap()
            ),
            ["Alpha", "Piękni"]
        );
        assert_eq!(
            names(
                lib.items(Kind::Movie, "Netflix", Sort::NameAsc, 10, 0)
                    .unwrap()
            ),
            ["Alpha", "Piękni"],
            "A–Z keeps its order"
        );
        assert_eq!(
            lib.spotlight(0).unwrap().unwrap().name,
            "Alpha",
            "the newest unforeign title"
        );

        lib.set_preferred_languages(vec!["pl".into(), "en".into()]);
        assert_eq!(
            newest(),
            ["Piękni", "Gamma", "Alpha", "Delta"],
            "German is foreign now"
        );
        assert_eq!(groups(), ["Netflix", "Movie: Poland", "Movie: German"]);
        // Sorted by name, or put in order by the user, the groups stay as they are.
        let named: Vec<String> = lib
            .categories(Kind::Movie, Sort::NameAsc)
            .unwrap()
            .into_iter()
            .map(|c| c.name)
            .collect();
        assert_eq!(named, ["Movie: German", "Movie: Poland", "Netflix"]);
        let mine = ["Movie: German", "Netflix", "Movie: Poland"].map(String::from);
        lib.set_group_order(Kind::Movie, &mine).unwrap();
        assert_eq!(groups(), mine, "the user's own order wins");
    }

    #[test]
    fn a_group_narrows_to_genres_decades_and_letters() {
        let dir = tempdir("facets");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        // (name, genre, year); M3U has neither, so they are set below as an Xtream Codes sync would.
        let shows = [
            ("Alpha", "Drama, Crime", 1994),
            ("Ärger", "Docudrama", 1999),
            ("Beta", "Drama", 2005),
            ("Gamma", "Comedy, Drama", 2008),
            ("24 Hours", "Crime", 2001),
        ];
        let mut m3u = String::from("#EXTM3U\n");
        for (i, (name, _, _)) in shows.iter().enumerate() {
            m3u += &format!(
                "#EXTINF:-1 group-title=\"Netflix\",{name}\nhttp://example.invalid/movie/u/p/{i}.mkv\n"
            );
        }
        std::fs::write(&list, m3u).unwrap();
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(lib.sync())
            .unwrap();
        for (name, genre, year) in shows {
            lib.conn
                .lock()
                .execute(
                    "UPDATE items SET genre = ?2, year = ?3 WHERE name = ?1",
                    params![name, genre, year],
                )
                .unwrap();
        }
        assert_eq!(
            lib.group_genres(Kind::Movie, "Netflix", 2).unwrap(),
            [("Drama".to_string(), 3), ("Crime".to_string(), 2)],
            "Docudrama is no Drama; Comedy and Docudrama are under the minimum"
        );
        assert_eq!(
            lib.group_decades(Kind::Movie, "Netflix", 2).unwrap(),
            [(2000, 3), (1990, 2)]
        );
        let names = |id: &str, offset| -> Vec<String> {
            lib.items(Kind::Movie, id, Sort::NameAsc, 2, offset)
                .unwrap()
                .into_iter()
                .map(|h| h.name)
                .collect()
        };
        let genre = |g: &str| format!("facet:genre\u{1f}{g}\u{1f}Netflix");
        assert_eq!(names(&genre("Drama"), 0), ["Alpha", "Beta"]);
        assert_eq!(names(&genre("Drama"), 2), ["Gamma"]);
        assert!(names(&genre("drama"), 0).is_empty(), "exact case");
        assert!(names(&genre("Dr_ma"), 0).is_empty(), "no wildcards");
        assert_eq!(
            names("facet:decade\u{1f}1990\u{1f}Netflix", 0),
            ["Alpha", "Ärger"]
        );
        assert!(names(&genre("Western"), 0).is_empty());
        assert_eq!(
            names("facet:nonsense", 0),
            Vec::<String>::new(),
            "a plain (unknown) id"
        );
        assert_eq!(
            lib.group_letters(Kind::Movie, "Netflix").unwrap(),
            [
                ("#".to_string(), 0),
                ("A".to_string(), 1),
                ("B".to_string(), 3),
                ("G".to_string(), 4)
            ],
            "Ärger sorts under A"
        );
        assert_eq!(
            lib.group_letters(Kind::Movie, &genre("Drama")).unwrap(),
            [
                ("A".to_string(), 0),
                ("B".to_string(), 1),
                ("G".to_string(), 2)
            ]
        );
    }

    /// New, because nothing owns "More like this": TMDB's recommendations become the catalogue's items by cleaned
    /// title and year (the first twin, not the item itself, hidden groups left out); nothing without a cached answer.
    /// Extended: trending, Discover and "Because you watched" match TMDB's lists the same way.
    #[test]
    fn similar_finds_recommendations_in_the_catalogue() {
        let dir = tempdir("similar");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        let films = [
            ("Filme", "DE - Die Reise nach München (2019) 4K"),
            ("Filme", "Die Reise nach München (2019) HD"), // its twin, later in the list
            ("Filme", "Die Reise nach München (1972)"),    // another year
            ("Filme", "Größe und Straße"),                 // no year: the title decides
            ("Filme", "Planet Wissen (2011)"),             // the item itself
            ("Versteckt", "Küche der Welt (2015)"),        // a hidden group
        ];
        let mut m3u = String::from("#EXTM3U\n");
        for (i, (group, name)) in films.iter().enumerate() {
            m3u += &format!(
                "#EXTINF:-1 group-title=\"{group}\",{name}\nhttp://example.invalid/movie/u/p/{i}.mkv\n"
            );
        }
        std::fs::write(&list, m3u).unwrap();
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(lib.sync())
            .unwrap();
        let key = |name: &str| {
            lib.conn
                .lock()
                .query_row("SELECT key FROM items WHERE name = ?1", [name], |r| {
                    r.get::<_, String>(0)
                })
                .unwrap()
        };
        let me = key("Planet Wissen (2011)");
        assert!(
            lib.similar(&me, 12).unwrap().is_empty(),
            "no TMDB answer cached"
        );
        let rec = |title: &str, original: &str, date: &str| serde_json::json!({"title": title, "original_title": original, "release_date": date});
        let data = serde_json::json!({"id": 1004, "recommendations": {"results": [
            rec("Planet Wissen", "Planet Knowledge", "2011-05-01"),
            rec("Die Reise nach München", "The Journey to Munich", "2019-05-01"),
            rec("Size and Street", "Größe und Straße", "2005-05-01"),
            rec("World Kitchen", "Küche der Welt", "2015-05-01"),
            rec("Unknown here", "", ""),
        ]}});
        lib.conn
            .lock()
            .execute(
                "INSERT INTO tmdb (key, data, fetched_at) VALUES (?1, ?2, 0)",
                params![me, data.to_string()],
            )
            .unwrap();
        lib.set_group_hidden(Kind::Movie, "Versteckt", true)
            .unwrap();
        let names: Vec<String> = lib
            .similar(&me, 12)
            .unwrap()
            .into_iter()
            .map(|h| h.name)
            .collect();
        assert_eq!(
            names,
            ["DE - Die Reise nach München (2019) 4K", "Größe und Straße"]
        );
        assert_eq!(lib.similar(&me, 1).unwrap().len(), 1);
        // A person's page and a collection match their titles the same way (in_catalogue), the page's item included.
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let names: Vec<String> = rt.block_on(async {
            let mock = gerdtv_testkit::mock_tmdb::MockTmdb::start().await;
            let t = tmdb::Tmdb::new(&mock.base(), gerdtv_testkit::mock_tmdb::KEY);
            let hits = lib.person(500, &t, 40).await.unwrap();
            assert_eq!(lib.person(500, &t, 1).await.unwrap().len(), 1);
            // Extended: a cloud file's release title finds its poster and plot the same way (cached per title).
            let (poster, _, plot) = lib
                .cloud_art(&t, "The Journey to Munich", Some(2019), false)
                .await
                .unwrap();
            assert!(poster.ends_with("/p1001.jpg") && plot.contains("1001"), "{poster} {plot}");
            // A file's name: its number in a collection doesn't matter, and of two films of that
            // name TMDB's first counts.
            for (title, year) in [
                ("24 The Journey to Munich", Some(2019)),
                ("03 - The Journey to Munich", Some(2019)),
                ("Die Reise nach München", None),
            ] {
                let (poster, ..) = lib.cloud_art(&t, title, year, false).await.unwrap();
                assert!(poster.ends_with("/p1001.jpg"), "{title}: {poster}");
            }
            assert_eq!(
                lib.cloud_art(&t, "Nothing Like It", None, false).await.unwrap(),
                Default::default()
            );
            // A collection: its films that the catalogue has, oldest first, this one included (the page marks it);
            // none for a movie without one.
            let reise = key("DE - Die Reise nach München (2019) 4K");
            lib.conn
                .lock()
                .execute(
                    "INSERT INTO tmdb (key, data, fetched_at) VALUES (?1, ?2, 0)",
                    params![
                        reise,
                        r#"{"id":1001,"belongs_to_collection":{"id":3001,"name":"Reihe"}}"#
                    ],
                )
                .unwrap();
            let (name, parts) = lib.collection(&reise, &t).await.unwrap().unwrap();
            assert_eq!(name, "Reihe");
            let parts: Vec<String> = parts.into_iter().map(|h| h.name).collect();
            assert_eq!(
                parts,
                ["Die Reise nach München (1972)", "DE - Die Reise nach München (2019) 4K"]
            );
            assert!(lib.collection(&me, &t).await.unwrap().is_none());
            // Where to watch reads the same cached answer: the region's services, none elsewhere or uncached.
            lib.conn
                .lock()
                .execute(
                    "UPDATE tmdb SET data = ?2 WHERE key = ?1",
                    params![
                        reise,
                        r#"{"id":1001,"watch/providers":{"results":{"DE":{"link":"l","flatrate":[{"provider_name":"Netflix"}]}}}}"#
                    ],
                )
                .unwrap();
            let (link, services) = lib.watch(&reise, "DE").unwrap().unwrap();
            assert_eq!((link.as_str(), services[0].name.as_str()), ("l", "Netflix"));
            assert!(lib.watch(&reise, "AT").unwrap().is_none());
            assert!(lib.watch(&me, "DE").unwrap().is_none());
            // Trending (Home's row): this week's titles the catalogue has, in TMDB's order, people and titles from
            // elsewhere left out; Discover keeps those, with where to watch by TMDB's id, and filters by genre.
            let trending: Vec<String> = lib
                .trending(&t, "de-DE", 10)
                .await
                .unwrap()
                .into_iter()
                .map(|h| h.name)
                .collect();
            assert_eq!(
                trending,
                [
                    "DE - Die Reise nach München (2019) 4K",
                    "Die Reise nach München (1972)",
                    "Größe und Straße",
                    "Planet Wissen (2011)"
                ]
            );
            let found = lib.discover(&t, false, Some(12), "de-DE").await.unwrap();
            assert_eq!(found.len(), 5);
            let (elsewhere, none) = found.last().unwrap();
            assert_eq!((elsewhere.title.title.as_str(), none), ("Anderswo", &None));
            assert!(elsewhere.poster.starts_with("https://image.tmdb.org/t/p/w342/"));
            assert!(found[0].1.is_some(), "the catalogue's title");
            assert!(lib.discover(&t, false, Some(18), "de-DE").await.unwrap().is_empty());
            assert_eq!(lib.discover(&t, true, None, "de-DE").await.unwrap().len(), 2, "trending series");
            assert_eq!(lib.tmdb_genres(&t, false, "de-DE").await.unwrap()[1], (18, "Drama".to_string()));
            let (_, services) = lib.watch_by_id(&t, false, elsewhere.id, "DE").await.unwrap().unwrap();
            assert_eq!(services[0].name, "Netflix");
            // Because you watched: the film watched last and its recommendations the catalogue has.
            assert!(lib.because(&t, 12).await.unwrap().is_none(), "nothing finished");
            lib.set_watched(&me, true).unwrap();
            let (title, recs) = lib.because(&t, 12).await.unwrap().unwrap();
            assert_eq!(title.name, "Planet Wissen (2011)");
            assert!(!recs.is_empty());
            hits.into_iter().map(|h| h.name).collect()
        });
        assert_eq!(
            names,
            [
                "DE - Die Reise nach München (2019) 4K",
                "Planet Wissen (2011)",
                "Größe und Straße",
                "Die Reise nach München (1972)"
            ]
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// One provider is one account (owner decision), however its address was typed; another user or list isn't.
    #[test]
    fn account_keys_name_one_provider() {
        let xc = |server: &str, user: &str| {
            account_key(
                &profile(SourceKind::Xtream, server),
                &[user.into(), "pass".into()],
            )
        };
        let m3u = |url: &str| account_key(&profile(SourceKind::M3uUrl, ""), &[url.into()]);
        let one = xc("http://panel.example.invalid", "bob");
        for same in [
            xc("HTTP://Panel.Example.invalid:80/", "bob"),
            xc(" http://panel.example.invalid/ ", " bob "),
        ] {
            assert_eq!(same, one);
        }
        for other in [
            xc("http://panel.example.invalid", "Bob"),
            xc("http://panel.example.invalid:8080", "bob"),
            xc("https://panel.example.invalid", "bob"),
            m3u("http://panel.example.invalid/get.php?username=bob"),
        ] {
            assert_ne!(other, one);
        }
        assert_eq!(
            m3u("http://Panel.example.invalid:80/get.php?username=bob&password=x"),
            m3u("http://panel.example.invalid/get.php?username=bob&password=x")
        );
        assert_ne!(
            m3u("http://panel.example.invalid/get.php?username=bob&password=x"),
            m3u("http://panel.example.invalid/get.php?username=amy&password=x")
        );
        // No login, a local file or no provider: no account, so nothing is matched by it.
        assert_eq!(xc("http://panel.example.invalid", ""), "");
        assert_eq!(
            account_key(&profile(SourceKind::M3uFile, "/x.m3u"), &[]),
            ""
        );
    }

    /// Self-heal at start: three profiles of one account become the smaller id with the newest settings and all
    /// databases' user data; the others' databases are copied aside first. Another account stays. The kept one is
    /// still at schema 11 (the first start after the update): its migration copy and both fold copies all survive.
    #[test]
    fn duplicates_fold_into_one_profile() {
        let dir = tempdir("fold");
        let server = "http://xc.example.invalid";
        let login = vec!["bob".to_string(), "pw".to_string()];
        for (id, name, at, fav) in [
            ("pb", "Newer", 20, "live:2"),
            ("pa", "Older", 10, "live:1"),
            ("pc", "Oldest", 5, "live:3"),
        ] {
            let p = Profile {
                id: id.into(),
                name: name.into(),
                updated_at: at,
                ..profile(SourceKind::Xtream, server)
            };
            put_profile(&dir, &p).unwrap();
            // pb was last opened with another login: the stored logins tell its account now.
            let opened_with = if id == "pa" {
                login.clone()
            } else {
                vec!["x".into(), "y".into()]
            };
            let lib = Library::open(&dir, id, opened_with).unwrap();
            lib.set_listed(UserList::Favourites, fav, true).unwrap();
        }
        {
            // pa as version 11 left it: no `removed` table yet (12 adds it), nor `watch_time` (13), `watchlist` (14),
            // `series_rules` (15), the items' `genre` (16) or `followed` (17).
            let c = rusqlite::Connection::open(dir.join("profiles/pa.db")).unwrap();
            c.execute_batch(
                "DROP INDEX items_archive; DROP TABLE downloads; DROP TABLE download_rules;
                 DROP TABLE show_last; DROP TABLE not_interested;
                 DROP INDEX items_newest; DROP INDEX items_by_category;
                 CREATE INDEX items_by_category ON items (kind, category, position);
                 DROP INDEX items_work; ALTER TABLE items DROP COLUMN work; ALTER TABLE items DROP COLUMN twin;
                 DROP TABLE removed; DROP TABLE watch_time; DROP TABLE watchlist; DROP TABLE series_rules;
                 DROP TABLE followed; DROP TABLE kept_shows; DROP TABLE known_episodes;
                 ALTER TABLE items DROP COLUMN genre;
                 UPDATE meta SET value = '11' WHERE key = 'schema'",
            )
            .unwrap();
        }
        // pb's migration backup from an older version: pb never opens again, so the fold must not leave it behind.
        std::fs::copy(dir.join("profiles/pb.db"), dir.join("profiles/pb.db.bak-1")).unwrap();
        let other = save_profile(&dir, profile(SourceKind::Xtream, server)).unwrap();
        let logins = std::collections::BTreeMap::from([
            ("pa".to_string(), login.clone()),
            ("pb".to_string(), login.clone()),
            ("pc".to_string(), login.clone()),
            (other.id.clone(), vec!["amy".to_string(), "pw".to_string()]),
        ]);
        let folded = fold_duplicates(&dir, &logins).unwrap();
        // pb gave the newest settings, so the app takes its login along (Session.moveSecrets); pc's only fills gaps.
        assert_eq!(
            folded,
            [
                ("pb".to_string(), "pa".to_string(), true),
                ("pc".to_string(), "pa".to_string(), false)
            ]
        );
        let all = load_profiles(&dir).unwrap();
        let pa = all.iter().find(|p| p.id == "pa").unwrap();
        assert_eq!((pa.name.as_str(), pa.updated_at), ("Newer", 20));
        assert_eq!(all.len(), 2, "amy's account stays");
        assert!(
            removed_profiles(&dir).unwrap().is_empty(),
            "a fold removes no account"
        );
        let data = Library::open(&dir, "pa", login.clone())
            .unwrap()
            .export_user_data()
            .unwrap();
        assert!(
            ["live:1", "live:2", "live:3"]
                .iter()
                .all(|f| data.contains(f))
        );
        assert!(!dir.join("profiles/pb.db").exists() && !dir.join("profiles/pc.db").exists());
        // pa's migration copy, and pb's and pc's fold copies (all within one second), and nothing else of pb.
        assert!(db::backups(&dir.join("profiles/pb.db")).is_empty());
        assert_eq!(db::backups(&dir.join("profiles/pa.db")).len(), 1);
        assert_eq!(db::fold_copies(&dir.join("profiles/pa.db")).len(), 2);
        assert!(fold_duplicates(&dir, &logins).unwrap().is_empty(), "once");
        // Removing pa takes its fold copies along.
        delete_profile(&dir, "pa").unwrap();
        assert!(db::fold_copies(&dir.join("profiles/pa.db")).is_empty());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn profiles_round_trip_without_secrets() {
        let dir = tempdir("profiles");
        assert!(load_profiles(&dir).unwrap().is_empty());
        let a = save_profile(
            &dir,
            profile(SourceKind::Xtream, "http://xc.example.invalid"),
        )
        .unwrap();
        let b = save_profile(&dir, profile(SourceKind::M3uFile, "/tmp/x.m3u")).unwrap();
        assert_ne!(a.id, b.id);
        let mut renamed = a.clone();
        renamed.name = "Renamed".into();
        // Pasted text may carry a line break or an emoji, which no HTTP header takes (the client would not build).
        renamed.user_agent = " VLC/3.0\r\nX: y \u{1F600}".into();
        save_profile(&dir, renamed).unwrap();
        let all = load_profiles(&dir).unwrap();
        assert_eq!(
            all.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(),
            ["Renamed", "Test"]
        );
        std::fs::create_dir_all(dir.join("profiles")).unwrap();
        let backup = |id: &str| dir.join("profiles").join(format!("{id}.db.bak-100"));
        std::fs::write(backup(&a.id), "x").unwrap();
        std::fs::write(backup(&b.id), "x").unwrap();
        assert_eq!(all[0].user_agent, "VLC/3.0X: y");
        Xtream::new("http://h.invalid", "u", "p", Some(&all[0].user_agent));
        delete_profile(&dir, &b.id).unwrap();
        assert!(backup(&a.id).exists() && !backup(&b.id).exists());
        assert_eq!(load_profiles(&dir).unwrap().len(), 1);
        // The removal stays as a mark, so it travels with a sync (pairing.rs); a profile without provider leaves none.
        assert_eq!(removed_profiles(&dir).unwrap()[0].id, b.id);
        let none = save_profile(&dir, profile(SourceKind::None, "")).unwrap();
        delete_profile(&dir, &none.id).unwrap();
        assert_eq!(removed_profiles(&dir).unwrap().len(), 1);
        // A profile whose first sync failed goes without a mark: it opened (so its account is known) but never
        // reached another device, where a mark would remove that account's copies.
        let failed = save_profile(
            &dir,
            profile(SourceKind::Xtream, "http://new.example.invalid"), // another id than a's
        )
        .unwrap();
        drop(Library::open(&dir, &failed.id, vec!["bob".into(), "typo".into()]).unwrap());
        discard_profile(&dir, &failed.id).unwrap();
        assert_eq!(removed_profiles(&dir).unwrap().len(), 1, "no new mark");
        assert_eq!(load_profiles(&dir).unwrap().len(), 1);
        assert!(!dir.join(format!("profiles/{}.db", failed.id)).exists());
        assert!(
            !std::fs::read_to_string(dir.join("profiles.json"))
                .unwrap()
                .contains(PASS)
        );
        // Every change holds a lock on a file, so another process (the host's CLI beside its service) waits for it
        // instead of overwriting the change with what it read before.
        edit_profiles(&dir, |_| {
            let other = std::fs::File::open(dir.join("profiles.json.lock")).unwrap();
            assert!(other.try_lock().is_err(), "held while changing");
        })
        .unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn app_settings_round_trip() {
        let dir = tempdir("app-settings");
        assert_eq!(app_setting(&dir, "app_logo").unwrap(), None); // no app.json yet
        // Taken before the changes: under load the steps below can take seconds, so no window around now() later.
        let before = now();
        set_app_setting(&dir, "app_logo", "signal").unwrap();
        set_app_setting(&dir, "other", "1").unwrap();
        set_app_setting(&dir, "app_logo", "frame").unwrap();
        assert_eq!(
            app_setting(&dir, "app_logo").unwrap().as_deref(),
            Some("frame")
        );
        assert_eq!(app_setting(&dir, "other").unwrap().as_deref(), Some("1"));
        assert!(
            !dir.join(format!("app.json.tmp-{}", std::process::id()))
                .exists()
        );
        // The settings that travel (SYNCED_APP_SETTINGS) get a time when one changes here; others don't.
        let at = |k: &str| synced_app_settings(&dir).unwrap().1.get(k).copied();
        assert!(at("app_logo").unwrap() >= before, "app_logo changed above");
        assert_eq!(at("other"), None);
        let merge = |k: &str, v: &str, t| {
            merge_synced_app_settings(
                &dir,
                &BTreeMap::from([(k.to_string(), v.to_string())]),
                &BTreeMap::from([(k.to_string(), t)]),
            )
            .unwrap()
        };
        assert!(!merge("app_logo", "signal", 7), "older than the one here");
        assert!(merge("theme_mode", "dark", 7), "none here");
        assert!(!merge("device_id", "x", 9), "this device's own never comes");
        assert_eq!(
            synced_app_settings(&dir).unwrap().0,
            BTreeMap::from([
                ("app_logo".into(), "frame".into()),
                ("theme_mode".into(), "dark".into())
            ]),
        );
        assert_eq!(at("theme_mode"), Some(7), "with its time");
        assert_eq!(app_setting(&dir, "other").unwrap().as_deref(), Some("1"));
        set_app_setting(&dir, "other", "2").unwrap();
        set_app_setting(&dir, "theme_mode", "dark").unwrap();
        assert_eq!(
            at("theme_mode"),
            Some(7),
            "an unchanged value or a setting that stays here is no change"
        );
        set_app_setting(&dir, "theme_mode", "light").unwrap();
        assert!(at("theme_mode").unwrap() >= now() - 5);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// The synced settings are named twice: in [SYNCED_APP_SETTINGS] and as the Dart constant of the setting's owner
    /// (Session.settingThemeMode, Devices.settingRelay, …). A Dart constant renamed alone would silently stop that
    /// setting from travelling, so each name must still be spelled as a quoted string somewhere in the app's code.
    #[test]
    fn synced_app_settings_have_their_dart_owner() {
        fn dart(dir: &Path, out: &mut String) {
            for e in std::fs::read_dir(dir).unwrap() {
                let p = e.unwrap().path();
                if p.is_dir() && !p.ends_with("src/rust") && !p.ends_with("l10n") {
                    dart(&p, out);
                } else if p.extension().is_some_and(|x| x == "dart") {
                    out.push_str(&std::fs::read_to_string(&p).unwrap());
                }
            }
        }
        let mut code = String::new();
        dart(
            &Path::new(env!("CARGO_MANIFEST_DIR")).join("../../app/lib"),
            &mut code,
        );
        for key in SYNCED_APP_SETTINGS {
            assert!(
                code.contains(&format!("'{key}'")),
                "no Dart constant spells '{key}'"
            );
        }
    }

    /// A tiny server for one guide file: answers each request with the next response, remembering what was asked.
    /// None: it accepts and then says nothing.
    async fn serve(
        answers: Vec<Option<Vec<u8>>>,
    ) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/g.xml", l.local_addr().unwrap());
        let asked = std::sync::Arc::new(std::sync::Mutex::new(vec![]));
        let log = asked.clone();
        tokio::spawn(async move {
            let mut open = vec![];
            for a in answers {
                let (mut s, _) = l.accept().await.unwrap();
                let mut buf = vec![0; 4096];
                let n = s.read(&mut buf).await.unwrap();
                log.lock()
                    .unwrap()
                    .push(String::from_utf8_lossy(&buf[..n]).to_lowercase());
                match a {
                    Some(bytes) => s.write_all(&bytes).await.unwrap(),
                    None => open.push(s),
                }
            }
        });
        (url, asked)
    }

    /// Own offset, "not modified", and every bad answer keeps the guide that was there.
    async fn extra_guide_behaves(lib: &Library, key: &str) {
        let at = xmltv_time(now() + 3600);
        let end = xmltv_time(now() + 7200);
        let doc = format!(
            r#"<tv><channel id="own"><display-name>Own</display-name></channel><programme start="{at} +0000" stop="{end} +0000" channel="own"><title>Own show</title></programme></tv>"#
        );
        let ok = |body: &str, extra: &str| {
            Some(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n{extra}Connection: close\r\n\r\n{body}",
                    body.len()
                )
                .into_bytes(),
            )
        };
        let unchanged = Some(b"HTTP/1.1 304 Not Modified\r\nConnection: close\r\n\r\n".to_vec());
        let huge = Some(
            b"HTTP/1.1 200 OK\r\nContent-Length: 600000000\r\nConnection: close\r\n\r\n".to_vec(),
        );
        let (url, asked) = serve(vec![
            ok(&doc, "ETag: \"v1\"\r\n"),
            unchanged,
            ok(&doc, "ETag: \"v1\"\r\n"),
            ok("<tv></tv>", ""),
            huge,
            None,
        ])
        .await;
        lib.map_channel(key, Some("own")).unwrap();
        lib.add_guide_url(&url).unwrap();
        let show = || {
            lib.guide_window(&[key.to_string()], 0, i64::MAX).unwrap()[0]
                .iter()
                .map(|(p, _)| p.clone())
                .collect::<Vec<_>>()
        };
        let own = || lib.guide_sources().unwrap().pop().unwrap();
        lib.refresh_guide(7, true).await.unwrap();
        let first = show().last().unwrap().clone();
        assert_eq!(first.title, "Own show");
        // At least the mapped one (a twin of it may borrow its channel).
        assert!(own().status.is_empty() && own().matched >= 1, "{:?}", own());
        // Unchanged: asked with the ETag, kept, and fresh.
        lib.refresh_guide(7, true).await.unwrap();
        assert!(asked.lock().unwrap()[1].contains("if-none-match: \"v1\""));
        assert_eq!(
            (show().last().unwrap().start, own().status.as_str()),
            (first.start, "")
        );
        // Its own offset: asked again in full (the stored times change), and only its times move.
        lib.set_guide_offset(own().id, 2).unwrap();
        lib.refresh_guide(7, true).await.unwrap();
        assert!(!asked.lock().unwrap()[2].contains("if-none-match"));
        assert_eq!(show().last().unwrap().start, first.start + 7200);
        // Empty, too big, hanging: an error each, and the guide stays.
        for what in ["empty", "too big", "hanging"] {
            lib.refresh_guide(7, true).await.unwrap();
            assert!(!own().status.is_empty(), "{what}");
            assert_eq!(show().last().unwrap().title, "Own show", "{what}");
        }
        // Bug: the mapping removed on another device left the guide on the removed mapping's programmes (item_epg
        // was only rebuilt by map_channel) until the next guide refresh. Its removal coming with a sync rebuilds it.
        let mut theirs: serde_json::Value =
            serde_json::from_str(&lib.export_user_data().unwrap()).unwrap();
        theirs["guide_map"] = serde_json::json!([]);
        theirs["removed"] =
            serde_json::json!([{"table": "epg_map", "key": key, "updated_at": now() + 10}]);
        lib.import_user_data(&theirs.to_string()).unwrap();
        assert!(
            show().iter().all(|p| p.title != "Own show"),
            "the removed mapping's guide is gone"
        );
        lib.remove_guide_source(own().id).unwrap();
    }

    /// UTC seconds as XMLTV's digits, by the database's clock functions (no date crate needed).
    fn xmltv_time(t: i64) -> String {
        rusqlite::Connection::open_in_memory()
            .unwrap()
            .query_row(
                "SELECT strftime('%Y%m%d%H%M%S', ?1, 'unixepoch')",
                [t],
                |r| r.get(0),
            )
            .unwrap()
    }

    #[tokio::test]
    async fn xtream_profile_syncs_browses_searches_and_plays() {
        let mock = MockXc::start(2000, 9).await;
        let dir = tempdir("xc");
        let p = save_profile(&dir, profile(SourceKind::Xtream, &mock.base())).unwrap();
        assert!(matches!(
            Library::open(&dir, &p.id, vec![]),
            Err(LibraryError::Secrets(2))
        ));
        let lib = Library::open(&dir, &p.id, vec![USER.into(), PASS.into()]).unwrap();
        let r = lib.sync().await.unwrap();
        assert_eq!(r.account.unwrap().max_connections, 2);
        // Kept for Settings, but not exported: another device reads its own.
        let kept = |k: &str| lib.setting(k).unwrap();
        assert_eq!(kept(SETTING_ACCOUNT_EXPIRES).as_deref(), Some("4102444800"));
        assert_eq!(kept(SETTING_ACCOUNT_LIMIT).as_deref(), Some("2"));
        assert!(!lib.export_user_data().unwrap().contains("account_"));
        // Auto-sync's cheap question before it exports again: still after reading, moved after a write.
        let before = lib.changes().unwrap();
        lib.export_user_data().unwrap();
        assert_eq!(lib.changes().unwrap(), before);
        lib.set_setting("sort_live", "name").unwrap();
        assert!(lib.changes().unwrap() > before);

        let cats = lib.categories(Kind::Live, Sort::Provider).unwrap();
        assert!(!cats.is_empty() && cats.iter().all(|c| c.count > 0));
        let page = lib
            .items(Kind::Live, &cats[0].id, Sort::Provider, 5, 0)
            .unwrap();
        assert_eq!(page.len(), 5.min(cats[0].count));
        let (hits, counts, _) = lib.search("munchen", &[], None, 10, 0).unwrap();
        assert!(!hits.is_empty() && !counts.is_empty());
        assert!(
            lib.stream_url(&page[0].key, "m3u8")
                .unwrap()
                .ends_with(".m3u8")
        );

        // Stream health and the per-channel URL form.
        let key = page[0].key.clone();
        assert!(!lib.prefer_hls(&key).unwrap());
        lib.set_prefer_hls(&key, true).unwrap();
        assert!(lib.prefer_hls(&key).unwrap());
        lib.record_health(&key, "live_end", 4, true, 15).unwrap();
        lib.record_health("live:gone", "error", 6, false, 90)
            .unwrap();
        let h = lib.health(10).unwrap();
        assert_eq!(
            (
                h.len(),
                h[0].name.as_str(),
                h[1].name.as_str(),
                h[1].recovered
            ),
            (2, "live:gone", page[0].name.as_str(), true)
        );

        // Buffer: profile preset, per-channel override (cleared again), measured bitrate.
        use crate::playback::BufferPreset;
        assert_eq!(lib.buffer_for(&key).unwrap(), BufferPreset::Balanced);
        lib.set_setting(SETTING_BUFFER, "smooth").unwrap();
        assert_eq!(lib.buffer_for(&key).unwrap(), BufferPreset::Smooth);
        assert_eq!(lib.channel_buffer(&key).unwrap(), None);
        lib.set_channel_buffer(&key, Some(BufferPreset::Custom(45)))
            .unwrap();
        assert_eq!(lib.buffer_for(&key).unwrap(), BufferPreset::Custom(45));
        assert_eq!(
            lib.channel_buffer(&key).unwrap(),
            Some(BufferPreset::Custom(45))
        );
        assert_eq!(
            lib.raise_buffer(&key).unwrap(),
            BufferPreset::MaxSmooth,
            "45 s steps up past Smooth (30 s)"
        );
        assert!(
            lib.prefer_hls(&key).unwrap(),
            "the override keeps the remembered URL form"
        );
        lib.set_channel_buffer(&key, None).unwrap();
        assert_eq!(lib.buffer_for(&key).unwrap(), BufferPreset::Smooth);
        assert_eq!(lib.bitrate(&key).unwrap(), 0);
        lib.set_bitrate(&key, 6_500_000).unwrap();
        assert_eq!(lib.bitrate(&key).unwrap(), 6_500_000);

        // The guide: the panel's xmltv.php is the built-in source; after a refresh, matched channels have now/next.
        let sources = lib.refresh_guide(7, true).await.unwrap();
        assert_eq!(sources.len(), 1);
        assert!(
            sources[0].builtin && sources[0].status.is_empty() && sources[0].programmes > 1000,
            "{sources:?}"
        );
        assert!(!lib.guide_due().unwrap());
        assert!(sources[0].matched > 10, "{sources:?}");
        let live: Vec<String> = lib
            .items(Kind::Live, &cats[0].id, Sort::Provider, 50, 0)
            .unwrap()
            .into_iter()
            .map(|h| h.key)
            .collect();
        let nn = lib.now_next(&live).unwrap();
        assert!(
            nn.iter().any(|(now, next)| now.is_some() && next.is_some()),
            "some channels show now/next"
        );
        assert!(
            !lib.unmatched_channels(100, 0, "").unwrap().is_empty(),
            "channels without epg id stay unmatched"
        );
        let hits = lib
            .search_programmes("sport", 5, epg::When::Upcoming, None)
            .unwrap();
        assert!(!hits.is_empty());
        // The profile's guide offset shifts every imported time.
        let w = lib.guide_window(&live, 0, i64::MAX).unwrap();
        let (i, first) = w
            .iter()
            .enumerate()
            .find_map(|(i, v)| v.first().map(|(p, _)| (i, p.clone())))
            .unwrap();
        lib.set_setting(SETTING_GUIDE_OFFSET, "1").unwrap();
        lib.refresh_guide(7, true).await.unwrap();
        let shifted = &lib.guide_window(&live[i..=i], 0, i64::MAX).unwrap()[0][0].0;
        assert_eq!(
            (shifted.title.as_str(), shifted.start),
            (first.title.as_str(), first.start + 3600)
        );
        lib.add_guide_url("http://127.0.0.1:9/extra.xml").unwrap();
        assert!(lib.guide_due().unwrap(), "never imported");
        let sources = lib.refresh_guide(7, true).await.unwrap();
        assert_eq!(sources.len(), 2);
        assert!(
            sources[1].status.starts_with("network error"),
            "a failing extra source records its error"
        );
        lib.remove_guide_source(sources[1].id).unwrap();
        extra_guide_behaves(&lib, &live[i]).await;

        // Catch-up: the mock panel gives every 13th live channel a 3-day archive.
        let t = now();
        let all_live: Vec<Hit> = cats
            .iter()
            .flat_map(|c| {
                lib.items(Kind::Live, &c.id, Sort::Provider, 500, 0)
                    .unwrap()
            })
            .collect();
        let archive = all_live
            .iter()
            .find(|h| h.archive_days == 3)
            .expect("an archive channel");
        let plain = all_live.iter().find(|h| h.archive_days == 0).unwrap();
        // (channel, start, stop, catch-up URL expected)
        let cases = [
            (&archive.key, t - 7200, t - 3600, true),
            (&archive.key, t - 1800, t + 1800, true), // running: from its start up to now
            (&archive.key, t - 4 * 86_400, t - 4 * 86_400 + 3600, false), // beyond the 3 days
            (&archive.key, t + 600, t + 4200, false), // not started
            (&plain.key, t - 7200, t - 3600, false),  // no archive
        ];
        for (key, start, stop, want) in cases {
            let url = lib.catchup_url(key, start, stop).unwrap();
            assert_eq!(url.is_some(), want, "{key} {start}");
            if let Some(u) = url {
                assert!(
                    u.contains("/timeshift/") && u.ends_with(".ts"),
                    "the timeshift form"
                );
            }
        }
        // Reminders: set, listed soonest first, cleared.
        let r = |start: i64| Reminder {
            item_key: archive.key.clone(),
            start,
            stop: start + 1800,
            title: "Film".into(),
        };
        lib.set_reminder(&r(t + 7200), true).unwrap();
        lib.set_reminder(&r(t + 3600), true).unwrap();
        assert_eq!(
            lib.reminders()
                .unwrap()
                .iter()
                .map(|x| x.start)
                .collect::<Vec<_>>(),
            [t + 3600, t + 7200]
        );
        lib.set_reminder(&r(t + 3600), false).unwrap();
        assert_eq!(lib.reminders().unwrap().len(), 1);
        // Series rules: every programme of a title on the channel (any case) within the horizon that has no reminder
        // or recording yet; a reminder turned off stays off, a planned recording (by its start with the lead) counts.
        {
            let c = lib.conn.lock();
            c.execute(
                "INSERT OR REPLACE INTO item_epg (item_key, channel) VALUES (?1, 'rule.ch')",
                [&archive.key],
            )
            .unwrap();
            for (start, title) in [
                (t + 600, "Krimi"),
                (t + 3600, "KRIMI"),
                (t + 7200, "Krimi"),
                (t + 9000, "News"),
                (t + 30 * 86_400, "Krimi"),
            ] {
                c.execute(
                    "INSERT INTO programmes (channel, start, stop, title, source) VALUES ('rule.ch', ?1, ?2, ?3, 0)",
                    params![start, start + 1800, title],
                )
                .unwrap();
            }
        }
        let rule = |record| SeriesRule {
            item_key: archive.key.clone(),
            title: "Krimi".into(),
            record,
        };
        lib.set_series_rule(&rule(false), true).unwrap();
        lib.set_series_rule(&rule(true), true).unwrap();
        assert_eq!(lib.series_rules().unwrap().len(), 2);
        // The list with its channels (one query): the same item as `item` reads, and None for a channel that is gone.
        let gone = SeriesRule {
            item_key: "gone".into(),
            title: "Zapped".into(),
            record: false,
        };
        lib.set_series_rule(&gone, true).unwrap();
        let listed = lib.series_rules_with_channels().unwrap();
        let keys: Vec<_> = listed
            .iter()
            .map(|(r, c)| {
                (
                    r.item_key.as_str(),
                    r.record,
                    c.as_ref().map(|h| h.key.as_str()),
                )
            })
            .collect();
        let k = archive.key.as_str();
        assert_eq!(
            keys,
            [
                (k, false, Some(k)),
                (k, true, Some(k)),
                ("gone", false, None)
            ]
        );
        assert_eq!(listed[0].1, lib.item(k).unwrap());
        lib.set_series_rule(&gone, false).unwrap();
        // t + 3600: the reminder removed above; t + 7200: still set from above.
        lib.schedule_recording(&archive.key, "Krimi", t + 600 - 120, t + 2400)
            .unwrap();
        let due = |lib: &Library| -> Vec<(bool, i64)> {
            lib.series_rule_due(120, 14 * 86_400)
                .unwrap()
                .into_iter()
                .map(|(r, p)| (r.record, p.start))
                .collect()
        };
        assert_eq!(
            due(&lib),
            [(false, t + 600), (true, t + 3600), (true, t + 7200)]
        );
        // A rule's recording deleted by the user stays deleted (its removal is kept, like a reminder's).
        let id = lib
            .schedule_recording(&archive.key, "Krimi", t + 3600 - 120, t + 5400)
            .unwrap();
        lib.delete_recording(id).await.unwrap();
        assert_eq!(due(&lib), [(false, t + 600), (true, t + 7200)]);
        lib.set_series_rule(&rule(true), false).unwrap();
        assert_eq!(due(&lib), [(false, t + 600)]);
        // Missed it?: past films the archive still reaches (3 days here), newest first, one per title; the guide keeps
        // a catch-up channel's past week, other channels' only 2 days.
        {
            let c = lib.conn.lock();
            c.execute(
                "INSERT OR REPLACE INTO item_epg (item_key, channel) VALUES (?1, 'plain.ch')",
                [&plain.key],
            )
            .unwrap();
            for (ch, stop, title, category) in [
                ("rule.ch", t - 600, "Late Film", "Spielfilm"),
                ("rule.ch", t - 7200, "Late Film", "Spielfilm"), // a repeat
                ("rule.ch", t - 3600, "News", "Nachrichten"),
                ("rule.ch", t - 86_400, "Old Film", "Movie / Drama"),
                ("rule.ch", t - 5 * 86_400, "Too Old", "Spielfilm"), // beyond the archive, kept by the guide
                ("plain.ch", t - 3600, "No Archive", "Spielfilm"),
                ("plain.ch", t - 3 * 86_400, "Pruned", "Spielfilm"),
            ] {
                c.execute(
                    "INSERT INTO programmes (channel, start, stop, title, category, source) VALUES (?1, ?2, ?3, ?4, ?5, 0)",
                    params![ch, stop - 5400, stop, title, category],
                )
                .unwrap();
            }
            epg::prune(&c, t, 2).unwrap();
            let left = |title: &str| -> bool {
                c.query_row(
                    "SELECT EXISTS (SELECT 1 FROM programmes WHERE title = ?1)",
                    [title],
                    |r| r.get(0),
                )
                .unwrap()
            };
            assert!(left("Too Old") && !left("Pruned"));
        }
        let missed: Vec<String> = lib
            .missed(10)
            .unwrap()
            .into_iter()
            .map(|(p, h)| {
                assert_eq!(h.key, archive.key);
                p.title
            })
            .collect();
        assert_eq!(missed, ["Late Film", "Old Film"]);
        // A reminder's channel comes back by key; a key that's gone gives None.
        assert_eq!(lib.item(&archive.key).unwrap().unwrap().name, archive.name);
        assert!(lib.item("live:0").unwrap().is_none());
        assert_eq!(lib.guide_sources().unwrap().len(), 1);

        // Watch tracking: a movie by its name and year, an episode by its series' name, season and number.
        let series: String = lib
            .conn
            .lock()
            .query_row("SELECT key FROM items WHERE kind = 3 LIMIT 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        let eps = lib.episodes(&series).await.unwrap();
        let t = lib.track_info(&eps[0].key).unwrap().unwrap();
        assert!(!t.movie && !t.show.is_empty() && t.season > 0 && t.number > 0);
        let next = lib.next_episode(&eps[0].key).await.unwrap();
        assert_eq!(next.as_ref(), eps.get(1), "the series' next one");
        assert!(
            lib.track_info(&archive.key).unwrap().is_none(),
            "live: nothing to track"
        );

        // The series' page: each episode with season and number, where it was left, and TMDB's name, plot and still
        // once the series matched TMDB (here its cached answer names the mock's series 2001).
        lib.save_progress(&eps[0].key, 600, 2400).unwrap();
        let guide = lib.episode_guide(&series, None).await.unwrap();
        assert_eq!(guide.len(), eps.len());
        assert!(
            guide[0].facts.title.is_empty(),
            "nothing from TMDB without it"
        );
        assert_eq!((guide[0].position, guide[0].duration), (600, 2400));
        lib.conn
            .lock()
            .execute(
                "INSERT INTO tmdb (key, data, fetched_at) VALUES (?1, '{\"id\": 2001}', ?2)",
                params![series, now()],
            )
            .unwrap();
        let mock_tmdb = gerdtv_testkit::mock_tmdb::MockTmdb::start().await;
        let t = tmdb::Tmdb::new(&mock_tmdb.base(), gerdtv_testkit::mock_tmdb::KEY);
        let guide = lib.episode_guide(&series, Some(&t)).await.unwrap();
        let e = &guide[0];
        assert!(e.season > 0 && e.number > 0);
        assert_eq!(e.facts.title, format!("Folge {}", e.number));
        assert_eq!(e.facts.plot, format!("Plot {}", e.number));
        assert!(
            e.facts
                .still
                .starts_with("https://image.tmdb.org/t/p/w300/s2001")
        );

        // Home's personal rows. New episodes: a followed series' next episode once the provider added it after the
        // last one was watched (not before), and Coming up: TMDB's next air date of a followed series it knows.
        let shows: Vec<String> = lib
            .conn
            .lock()
            .prepare("SELECT key FROM items WHERE kind = 3")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        let mut two = None;
        for show in shows {
            let eps = lib.episodes(&show).await.unwrap();
            if eps.len() >= 2 {
                two = Some((show, eps));
                break;
            }
        }
        let (show, eps2) = two.expect("a series with two episodes");
        lib.set_watched(&eps2[0].key, true).unwrap();
        let seen_at = |t: i64| {
            lib.conn
                .lock()
                .execute(
                    "UPDATE watched SET updated_at = ?2 WHERE key = ?1",
                    params![eps2[0].key, t],
                )
                .unwrap()
        };
        seen_at(0);
        let new: Vec<String> = lib
            .new_episodes(10)
            .unwrap()
            .into_iter()
            .map(|h| h.key)
            .collect();
        assert_eq!(new, [eps2[1].key.clone()]);
        seen_at(4_000_000_000);
        assert!(
            lib.new_episodes(10).unwrap().is_empty(),
            "there before the last watch"
        );
        lib.conn
            .lock()
            .execute(
                "INSERT INTO tmdb (key, data, fetched_at) VALUES (?1, '{\"id\": 2002}', ?2)",
                params![show, now()],
            )
            .unwrap();
        let up = lib.coming_up(&t).await.unwrap();
        assert!(
            up.iter()
                .any(|(h, date, s, n)| h.key == show && date == "2099-01-15" && (*s, *n) == (3, 1))
        );
        // Its group hidden: neither row shows the series any more; shown again, it is back.
        let group = lib.item(&show).unwrap().unwrap().category;
        seen_at(0);
        lib.set_group_hidden(Kind::Series, &group, true).unwrap();
        assert!(lib.new_episodes(10).unwrap().is_empty(), "hidden group");
        let up = lib.coming_up(&t).await.unwrap();
        assert!(up.iter().all(|(h, ..)| h.key != show), "hidden group");
        lib.set_group_hidden(Kind::Series, &group, false).unwrap();
        assert_eq!(lib.new_episodes(10).unwrap().len(), 1);

        // Skip segments for an episode of `series` (matched to TMDB 2001 above): fetched from both community DBs
        // (via TMDB's external_ids for IntroDB), merged, and served from cache on the second ask without new hits.
        lib.conn
            .lock()
            .execute(
                "UPDATE items SET season = 1, episode = 1 WHERE key = ?1",
                [&eps[0].key],
            )
            .unwrap();
        let mock_seg = gerdtv_testkit::mock_segments::MockSegments::start().await;
        let seg_client = SegmentsClient::new(&mock_seg.base(), &mock_seg.base());
        let seg = lib
            .segments(&eps[0].key, 2_400_000, &seg_client, Some(&t))
            .await
            .unwrap();
        assert_eq!(
            seg,
            Segments {
                recap: Some(segments::Segment {
                    start_ms: 0,
                    end_ms: 30_000,
                }),
                intro: Some(segments::Segment {
                    start_ms: 0,
                    end_ms: 45_000,
                }),
                credits_ms: Some(2_100_000),
            }
        );
        assert_eq!(mock_seg.requests(), 2);
        assert_eq!(
            lib.segments(&eps[0].key, 2_400_000, &seg_client, Some(&t))
                .await
                .unwrap(),
            seg
        );
        assert_eq!(mock_seg.requests(), 2, "second lookup hits the cache");
        assert_eq!(
            lib.segments(&archive.key, 2_400_000, &seg_client, Some(&t))
                .await
                .unwrap(),
            Segments::default()
        );
        assert_eq!(mock_seg.requests(), 2, "non-episode skips the network");

        // Finished from 30 s before those credits (2100 s of 2400), without known ones from 90 %; the services hear a
        // stop, which they count as watched from 80 %, only then.
        use crate::tracking::Action::{Pause, Start, Stop};
        let ep = &eps[0].key;
        let movie: String = lib
            .conn
            .lock()
            .query_row("SELECT key FROM items WHERE kind = 1 LIMIT 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        for (key, action, at, want) in [
            (ep, Stop, 1200, (Stop, 50.0)),
            (ep, Stop, 2064, (Pause, 86.0)),
            (ep, Stop, 2076, (Stop, 86.5)),
            (ep, Pause, 2076, (Pause, 86.5)),
            (&movie, Stop, 2076, (Pause, 86.5)),
            (&movie, Stop, 2160, (Stop, 90.0)),
            (&movie, Start, 0, (Start, 0.0)),
        ] {
            assert_eq!(lib.track_step(key, action, at, 2400).unwrap(), want);
        }
        assert!(!lib.save_progress(ep, 2064, 2400).unwrap());
        // Left in the credits under an earlier version's rule: finished at the next open, at the time it was left.
        let left = now() - 5000;
        lib.conn
            .lock()
            .execute("UPDATE resume SET position = 2076, updated_at = ?1", [left])
            .unwrap();
        // One marked by hand since then keeps the mark's own time.
        let marked = left + 1000;
        lib.conn
            .lock()
            .execute_batch(&format!(
                "INSERT INTO resume VALUES ('{movie}', 2300, 2400, {left});
                 INSERT INTO watched VALUES ('{movie}', 1, {marked});"
            ))
            .unwrap();

        // Cache-first: reopening without network shows the catalogue at once.
        drop(lib);
        let lib = Library::open(&dir, &p.id, vec![USER.into(), PASS.into()]).unwrap();
        assert_eq!(lib.categories(Kind::Live, Sort::Provider).unwrap(), cats);
        assert_eq!(lib.resume_position(&eps[0].key).unwrap(), None);
        assert_eq!(lib.resume_position(&movie).unwrap(), None);
        for (key, at) in [(&eps[0].key, left), (&movie, marked)] {
            let seen: i64 = lib
                .conn
                .lock()
                .query_row(
                    "SELECT updated_at FROM watched WHERE key = ?1 AND watched = 1",
                    [key],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(seen, at);
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Recordings of a profile: one records through the provider until stopped, a planned one is skipped, and a
    /// recording that reaches its stop time ends by itself; the list keeps each one's state and size.
    /// The next evening: the app's start has synced, and Home still has the started episode and the one after the
    /// finished one, one tile per series (a sync used to drop every episode, and the tiles with them). A device that
    /// only got the user data fetches the episodes it needs.
    #[tokio::test]
    async fn series_stay_in_continue_watching_after_a_sync() {
        let mock = MockXc::start(2000, 9).await;
        let open = |name: &str| {
            let dir = tempdir(name);
            let p = save_profile(&dir, profile(SourceKind::Xtream, &mock.base())).unwrap();
            Library::open(&dir, &p.id, vec![USER.into(), PASS.into()]).unwrap()
        };
        let lib = open("next-evening");
        assert!(lib.sync_due().unwrap(), "never synced");
        lib.sync().await.unwrap();
        assert!(!lib.sync_due().unwrap());
        for at in [now() - SYNC_EVERY_SECS, now() + 3600] {
            lib.set_setting(SETTING_SYNCED_AT, &at.to_string()).unwrap();
            assert!(lib.sync_due().unwrap(), "too old, or a clock set back");
        }
        let series: Vec<String> = lib
            .conn
            .lock()
            .prepare("SELECT key FROM items WHERE kind = 3 ORDER BY key")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        let (mut a, mut b) = (Vec::new(), Vec::new());
        for s in series {
            let eps = lib.episodes(&s).await.unwrap();
            if eps.len() >= 2 && a.is_empty() {
                a = eps;
            } else if !eps.is_empty() {
                b = eps;
            }
            if !a.is_empty() && !b.is_empty() {
                break;
            }
        }
        let row = |lib: &Library| -> Vec<(String, u32)> {
            let mut row: Vec<_> = lib
                .continue_watching(&[Kind::Movie, Kind::Episode], 10)
                .unwrap()
                .into_iter()
                .map(|c| (c.hit.key, c.position))
                .collect();
            row.sort(); // both within a second: their order isn't the point
            row
        };
        let want = |rows: &[(&Hit, u32)]| {
            let mut w: Vec<_> = rows.iter().map(|(h, p)| (h.key.clone(), *p)).collect();
            w.sort();
            w
        };
        lib.set_watched(&a[0].key, true).unwrap();
        lib.save_progress(&b[0].key, 600, 2400).unwrap();
        let both = want(&[(&a[1], 0), (&b[0], 600)]);
        assert_eq!(row(&lib), both);
        lib.sync().await.unwrap();
        assert_eq!(row(&lib), both, "after the next start's sync");
        // The tile is the series': its name and, as the mock's episodes have no picture, its cover.
        let series = lib.item(&a[0].category).unwrap().unwrap();
        let tiles = lib.continue_watching(&[Kind::Episode], 10).unwrap();
        let tile = tiles.iter().find(|t| t.hit.key == a[1].key).unwrap();
        let seasons = [&a[0], &a[1]].map(|e| lib.track_info(&e.key).unwrap().unwrap().season);
        assert_eq!(
            (tile.season, tile.new_season),
            (seasons[1], seasons[0] < seasons[1])
        );
        assert!(series.name.contains(&tile.show) && !tile.show.is_empty());
        let tile = &tile.hit;
        assert_eq!(tile.logo, series.logo);
        assert!(tile.name.contains(&series.name), "{}", tile.name);

        let other = open("other-device");
        other.sync().await.unwrap();
        other
            .import_user_data(&lib.export_user_data().unwrap())
            .unwrap();
        assert!(row(&other).is_empty(), "no episodes here yet");
        other.fetch_shows().await.unwrap();
        assert_eq!(row(&other), both);

        // Started before the one ahead of it was finished: it keeps its place.
        lib.save_progress(&a[1].key, 700, 2400).unwrap();
        lib.conn
            .lock()
            .execute("UPDATE resume SET updated_at = updated_at - 20", [])
            .unwrap();
        lib.set_watched(&a[0].key, true).unwrap();
        assert_eq!(row(&lib), want(&[(&a[1], 700), (&b[0], 600)]));

        // Finished by mistake and unmarked: it is the next one again.
        lib.save_progress(&a[1].key, 2400, 2400).unwrap();
        lib.set_watched(&a[1].key, false).unwrap();
        assert_eq!(row(&lib), both);
        // Removed from the row: it stays away, also after a sync with the other device.
        lib.forget_watched(&a[1].key).unwrap();
        assert_eq!(row(&lib), want(&[(&b[0], 600)]));
        other
            .import_user_data(&lib.export_user_data().unwrap())
            .unwrap();
        assert_eq!(row(&other), want(&[(&b[0], 600)]));
        // The same from Your week, which names the series.
        lib.set_watched(&a[1].key, false).unwrap();
        assert_eq!(row(&lib), both);
        lib.forget_watched(&a[0].category).unwrap();
        assert_eq!(row(&lib), want(&[(&b[0], 600)]));
        // Unmarked after the removal: that one, coming back from another device, is out of date.
        lib.set_watched(&a[1].key, false).unwrap();
        lib.conn
            .lock()
            .execute_batch(&format!(
                "UPDATE watched SET updated_at = updated_at - 20 WHERE key = '{}';
                 INSERT INTO removed (tbl, k1, k2, updated_at) VALUES ('resume', '{}', '', unixepoch() - 10);",
                a[0].key, a[1].key
            ))
            .unwrap();
        assert_eq!(row(&lib), both);
    }

    /// The downloads' list: one runs at a time and is kept with its size, a watched one is due to go (not one that was
    /// watched before it was added), and a series' rule keeps the next three unwatched episodes, never one the user
    /// deleted.
    #[tokio::test]
    async fn downloads_run_and_follow_the_series() {
        let mock = MockXc::start(200, 4).await;
        let dir = tempdir("downloads");
        let p = save_profile(&dir, profile(SourceKind::Xtream, &mock.base())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![USER.into(), PASS.into()]).unwrap();
        lib.sync().await.unwrap();
        let first = |kind| {
            let cats = lib.categories(kind, Sort::Provider).unwrap();
            lib.items(kind, &cats[0].id, Sort::Provider, 1, 0)
                .unwrap()
                .remove(0)
        };

        // The mock's shows are short: one of six episodes, as an M3U group has them (the provider isn't asked).
        let eps: Vec<String> = (1..7).map(|n| format!("episode:90{n}")).collect();
        for (i, key) in eps.iter().enumerate() {
            lib.conn
                .lock()
                .execute(
                    "INSERT INTO items (key, kind, name, category, season, episode, position, seen)
                     VALUES (?1, 2, 'Show', 'show', 1, ?2, ?2, 0)",
                    params![key, i as i64 + 1],
                )
                .unwrap();
        }
        let auto = || -> Vec<String> {
            let all = lib.downloads().unwrap();
            all.into_iter().filter(|d| d.auto).map(|d| d.key).collect()
        };
        lib.set_watched(&eps[0], true).unwrap();
        lib.set_download_rule("show", "Show", true).unwrap();
        lib.fill_download_rules().await.unwrap();
        assert_eq!(auto(), eps[1..4]);
        lib.delete_download(&eps[2], &dir, true).await.unwrap();
        lib.fill_download_rules().await.unwrap();
        assert_eq!(
            auto(),
            [&eps[1..2], &eps[3..5]].concat(),
            "not the deleted one"
        );
        lib.set_download_rule("show", "Show", false).unwrap();
        for k in auto() {
            lib.delete_download(&k, &dir, true).await.unwrap();
        }
        assert!(lib.downloads().unwrap().is_empty());

        let movie = first(Kind::Movie);
        let (_, ending) = {
            lib.add_download(&DownloadRow {
                key: movie.key.clone(),
                title: "Film".into(),
                ..DownloadRow::default()
            })
            .unwrap();
            lib.download_source(&movie.key).unwrap()
        };
        let file = format!("Film.{ending}");
        lib.start_download(&movie.key, &dir.join(&file), &file)
            .await
            .unwrap();
        let played = lib.play_download(&movie.key).await.unwrap().unwrap();
        for _ in 0..200 {
            if lib.check_download(&dir).await.unwrap().is_none() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let row = lib.downloads().unwrap().remove(0);
        assert_eq!((row.state.as_str(), &row.file), ("done", &file), "{row:?}");
        assert_eq!(row.bytes, std::fs::metadata(dir.join(&file)).unwrap().len());
        // Who began to watch while it ran goes on.
        let rest = gerdtv_testkit::http::get(&played).await.2;
        assert_eq!(rest.len() as u64, row.bytes);
        let watched_at = |t: i64| {
            lib.set_watched(&movie.key, true).unwrap();
            lib.conn
                .lock()
                .execute(
                    "UPDATE watched SET updated_at = ?1 WHERE key = ?2",
                    params![t, movie.key],
                )
                .unwrap();
            lib.watched_downloads().unwrap().len()
        };
        assert_eq!((watched_at(now() - 60), watched_at(now() + 60)), (0, 1));
        lib.delete_download(&movie.key, &dir, false).await.unwrap();
        assert!(!dir.join(&file).exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[tokio::test]
    async fn recordings_run_and_end() {
        let mock = MockXc::start(200, 4).await;
        let dir = tempdir("rec");
        let p = save_profile(&dir, profile(SourceKind::Xtream, &mock.base())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![USER.into(), PASS.into()]).unwrap();
        lib.sync().await.unwrap();
        let cats = lib.categories(Kind::Live, Sort::Provider).unwrap();
        let channel = lib
            .items(Kind::Live, &cats[0].id, Sort::Provider, 1, 0)
            .unwrap()
            .remove(0);
        let file = |name: &str| {
            let path = dir.join(name);
            (std::fs::File::create(&path).unwrap(), path)
        };
        let t = now();
        let manual = lib
            .schedule_recording(&channel.key, "Now", t, t + 600)
            .unwrap();
        let planned = lib
            .schedule_recording(&channel.key, "Later", t + 3600, t + 7200)
            .unwrap();
        let short = lib
            .schedule_recording(&channel.key, "Short", t, t + 2)
            .unwrap();
        let (f, path) = file("now.ts");
        lib.start_recording(manual, f, &path.to_string_lossy())
            .await
            .unwrap();
        let (f, short_path) = file("short.ts");
        lib.start_recording(short, f, &short_path.to_string_lossy())
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_secs(3)).await;
        assert_eq!(
            lib.check_recordings().unwrap(),
            1,
            "the short one ended by itself"
        );
        lib.stop_recording(manual).await.unwrap();
        lib.stop_recording(planned).await.unwrap();
        let rows = lib.recordings().unwrap();
        let state = |id: i64| rows.iter().find(|r| r.id == id).unwrap();
        assert_eq!(state(manual).state, "done");
        assert!(
            state(manual).bytes > 0
                && state(manual).bytes == std::fs::metadata(&path).unwrap().len()
        );
        assert_eq!(
            (state(short).state.as_str(), state(planned).state.as_str()),
            ("done", "skipped")
        );
        lib.delete_recording(planned).await.unwrap();
        assert_eq!(lib.recordings().unwrap().len(), 2);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[tokio::test]
    async fn check_login_accepts_only_a_working_login() {
        let mock = MockXc::start(10, 1).await;
        let xc = profile(SourceKind::Xtream, &mock.base());
        let m3u = profile(SourceKind::M3uUrl, "");
        let list = |user: &str| {
            vec![format!(
                "{}/get.php?username={user}&password={PASS}&type=m3u_plus",
                mock.base()
            )]
        };
        let s = |u: &str, p: &str| vec![u.to_string(), p.to_string()];
        assert!(check_login(&xc, &s(USER, PASS)).await.is_ok());
        assert!(matches!(
            check_login(&xc, &s(USER, "wrong")).await,
            Err(LibraryError::Xtream(XcError::Auth))
        ));
        assert!(check_login(&m3u, &list(USER)).await.is_ok());
        assert!(matches!(
            check_login(&m3u, &list("wrong")).await,
            Err(LibraryError::Xtream(XcError::Http(401)))
        ));
        // Something that answers, but not with a playlist (the panel's API instead of get.php).
        let api = vec![format!(
            "{}/player_api.php?username={USER}&password={PASS}",
            mock.base()
        )];
        assert!(matches!(
            check_login(&m3u, &api).await,
            Err(LibraryError::Xtream(XcError::Parse("playlist")))
        ));
        mock.set_expired(true);
        assert!(matches!(
            check_login(&xc, &s(USER, PASS)).await,
            Err(LibraryError::Xtream(XcError::Expired(_)))
        ));
    }

    #[tokio::test]
    async fn m3u_url_profile_keeps_credentials_out_of_the_database() {
        let mock = MockXc::start(500, 2).await;
        let dir = tempdir("m3u");
        let p = save_profile(&dir, profile(SourceKind::M3uUrl, "")).unwrap();
        let url = format!(
            "{}/get.php?username={USER}&password={PASS}&type=m3u_plus&output=m3u8",
            mock.base()
        );
        let lib = Library::open(&dir, &p.id, vec![url]).unwrap();
        let r = lib.sync().await.unwrap();
        assert_eq!(r.stats.entries, 500);
        let (hits, _, _) = lib.search("s", &[Kind::Movie], None, 1, 0).unwrap();
        // The generated playlist uses the testkit's fixed example credentials, which equal the mock's.
        assert!(
            lib.stream_url(&hits[0].key, "ts")
                .unwrap()
                .contains(&format!("/{USER}/{PASS}/"))
        );
        drop(lib);
        let raw = std::fs::read(db_path(&dir, &p.id)).unwrap();
        assert!(
            !String::from_utf8_lossy(&raw).contains(PASS),
            "no password in the database file"
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// "What should I watch?": movies with `max_minutes` check cached runtimes via `details`, skip titles known to be
    /// too long, and fill remaining slots with unknown-runtime titles at the end; without `max_minutes` or for series
    /// no network is asked.
    #[tokio::test]
    async fn pick_respects_runtime_limit_and_fills_with_unknown() {
        let dir = tempdir("pick");
        std::fs::create_dir_all(&dir).unwrap();
        let list = dir.join("list.m3u");
        let m3u = "#EXTM3U\n\
            #EXTINF:-1 group-title=\"Comedy\",Short Film\nhttp://example.invalid/movie/u/p/1.mkv\n\
            #EXTINF:-1 group-title=\"Comedy\",Long Film\nhttp://example.invalid/movie/u/p/2.mkv\n\
            #EXTINF:-1 group-title=\"Comedy\",Mystery Length\nhttp://example.invalid/movie/u/p/3.mkv\n";
        std::fs::write(&list, m3u).unwrap();
        let p = save_profile(&dir, profile(SourceKind::M3uFile, list.to_str().unwrap())).unwrap();
        let lib = Library::open(&dir, &p.id, vec![]).unwrap();
        lib.sync().await.unwrap();
        // Add a series row too (series ignore max_minutes).
        lib.conn
            .lock()
            .execute_batch(
                "INSERT INTO items (key, kind, name, category, position, seen, genre) VALUES
                    ('series:1', 3, 'Funny Show', 'g', 10, 1, 'Comedy');",
            )
            .unwrap();
        // Seed fresh TMDB cache answers so `details` needs no network: 80 min (fits), 150 min (too long), {} (unknown).
        let fresh = now();
        let cached = |mins: u32| {
            format!(
                r#"{{"runtime":{mins},"recommendations":{{"results":[]}},"watch/providers":{{"results":{{}}}}}}"#
            )
        };
        for (key, data) in [
            ("movie:1", cached(80)),
            ("movie:2", cached(150)),
            ("movie:3", "{}".to_string()),
        ] {
            lib.conn
                .lock()
                .execute(
                    "INSERT INTO tmdb (key, data, fetched_at) VALUES (?1, ?2, ?3)",
                    params![key, data, fresh],
                )
                .unwrap();
        }
        // Unreachable base URL proves cached answers are used and no-limit / series paths never hit the network.
        let t = tmdb::Tmdb::new("http://127.0.0.1:1", "k");
        let picked = lib
            .pick(Kind::Movie, db::Mood::Funny, Some(90), Some(&t), 2)
            .await
            .unwrap();
        assert_eq!(picked.len(), 2);
        assert_eq!(picked[0].0.key, "movie:1", "known fit comes first");
        assert_eq!(picked[0].1, Some(80 * 60));
        assert_eq!(picked[1].0.key, "movie:3", "unknown fills up at the end");
        assert_eq!(picked[1].1, None);
        // Without max_minutes: no details fetched, runtimes stay None.
        let any_time = lib
            .pick(Kind::Movie, db::Mood::Funny, None, Some(&t), 2)
            .await
            .unwrap();
        assert_eq!(any_time.len(), 2);
        assert!(any_time.iter().all(|(_, d)| d.is_none()));
        // Series ignore max_minutes.
        let shows = lib
            .pick(Kind::Series, db::Mood::Funny, Some(90), Some(&t), 2)
            .await
            .unwrap();
        assert_eq!(shows.len(), 1);
        assert_eq!(shows[0].0.key, "series:1");
        assert_eq!(shows[0].1, None);
        drop(lib);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
