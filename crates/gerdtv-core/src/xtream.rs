//! Xtream Codes client and sync (the main source). Talks to `player_api.php` like every XC panel:
//! account info first (auth, status, expiry, max_connections), then the three category lists (shown at once), then
//! the three stream lists, written into the profile database in one transaction (db::Sync).
//!
//! Credentials never leave this struct: error messages drop the request URL (`net::error_text`), stream URLs
//! are built on demand (`stream_url`) and never stored. Panel quirks handled: numbers sent as strings, empty strings
//! for missing values, `null` EPG ids, unknown ids answered with `[]`.
//!
//! Debug hints: `XcError::Auth` = the panel said auth 0 (wrong login); `Expired` = status/expiry; a `Parse` error
//! names the action whose JSON didn't match (log the body length, never the body: it can hold the login).

use crate::db::{self, Kind, NewItem};
use serde_json::Value;
use std::time::Duration;

#[derive(Debug, thiserror::Error)]
pub enum XcError {
    #[error("the server rejected the login")]
    Auth,
    #[error("the account has expired or is disabled ({0})")]
    Expired(String),
    #[error("the server answered HTTP {0}")]
    Http(u16),
    #[error("network error: {0}")]
    Network(String),
    #[error("unexpected answer to {0}")]
    Parse(&'static str),
    #[error("database error: {0}")]
    Db(#[from] rusqlite::Error),
}

pub type Result<T> = std::result::Result<T, XcError>;

/// What the panel says about the account.
#[derive(Debug, Clone, PartialEq)]
pub struct Account {
    pub status: String,
    /// Unix seconds; None = no expiry.
    pub expires: Option<i64>,
    pub max_connections: u32,
    pub active_connections: u32,
    /// The server's clock against UTC in seconds (its local time − UTC, in 15-minute steps; 0 when it doesn't say):
    /// catch-up URLs name the start in the server's local time.
    pub time_offset: i64,
}

pub struct Xtream {
    http: reqwest::Client,
    base: String,
    user: String,
    pass: String,
}

/// A number the panel may send as a number, a numeric string, or "".
fn num(v: &Value) -> Option<u64> {
    match v {
        Value::Number(n) => n.as_u64().or_else(|| n.as_f64().map(|f| f as u64)),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

/// A rating the panel may send as a number or a string; None for empty, garbage, 0 and anything outside 0–10.
fn rating(v: &Value) -> Option<f64> {
    let r = match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }?;
    (r > 0.0 && r <= 10.0).then_some(r)
}

fn text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        _ => String::new(),
    }
}

/// A movie's or series' details for its page (get_vod_info / get_series_info), fetched when the page opens and not
/// stored. Every field may be empty: panels fill them from TMDB, often only partly.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Details {
    pub plot: String,
    pub genre: String,
    pub cast: String,
    pub director: String,
    /// As the panel sends it ("2019-05-01" or "2019").
    pub release: String,
    pub duration_secs: Option<u32>,
    pub rating: Option<f64>,
    /// The first backdrop picture's URL.
    pub backdrop: String,
    /// The YouTube video id of the trailer (panels send an id or a whole YouTube URL).
    pub trailer: String,
    /// The panel's TMDB id, which spares TMDB a search (tmdb.rs).
    pub tmdb_id: Option<u64>,
    /// Directors and leading cast with their TMDB ids (their pages: Library::person); TMDB only, panels name people
    /// in `cast` and `director` without ids.
    pub people: Vec<crate::tmdb::Person>,
}

/// A YouTube video id from what panels put into `youtube_trailer`: the id itself, or a watch, short, embed or
/// youtu.be URL; "" for anything else (an id is 11 letters, digits, '-' or '_').
pub fn trailer_id(raw: &str) -> String {
    let raw = raw.trim();
    let id = ["v=", "youtu.be/", "/embed/", "/shorts/"]
        .iter()
        .find_map(|m| raw.split_once(m).map(|(_, rest)| rest))
        .unwrap_or(raw);
    let id: String = id
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    if id.len() == 11 { id } else { String::new() }
}

