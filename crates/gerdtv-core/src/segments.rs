//! Skip segments (recap, intro, end credits) per episode, fetched from two free community databases so the player
//! can offer "Skip recap" / "Skip intro" and "Next episode" at the right timestamps without user configuration.
//!
//! Sources (queried in parallel by [SegmentsClient::fetch]):
//! - TheIntroDB (`https://api.theintrodb.org`, keyed by TMDB series id): `GET /v4/media?tmdb_id=&season=&episode=&duration_ms=`.
//!   Returns arrays per kind (`intro`, `recap`, `credits`). `start_ms` may be `null` (means 0) on intro/recap,
//!   `end_ms` may be `null` (means to the end) on credits, and a `0→0` recap is its placeholder for "no recap".
//!   HTTP 404 is a normal "nothing known yet" answer.
//! - IntroDB (`https://api.introdb.app`, keyed by IMDb series id, asked only when we have one from TMDB):
//!   `GET /segments?imdb_id=&season=&episode=`. Returns one object or `null` per kind (`intro`, `recap`, `outro`).
//!
//! Merging and safety: because every timestamp comes from strangers, each service's answer passes sanity checks
//! before merging, so a bad entry in TheIntroDB lets IntroDB fill that kind in. Per kind TheIntroDB wins and
//! IntroDB fills what it lacks. [SegmentsClient::fetch] returns `None` only when at least one asked service failed
//! (network, non-200/non-404 status, or malformed JSON) *and* nothing usable was found, so the library never caches
//! an outage as "no segments".
//!
//! Debug hints: check `tmdb` rows keyed `segments:<item key>` in the profile DB — all-null fields mean both
//! services answered cleanly with nothing (re-checked after a day); a missing row means never asked, no TMDB id,
//! or an outage. Failures are logged at WARN with the service name only (never the URL).

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::time::Duration;

pub const THEINTRODB: &str = "https://api.theintrodb.org";
pub const INTRODB: &str = "https://api.introdb.app";

/// Intro and recap bounds: shorter than 5 s is almost certainly a bad submission (or TheIntroDB's `0→0` "no recap"
/// placeholder); longer than 20 min would skip half an episode.
const MIN_SEGMENT_MS: u64 = 5_000;
const MAX_SEGMENT_MS: u64 = 20 * 60 * 1_000;

/// One episode's segment JSON is a few hundred bytes; cap reads so a broken upstream cannot exhaust memory.
const MAX_BYTES: usize = 256 << 10;

/// A skippable range inside an episode, in milliseconds from stream start.
#[derive(Debug, Default, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Segment {
    pub start_ms: u64,
    pub end_ms: u64,
}

/// Skip timestamps for one episode; `credits_ms` is where the end credits start.
#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
pub struct Segments {
    pub recap: Option<Segment>,
    pub intro: Option<Segment>,
    pub credits_ms: Option<u64>,
}

impl Segments {
    /// True when none of the three kinds is known.
    pub fn is_empty(&self) -> bool {
        self.recap.is_none() && self.intro.is_none() && self.credits_ms.is_none()
    }
}

/// Which episode to ask about (series ids + episode position + stream length for sanity checks).
pub struct Episode<'a> {
    pub tmdb: u64,
    pub imdb: Option<&'a str>,
    pub season: u32,
    pub number: u32,
    pub duration_ms: u64,
}

pub struct SegmentsClient {
    http: reqwest::Client,
    theintrodb: String,
    introdb: String,
}

impl SegmentsClient {
    /// Builds a client against `theintrodb` and `introdb` (tests pass a mock server's base URL).
    pub fn new(theintrodb: &str, introdb: &str) -> SegmentsClient {
        static HTTP: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
        SegmentsClient {
            http: crate::net::shared(&HTTP, |b| {
                b.connect_timeout(Duration::from_secs(5))
                    .timeout(Duration::from_secs(10))
                    .user_agent(concat!("gerdTV/", env!("CARGO_PKG_VERSION")))
            }),
            theintrodb: theintrodb.trim_end_matches('/').to_string(),
            introdb: introdb.trim_end_matches('/').to_string(),
        }
    }

