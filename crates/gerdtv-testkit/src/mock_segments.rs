//! A mock of the two community skip-segment APIs (gerdtv-core's segments.rs), on one server:
//! - TheIntroDB: `GET /v4/media?tmdb_id=&season=&episode=&duration_ms=` — answers for series 2001 S1E1 (intro with
//!   null start, a 0→0 recap placeholder that the client drops, and credits with null end); 404 for everything else.
//! - IntroDB: `GET /segments?imdb_id=&season=&episode=` — answers for `tt2002001` S1E1 (a real recap and a different
//!   intro, so tests can verify TheIntroDB wins per kind while IntroDB fills gaps); all nulls for everything else.
//!
//! `set_fail(true)` makes every request answer HTTP 500 (to test that outages are not cached as empty); `requests()`
//! counts every request seen so tests can verify caching.

use crate::http::{self, Handler, Server};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

pub struct MockSegments {
    server: Server,
    /// `(fail_with_500, requests_seen)`
    state: Arc<Mutex<(bool, usize)>>,
}

impl MockSegments {
    pub async fn start() -> MockSegments {
        let state = Arc::new(Mutex::new((false, 0usize)));
        let st = state.clone();
        let handler: Handler = Arc::new(move |req, stream| {
            let st = st.clone();
            Box::pin(async move {
                let fail = {
                    let mut s = st.lock().unwrap();
                    s.1 += 1;
                    s.0
                };
                let (status, body) = if fail {
                    (500, json!({ "error": "server error" }))
                } else {
                    answer(&req)
                };
                http::respond(
                    stream,
                    status,
                    "application/json",
                    body.to_string().as_bytes(),
                )
                .await;
            })
        });
        MockSegments {
            server: Server::start(handler).await,
            state,
        }
    }

    /// The base URL (in place of https://api.theintrodb.org and https://api.introdb.app).
    pub fn base(&self) -> String {
        self.server.url("")
    }

    /// Makes every subsequent request answer HTTP 500 when `fail` is true.
    pub fn set_fail(&self, fail: bool) {
        self.state.lock().unwrap().0 = fail;
    }

    /// Requests seen so far (to verify cache hits make no network calls).
    pub fn requests(&self) -> usize {
        self.state.lock().unwrap().1
    }
}

fn answer(req: &http::Request) -> (u16, Value) {
    match req.path.trim_end_matches('/') {
        "/v4/media" => {
            if req.param("tmdb_id") == Some("2001")
                && req.param("season") == Some("1")
                && req.param("episode") == Some("1")
            {
                (
                    200,
                    json!({
                        "intro": [{ "start_ms": null, "end_ms": 45_000 }],
                        "recap": [{ "start_ms": 0, "end_ms": 0 }],
                        "credits": [{ "start_ms": 2_100_000, "end_ms": null }],
                    }),
                )
            } else {
                (404, json!({}))
            }
        }
        "/segments" => {
            if req.param("imdb_id") == Some("tt2002001")
                && req.param("season") == Some("1")
                && req.param("episode") == Some("1")
            {
                (
                    200,
                    json!({
                        "recap": { "start_ms": 0, "end_ms": 30_000 },
                        "intro": { "start_ms": 60_000, "end_ms": 120_000 },
                        "outro": null,
                    }),
                )
            } else {
                (200, json!({ "intro": null, "recap": null, "outro": null }))
            }
        }
        _ => (404, json!({})),
    }
}
