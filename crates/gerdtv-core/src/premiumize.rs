//! Premiumize (owner request: a debrid account as a source): the user's own cloud, browsed folder by folder, with
//! its transfers; files play from their direct `link`. API: https://www.premiumize.me/api (v1, JSON).
//!
//! Sign-in: the account's API key (premiumize.me/account), or the OAuth device flow (premiumize.me/device, a code
//! typed on another device) with the user's own client id (premiumize.me/registerclient, entered in Settings).
//! Both give a token sent as `Authorization: Bearer`; it is a secret: kept in the app's secure storage, held only
//! in memory here, never logged.
//!
//! Debug hints: Premiumize answers business errors with HTTP 200 and `{"status":"error","message":…}`, which
//! becomes `PmError::Api(message)`; `authentication_failed` means the key or token is no longer valid.

use serde_json::Value;
use std::time::Duration;

/// The service's address (tests pass the mock's).
pub const BASE: &str = "https://www.premiumize.me";

#[derive(Debug, thiserror::Error)]
pub enum PmError {
    #[error("Premiumize: {0}")]
    Api(String),
    #[error("Premiumize answered HTTP {0}")]
    Http(u16),
    #[error("network error: {0}")]
    Network(String),
    #[error("unexpected answer from Premiumize")]
    Parse,
}

pub type Result<T> = std::result::Result<T, PmError>;

/// A folder or file of the cloud.
#[derive(Debug, Clone, PartialEq)]
pub struct Entry {
    pub id: String,
    pub name: String,
    pub folder: bool,
    pub size: u64,
    pub mime: String,
    /// The file's direct link (playable by mpv); "" for folders.
    pub link: String,
}

/// A file anywhere in the cloud (`item/listall`, one answer for the whole cloud): no link there, [Premiumize::link]
/// asks for it when the file plays.
#[derive(Debug, Clone, PartialEq)]
pub struct CloudFile {
    pub id: String,
    pub name: String,
    /// From the cloud's root, with the name: "Films/A Film (2019).mp4".
    pub path: String,
    pub size: u64,
    /// UTC seconds.
    pub created_at: i64,
    pub mime: String,
}

/// The cloud's playable files as a library (owner request: Premiumize as a media centre): films and series by
/// their release names, newest first.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct CloudLibrary {
    pub movies: Vec<CloudMovie>,
    pub shows: Vec<CloudShow>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CloudMovie {
    pub title: String,
    pub year: Option<u32>,
    /// In a language the user doesn't speak (lang.rs, set by Library::cloud_library): sorts after the others.
    pub foreign: bool,
    /// Of several copies the largest (the best quality, usually).
    pub file: CloudFile,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CloudShow {
    pub title: String,
    /// As [CloudMovie::foreign].
    pub foreign: bool,
    /// Its newest episode's upload (the show's place in "newest first").
    pub added: i64,
    /// By season, then episode; of several copies the largest.
    pub episodes: Vec<CloudEpisode>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CloudEpisode {
    pub season: u32,
    pub episode: u32,
    pub file: CloudFile,
}

/// A transfer (a download into the cloud).
#[derive(Debug, Clone, PartialEq)]
pub struct Transfer {
    pub id: String,
    pub name: String,
    /// queued, running, finished, seeding or error.
    pub status: String,
    /// 0–1.
    pub progress: f64,
    pub message: String,
    /// Where it landed once finished: a folder, or a single file.
    pub folder_id: String,
    pub file_id: String,
}

/// The device flow's first answer: show `user_code` and `verification_uri`, then poll with `device_code`.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceCode {
    pub device_code: String,
    pub user_code: String,
    pub verification_uri: String,
    pub interval: u32,
    pub expires_in: u32,
}

/// One poll of the device flow.
#[derive(Debug, Clone, PartialEq)]
pub enum DevicePoll {
    /// Not confirmed yet: ask again after the interval.
    Pending,
    /// Asked too often: wait 5 s longer.
    SlowDown,
    /// Confirmed: the token.
    Token(String),
    /// Refused, or the code expired: start again.
    Failed(String),
}

fn text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        _ => String::new(),
    }
}