fn details(info: &Value) -> Details {
    let first = |keys: &[&str]| {
        keys.iter()
            .map(|k| text(&info[*k]))
            .find(|s| !s.trim().is_empty())
            .unwrap_or_default()
    };
    Details {
        plot: first(&["plot", "description"]),
        genre: first(&["genre"]),
        cast: first(&["cast", "actors"]),
        director: first(&["director"]),
        release: first(&["releasedate", "releaseDate", "release_date"]),
        duration_secs: num(&info["duration_secs"]).map(|n| n as u32),
        rating: rating(&info["rating"]),
        backdrop: info["backdrop_path"]
            .as_array()
            .and_then(|a| a.first())
            .map(text)
            .unwrap_or_else(|| text(&info["backdrop_path"])),
        trailer: trailer_id(&text(&info["youtube_trailer"])),
        tmdb_id: num(&info["tmdb_id"]).or_else(|| num(&info["tmdb"])),
        people: Vec::new(), // names only (cast, director): no ids to link
    }
}

impl Xtream {
    /// `base` as the user typed it ("http://host:port", trailing slash and path tolerated).
    pub fn new(base: &str, user: &str, pass: &str, user_agent: Option<&str>) -> Xtream {
        let base = base
            .trim()
            .trim_end_matches('/')
            .trim_end_matches("/player_api.php")
            .to_string();
        let mut b = crate::net::client_builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(120));
        if let Some(ua) = user_agent.filter(|u| !u.is_empty()) {
            b = b.user_agent(ua.to_string());
        }
        Xtream {
            http: b.build().expect("HTTP client"),
            base,
            user: user.to_string(),
            pass: pass.to_string(),
        }
    }

    async fn api(&self, action: Option<&'static str>, extra: &[(&str, String)]) -> Result<Value> {
        serde_json::from_slice(&self.body(action, extra).await?)
            .map_err(|_| XcError::Parse(action.unwrap_or("account info")))
    }

    async fn body(
        &self,
        action: Option<&'static str>,
        extra: &[(&str, String)],
    ) -> Result<impl std::ops::Deref<Target = [u8]> + use<>> {
        let mut query: Vec<(&str, String)> = vec![
            ("username", self.user.clone()),
            ("password", self.pass.clone()),
        ];
        if let Some(a) = action {
            query.push(("action", a.to_string()));
        }
        query.extend(extra.iter().map(|(k, v)| (*k, v.clone())));
        let res = self
            .http
            .get(format!("{}/player_api.php", self.base))
            .query(&query)
            .send()
            .await
            .map_err(|e| XcError::Network(crate::net::error_text(e)))?;
        if !res.status().is_success() {
            return Err(XcError::Http(res.status().as_u16()));
        }
        res.bytes()
            .await
            .map_err(|e| XcError::Network(crate::net::error_text(e)))
    }

    /// Account info; `Auth` or `Expired` errors are hard errors (no retry loops, the user must act).
    pub async fn account(&self) -> Result<Account> {
        let v = self.api(None, &[]).await?;
        let u = &v["user_info"];
        if num(&u["auth"]) != Some(1) {
            return Err(XcError::Auth);
        }
        let status = text(&u["status"]);
        let expires = num(&u["exp_date"]).map(|e| e as i64);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        if status != "Active" || expires.is_some_and(|e| e < now) {
            return Err(XcError::Expired(status));
        }
        Ok(Account {
            status,
            expires,
            max_connections: num(&u["max_connections"]).unwrap_or(1) as u32,
            active_connections: num(&u["active_cons"]).unwrap_or(0) as u32,
            time_offset: server_offset(&v["server_info"]),
        })
    }

    /// The category lists for live, movies and series, in provider order: (kind, id, name).
    pub async fn categories(&self) -> Result<Vec<(Kind, String, String)>> {
        let mut out = Vec::new();
        for (kind, action) in [
            (Kind::Live, "get_live_categories"),
            (Kind::Movie, "get_vod_categories"),
            (Kind::Series, "get_series_categories"),
        ] {
            let v = self.api(Some(action), &[]).await?;
            for c in v.as_array().ok_or(XcError::Parse(action))? {
                out.push((kind, text(&c["category_id"]), text(&c["category_name"])));
            }
        }
        Ok(out)
    }

    /// All streams of one kind (Live, Movie or Series) as catalogue rows.
    pub async fn streams(&self, kind: Kind) -> Result<Vec<NewItem>> {
        let action = match kind {
            Kind::Live => "get_live_streams",
            Kind::Movie => "get_vod_streams",
            _ => "get_series",
        };
        let body = self.body(Some(action), &[]).await?;
        each(&body, |s| {
            let (prefix, id) = match kind {
                Kind::Live => ("live", num(&s["stream_id"])?),
                Kind::Movie => ("movie", num(&s["stream_id"])?),
                _ => ("series", num(&s["series_id"])?),
            };
            let name = text(&s["name"]);
            let year = name
                .rfind('(')
                .and_then(|i| name[i + 1..].get(..4))
                .and_then(|y| y.parse().ok())
                .filter(|y| (1900..2100).contains(y));
            Some(NewItem {
                key: format!("{prefix}:{id}"),
                category: text(&s["category_id"]),
                logo: text(if kind == Kind::Series {
                    &s["cover"]
                } else {
                    &s["stream_icon"]
                }),
                epg_id: text(&s["epg_channel_id"]),
                archive_days: if kind == Kind::Live && num(&s["tv_archive"]) == Some(1) {
                    num(&s["tv_archive_duration"]).unwrap_or(0) as u32
                } else {
                    0
                },
                number: if kind == Kind::Live {
                    num(&s["num"]).map(|n| n as u32)
                } else {
                    None
                },
                year,
                // Movies send `added`, series `last_modified` (unix seconds as strings); live channels don't
                // sort by either. Ratings come as "7.5", 7.5, "" or "0"; 0 means "not rated".
                added: if kind == Kind::Live {
                    None
                } else {
                    num(&s["added"])
                        .or_else(|| num(&s["last_modified"]))
                        .map(|t| t as i64)
                },
                rating: if kind == Kind::Live {
                    None
                } else {
                    rating(&s["rating"])
                },
                // Only the series list names genres (TMDB's, "Drama, Crime"); movies' come per title.
                genre: if kind == Kind::Series {
                    crate::db::genre_text(&text(&s["genre"]))
                } else {
                    String::new()
                },
                name,
                ..NewItem::default()
            })
        })
        .map_err(|_| XcError::Parse(action))
    }

    /// A series' episodes (get_series_info), as catalogue rows with `category` = the series key, in season and
    /// episode order. Fetched lazily when a series opens.
    pub async fn episodes(&self, series_id: u64) -> Result<Vec<NewItem>> {
        let v = self
            .api(
                Some("get_series_info"),
                &[("series_id", series_id.to_string())],
            )
            .await?;
        let mut out = Vec::new();
        if let Some(seasons) = v["episodes"].as_object() {
            for list in seasons.values() {
                for e in list.as_array().into_iter().flatten() {
                    let Some(id) = num(&e["id"]) else { continue };
                    out.push(NewItem {
                        key: format!("episode:{id}"),
                        name: text(&e["title"]),
                        category: format!("series:{series_id}"),
                        logo: text(&e["info"]["movie_image"]),
                        season: num(&e["season"]).map(|n| n as u32),
                        episode: num(&e["episode_num"]).map(|n| n as u32),
                        // When the panel got it (unix seconds): "New episodes" are the ones added after the last
                        // watched one.
                        added: num(&e["added"]).map(|t| t as i64),
                        ext: text(&e["container_extension"]),
                        ..NewItem::default()
                    });
                }
            }
        }
        out.sort_by_key(|e| (e.season, e.episode));
        Ok(out)
    }

    /// A movie's details (get_vod_info); an unknown id gives empty details.
    pub async fn vod_details(&self, vod_id: u64) -> Result<Details> {
        let v = self
            .api(Some("get_vod_info"), &[("vod_id", vod_id.to_string())])
            .await?;
        Ok(details(&v["info"]))
    }

    /// A series' details (get_series_info, the same call as [Self::episodes]).
    pub async fn series_details(&self, series_id: u64) -> Result<Details> {
        let v = self
            .api(
                Some("get_series_info"),
                &[("series_id", series_id.to_string())],
            )
            .await?;
        Ok(details(&v["info"]))
    }

    /// The panel's own guide (XMLTV), built when needed and never stored (it holds the login).
    pub fn xmltv_url(&self) -> String {
        format!(
            "{}/xmltv.php?username={}&password={}",
            self.base, self.user, self.pass
        )
    }

    /// The catch-up URL of a live channel's archive: `duration` minutes from `start` (UTC seconds), the start named
    /// in the server's local time (`time_offset` from the account): /timeshift/<user>/<pass>/<minutes>/
    /// <YYYY-MM-DD:HH-MM>/<id>.ts. `just test-live` checks a real panel answers it with MPEG-TS (it may start
    /// mid-packet); that the start minute is right shows only by watching (docs/DEVICE_CHECKS.md).
    pub fn catchup_url(
        &self,
        stream_id: u64,
        start: i64,
        minutes: u32,
        time_offset: i64,
    ) -> String {
        format!(
            "{}/timeshift/{}/{}/{minutes}/{}/{stream_id}.ts",
            self.base,
            self.user,
            self.pass,
            server_time(start + time_offset)
        )
    }

    /// The play URL of a stream (built at play time, never stored). Live defaults to `.ts`; the watchdog may ask
    /// for `m3u8` instead. Movies/episodes use their container extension.
    pub fn stream_url(&self, kind: Kind, id: u64, ext: &str) -> String {
        let dir = match kind {
            Kind::Live => "live",
            Kind::Movie => "movie",
            _ => "series",
        };
        format!("{}/{dir}/{}/{}/{id}.{ext}", self.base, self.user, self.pass)
    }
}

