//! Mediathek (owner request: the public broadcasters' on-demand films, "like MediathekView"): the films of ARD, ZDF,
//! arte, 3sat, ORF, SRF and the others from MediathekView's film list, searched through MediathekViewWeb's query API
//! (`POST /api/query`, https://github.com/mediathekview/mediathekviewweb/blob/master/API.md). The list is crawled
//! by the MediathekView project from the broadcasters' web players; the films play straight from the broadcasters'
//! CDNs (mostly MP4). For personal use: the broadcasters offer no API for third-party apps (HANDOVER notes the risk).
//!
//! Debug hints: the API wants the JSON body sent as `text/plain`; it answers `{"result": …, "err": null}`, and a
//! non-null `err` becomes `MtError::Api`. Without a query it lists the newest films (sorted by broadcast time).

use serde_json::{Value, json};
use std::time::Duration;

/// The service's address (tests pass the mock's).
pub const BASE: &str = "https://mediathekviewweb.de";

/// Browsing without a query skips clips shorter than this (trailers, snippets): seconds.
const BROWSE_MIN_SECS: u32 = 5 * 60;

#[derive(Debug, thiserror::Error)]
pub enum MtError {
    #[error("Mediathek: {0}")]
    Api(String),
    #[error("Mediathek answered HTTP {0}")]
    Http(u16),
    #[error("network error: {0}")]
    Network(String),
    #[error("unexpected answer from the Mediathek")]
    Parse,
}

/// One film of the list.
#[derive(Debug, Clone, PartialEq)]
pub struct Film {
    pub id: String,
    /// The broadcaster as MediathekView names it ("ARD", "ZDF", "ARTE.DE", "3Sat" …).
    pub channel: String,
    /// The programme it belongs to ("Tatort"); the title is the film's own.
    pub topic: String,
    pub title: String,
    pub description: String,
    /// Broadcast time, UTC seconds.
    pub timestamp: i64,
    pub duration: u32,
    /// The best video: HD when there is one, else the normal one.
    pub url: String,
    /// The film's page at the broadcaster.
    pub website: String,
}

fn text(v: &Value) -> String {
    v.as_str().unwrap_or_default().to_string()
}

/// Films matching `query` in their title or programme (all when empty: the newest), of one broadcaster when
/// `channel` is set, newest first; `size` from `offset`.
pub async fn search(
    base: &str,
    query: &str,
    channel: Option<&str>,
    offset: u32,
    size: u32,
) -> Result<Vec<Film>, MtError> {
    let mut queries = Vec::new();
    if !query.trim().is_empty() {
        queries.push(json!({ "fields": ["title", "topic"], "query": query.trim() }));
    }
    if let Some(c) = channel {
        queries.push(json!({ "fields": ["channel"], "query": c }));
    }
    let mut body = json!({
        "queries": queries, "sortBy": "timestamp", "sortOrder": "desc",
        "future": false, "offset": offset, "size": size,
    });
    if query.trim().is_empty() {
        body["duration_min"] = json!(BROWSE_MIN_SECS);
    }
    let network = |e: reqwest::Error| MtError::Network(crate::net::error_text(e));
    static HTTP: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    let http = crate::net::shared(&HTTP, |b| {
        b.connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(30))
    });
    let res = http
        .post(format!("{}/api/query", base.trim_end_matches('/')))
        .header("Content-Type", "text/plain")
        .body(body.to_string())
        .send()
        .await
        .map_err(network)?;
    if !res.status().is_success() {
        return Err(MtError::Http(res.status().as_u16()));
    }
    let v: Value =
        serde_json::from_slice(&res.bytes().await.map_err(network)?).map_err(|_| MtError::Parse)?;
    if !v["err"].is_null() {
        return Err(MtError::Api(v["err"].to_string()));
    }
    Ok(v["result"]["results"]
        .as_array()
        .ok_or(MtError::Parse)?
        .iter()
        .map(|f| Film {
            id: text(&f["id"]),
            channel: text(&f["channel"]),
            topic: text(&f["topic"]),
            title: text(&f["title"]),
            description: text(&f["description"]),
            timestamp: f["timestamp"].as_i64().unwrap_or(0),
            duration: f["duration"].as_u64().unwrap_or(0) as u32,
            url: [&f["url_video_hd"], &f["url_video"]]
                .into_iter()
                .map(text)
                .find(|u| !u.is_empty())
                .unwrap_or_default(),
            website: text(&f["url_website"]),
        })
        // Nothing to play without a video (the list has a few such entries).
        .filter(|f| !f.url.is_empty())
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_mediathek::MockMediathek;

    #[tokio::test]
    async fn finds_films_newest_first_by_title_and_channel() {
        let mock = MockMediathek::start().await;
        // Browsing: the newest films, clips left out, the HD video preferred, the entry without a video dropped.
        let newest = search(&mock.base(), "", None, 0, 50).await.unwrap();
        assert_eq!(
            newest.iter().map(|f| f.title.as_str()).collect::<Vec<_>>(),
            ["Tatort: Am Fluss", "Wetter am Abend", "Doku: Wälder"]
        );
        assert!(newest[0].url.ends_with("_hd.mp4") && newest[1].url.ends_with("_sd.mp4"));
        // A query matches title or programme; a channel narrows it.
        let found = search(&mock.base(), "tatort", None, 0, 50).await.unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].topic, "Tatort");
        let zdf = search(&mock.base(), "", Some("ZDF"), 0, 50).await.unwrap();
        assert_eq!(
            zdf.iter().map(|f| f.channel.as_str()).collect::<Vec<_>>(),
            ["ZDF"]
        );
        // The service's error comes back as one.
        assert!(matches!(
            search(&mock.base(), "fail", None, 0, 50).await,
            Err(MtError::Api(_))
        ));
    }
}
