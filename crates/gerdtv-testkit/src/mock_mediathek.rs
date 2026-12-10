//! A mock of MediathekViewWeb's query API (`POST /api/query`, a JSON body sent as text/plain), enough for the
//! Mediathek: a fixed, synthetic film list (videos on `example.invalid`); the queries match case-insensitively by
//! substring in their fields, `duration_min` drops shorter films, results come newest first. The query "fail"
//! answers with the API's error shape.

use crate::http::{self, Handler, Server};
use serde_json::{Value, json};
use std::sync::Arc;

pub struct MockMediathek {
    server: Server,
}

impl MockMediathek {
    pub async fn start() -> MockMediathek {
        let handler: Handler = Arc::new(move |req, stream| {
            let body = answer(&serde_json::from_str(&req.body).unwrap_or_default());
            Box::pin(async move {
                http::respond(stream, 200, "application/json", body.to_string().as_bytes()).await;
            })
        });
        MockMediathek {
            server: Server::start(handler).await,
        }
    }

    /// The base URL (in place of https://mediathekviewweb.de).
    pub fn base(&self) -> String {
        self.server.url("")
    }
}

fn film(channel: &str, topic: &str, title: &str, at: i64, secs: u64, hd: bool) -> Value {
    let video = |q: &str| format!("https://cdn.example.invalid/{at}_{q}.mp4");
    json!({ "id": format!("f{at}"), "channel": channel, "topic": topic, "title": title,
            "description": format!("About {title}."), "timestamp": at, "duration": secs,
            "url_video": video("sd"), "url_video_hd": if hd { video("hd") } else { String::new() },
            "url_website": format!("https://www.example.invalid/{at}") })
}

fn answer(q: &Value) -> Value {
    if q["queries"]
        .as_array()
        .into_iter()
        .flatten()
        .any(|x| x["query"] == "fail")
    {
        return json!({ "result": null, "err": ["search failed"] });
    }
    let mut no_video = film("ARD", "Kurz", "Ohne Video", 1_700_000_500, 900, false);
    no_video["url_video"] = json!("");
    let films = [
        film(
            "ARD",
            "Tatort",
            "Tatort: Am Fluss",
            1_700_000_400,
            5400,
            true,
        ),
        no_video,
        film("ARD", "Trailer", "Vorschau", 1_700_000_300, 30, false),
        film(
            "ZDF",
            "Wetter",
            "Wetter am Abend",
            1_700_000_200,
            600,
            false,
        ),
        film("ARTE.DE", "Doku", "Doku: Wälder", 1_700_000_100, 3000, true),
    ];
    let min = q["duration_min"].as_u64().unwrap_or(0);
    let results: Vec<&Value> = films
        .iter()
        .filter(|f| f["duration"].as_u64().unwrap_or(0) >= min)
        .filter(|f| {
            q["queries"].as_array().into_iter().flatten().all(|x| {
                let needle = x["query"].as_str().unwrap_or("").to_lowercase();
                x["fields"].as_array().into_iter().flatten().any(|k| {
                    f[k.as_str().unwrap_or("")]
                        .as_str()
                        .unwrap_or("")
                        .to_lowercase()
                        .contains(&needle)
                })
            })
        })
        .collect();
    json!({ "result": { "results": results, "queryInfo": { "resultCount": results.len() } }, "err": null })
}
