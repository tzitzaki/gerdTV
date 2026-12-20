//! A mock of the TMDB v3 API, enough for matching and enrichment tests:
//!   /3/search/movie?query=&year=&language=   /3/search/tv?query=&first_air_date_year=
//!   /3/movie/<id>?append_to_response=credits,videos,recommendations   /3/tv/<id>   /3/tv/<id>/season/<n>
//!   /3/tv/<id>/external_ids (returns `{"imdb_id": "tt200<id>"}`)
//!   /3/person/<id>/combined_credits   /3/collection/<id>   /3/trending/all/week   /3/discover/<movie|tv>
//!   /3/search/person?query=   /3/genre/<movie|tv>/list   /3/<movie|tv>/<id>/watch/providers (any id)
//! Recommendations (when asked for) are the catalogue's other entries of the same kind. Every title's credits name
//! the director (person 900) and twelve actors (persons 500..512); person 500 ("Actor 0") is credited with the whole
//! catalogue, person 900 with the films only; other people are unknown (404). The two "Die Reise nach München"
//! films belong to collection 3001, listed newest first (the client sorts by date).
//! The key is `testkey` (as `api_key=` or `Authorization: Bearer testkey`); others get TMDB's 401 body.
//! `rate_limit(n)` makes the next n requests answer 429 with `Retry-After: 1`, as TMDB does when hammered.
//! The catalogue is a small fixed table, written to exercise matching: umlauts, the same title in two years,
//! a film and a series with the same name, and an original title that differs from the German one.

use crate::http::{self, Handler, Request, Server};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

pub const KEY: &str = "testkey";

/// (id, German title, original title, year, is_series)
pub const CATALOGUE: &[(u64, &str, &str, u32, bool)] = &[
    (
        1001,
        "Die Reise nach München",
        "The Journey to Munich",
        2019,
        false,
    ),
    (
        1002,
        "Die Reise nach München",
        "The Journey to Munich",
        1972,
        false,
    ),
    (1003, "Größe und Straße", "Size and Street", 2005, false),
    (1004, "Planet Wissen", "Planet Knowledge", 2011, false),
    (2001, "Planet Wissen", "Planet Knowledge", 2008, true),
    (2002, "Küche der Welt", "World Kitchen", 2015, true),
];

pub struct MockTmdb {
    server: Server,
    limit: Arc<Mutex<(u32, usize)>>, // (429s still to send, requests seen)
}

