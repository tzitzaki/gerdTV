//! Free TV every profile gets next to its provider's channels (owner decision, docs/DECISIONS.md "Free TV"):
//! - "Public TV (DE)": the German public broadcasters' own live streams (fixed HLS URLs, listed below);
//! - "Pluto TV": Pluto's free channels for the device's region, listed and played through Pluto's session API.
//!
//! They never use the provider's connections. Rows carry keys starting with [PREFIX], which a provider sync leaves
//! alone (db::Sync::finish); [write] replaces them after every sync of a profile. Their guides come from the usual
//! matching: the public channels by name from the provider's or an extra guide, Pluto's by its channel id from the
//! community guide [PLUTO_GUIDE] (added once as an extra guide source when Pluto's channels first arrive).
//!
//! Pluto streams need a session token in their URL. [prepare] fetches one (cached for the process, renewed after the
//! `refreshInSec` Pluto names, about 8 h; a token lasts 24 h), and the synchronous [stream_url] builds the URL from
//! the cached session, so the player's reconnects (which ask for the URL again, synchronously) keep working.
//!
//! Debug hints: a public channel that stopped playing: its broadcaster moved the URL; `just test-live` probes every
//! URL in [PUBLIC_DE] (fix the list, release). "Pluto TV" missing after a sync: the log says "Pluto TV: …" with the
//! cause; the previous channels are kept meanwhile. A Pluto channel that fails with "no Pluto session": the app
//! played it without calling prepare first.

use crate::db::{self, Kind, NewItem};
use rusqlite::{Connection, params};
use serde::Deserialize;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Key and category prefix of every free row; a provider's keys never start like this (xtream.rs, db::m3u_key).
pub const PREFIX: &str = "free:";
const PUBLIC_CATEGORY: &str = "free:de";
const PLUTO_CATEGORY: &str = "free:pluto";
const PLUTO_KEY: &str = "free:pluto:";

/// Pluto's community guide (the channel ids are Pluto's own), already listed among Settings → Guide's community guides.
pub const PLUTO_GUIDE: &str = "https://i.mjh.nz/PlutoTV/de.xml.gz";

/// The public broadcasters' own streams: (key suffix, name as guides spell it, HLS URL). Regional programmes in one
/// variant each (the capital's or the largest region's). The names match the guides' display names, so the guide
/// comes by name matching (epg.rs). Checked by `just test-live`; KiKA and arte have no "de"-only stream, their
/// worldwide ones are used.
pub const PUBLIC_DE: &[(&str, &str, &str)] = &[
    (
        "daserste",
        "Das Erste",
        "https://daserste-live.ard-mcdn.de/daserste/live/hls/de/master.m3u8",
    ),
    (
        "zdf",
        "ZDF",
        "https://zdf-hls-15.akamaized.net/hls/live/2016498/de/high/master.m3u8",
    ),
    (
        "zdfneo",
        "ZDFneo",
        "https://zdf-hls-16.akamaized.net/hls/live/2016499/de/high/master.m3u8",
    ),
    (
        "zdfinfo",
        "ZDFinfo",
        "https://zdf-hls-17.akamaized.net/hls/live/2016500/de/high/master.m3u8",
    ),
    (
        "3sat",
        "3sat",
        "https://zdf-hls-18.akamaized.net/hls/live/2016501/dach/high/master.m3u8",
    ),
    (
        "phoenix",
        "phoenix",
        "https://zdf-hls-19.akamaized.net/hls/live/2016502/de/high/master.m3u8",
    ),
    (
        "arte",
        "arte",
        "https://artesimulcast.akamaized.net/hls/live/2030993/artelive_de/index.m3u8",
    ),
    // arte's French feed too (French sound and programme); "(FR)" lets French guides match it, not German ones.
    (
        "artefr",
        "arte (FR)",
        "https://artesimulcast.akamaized.net/hls/live/2031003/artelive_fr/index.m3u8",
    ),
    (
        "kika",
        "KiKA",
        "https://kikahls.akamaized.net/hls/live/2022690/livetvkika_ww/master.m3u8",
    ),
    (
        "tagesschau24",
        "tagesschau24",
        "https://tagesschau-live.ard-mcdn.de/tagesschau/live/hls/de/master.m3u8",
    ),
    (
        "one",
        "ONE",
        "https://mcdn-one.ard.de/ardone/hls/master.m3u8",
    ),
    (
        "ardalpha",
        "ARD alpha",
        "https://mcdn.br.de/br/fs/ard_alpha/hls/de/master.m3u8",
    ),
    (
        "br",
        "BR Fernsehen",
        "https://mcdn.br.de/br/fs/bfs_sued/hls/de/master.m3u8",
    ),
    (
        "hr",
        "hr-fernsehen",
        "https://hrhls.akamaized.net/hls/live/2024525/hrhls/index.m3u8",
    ),
    (
        "mdr",
        "MDR Fernsehen",
        "https://mdrtvsnhls.akamaized.net/hls/live/2016928/mdrtvsn/index.m3u8",
    ),
    (
        "ndr",
        "NDR Fernsehen",
        "https://mcdn.ndr.de/ndr/hls/ndr_fs/ndr_hh/master.m3u8",
    ),
    (
        "radiobremen",
        "Radio Bremen TV",
        "https://rbhlslive.akamaized.net/hls/live/2020435/rbfs/master.m3u8",
    ),
    (
        "rbb",
        "rbb Fernsehen",
        "https://rbb-hls-berlin.akamaized.net/hls/live/2017824/rbb_berlin/index.m3u8",
    ),
    (
        "sr",
        "SR Fernsehen",
        "https://srfs.akamaized.net/hls/live/689649/srfsgeo/index.m3u8",
    ),
    (
        "swr",
        "SWR Fernsehen",
        "https://swrbwd-hls.akamaized.net/hls/live/2018672/swrbwd/master.m3u8",
    ),
    (
        "wdr",
        "WDR Fernsehen",
        "https://wdr-live.ard-mcdn.de/wdr/live/hls/de/master.m3u8",
    ),
];