fn client() -> reqwest::Client {
    static HTTP: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    crate::net::shared(&HTTP, |b| {
        b.connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(60))
    })
}

fn network(e: reqwest::Error) -> PmError {
    PmError::Network(crate::net::error_text(e))
}

/// A form body (reqwest's `form` needs a feature the workspace doesn't enable for two calls); everything but
/// letters, digits and `-._~` is percent-encoded.
pub(crate) fn form(pairs: &[(&str, &str)]) -> String {
    let enc = |s: &str| {
        s.bytes()
            .map(|b| match b {
                b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                    (b as char).to_string()
                }
                _ => format!("%{b:02X}"),
            })
            .collect::<String>()
    };
    pairs
        .iter()
        .map(|(k, v)| format!("{}={}", enc(k), enc(v)))
        .collect::<Vec<_>>()
        .join("&")
}

async fn post_token(base: &str, pairs: &[(&str, &str)]) -> Result<(u16, Value)> {
    let res = client()
        .post(format!("{base}/token"))
        .header("Content-Type", "application/x-www-form-urlencoded")
        .body(form(pairs))
        .send()
        .await
        .map_err(network)?;
    let status = res.status().as_u16();
    let bytes = res.bytes().await.map_err(network)?;
    Ok((
        status,
        serde_json::from_slice(&bytes).map_err(|_| PmError::Parse)?,
    ))
}

/// The device flow, step 1 (`client_id` is gerdTV's registered one).
pub async fn device_start(base: &str, client_id: &str) -> Result<DeviceCode> {
    let (status, v) = post_token(
        base,
        &[("response_type", "device_code"), ("client_id", client_id)],
    )
    .await?;
    if status != 200 {
        return Err(PmError::Http(status));
    }
    let num = |k: &str, default| v[k].as_u64().map_or(default, |n| n as u32);
    let code = DeviceCode {
        device_code: text(&v["device_code"]),
        user_code: text(&v["user_code"]),
        verification_uri: text(&v["verification_uri"]),
        interval: num("interval", 5).max(5),
        expires_in: num("expires_in", 600),
    };
    if code.device_code.is_empty() || code.user_code.is_empty() {
        return Err(PmError::Parse);
    }
    Ok(code)
}

/// The device flow, step 2: one poll (the caller waits `interval` seconds between them).
pub async fn device_poll(base: &str, client_id: &str, device_code: &str) -> Result<DevicePoll> {
    // Pending and refusals come as HTTP 400 with an OAuth error name.
    let (_, v) = post_token(
        base,
        &[
            ("grant_type", "device_code"),
            ("code", device_code),
            ("client_id", client_id),
        ],
    )
    .await?;
    let token = text(&v["access_token"]);
    if !token.is_empty() {
        return Ok(DevicePoll::Token(token));
    }
    Ok(match v["error"].as_str().unwrap_or_default() {
        "authorization_pending" => DevicePoll::Pending,
        "slow_down" => DevicePoll::SlowDown,
        other => DevicePoll::Failed(other.to_string()),
    })
}

/// The signed-in account.
pub struct Premiumize {
    http: reqwest::Client,
    base: String,
    token: String,
}

impl Premiumize {
    pub fn new(base: &str, token: &str) -> Premiumize {
        Premiumize {
            http: client(),
            base: base.trim_end_matches('/').to_string(),
            token: token.trim().to_string(),
        }
    }

    async fn get(&self, path: &str, query: &[(&str, &str)]) -> Result<Value> {
        let res = self
            .http
            .get(format!("{}/api/{path}", self.base))
            .bearer_auth(&self.token)
            .query(query)
            .send()
            .await
            .map_err(network)?;
        if !res.status().is_success() {
            return Err(PmError::Http(res.status().as_u16()));
        }
        let bytes = res.bytes().await.map_err(network)?;
        let v: Value = serde_json::from_slice(&bytes).map_err(|_| PmError::Parse)?;
        if v["status"] == "error" {
            return Err(PmError::Api(text(&v["message"])));
        }
        Ok(v)
    }