impl MockTmdb {
    pub async fn start() -> MockTmdb {
        let limit = Arc::new(Mutex::new((0u32, 0usize)));
        let l = limit.clone();
        let handler: Handler = Arc::new(move |req, stream| {
            let l = l.clone();
            Box::pin(async move {
                let throttled = {
                    let mut l = l.lock().unwrap();
                    l.1 += 1;
                    let t = l.0 > 0;
                    l.0 = l.0.saturating_sub(1);
                    t
                };
                if throttled {
                    let mut stream = stream;
                    use tokio::io::AsyncWriteExt;
                    let body = br#"{"status_code":25,"status_message":"Your request count is over the allowed limit."}"#;
                    let head = format!(
                        "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(head.as_bytes()).await;
                    let _ = stream.write_all(body).await;
                    return;
                }
                let (status, body) = answer(&req);
                http::respond(
                    stream,
                    status,
                    "application/json",
                    body.to_string().as_bytes(),
                )
                .await
            })
        });
        MockTmdb {
            server: Server::start(handler).await,
            limit,
        }
    }

    /// The API base (what the client uses instead of https://api.themoviedb.org).
    pub fn base(&self) -> String {
        self.server.url("")
    }

    /// The next `n` requests get 429.
    pub fn rate_limit(&self, n: u32) {
        self.limit.lock().unwrap().0 = n;
    }

    /// Requests seen so far (to assert a client backs off instead of hammering).
    pub fn requests(&self) -> usize {
        self.limit.lock().unwrap().1
    }
}

/// Lowercase and fold the German special letters, like TMDB's search does.
fn fold(s: &str) -> String {
    s.to_lowercase()
        .replace('ä', "a")
        .replace('ö', "o")
        .replace('ü', "u")
        .replace('ß', "ss")
}

fn answer(req: &Request) -> (u16, Value) {
    let bearer = req.header("authorization") == Some(&format!("Bearer {KEY}"));
    if req.param("api_key") != Some(KEY) && !bearer {
        return (
            401,
            json!({"status_code": 7, "status_message": "Invalid API key: You must be granted a valid key."}),
        );
    }
    let query = fold(&http::decode(req.param("query").unwrap_or("")));
    let year: Option<u32> = req
        .param("year")
        .or(req.param("first_air_date_year"))
        .and_then(|y| y.parse().ok());
    let path: Vec<&str> = req.path.trim_start_matches("/3/").split('/').collect();
    let item = |&(id, title, original, y, series): &(u64, &str, &str, u32, bool)| {
        if series {
            json!({"id": id, "name": title, "original_name": original, "first_air_date": format!("{y}-03-01"),
                   "overview": format!("Synthetic series {id}."), "poster_path": format!("/p{id}.jpg"),
                   "backdrop_path": format!("/b{id}.jpg"), "vote_average": 7.5, "genre_ids": [18]})
        } else {
            json!({"id": id, "title": title, "original_title": original, "release_date": format!("{y}-05-01"),
                   "overview": format!("Synthetic film {id}."), "poster_path": format!("/p{id}.jpg"),
                   "backdrop_path": format!("/b{id}.jpg"), "vote_average": 6.8, "genre_ids": [12]})
        }
    };
    // A title TMDB lists that the catalogue doesn't have (Discover shows it with where to watch).
    let elsewhere = |series: bool| {
        let mut v = item(&(4001, "Anderswo", "Elsewhere", 2024, series));
        v["media_type"] = json!(if series { "tv" } else { "movie" });
        v
    };
    match path.as_slice() {
        // This week: every catalogue title, a person (left out by the client) and one title from elsewhere.
        ["trending", "all", "week"] => {
            let mut results: Vec<Value> = CATALOGUE
                .iter()
                .map(|c| {
                    let mut v = item(c);
                    v["media_type"] = json!(if c.4 { "tv" } else { "movie" });
                    v
                })
                .collect();
            results.insert(
                1,
                json!({"id": 600, "name": "Actor 100", "media_type": "person"}),
            );
            results.push(elsewhere(false));
            (200, json!({"page": 1, "results": results}))
        }
        // Popular of a kind, optionally of one genre (films are 12, series 18; another genre lists nothing).
        ["discover", kind @ ("movie" | "tv")] => {
            let series = *kind == "tv";
            let genre = if series { "18" } else { "12" };
            let results: Vec<Value> = match req.param("with_genres") {
                Some(g) if g != genre => vec![],
                _ => CATALOGUE
                    .iter()
                    .filter(|c| c.4 == series)
                    .map(item)
                    .chain([elsewhere(series)])
                    .collect(),
            };
            (200, json!({"page": 1, "results": results}))
        }
        ["genre", "movie" | "tv", "list"] => (
            200,
            json!({"genres": [{"id": 12, "name": "Abenteuer"}, {"id": 18, "name": "Drama"}]}),
        ),
        // Where any title streams: one service in Germany.
        ["movie" | "tv", id, "watch", "providers"] => (
            200,
            json!({"id": id.parse::<u64>().unwrap_or(0), "results": {"DE": {
                "link": format!("https://www.themoviedb.org/movie/{id}/watch?locale=DE"),
                "flatrate": [{"provider_name": "Netflix", "logo_path": "/1.jpg", "provider_id": 1, "display_priority": 1}],
            }}}),
        ),
        // People by name: the director (900) and the twelve actors (500..512).
        ["search", "person"] => {
            let people = std::iter::once((900, "Director X".to_string(), "Directing"))
                .chain((0..12).map(|i| (500 + i, format!("Actor {i}"), "Acting")))
                .filter(|(_, name, _)| fold(name).contains(&query))
                .map(|(id, name, dept)| json!({"id": id, "name": name, "known_for_department": dept}))
                .collect::<Vec<_>>();
            (200, json!({"page": 1, "results": people}))
        }
        ["search", kind @ ("movie" | "tv")] => {
            let series = *kind == "tv";
            let results: Vec<Value> = CATALOGUE
                .iter()
                .filter(|c| {
                    c.4 == series && (fold(c.1).contains(&query) || fold(c.2).contains(&query))
                })
                .filter(|c| year.is_none_or(|y| c.3 == y))
                .map(item)
                .collect();
            let n = results.len();
            (
                200,
                json!({"page": 1, "results": results, "total_pages": 1, "total_results": n}),
            )
        }
        [kind @ ("movie" | "tv"), id, rest @ ..] => {
            let series = *kind == "tv";
            let Some(c) = CATALOGUE
                .iter()
                .find(|c| c.4 == series && id.parse() == Ok(c.0))
            else {
                return (
                    404,
                    json!({"status_code": 34, "status_message": "The resource you requested could not be found."}),
                );
            };
            if series && rest == ["external_ids"] {
                return (200, json!({"id": c.0, "imdb_id": format!("tt200{}", c.0)}));
            }
            if let ["season", n] = rest {
                let episodes: Vec<Value> = (1..=24)
                    .map(|e| {
                        json!({"episode_number": e, "name": format!("Folge {e}"), "overview": format!("Plot {e}"),
                                    "still_path": format!("/s{}{n}{e}.jpg", c.0)})
                    })
                    .collect();
                return (
                    200,
                    json!({"season_number": n.parse::<u32>().unwrap_or(1), "episodes": episodes}),
                );
            }
            let mut v = item(c);
            v["runtime"] = json!(97);
            v["genres"] = json!([{"id": 12, "name": "Abenteuer"}]);
            v["credits"] = json!({
                "cast": (0..12).map(|i| json!({"id": 500 + i, "name": format!("Actor {i}"), "character": format!("Role {i}"), "profile_path": format!("/a{i}.jpg")})).collect::<Vec<_>>(),
                "crew": [{"id": 900, "name": "Director X", "job": "Director", "department": "Directing"}],
            });
            v["videos"] = json!({"results": [{"site": "YouTube", "type": "Trailer", "key": format!("yt{}", c.0)}]});
            if series {
                v["number_of_seasons"] = json!(2);
                // Far ahead, so "Coming up" always lists it.
                v["next_episode_to_air"] = json!({"air_date": "2099-01-15", "season_number": 3,
                                                  "episode_number": 1, "name": "Neu"});
            }
            if matches!(c.0, 1001 | 1002) {
                v["belongs_to_collection"] =
                    json!({"id": 3001, "name": "Die Reise nach München – Filmreihe"});
            }
            if req
                .param("append_to_response")
                .is_some_and(|a| a.contains("recommendations"))
            {
                let others: Vec<Value> = CATALOGUE
                    .iter()
                    .filter(|o| o.4 == series && o.0 != c.0)
                    .map(item)
                    .collect();
                v["recommendations"] = json!({"page": 1, "results": others});
            }
            // Where to watch in Germany only: a subscription listed twice (flatrate and ads) and out of priority
            // order, a free one, and one service to rent and buy.
            if req
                .param("append_to_response")
                .is_some_and(|a| http::decode(a).contains("watch/providers"))
            {
                let p = |name: &str, prio: u32| json!({"provider_name": name, "logo_path": format!("/{prio}.jpg"), "provider_id": prio, "display_priority": prio});
                v["watch/providers"] = json!({"results": {"DE": {
                    "link": format!("https://www.themoviedb.org/movie/{}/watch?locale=DE", c.0),
                    "flatrate": [p("ARD Mediathek", 5), p("Netflix", 1)],
                    "ads": [p("Netflix", 1)],
                    "rent": [p("Apple TV", 3)],
                    "buy": [p("Apple TV", 3)],
                }}});
            }
            (200, v)
        }
        ["person", id @ ("500" | "900"), "combined_credits"] => {
            let credit = |c: &(u64, &str, &str, u32, bool)| {
                let mut v = item(c);
                v["media_type"] = json!(if c.4 { "tv" } else { "movie" });
                v
            };
            let (cast, crew): (Vec<Value>, Vec<Value>) = if *id == "500" {
                (CATALOGUE.iter().map(credit).collect(), vec![])
            } else {
                let films = CATALOGUE.iter().filter(|c| !c.4).map(|c| {
                    let mut v = credit(c);
                    v["job"] = json!("Director");
                    v
                });
                (vec![], films.collect())
            };
            (
                200,
                json!({"id": id.parse::<u64>().unwrap_or(0), "cast": cast, "crew": crew}),
            )
        }
        ["collection", "3001"] => {
            let parts: Vec<Value> = [1001, 1002]
                .iter()
                .filter_map(|id| CATALOGUE.iter().find(|c| c.0 == *id))
                .map(item)
                .collect();
            (
                200,
                json!({"id": 3001, "name": "Die Reise nach München – Filmreihe", "parts": parts}),
            )
        }
        _ => (
            404,
            json!({"status_code": 34, "status_message": "The resource you requested could not be found."}),
        ),
    }
}