    /// Queries both databases concurrently and merges their validated answers (TheIntroDB wins per kind).
    /// Returns `None` only when any asked service failed *and* nothing at all was found, signalling the caller not
    /// to cache the empty result.
    pub async fn fetch(&self, e: &Episode<'_>) -> Option<Segments> {
        let imdb = e.imdb.map(str::trim).filter(|s| !s.is_empty());
        let (primary, fallback) = tokio::join!(self.fetch_theintrodb(e), async {
            match imdb {
                Some(id) => self.fetch_introdb(id, e).await,
                None => Ok(Segments::default()),
            }
        });
        let mut failed = false;
        let a = match primary {
            Ok(s) => s,
            Err(msg) => {
                tracing::warn!("segments: {msg}");
                failed = true;
                Segments::default()
            }
        };
        let b = match fallback {
            Ok(s) => s,
            Err(msg) => {
                tracing::warn!("segments: {msg}");
                failed = true;
                Segments::default()
            }
        };
        let merged = merge(a, b);
        if failed && merged.is_empty() {
            None
        } else {
            Some(merged)
        }
    }

    async fn fetch_theintrodb(&self, e: &Episode<'_>) -> Result<Segments, String> {
        let query = [
            ("tmdb_id", e.tmdb.to_string()),
            ("season", e.season.to_string()),
            ("episode", e.number.to_string()),
            ("duration_ms", e.duration_ms.to_string()),
        ];
        match self
            .get_json(
                "theintrodb",
                &format!("{}/v4/media", self.theintrodb),
                &query,
            )
            .await?
        {
            Some(v) => Ok(parse_theintrodb(&v, e.duration_ms)),
            None => Ok(Segments::default()),
        }
    }

    async fn fetch_introdb(&self, imdb: &str, e: &Episode<'_>) -> Result<Segments, String> {
        let query = [
            ("imdb_id", imdb.to_string()),
            ("season", e.season.to_string()),
            ("episode", e.number.to_string()),
        ];
        match self
            .get_json("introdb", &format!("{}/segments", self.introdb), &query)
            .await?
        {
            Some(v) => Ok(parse_introdb(&v, e.duration_ms)),
            None => Ok(Segments::default()),
        }
    }

    /// Sends one GET; HTTP 404 is `Ok(None)` (normal empty answer), any other non-200 status, network error or
    /// non-object JSON is `Err` with a URL-free message for `tracing::warn!`.
    async fn get_json(
        &self,
        service: &'static str,
        url: &str,
        query: &[(&str, String)],
    ) -> Result<Option<Value>, String> {
        let network =
            |e: reqwest::Error| format!("{service}: network error: {}", crate::net::error_text(e));
        let res = self
            .http
            .get(url)
            .query(query)
            .send()
            .await
            .map_err(network)?;
        match res.status().as_u16() {
            200 => {
                let body = res.bytes().await.map_err(network)?;
                if body.len() > MAX_BYTES {
                    return Err(format!("{service}: response too large"));
                }
                let v: Value = serde_json::from_slice(&body)
                    .map_err(|_| format!("{service}: invalid JSON"))?;
                if !v.is_object() {
                    return Err(format!("{service}: unexpected JSON"));
                }
                Ok(Some(v))
            }
            404 => Ok(None),
            code => Err(format!("{service}: HTTP {code}")),
        }
    }
}

/// Validates an intro or recap range against the episode length; also drops `0→0` placeholders.
fn valid_segment(start_ms: u64, end_ms: u64, duration_ms: u64) -> Option<Segment> {
    let len = end_ms.checked_sub(start_ms)?;
    (duration_ms > 0 && end_ms <= duration_ms && (MIN_SEGMENT_MS..=MAX_SEGMENT_MS).contains(&len))
        .then_some(Segment { start_ms, end_ms })
}