    /// Checks the key or token: premium until (UTC seconds), or None for a free account.
    pub async fn account(&self) -> Result<Option<i64>> {
        let v = self.get("account/info", &[]).await?;
        Ok(v["premium_until"].as_i64())
    }

    /// A folder's content (None: the cloud's root), folders first, then by name as Premiumize sorts them.
    pub async fn folder(&self, id: Option<&str>) -> Result<Vec<Entry>> {
        let query: Vec<(&str, &str)> = id.map(|i| ("id", i)).into_iter().collect();
        entries(&self.get("folder/list", &query).await?)
    }

    /// Files and folders anywhere in the cloud whose name matches `q` (`folder/search`), folders first.
    pub async fn search(&self, q: &str) -> Result<Vec<Entry>> {
        entries(&self.get("folder/search", &[("q", q)]).await?)
    }

    /// Every file of the cloud, all folders down (`item/listall`; the library page reads it once per open and pull).
    pub async fn all_files(&self) -> Result<Vec<CloudFile>> {
        let v = self.get("item/listall", &[]).await?;
        Ok(v["files"]
            .as_array()
            .ok_or(PmError::Parse)?
            .iter()
            .map(|f| CloudFile {
                id: text(&f["id"]),
                name: text(&f["name"]),
                path: text(&f["path"]),
                size: f["size"].as_u64().unwrap_or(0),
                created_at: f["created_at"].as_i64().unwrap_or(0),
                mime: text(&f["mime_type"]),
            })
            .collect())
    }

    /// A cloud file's direct link (`item/details`), asked when it plays: listall names none.
    pub async fn link(&self, id: &str) -> Result<String> {
        let link = text(&self.get("item/details", &[("id", id)]).await?["link"]);
        if link.is_empty() {
            return Err(PmError::Parse);
        }
        Ok(link)
    }

    /// The transfers, newest first.
    pub async fn transfers(&self) -> Result<Vec<Transfer>> {
        let v = self.get("transfer/list", &[]).await?;
        Ok(v["transfers"]
            .as_array()
            .ok_or(PmError::Parse)?
            .iter()
            .map(|t| Transfer {
                id: text(&t["id"]),
                name: text(&t["name"]),
                status: text(&t["status"]),
                progress: t["progress"].as_f64().unwrap_or(0.0).clamp(0.0, 1.0),
                message: text(&t["message"]),
                folder_id: text(&t["folder_id"]),
                file_id: text(&t["file_id"]),
            })
            .collect())
    }
}

/// A folder's or a search's entries, folders first (stable: Premiumize's order within each).
fn entries(v: &Value) -> Result<Vec<Entry>> {
    let mut out: Vec<Entry> = v["content"]
        .as_array()
        .ok_or(PmError::Parse)?
        .iter()
        .map(|e| Entry {
            id: text(&e["id"]),
            name: text(&e["name"]),
            folder: e["type"] == "folder",
            size: e["size"].as_u64().unwrap_or(0),
            mime: text(&e["mime_type"]),
            link: text(&e["link"]),
        })
        .collect();
    out.sort_by_key(|e| !e.folder);
    Ok(out)
}

/// Whether a cloud file is something to play (video or audio by MIME type, or by extension when that's missing).
pub fn playable(e: &Entry) -> bool {
    !e.folder && !e.link.is_empty() && playable_file(&e.name, &e.mime)
}

fn playable_file(name: &str, mime: &str) -> bool {
    if mime.starts_with("video/") || mime.starts_with("audio/") {
        return true;
    }
    let ext = name.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    [
        "mkv", "mp4", "avi", "mov", "m4v", "ts", "webm", "mp3", "flac", "m4a",
    ]
    .contains(&ext.as_str())
}