/// A full sync in db::Sync's steps (the connection taken per step, never during a download: the UI keeps browsing).
/// One list at a time is downloaded, written and dropped, so a big catalogue's lists never sit in memory together.
/// A download that fails midway keeps what was written and removes nothing (db::Sync).
pub async fn sync(mut conn: impl db::Steps, xc: &Xtream) -> Result<(Account, db::ImportStats)> {
    let account = xc.account().await?;
    let categories = xc.categories().await?;
    let mut s = conn.with(|c| db::Sync::begin(c))?;
    for (kind, id, name) in &categories {
        s.category(*kind, id, name);
    }
    let mut stats = db::ImportStats {
        categories: categories.len(),
        ..Default::default()
    };
    for kind in [Kind::Live, Kind::Movie, Kind::Series] {
        if !categories.iter().any(|c| c.0 == kind) {
            conn.with(|c| s.keep_groups(c, kind))?;
        }
        let items = xc.streams(kind).await?;
        if items.is_empty() {
            let kept = conn.with(|c| s.keep_kind(c, kind))?;
            if kept > 0 {
                tracing::warn!("{kind:?} list came back empty; keeping the {kept} known entries");
            }
        }
        for it in items {
            stats.entries += 1;
            if s.item(kind, it) {
                conn.with(|c| s.step(c))?;
            }
        }
    }
    stats.removed = conn.with(|c| s.finish(c))?;
    Ok((account, stats))
}