/// Validates a credits start timestamp: must fall in the second half of the episode and before its end, so a bogus
/// early submission never pops up "Next episode" mid-story.
fn valid_credits(start_ms: u64, duration_ms: u64) -> Option<u64> {
    (duration_ms > 0 && start_ms >= duration_ms.div_ceil(2) && start_ms < duration_ms)
        .then_some(start_ms)
}

/// Parses one intro/recap object where `start_ms` may be `null` (= 0) and `end_ms` must be present.
fn parse_segment(obj: &Value, duration_ms: u64) -> Option<Segment> {
    let end_ms = obj["end_ms"].as_u64()?;
    let start_ms = match &obj["start_ms"] {
        Value::Null => 0,
        v => v.as_u64()?,
    };
    valid_segment(start_ms, end_ms, duration_ms)
}

/// Parses TheIntroDB's `/v4/media` body: arrays per kind, first valid intro/recap, last valid credits start.
fn parse_theintrodb(v: &Value, duration_ms: u64) -> Segments {
    let first = |key: &str| {
        v[key]
            .as_array()?
            .iter()
            .find_map(|item| parse_segment(item, duration_ms))
    };
    let credits_ms = v["credits"].as_array().and_then(|items| {
        items
            .iter()
            .rev()
            .find_map(|item| valid_credits(item["start_ms"].as_u64()?, duration_ms))
    });
    Segments {
        recap: first("recap"),
        intro: first("intro"),
        credits_ms,
    }
}

/// Parses IntroDB's `/segments` body: single object or `null` per kind (`outro` maps to `credits_ms`).
fn parse_introdb(v: &Value, duration_ms: u64) -> Segments {
    Segments {
        recap: parse_segment(&v["recap"], duration_ms),
        intro: parse_segment(&v["intro"], duration_ms),
        credits_ms: v["outro"]["start_ms"]
            .as_u64()
            .and_then(|s| valid_credits(s, duration_ms)),
    }
}