/// A release name taken apart: "The.Matrix.1999.1080p.BluRay.x264-GRP.mkv" is "The Matrix" from 1999,
/// "Dark.S02E03.German.720p.WEB.mkv" is episode 3 of season 2 of "Dark". The title ends at the year, the episode or
/// the first quality or source tag; dots and underscores are spaces. An empty title means the name holds none
/// ("S01E02.mkv"): [library] then takes the folder's.
#[derive(Debug, Clone, PartialEq)]
pub struct Release {
    pub title: String,
    pub year: Option<u32>,
    pub episode: Option<(u32, u32)>,
}

pub fn release(name: &str) -> Release {
    // The extension goes ("mkv", "mp4"), a dot inside a title stays a space.
    let stem = match name.rsplit_once('.') {
        Some((stem, ext))
            if (2..=4).contains(&ext.len()) && ext.chars().all(|c| c.is_ascii_alphanumeric()) =>
        {
            stem
        }
        _ => name,
    };
    // Dots and underscores become spaces first, so "Show.S01.E02" reads like "Show S01 E02".
    let spaced = stem.replace(['.', '_'], " ");
    let episode = crate::m3u::episode_of(&spaced);
    let words: Vec<&str> = crate::m3u::before_episode(&spaced)
        .split_whitespace()
        .collect();
    // Tags that end a title: resolutions, sources, codecs, languages of releases.
    const TAGS: [&str; 23] = [
        "2160p", "1080p", "1080i", "720p", "576p", "480p", "4k", "uhd", "bluray", "blu", "bdrip",
        "brrip", "web", "webrip", "hdtv", "dvdrip", "x264", "x265", "h264", "h265", "hevc",
        "remux", "german",
    ];
    // A word without brackets and a release group's suffix ("2016-GRP", "WEB-DL"), lower case.
    let bare = |w: &str| {
        w.trim_matches(|c: char| "()[]".contains(c))
            .split('-')
            .next()
            .unwrap_or("")
            .to_ascii_lowercase()
    };
    let year_of = |w: &str| {
        let b = bare(w);
        (b.len() == 4)
            .then(|| b.parse::<u32>().ok())
            .flatten()
            .filter(|y| (1900..2100).contains(y))
    };
    // The title ends at the last year after its first word ("1917 2019", "Blade Runner 2049 2017") and before the
    // first technical tag or season marker ("Dark S01 2017", "The Matrix 1999 1080p 2024"); without one at the first
    // tag of any kind ("Charlotte's Web 2006" keeps its year: "Web" is no technical tag). A first word ends it only as
    // a technical tag ("1080p.mkv"), never as a word ("Web of Lies").
    let technical = |i: usize, w: &str| {
        let b = bare(w);
        (TAGS.contains(&b.as_str()) && b.contains(|c: char| c.is_ascii_digit()))
            || (i > 0 && season_marker(&b))
    };
    let before = words
        .iter()
        .enumerate()
        .position(|(i, w)| technical(i, w))
        .unwrap_or(words.len());
    let year_at = words[..before]
        .iter()
        .enumerate()
        .skip(1)
        .rev()
        .find_map(|(i, w)| year_of(w).map(|y| (i, y)));
    let end = match year_at {
        Some((i, _)) => i,
        None => words
            .iter()
            .enumerate()
            .position(|(i, w)| {
                let b = bare(w);
                let tag = TAGS.contains(&b.as_str());
                (tag && (i > 0 || b.contains(|c: char| c.is_ascii_digit())))
                    || (i > 0 && season_marker(&b))
            })
            .unwrap_or(words.len()),
    };
    Release {
        title: words[..end]
            .join(" ")
            .trim_matches(|c: char| c == '-' || c.is_whitespace())
            .to_string(),
        year: year_at.map(|(_, y)| y),
        episode,
    }
}

/// "s01", "s2": a season pack's marker (lower case).
fn season_marker(b: &str) -> bool {
    b.len() > 1 && b.len() <= 3 && b.starts_with('s') && b[1..].chars().all(|c| c.is_ascii_digit())
}

/// A folder named after a season only ("Season 1", "Staffel 2", "S01"): not the show's name ("Season of the Witch"
/// is one).
fn season_folder(title: &str) -> bool {
    let t = title.to_ascii_lowercase();
    let number = |rest: &str| rest.trim().chars().all(|c| c.is_ascii_digit());
    t.strip_prefix("season").is_some_and(number)
        || t.strip_prefix("staffel").is_some_and(number)
        || season_marker(&t)
}