#[derive(Debug, thiserror::Error)]
pub enum FreeError {
    #[error("Pluto TV: {0}")]
    Network(String),
    #[error("Pluto TV answered {0}")]
    Http(u16),
    #[error("Pluto TV: unreadable answer ({0})")]
    Parse(String),
    #[error("no Pluto session (prepare the stream first)")]
    NoSession,
}

// ---- Pluto's session API ----

/// What Pluto's boot call answers (only the parts used).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Boot {
    servers: Servers,
    /// Query parameters Pluto wants on every stream URL (device, region, consent …).
    stitcher_params: String,
    session_token: String,
    /// When Pluto wants the session renewed.
    refresh_in_sec: u64,
}

#[derive(Debug, Clone, Deserialize)]
struct Servers {
    channels: String,
    stitcher: String,
}

#[derive(Debug, Clone)]
struct Session {
    boot: Boot,
    at: Instant,
}

/// One session per process, shared by every profile (Pluto's channels don't depend on the provider).
static SESSION: Mutex<Option<Session>> = Mutex::new(None);

/// Where Pluto's boot call goes; None: Pluto's own. Tests point it at their mock (no real network in tests).
static BOOT_URL: Mutex<Option<String>> = Mutex::new(None);

/// Points Pluto's boot call at `url` for this process (the integration tests' mock panel, which refuses it, so the
/// tests run without Pluto and without the network). Drops the cached session.
pub fn set_boot_url(url: &str) {
    *BOOT_URL.lock().unwrap() = Some(url.to_string());
    *SESSION.lock().unwrap() = None;
}

/// Pluto expects a device id; a random one per process (never anything about the device).
fn device_id() -> &'static str {
    static ID: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    ID.get_or_init(|| {
        let h = crate::pairing::hex(&crate::pairing::random::<16>());
        // UUID v4 layout: 8-4-4-4-12, version nibble 4.
        format!(
            "{}-{}-4{}-a{}-{}",
            &h[0..8],
            &h[8..12],
            &h[13..16],
            &h[17..20],
            &h[20..32]
        )
    })
}

fn client() -> Result<reqwest::Client, FreeError> {
    crate::net::client_builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(30))
        .build()
        .map_err(|e| FreeError::Network(crate::net::error_text(e)))
}

async fn get_json<T: serde::de::DeserializeOwned>(
    req: reqwest::RequestBuilder,
) -> Result<T, FreeError> {
    let net = |e: reqwest::Error| FreeError::Network(crate::net::error_text(e));
    let res = req.send().await.map_err(net)?;
    if !res.status().is_success() {
        return Err(FreeError::Http(res.status().as_u16()));
    }
    let body = res.bytes().await.map_err(net)?;
    serde_json::from_slice(&body).map_err(|e| FreeError::Parse(e.to_string()))
}

/// The cached session, or a fresh one when there is none or Pluto asked for renewal.
async fn session() -> Result<Boot, FreeError> {
    if let Some(s) = SESSION.lock().unwrap().as_ref()
        && s.at.elapsed() < Duration::from_secs(s.boot.refresh_in_sec)
    {
        return Ok(s.boot.clone());
    }
    let id = device_id();
    let url = BOOT_URL.lock().unwrap().clone();
    let url = url.as_deref().unwrap_or("https://boot.pluto.tv/v4/start");
    let boot: Boot = get_json(client()?.get(url).query(&[
        ("appName", "web"),
        ("appVersion", "8.0.0"),
        ("deviceVersion", "1"),
        ("deviceModel", "web"),
        ("deviceMake", "gerdtv"),
        ("deviceType", "web"),
        ("clientID", id),
        ("clientModelNumber", "1.0.0"),
        ("serverSideAds", "false"),
    ]))
    .await?;
    *SESSION.lock().unwrap() = Some(Session {
        boot: boot.clone(),
        at: Instant::now(),
    });
    Ok(boot)
}

