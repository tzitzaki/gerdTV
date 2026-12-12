//! A mock of the two fixture APIs the Sport page reads (gerdtv-core's fixtures.rs), on one server: OpenLigaDB's
//! `GET /getmatchdata/<league>/<season>` and football-data.org's `GET /v4/matches` (only with [TOKEN] in
//! `X-Auth-Token`, else HTTP 403 like the real one). Invented teams and times around [NOW]: per source one match
//! still to come, plus a finished one, one far ahead, and a cup placeholder without teams, which the client drops.

use crate::http::{self, Handler, Server};
use serde_json::{Value, json};
use std::sync::Arc;

/// The moment the mock's matches are placed around: 2027-01-15 08:00 UTC (season 2026 in OpenLigaDB's terms).
pub const NOW: i64 = 1_800_000_000;
/// The football-data.org token the mock accepts.
pub const TOKEN: &str = "fd-test-token";

pub struct MockFixtures {
    server: Server,
}

impl MockFixtures {
    pub async fn start() -> MockFixtures {
        let handler: Handler = Arc::new(move |req, stream| {
            let (status, body) = answer(&req);
            Box::pin(async move {
                http::respond(
                    stream,
                    status,
                    "application/json",
                    body.to_string().as_bytes(),
                )
                .await;
            })
        });
        MockFixtures {
            server: Server::start(handler).await,
        }
    }

    /// The base URL (in place of https://api.openligadb.de and https://api.football-data.org).
    pub fn base(&self) -> String {
        self.server.url("")
    }
}

fn oldb(id: i64, at: &str, home: (&str, &str), away: (&str, &str), finished: bool) -> Value {
    let team = |(name, short): (&str, &str)| json!({ "teamName": name, "shortName": short });
    json!({ "matchID": id, "matchDateTimeUTC": at, "matchIsFinished": finished,
            "team1": team(home), "team2": team(away) })
}

fn fd(id: i64, at: &str, home: (&str, &str), away: (&str, &str), status: &str) -> Value {
    let team =
        |(name, short): (&str, &str)| json!({ "name": name, "shortName": short, "tla": "XXX" });
    json!({ "id": id, "utcDate": at, "status": status,
            "competition": { "name": "Premier League", "code": "PL" },
            "homeTeam": team(home), "awayTeam": team(away) })
}

fn answer(req: &http::Request) -> (u16, Value) {
    match req.path.trim_end_matches('/') {
        "/getmatchdata/bl1/2026" => (
            200,
            json!([
                oldb(
                    1,
                    "2027-01-15T06:00:00Z",
                    ("SV Altdorf", "Altdorf"),
                    ("FC Neuberg", "Neuberg"),
                    true
                ),
                oldb(
                    2,
                    "2027-01-15T09:00:00Z",
                    ("FC Nordstadt 1900", "Nordstadt"),
                    ("SC Südhafen", "Südhafen"),
                    false
                ),
                oldb(
                    3,
                    "2027-01-20T08:00:00Z",
                    ("SV Altdorf", "Altdorf"),
                    ("SC Südhafen", "Südhafen"),
                    false
                ),
            ]),
        ),
        "/getmatchdata/del/2026" => (
            200,
            json!([oldb(
                4,
                "2027-01-16T08:00:00Z",
                ("Eisbären Weststadt", "Eisbären"),
                ("Pinguine Oststadt", "Pinguine"),
                false
            )]),
        ),
        "/getmatchdata/dfb/2026" => (
            200,
            json!([oldb(5, "2027-01-15T10:00:00Z", ("", ""), ("", ""), false)]),
        ),
        p if p.starts_with("/getmatchdata/") => (200, json!([])),
        "/v4/matches" if req.header("X-Auth-Token") == Some(TOKEN) => (
            200,
            json!({ "matches": [
                fd(10, "2027-01-15T07:00:00Z", ("Westvale FC", "Westvale"), ("Eastham United", "Eastham"), "FINISHED"),
                fd(11, "2027-01-16T10:00:00Z", ("Northtown FC", "Northtown"), ("Southport City", "Southport"), "TIMED"),
            ] }),
        ),
        "/v4/matches" => (
            403,
            json!({ "message": "The resource you are looking for is restricted." }),
        ),
        _ => (404, json!({})),
    }
}