/// "The Joy of Painting Season 11" → ("The Joy of Painting", Some(11)): episodes that carry their season's name
/// belong to one series, which TMDB knows only without it.
fn split_season(title: &str) -> (&str, Option<u32>) {
    let words = |c: char| c.is_whitespace() || "()[]-".contains(c);
    let whole = title.trim_end_matches(words);
    let head = whole.trim_end_matches(|c: char| c.is_ascii_digit());
    let Ok(season) = whole[head.len()..].parse() else {
        return (title, None);
    };
    let head = head.trim_end();
    let Some((show, word)) = head.rsplit_once(words) else {
        return (title, None);
    };
    let show = show.trim_end_matches(words);
    if show.is_empty() || !["season", "staffel"].contains(&word.to_ascii_lowercase().as_str()) {
        return (title, None);
    }
    (show, Some(season))
}

/// The cloud's playable files sorted into films and series ([release] names), newest first; samples left out, and
/// of several copies of a film or an episode the largest kept.
pub fn library(files: &[CloudFile]) -> CloudLibrary {
    use std::collections::HashMap;
    let mut movies: HashMap<(String, Option<u32>), CloudMovie> = HashMap::new();
    let mut shows: HashMap<String, CloudShow> = HashMap::new();
    for f in files
        .iter()
        .filter(|f| playable_file(&f.name, &f.mime) && !sample(f))
    {
        let mut r = release(&f.name);
        if r.title.is_empty() {
            // "Show/Season 1/S01E02.mkv", "Arrival.2016/1080p.mkv": the nearest folder that names something, with its
            // year. A stand-in extension, so release() strips it instead of a part of the folder's name.
            match f
                .path
                .rsplit('/')
                .skip(1)
                .map(|folder| release(&format!("{folder}.mkv")))
                .find(|d| !d.title.is_empty() && !season_folder(&d.title))
            {
                Some(d) => {
                    r.title = d.title;
                    r.year = r.year.or(d.year);
                }
                None => r.title = f.name.clone(),
            }
        }
        if let Some((season, _)) = &mut r.episode {
            // The named season wins: "Show Season 2 S01E03" must not hide season 1's third episode.
            let (show, named) = split_season(&r.title);
            *season = named.unwrap_or(*season);
            r.title = show.to_string();
        }
        let key = crate::db::fold(&r.title);
        match r.episode {
            Some((season, episode)) => {
                let show = shows.entry(key).or_insert_with(|| CloudShow {
                    title: r.title.clone(),
                    foreign: false,
                    added: 0,
                    episodes: Vec::new(),
                });
                match show
                    .episodes
                    .iter_mut()
                    .find(|e| (e.season, e.episode) == (season, episode))
                {
                    Some(e) if e.file.size >= f.size => {}
                    Some(e) => e.file = f.clone(),
                    None => show.episodes.push(CloudEpisode {
                        season,
                        episode,
                        file: f.clone(),
                    }),
                }
            }
            None => {
                let m = movies.entry((key, r.year)).or_insert_with(|| CloudMovie {
                    title: r.title.clone(),
                    year: r.year,
                    foreign: false,
                    file: f.clone(),
                });
                if f.size > m.file.size {
                    m.file = f.clone();
                }
            }
        }
    }
    let mut movies: Vec<CloudMovie> = movies.into_values().collect();
    // Newest first, ties by title: HashMap order must not leak into the rows.
    movies.sort_by(|a, b| {
        b.file
            .created_at
            .cmp(&a.file.created_at)
            .then_with(|| a.title.cmp(&b.title))
    });
    let mut shows: Vec<CloudShow> = shows.into_values().collect();
    for s in &mut shows {
        s.episodes.sort_by_key(|e| (e.season, e.episode));
        // From the copies kept, so the show's date matches its newest episode tile.
        s.added = s
            .episodes
            .iter()
            .map(|e| e.file.created_at)
            .max()
            .unwrap_or(0);
    }
    shows.sort_by(|a, b| b.added.cmp(&a.added).then_with(|| a.title.cmp(&b.title)));
    CloudLibrary { movies, shows }
}