/// Makes sure [stream_url] can build `key`'s URL: for a Pluto channel, a fresh enough session. Anything else: nothing.
pub async fn prepare(key: &str) -> Result<(), FreeError> {
    if key.starts_with(PLUTO_KEY) {
        session().await?;
    }
    Ok(())
}

/// A Pluto channel's stream URL from the cached session (see [prepare]).
pub fn pluto_url(key: &str) -> Result<String, FreeError> {
    let id = key.strip_prefix(PLUTO_KEY).unwrap_or(key);
    let guard = SESSION.lock().unwrap();
    let boot = &guard.as_ref().ok_or(FreeError::NoSession)?.boot;
    Ok(stitch_url(boot, id))
}

fn stitch_url(boot: &Boot, id: &str) -> String {
    format!(
        "{}/v2/stitch/hls/channel/{id}/master.m3u8?{}&jwt={}&masterJWTPassthrough=true",
        boot.servers.stitcher.trim_end_matches('/'),
        boot.stitcher_params,
        boot.session_token
    )
}

#[derive(Debug, Deserialize)]
struct ChannelList {
    data: Vec<PlutoChannel>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PlutoChannel {
    id: String,
    name: String,
    #[serde(default)]
    number: Option<u32>,
    #[serde(default)]
    images: Vec<Image>,
    #[serde(default)]
    pluto_office_only: bool,
}

#[derive(Debug, Deserialize)]
struct Image {
    #[serde(rename = "type")]
    kind: String,
    url: String,
}

/// Pluto's channel list as catalogue rows (region from the caller's address, as Pluto decides).
async fn pluto_channels() -> Result<Vec<NewItem>, FreeError> {
    let boot = session().await?;
    let url = format!(
        "{}/v2/guide/channels?channelIds=&offset=0&limit=1000&sort=number%3Aasc",
        boot.servers.channels.trim_end_matches('/')
    );
    let list: ChannelList = get_json(client()?.get(url).bearer_auth(&boot.session_token)).await?;
    Ok(pluto_items(list))
}

fn pluto_items(list: ChannelList) -> Vec<NewItem> {
    list.data
        .into_iter()
        .filter(|c| !c.pluto_office_only)
        .map(|c| NewItem {
            key: format!("{PLUTO_KEY}{}", c.id),
            logo: c
                .images
                .iter()
                .find(|i| i.kind == "colorLogoPNG")
                .map(|i| i.url.clone())
                .unwrap_or_default(),
            epg_id: c.id,
            name: c.name,
            number: c.number,
            category: PLUTO_CATEGORY.into(),
            ..NewItem::default()
        })
        .collect()
}

fn public_items() -> Vec<NewItem> {
    PUBLIC_DE
        .iter()
        .map(|(id, name, url)| NewItem {
            key: format!("{PUBLIC_CATEGORY}:{id}"),
            name: (*name).into(),
            url: (*url).into(),
            category: PUBLIC_CATEGORY.into(),
            ..NewItem::default()
        })
        .collect()
}

/// Fetches Pluto's channels and writes all free rows into a profile's catalogue. Pluto unreachable: the public
/// channels are still written and Pluto's previous rows kept (logged), so a sync never fails because of Pluto.
pub async fn sync(conn: &Mutex<Connection>) -> db::Result<()> {
    let pluto = match pluto_channels().await {
        Ok(p) => Some(p),
        Err(e) => {
            tracing::warn!("{e}; keeping the previous Pluto TV channels");
            None
        }
    };
    write(&mut conn.lock().unwrap(), pluto.as_deref())
}

/// Replaces the free rows (None for Pluto: keep its rows as they are). Adds Pluto's guide as an extra source the
/// first time Pluto's channels arrive (a user who removes it later keeps it removed).
pub fn write(conn: &mut Connection, pluto: Option<&[NewItem]>) -> db::Result<()> {
    let had_pluto: bool = conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM items WHERE key LIKE ?1 || '%')",
        [PLUTO_KEY],
        |r| r.get(0),
    )?;
    let mut s = db::Sync::begin(conn)?;
    // Both groups always: a group without channels isn't listed (db::categories joins the items).
    s.category(Kind::Live, PUBLIC_CATEGORY, "Public TV (DE)");
    s.category(Kind::Live, PLUTO_CATEGORY, "Pluto TV");
    for it in public_items() {
        s.item(Kind::Live, it); // a few hundred rows: one step, in finish_free's transaction
    }
    let keep = match pluto {
        Some(items) if !items.is_empty() => {
            for it in items {
                s.item(Kind::Live, it.clone());
            }
            None
        }
        // Nothing new: keep what there is (an empty list is a hiccup, as with providers' lists in xtream.rs).
        _ => Some(PLUTO_KEY),
    };
    s.finish_free(conn, keep)?;
    if !had_pluto && pluto.is_some_and(|p| !p.is_empty()) {
        conn.execute(
            "INSERT OR IGNORE INTO epg_sources (url, builtin, updated_at) VALUES (?1, 0, ?2)",
            params![PLUTO_GUIDE, crate::library::now()],
        )?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pluto(n: usize) -> Vec<NewItem> {
        let json = format!(
            r#"{{"data":[{}]}}"#,
            (0..n)
                .map(|i| format!(
                    r#"{{"id":"p{i}","name":"Channel {i}","number":{i},"images":[{{"type":"colorLogoPNG","url":"https://img.invalid/{i}.png"}}]}}"#
                ))
                .chain([r#"{"id":"x","name":"Office","plutoOfficeOnly":true}"#.to_string()])
                .collect::<Vec<_>>()
                .join(",")
        );
        pluto_items(serde_json::from_str(&json).unwrap())
    }

    fn keys(conn: &Connection, like: &str) -> Vec<String> {
        let mut st = conn
            .prepare("SELECT key FROM items WHERE key LIKE ?1 ORDER BY key")
            .unwrap();
        st.query_map([like], |r| r.get(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap()
    }

    #[test]
    fn free_rows_survive_provider_syncs_and_pluto_hiccups() {
        let mut conn = db::open(std::path::Path::new(":memory:")).unwrap();
        write(&mut conn, Some(&pluto(3))).unwrap();
        // Pluto's office-only channel is left out, its logo and guide id come along.
        assert_eq!(keys(&conn, "free:pluto:%").len(), 3);
        let (logo, epg): (String, String) = conn
            .query_row(
                "SELECT logo, epg_id FROM items WHERE key = 'free:pluto:p1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(
            (logo.as_str(), epg.as_str()),
            ("https://img.invalid/1.png", "p1")
        );
        // Pluto's guide was added once.
        let guide = |c: &Connection| -> i64 {
            c.query_row(
                "SELECT count(*) FROM epg_sources WHERE url = ?1",
                [PLUTO_GUIDE],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!(guide(&conn), 1);

        // A provider sync replaces only its own rows and categories.
        db::import_m3u(
            &mut conn,
            "#EXTM3U\n#EXTINF:-1 group-title=\"News\",A\nhttp://h.invalid/a.ts\n".as_bytes(),
            &[],
        )
        .unwrap();
        assert_eq!(keys(&conn, "free:de:%").len(), PUBLIC_DE.len());
        assert_eq!(keys(&conn, "free:pluto:%").len(), 3);
        let cats: Vec<String> = conn
            .prepare("SELECT id FROM categories ORDER BY position")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        assert_eq!(
            cats,
            ["News", "free:de", "free:pluto"],
            "free groups after the provider's"
        );

        // Pluto unreachable or empty: its rows stay; a shorter list removes the channels it dropped.
        write(&mut conn, None).unwrap();
        write(&mut conn, Some(&[])).unwrap();
        assert_eq!(keys(&conn, "free:pluto:%").len(), 3);
        write(&mut conn, Some(&pluto(2))).unwrap();
        assert_eq!(
            keys(&conn, "free:pluto:%"),
            ["free:pluto:p0", "free:pluto:p1"]
        );
        assert_eq!(
            keys(&conn, "url:%").len(),
            1,
            "the provider's row is untouched"
        );

        // A guide the user removed doesn't come back while Pluto's channels stay.
        conn.execute("DELETE FROM epg_sources", []).unwrap();
        write(&mut conn, Some(&pluto(2))).unwrap();
        assert_eq!(guide(&conn), 0);
    }

    #[test]
    fn pluto_urls_carry_the_session_token() {
        let boot = Boot {
            servers: Servers {
                channels: "https://c.invalid".into(),
                stitcher: "https://s.invalid/".into(),
            },
            stitcher_params: "country=DE&deviceId=x".into(),
            session_token: "tok".into(),
            refresh_in_sec: 28800,
        };
        assert_eq!(
            stitch_url(&boot, "abc"),
            "https://s.invalid/v2/stitch/hls/channel/abc/master.m3u8?country=DE&deviceId=x&jwt=tok&masterJWTPassthrough=true"
        );
        let id = device_id();
        assert_eq!((id.len(), &id[14..15], &id[19..20]), (36, "4", "a"));
    }
}