/// Merges two validated answers: `primary` (TheIntroDB) wins per kind, `fallback` (IntroDB) fills gaps.
fn merge(primary: Segments, fallback: Segments) -> Segments {
    Segments {
        recap: primary.recap.or(fallback.recap),
        intro: primary.intro.or(fallback.intro),
        credits_ms: primary.credits_ms.or(fallback.credits_ms),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_segments::MockSegments;
    use serde_json::json;

    const DUR: u64 = 2_400_000; // 40 min

    fn seg(start_ms: u64, end_ms: u64) -> Option<Segment> {
        Some(Segment { start_ms, end_ms })
    }

    #[test]
    fn parses_sanitises_and_merges_both_formats() {
        let cases = [
            (
                "primary wins per kind; 0->0 recap dropped so fallback fills; null start/end handled",
                json!({
                    "intro": [{"start_ms": null, "end_ms": 45_000}],
                    "recap": [{"start_ms": 0, "end_ms": 0}],
                    "credits": [{"start_ms": 2_100_000, "end_ms": null}],
                }),
                json!({
                    "recap": {"start_ms": 0, "end_ms": 30_000},
                    "intro": {"start_ms": 60_000, "end_ms": 120_000},
                    "outro": {"start_ms": 2_200_000, "end_ms": 2_400_000},
                }),
                DUR,
                Segments {
                    recap: seg(0, 30_000),
                    intro: seg(0, 45_000),
                    credits_ms: Some(2_100_000),
                },
            ),
            (
                "first valid intro/recap entry wins; last valid credits entry wins",
                json!({
                    "recap": [
                        {"start_ms": 0, "end_ms": 4_999},
                        {"start_ms": 0, "end_ms": 1_200_001},
                        {"start_ms": 50_000, "end_ms": 40_000},
                        {"start_ms": 10_000, "end_ms": 35_000},
                        {"start_ms": 40_000, "end_ms": 80_000},
                    ],
                    "intro": [
                        {"start_ms": 100_000, "end_ms": 2_400_001},
                        {"start_ms": 100_000, "end_ms": 105_000},
                    ],
                    "credits": [
                        {"start_ms": 1_800_000, "end_ms": 1_850_000},
                        {"start_ms": 2_250_000, "end_ms": null},
                    ],
                }),
                json!({}),
                DUR,
                Segments {
                    recap: seg(10_000, 35_000),
                    intro: seg(100_000, 105_000),
                    credits_ms: Some(2_250_000),
                },
            ),
            (
                "early or out-of-bounds credits rejected so fallback outro fills in",
                json!({
                    "credits": [
                        {"start_ms": 1_199_999, "end_ms": null},
                        {"start_ms": 2_400_000, "end_ms": null},
                    ],
                }),
                json!({
                    "intro": {"start_ms": 0, "end_ms": 1_200_000},
                    "recap": null,
                    "outro": {"start_ms": 1_200_000, "end_ms": 2_400_000},
                }),
                DUR,
                Segments {
                    recap: None,
                    intro: seg(0, 1_200_000),
                    credits_ms: Some(1_200_000),
                },
            ),
            (
                "missing or null fields and zero duration produce empty segments",
                json!({"intro": [{"start_ms": 0, "end_ms": 30_000}]}),
                json!({"recap": {"start_ms": 0, "end_ms": 20_000}, "outro": {"start_ms": 100_000}}),
                0,
                Segments::default(),
            ),
        ];
        for (label, tidb, idb, duration_ms, want) in cases {
            let got = merge(
                parse_theintrodb(&tidb, duration_ms),
                parse_introdb(&idb, duration_ms),
            );
            assert_eq!(got, want, "{label}");
        }
    }

    #[tokio::test]
    async fn fetches_merges_and_distinguishes_empty_from_outage() {
        let mock = MockSegments::start().await;
        let client = SegmentsClient::new(&mock.base(), &mock.base());

        // Known episode with both ids: TheIntroDB wins intro/credits, IntroDB fills recap.
        let s1e1 = Episode {
            tmdb: 2001,
            imdb: Some("tt2002001"),
            season: 1,
            number: 1,
            duration_ms: DUR,
        };
        let got = client.fetch(&s1e1).await;
        assert_eq!(
            got,
            Some(Segments {
                recap: seg(0, 30_000),
                intro: seg(0, 45_000),
                credits_ms: Some(2_100_000),
            })
        );
        assert_eq!(mock.requests(), 2);

        // Without an IMDb id only TheIntroDB is asked (its 0->0 recap stays None).
        let no_imdb = Episode { imdb: None, ..s1e1 };
        assert_eq!(
            client.fetch(&no_imdb).await,
            Some(Segments {
                recap: None,
                intro: seg(0, 45_000),
                credits_ms: Some(2_100_000),
            })
        );
        assert_eq!(mock.requests(), 3);

        // Unknown episode: 404 + nulls -> Some(empty), safe to cache.
        let unknown = Episode { number: 2, ..s1e1 };
        assert_eq!(client.fetch(&unknown).await, Some(Segments::default()));

        // Partial outage: one service 500s while the other returns data -> still Some(data).
        let broken = MockSegments::start().await;
        broken.set_fail(true);
        let partial = SegmentsClient::new(&mock.base(), &broken.base());
        assert_eq!(
            partial.fetch(&s1e1).await,
            Some(Segments {
                recap: None,
                intro: seg(0, 45_000),
                credits_ms: Some(2_100_000),
            })
        );
        // One service 404 + other 500 (nothing found) -> None, so caller does not cache an outage.
        assert_eq!(partial.fetch(&unknown).await, None);

        // Full outage (500 on both) -> None.
        mock.set_fail(true);
        assert_eq!(client.fetch(&s1e1).await, None);
    }
}