/// A release's sample clip ("Sample/x-sample.mkv"): not a title of its own.
fn sample(f: &CloudFile) -> bool {
    f.path.split('/').any(|part| {
        let p = part.to_ascii_lowercase();
        p == "sample"
            || p == "samples"
            || p.starts_with("sample.")
            || p.contains("-sample.")
            || p.contains(".sample.")
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_premiumize::{CLIENT_ID, KEY, MockPremiumize};

    #[tokio::test]
    async fn browses_the_cloud_and_its_transfers() {
        let mock = MockPremiumize::start().await;
        let pm = Premiumize::new(&mock.base(), KEY);
        assert!(pm.account().await.unwrap().is_some());
        let root = pm.folder(None).await.unwrap();
        assert_eq!(
            root.iter()
                .map(|e| (e.name.as_str(), e.folder))
                .collect::<Vec<_>>(),
            [
                ("Films", true),
                ("Notes.txt", false),
                ("Show.S01E01.mkv", false)
            ],
            "folders first"
        );
        assert!(playable(&root[2]) && !playable(&root[1]) && !playable(&root[0]));
        let films = pm.folder(Some(&root[0].id)).await.unwrap();
        assert_eq!(films[0].name, "A Film (2019).mp4");
        assert!(films[0].link.starts_with("https://"));
        // A search finds files anywhere in the cloud by name.
        let found = pm.search("film").await.unwrap();
        assert_eq!(
            found.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["Films", "A Film (2019).mp4"]
        );
        // The whole cloud at once, then a file's link when it plays.
        let all = pm.all_files().await.unwrap();
        assert_eq!(all[2].path, "Films/A Film (2019).mp4");
        let lib = library(&all);
        assert_eq!(
            (
                lib.movies[0].title.as_str(),
                lib.movies[0].year,
                lib.shows[0].title.as_str()
            ),
            ("A Film", Some(2019), "Show"),
            "Notes.txt is no title"
        );
        assert!(pm.link("f3").await.unwrap().starts_with("https://"));
        assert!(pm.link("gone").await.is_err());
        let t = pm.transfers().await.unwrap();
        assert_eq!((t[0].status.as_str(), t[0].progress), ("running", 0.42));
        // A wrong key is Premiumize's error, by its message.
        let bad = Premiumize::new(&mock.base(), "wrong");
        assert!(matches!(bad.folder(None).await, Err(PmError::Api(m)) if m.contains("auth")));
    }

    /// New, because nothing owns release names: films and episodes by name, the title ending at the year, the
    /// episode or a tag, and the folder's name when the file's names none.
    #[test]
    fn release_names_become_films_and_series() {
        for (name, title, year, episode) in [
            (
                "The.Matrix.1999.1080p.BluRay.x264-GRP.mkv",
                "The Matrix",
                Some(1999),
                None,
            ),
            ("A Film (2019).mp4", "A Film", Some(2019), None),
            ("1917.2019.2160p.UHD.mkv", "1917", Some(2019), None),
            (
                "Dark.S02E03.German.720p.WEB.mkv",
                "Dark",
                None,
                Some((2, 3)),
            ),
            (
                "the_office_s01e02_hdtv.avi",
                "the office",
                None,
                Some((1, 2)),
            ),
            ("Arrival.WEBRip.mkv", "Arrival", None, None),
            ("S01E02.mkv", "", None, Some((1, 2))),
            ("Show.S01.E02.mkv", "Show", None, Some((1, 2))),
            (
                "Charlotte's.Web.2006.mkv",
                "Charlotte's Web",
                Some(2006),
                None,
            ),
            ("Web.of.Lies.S01E01.mkv", "Web of Lies", None, Some((1, 1))),
            (
                "Blade.Runner.2049.2017.mkv",
                "Blade Runner 2049",
                Some(2017),
                None,
            ),
            ("Arrival.2016-GRP.mkv", "Arrival", Some(2016), None),
            ("Arrival.1080p-GRP.mkv", "Arrival", None, None),
            ("Dark.S01.1080p.mkv", "Dark", None, None),
            ("1080p.mkv", "", None, None),
            ("Dark.S01.2017.mkv", "Dark", None, None),
            (
                "The.Matrix.1999.1080p.2024.mkv",
                "The Matrix",
                Some(1999),
                None,
            ),
        ] {
            assert_eq!(
                release(name),
                Release {
                    title: title.into(),
                    year,
                    episode
                },
                "{name}"
            );
        }
        let f = |id: &str, path: &str, size: u64, at: i64| CloudFile {
            id: id.into(),
            name: path.rsplit('/').next().unwrap().into(),
            path: path.into(),
            size,
            created_at: at,
            mime: String::new(),
        };
        let lib = library(&[
            f("1", "Dark/Season 1/S01E02.mkv", 5, 10),
            f("2", "Dark.S01E01.720p.mkv", 5, 20),
            f("3", "Dark.S01E01.1080p.mkv", 9, 5),
            f("4", "Arrival.2016.mkv", 7, 30),
            f("5", "Arrival.2016/Sample/arrival-sample.mkv", 1, 40),
            f("6", "Old.Film.1950.mkv", 7, 1),
            f("8", "Other/S01/S01E01.mkv", 5, 2),
            f("9", "Heat.1995/1080p.mkv", 5, 3),
            f("10", "Season.of.the.Witch.2011/1080p.mkv", 5, 4),
            f("7", "readme.nfo", 1, 50),
            f("11", "The.Joy.Season.11.S11E01.mkv", 5, 1),
            f("12", "The Joy - Season 12 - S01E01.mkv", 5, 1),
            f("13", "The Joy (Staffel 13)/S13E01.mkv", 5, 1),
        ]);
        let movies: Vec<_> = lib
            .movies
            .iter()
            .map(|m| (m.title.as_str(), m.file.id.as_str()))
            .collect();
        assert_eq!(
            movies,
            [
                ("Arrival", "4"),
                ("Season of the Witch", "10"),
                ("Heat", "9"),
                ("Old Film", "6")
            ],
            "newest first, no sample, no .nfo"
        );
        assert_eq!(lib.movies[2].year, Some(1995), "the folder's year");
        let shows: Vec<_> = lib.shows.iter().map(|s| s.title.as_str()).collect();
        assert_eq!(
            shows,
            ["Dark", "Other", "The Joy"],
            "folders name the shows of S01E02.mkv, past season folders"
        );
        let eps: Vec<_> = lib.shows[0]
            .episodes
            .iter()
            .map(|e| (e.season, e.episode, e.file.id.as_str()))
            .collect();
        assert_eq!(eps, [(1, 1, "3"), (1, 2, "1")], "the larger copy of S01E01");
        let seasons: Vec<_> = lib.shows[2].episodes.iter().map(|e| e.season).collect();
        assert_eq!(seasons, [11, 12, 13], "one series, its seasons by name");
        assert_eq!(lib.shows[0].added, 10, "from the copies kept");
    }

    #[tokio::test]
    async fn device_flow_pending_then_token() {
        let mock = MockPremiumize::start().await;
        let code = device_start(&mock.base(), CLIENT_ID).await.unwrap();
        assert_eq!(code.verification_uri, "https://www.premiumize.me/device");
        assert!(code.interval >= 5);
        let base = mock.base();
        let poll = || device_poll(&base, CLIENT_ID, &code.device_code);
        assert_eq!(poll().await.unwrap(), DevicePoll::Pending);
        mock.confirm();
        assert_eq!(poll().await.unwrap(), DevicePoll::Token(KEY.to_string()));
        assert_eq!(form(&[("a b", "x/y&z")]), "a%20b=x%2Fy%26z");
        assert!(matches!(
            device_poll(&mock.base(), CLIENT_ID, "unknown").await.unwrap(),
            DevicePoll::Failed(e) if e == "invalid_grant"
        ));
    }
}