/// Reads a JSON array one element at a time through `f`: a list's whole `Value` tree takes many times the text's
/// memory (a TV box syncs 100k entries).
fn each<T>(json: &[u8], f: impl FnMut(&Value) -> Option<T>) -> serde_json::Result<Vec<T>> {
    struct Each<F, T>(F, std::marker::PhantomData<T>);
    impl<'de, T, F: FnMut(&Value) -> Option<T>> serde::de::Visitor<'de> for Each<F, T> {
        type Value = Vec<T>;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("a list")
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            mut self,
            mut seq: A,
        ) -> std::result::Result<Vec<T>, A::Error> {
            let mut out = Vec::new();
            while let Some(v) = seq.next_element::<Value>()? {
                out.extend((self.0)(&v));
            }
            Ok(out)
        }
    }
    use serde::Deserializer;
    let mut de = serde_json::Deserializer::from_slice(json);
    let out = de.deserialize_seq(Each(f, std::marker::PhantomData))?;
    de.end()?; // anything after the list: a broken answer, not a shorter catalogue
    Ok(out)
}

/// The server's offset from UTC: its `time_now` (local, "YYYY-MM-DD HH:MM:SS") against `timestamp_now` (UTC),
/// rounded to 15 minutes; 0 when either is missing.
fn server_offset(info: &Value) -> i64 {
    let digits: String = text(&info["time_now"])
        .chars()
        .filter(char::is_ascii_digit)
        .collect();
    match (crate::epg::parse_time(&digits), num(&info["timestamp_now"])) {
        (Some(local), Some(utc)) => ((local - utc as i64) as f64 / 900.0).round() as i64 * 900,
        _ => 0,
    }
}

/// "YYYY-MM-DD:HH-MM" for seconds since the epoch, as the timeshift URL wants it.
fn server_time(secs: i64) -> String {
    let rem = secs.rem_euclid(86_400);
    let (y, m, d) = crate::epg::civil_from_days(secs.div_euclid(86_400));
    format!(
        "{y:04}-{m:02}-{d:02}:{:02}-{:02}",
        rem / 3600,
        rem % 3600 / 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_xc::{MockXc, PASS, USER};
    use std::path::Path;

    #[test]
    fn catch_up_times_follow_the_server_clock() {
        // (UTC seconds, the server's local time as the timeshift URL names it) for an offset of +1 h.
        let table = [
            (1_763_830_800, "2025-11-22:18-00"), // 17:00 UTC
            (1_767_222_000, "2026-01-01:00-00"), // the year changes in local time only
            (951_825_600, "2000-02-29:13-00"),   // leap day
        ];
        for (utc, want) in table {
            assert_eq!(server_time(utc + 3600), want, "{utc}");
        }
        // The offset: local time_now against UTC timestamp_now, in 15-minute steps, 0 without both.
        let info = |now: &str, ts: i64| serde_json::json!({"time_now": now, "timestamp_now": ts});
        assert_eq!(
            server_offset(&info("2025-11-22 18:00:07", 1_763_830_800)),
            3600
        );
        assert_eq!(
            server_offset(&info("2025-11-22 22:29:50", 1_763_830_800)),
            5 * 3600 + 1800
        );
        assert_eq!(server_offset(&serde_json::json!({})), 0);
        let xc = Xtream::new("http://xc.example.invalid:8080", "u", "p", None);
        assert_eq!(
            xc.catchup_url(42, 1_763_830_800, 90, 3600),
            "http://xc.example.invalid:8080/timeshift/u/p/90/2025-11-22:18-00/42.ts"
        );
    }

    #[test]
    fn trailer_ids_from_what_panels_send() {
        for (raw, want) in [
            ("abcDEF12_-x", "abcDEF12_-x"),
            (
                "https://www.youtube.com/watch?v=abcDEF12_-x&t=3",
                "abcDEF12_-x",
            ),
            ("https://youtu.be/abcDEF12_-x", "abcDEF12_-x"),
            (
                "https://www.youtube.com/embed/abcDEF12_-x?rel=0",
                "abcDEF12_-x",
            ),
            (" abcDEF12_-x ", "abcDEF12_-x"),
            ("", ""),
            ("n/a", ""),
            ("https://example.invalid/trailer.mp4", ""),
        ] {
            assert_eq!(trailer_id(raw), want, "{raw}");
        }
    }

    #[tokio::test]
    async fn details_come_from_the_info_calls() {
        let mock = MockXc::start(200, 5).await;
        let xc = Xtream::new(&mock.base(), USER, PASS, None);
        let mut conn = db::open(Path::new(":memory:")).unwrap();
        sync(&mut conn, &xc).await.unwrap();
        let id: u64 = conn
            .query_row("SELECT key FROM items WHERE kind = 1 LIMIT 1", [], |r| {
                r.get::<_, String>(0)
            })
            .unwrap()
            .trim_start_matches("movie:")
            .parse()
            .unwrap();
        let d = xc.vod_details(id).await.unwrap();
        assert_eq!(d.plot, "A synthetic film.");
        assert_eq!(d.duration_secs, Some(5400));
        assert_eq!(d.trailer, "synthTrail1");
        assert_eq!(d.backdrop, "https://example.invalid/backdrop.jpg");
        assert_eq!(xc.vod_details(1).await.unwrap(), Details::default());
        let series: u64 = conn
            .query_row("SELECT key FROM items WHERE kind = 3 LIMIT 1", [], |r| {
                r.get::<_, String>(0)
            })
            .unwrap()
            .trim_start_matches("series:")
            .parse()
            .unwrap();
        let s = xc.series_details(series).await.unwrap();
        assert_eq!(
            (s.plot.as_str(), s.trailer.as_str()),
            ("A synthetic show.", "synthTrail2")
        );
    }

    #[tokio::test]
    async fn syncs_from_a_panel_and_reports_hard_errors() {
        let mock = MockXc::start(2000, 5).await;
        let xc = Xtream::new(&format!("{}/", mock.base()), USER, PASS, None);
        let mut conn = db::open(Path::new(":memory:")).unwrap();
        let (account, stats) = sync(&mut conn, &xc).await.unwrap();
        assert_eq!(
            (account.max_connections, account.status.as_str()),
            (2, "Active")
        );
        // 600 live + 1000 movies + the series (episodes are fetched lazily per series).
        let live: i64 = conn
            .query_row("SELECT count(*) FROM items WHERE kind = 0", [], |r| {
                r.get(0)
            })
            .unwrap();
        let movies: i64 = conn
            .query_row("SELECT count(*) FROM items WHERE kind = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!((live, movies), (600, 1000));
        assert!(stats.categories > 3 && stats.entries > 1600);
        let year: Option<u32> = conn
            .query_row("SELECT year FROM items WHERE kind = 1 LIMIT 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(year.is_some_and(|y| (1960..2030).contains(&y)));
        // "Recently added" and "rating": movies send `added`, series `last_modified`; "" and "0" are no rating.
        let (added, rated, unrated): (i64, i64, i64) = conn
            .query_row(
                "SELECT count(added), count(rating), sum(rating IS NULL) FROM items WHERE kind = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(added, 1000);
        assert!(rated > 0 && unrated > 0, "{rated} rated, {unrated} without");
        let (series_added, series_rated): (i64, i64) = conn
            .query_row(
                "SELECT count(added), count(rating) FROM items WHERE kind = 3",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert!(
            series_added > 0 && series_rated == 0,
            "series: last_modified, rating \"0\""
        );
        // Series carry the list's genres, normalised to "A, B" (each once); movies none (the panel's movie list has no genre).
        let genres: Vec<String> = conn
            .prepare("SELECT DISTINCT genre FROM items WHERE kind IN (1, 3) ORDER BY genre")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(genres, ["", "Comedy, Drama", "Drama, Crime"]);
        for (raw, want) in [
            (serde_json::json!("7.5"), Some(7.5)),
            (serde_json::json!(8), Some(8.0)),
            (serde_json::json!(""), None),
            (serde_json::json!("0"), None),
            (serde_json::json!("n/a"), None),
            (serde_json::json!("55"), None),
            (serde_json::json!(null), None),
        ] {
            assert_eq!(rating(&raw), want, "{raw}");
        }
        assert!(
            !db::search(&conn, "munchen", &[], None, 5, 0)
                .unwrap()
                .is_empty()
        );

        // Stream URLs are built, not stored.
        let url: String = conn
            .query_row("SELECT url FROM items WHERE key = 'live:100000'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(url, "");
        assert_eq!(
            xc.stream_url(Kind::Live, 100000, "ts"),
            format!("{}/live/{USER}/{PASS}/100000.ts", mock.base())
        );

        // A panel hiccup that answers [] for a whole list must not wipe that part of the catalogue.
        mock.empty_once("get_vod_streams");
        let (_, again) = sync(&mut conn, &xc).await.unwrap();
        let movies_after: i64 = conn
            .query_row("SELECT count(*) FROM items WHERE kind = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!((movies_after, again.removed), (1000, 0));
        // Nor one for a kind's groups: its titles would be in no list.
        let groups = |c: &rusqlite::Connection| -> i64 {
            c.query_row("SELECT count(*) FROM categories WHERE kind = 1", [], |r| {
                r.get(0)
            })
            .unwrap()
        };
        let before = groups(&conn);
        mock.empty_once("get_vod_categories");
        sync(&mut conn, &xc).await.unwrap();
        assert!(before > 0);
        assert_eq!(groups(&conn), before);

        // Hard errors: wrong login, expired account. The message never carries the credentials.
        let bad = Xtream::new(&mock.base(), USER, "wrong", None);
        assert!(matches!(bad.account().await, Err(XcError::Auth)));
        mock.set_expired(true);
        let e = xc.account().await.unwrap_err();
        assert!(matches!(e, XcError::Expired(ref s) if s == "Expired"));
        let down = Xtream::new("http://127.0.0.1:9", USER, PASS, None);
        let e = down.account().await.unwrap_err().to_string();
        assert!(
            e.starts_with("network error") && !e.contains(PASS) && !e.contains(USER),
            "{e}"
        );
    }
}
