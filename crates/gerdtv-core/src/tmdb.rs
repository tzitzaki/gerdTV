//! TMDB enrichment (opt-in, the user's own API key): a movie's or series' page gets what its panel leaves empty
//! (plot, genre, cast, director, release, length, rating, backdrop, trailer). Asked when a page opens, never in bulk,
//! and kept in the `tmdb` table for 30 days (TMDB's terms allow up to 6 months).
//!
//! Matching: the panel's own TMDB id when it sends one; else a search by the cleaned title (tracking::clean_title)
//! and year. Only an unambiguous hit counts: the one result, or the one whose title or original title is the
//! cleaned title. No match is cached too, so a title TMDB doesn't know isn't searched at every page open.
//!
//! Terms (themoviedb.org/api-terms-of-use): non-commercial use, attribution with TMDB's logo and notice in About,
//! respect 429. No key ships with gerdTV (owner decision: no secret in the repository or the app).
//! Debug hints: a 401 is a wrong key (nothing cached then); a page without TMDB facts after a match: look at the
//! `tmdb` row's `data`, `{}` means no match. The answer carries TMDB's recommendations too: the page's "More like
//! this" row is those of them the catalogue has (Library::similar).

use crate::xtream::Details;
use rusqlite::{OptionalExtension, params};
use serde_json::Value;
use std::time::Duration;

pub const BASE: &str = "https://api.themoviedb.org";
const IMAGES: &str = "https://image.tmdb.org/t/p/w1280";
/// How long a lookup (hit or miss) is kept.
pub const KEEP_SECS: i64 = 30 * 24 * 3600;
/// Trending and discover lists, and where a title streams, change daily.
pub(crate) const LIST_SECS: i64 = 24 * 3600;
/// Where to watch (JustWatch's data through TMDB), appended to a page's answer under this key.
const WATCH: &str = "watch/providers";
/// Streaming services' logos (TMDB's smallest square size that stays sharp at 48 px on a phone).
const LOGOS: &str = "https://image.tmdb.org/t/p/w92";

#[derive(Debug, thiserror::Error)]
pub enum TmdbError {
    #[error("TMDB refused the API key")]
    Key,
    #[error("TMDB: HTTP {0}")]
    Http(u16),
    #[error("TMDB: network error: {0}")]
    Network(String),
    #[error(transparent)]
    Db(#[from] rusqlite::Error),
}

pub type Result<T> = std::result::Result<T, TmdbError>;

pub struct Tmdb {
    http: reqwest::Client,
    base: String,
    key: String,
}

/// What a page shows about one item; `series` picks TMDB's tv endpoints.
pub struct Wanted<'a> {
    pub key: &'a str,
    pub name: &'a str,
    pub series: bool,
    /// The panel's TMDB id, when it sends one.
    pub id: Option<u64>,
    /// `name` comes from a file (Premiumize): see [Tmdb::find].
    pub release: bool,
}

/// "24 Black Widow" → "Black Widow": files of a collection often lead with their place in it. None without a number
/// of up to three digits, or when nothing follows it ("300").
fn without_number(title: &str) -> Option<&str> {
    let rest = title.trim_start_matches(|c: char| c.is_ascii_digit());
    let digits = title.len() - rest.len();
    let name = rest.trim_start_matches([' ', '-']);
    ((1..=3).contains(&digits) && name.len() < rest.len() && !name.is_empty()).then_some(name)
}

impl Tmdb {
    pub fn new(base: &str, key: &str) -> Tmdb {
        static HTTP: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
        Tmdb {
            http: crate::net::shared(&HTTP, |b| {
                b.connect_timeout(Duration::from_secs(10))
                    .timeout(Duration::from_secs(20))
                    .user_agent(concat!("gerdTV/", env!("CARGO_PKG_VERSION")))
            }),
            base: base.trim_end_matches('/').to_string(),
            key: key.trim().to_string(),
        }
    }

    /// A GET with the key; one wait on 429 (TMDB's Retry-After, at most 5 s), then the error.
    async fn get(&self, path: &str, query: &[(&str, String)]) -> Result<Value> {
        for attempt in 0..2 {
            let req = self.http.get(format!("{}/3/{path}", self.base));
            // TMDB hands out two kinds: the v4 read access token (a JWT, with dots) goes as a bearer token, the
            // shorter v3 API key as a query parameter.
            let req = if self.key.contains('.') {
                req.bearer_auth(&self.key)
            } else {
                req.query(&[("api_key", &self.key)])
            };
            let res = req
                .query(query)
                .send()
                .await
                .map_err(|e| TmdbError::Network(crate::net::error_text(e)))?;
            match res.status().as_u16() {
                200 => {
                    let body = res
                        .bytes()
                        .await
                        .map_err(|e| TmdbError::Network(crate::net::error_text(e)))?;
                    // Garbage is a server error, not a reason to stop: the page keeps the panel's facts.
                    return serde_json::from_slice(&body).map_err(|_| TmdbError::Http(200));
                }
                401 => return Err(TmdbError::Key),
                429 if attempt == 0 => {
                    let wait = res
                        .headers()
                        .get("retry-after")
                        .and_then(|v| v.to_str().ok()?.parse::<u64>().ok())
                        .unwrap_or(1)
                        .min(5);
                    tokio::time::sleep(Duration::from_secs(wait)).await;
                }
                s => return Err(TmdbError::Http(s)),
            }
        }
        Err(TmdbError::Http(429))
    }

    /// The TMDB id for `w`, or None when TMDB has no unambiguous match.
    /// The title's TMDB id: the panel's own, else by search. A file's name is matched more freely than a panel's:
    /// without its leading number when the whole name finds nothing ("12 Angry Men" keeps its own), without
    /// punctuation (file names can't hold a colon), and of several titles of that name TMDB's first, its best known.
    async fn find(&self, w: &Wanted<'_>) -> Result<Option<u64>> {
        if w.id.is_some() {
            return Ok(w.id);
        }
        let (title, year) = crate::tracking::clean_title(w.name);
        if title.is_empty() {
            return Ok(None);
        }
        let found = self.search_title(w, &title, year).await?;
        match without_number(&title).filter(|_| w.release && found.is_none()) {
            Some(name) => self.search_title(w, name, year).await,
            None => Ok(found),
        }
    }

    async fn search_title(
        &self,
        w: &Wanted<'_>,
        title: &str,
        year: Option<u32>,
    ) -> Result<Option<u64>> {
        let (kind, year_param) = if w.series {
            ("tv", "first_air_date_year")
        } else {
            ("movie", "year")
        };
        let mut query = vec![("query", title.to_string())];
        if let Some(y) = year {
            query.push((year_param, y.to_string()));
        }
        let found = self.get(&format!("search/{kind}"), &query).await?;
        let results = found["results"].as_array().cloned().unwrap_or_default();
        let fold = |s: &str| {
            let mut s = crate::db::fold(s);
            if w.release {
                s.retain(char::is_alphanumeric);
            }
            s
        };
        let same = |r: &&Value| {
            ["title", "name", "original_title", "original_name"]
                .iter()
                .any(|k| r[*k].as_str().is_some_and(|t| fold(t) == fold(title)))
        };
        let pick = match results.as_slice() {
            [one] => Some(one),
            many => {
                let exact: Vec<&Value> = many.iter().filter(same).collect();
                if exact.len() == 1 || (w.release && !exact.is_empty()) {
                    Some(exact[0])
                } else {
                    None
                }
            }
        };
        Ok(pick.and_then(|r| r["id"].as_u64()))
    }

    /// The page's facts from TMDB, from the cache when it is fresh. A miss is an empty [Details].
    pub async fn details(&self, conn: &crate::db::Db, w: &Wanted<'_>) -> Result<Details> {
        // A hit cached before the answer carried recommendations and where to watch is asked again, once (a miss,
        // `{}`, stays).
        let cached = cached(conn, w.key)?.filter(|v| {
            v.as_object().is_some_and(|o| {
                o.is_empty() || (o.contains_key("recommendations") && o.contains_key(WATCH))
            })
        });
        let data = match cached {
            Some(d) => d,
            None => {
                let data = match self.find(w).await? {
                    Some(id) => {
                        let kind = if w.series { "tv" } else { "movie" };
                        self.get(
                            &format!("{kind}/{id}"),
                            &[(
                                "append_to_response",
                                format!("credits,videos,recommendations,{WATCH}"),
                            )],
                        )
                        .await?
                    }
                    None => Value::Object(Default::default()),
                };
                store(conn, w.key, &data)?;
                data
            }
        };
        Ok(details(&data))
    }

    /// A person's films and series (TMDB's combined credits, as actor and crew), cached like a page's answer under
    /// `person:<id>`; a person TMDB doesn't know is an empty answer.
    pub async fn person(&self, conn: &crate::db::Db, id: u64) -> Result<Value> {
        self.cached_get(
            conn,
            &format!("person:{id}"),
            &format!("person/{id}/combined_credits"),
        )
        .await
    }

    /// A film collection (a franchise's films, `parts`), cached under `collection:<id>`.
    pub async fn collection(&self, conn: &crate::db::Db, id: u64) -> Result<Value> {
        self.cached_get(
            conn,
            &format!("collection:{id}"),
            &format!("collection/{id}"),
        )
        .await
    }

    /// A season of a series (its episodes' names, plots and stills), cached under `season:<id>:<n>`.
    pub async fn season(&self, conn: &crate::db::Db, id: u64, n: u32) -> Result<Value> {
        self.cached_get(
            conn,
            &format!("season:{id}:{n}"),
            &format!("tv/{id}/season/{n}"),
        )
        .await
    }

    /// A series' IMDb id (`tv/{id}/external_ids`), cached under `external:tv:<id>`; None when TMDB has none (or
    /// the series is 404). Used by `Library::segments` to also query IntroDB alongside TheIntroDB.
    pub async fn imdb_id(&self, conn: &crate::db::Db, id: u64) -> Result<Option<String>> {
        let v = self
            .cached_get(
                conn,
                &format!("external:tv:{id}"),
                &format!("tv/{id}/external_ids"),
            )
            .await?;
        Ok(v["imdb_id"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string))
    }

    /// People whose name matches `query` (TMDB's `search/person`, most popular first, at most 8) for the search
    /// everywhere page; `role` is what they're known for ("Acting", "Directing"). Not cached: one per typed query.
    pub async fn people(&self, query: &str) -> Result<Vec<Person>> {
        let v = self
            .get("search/person", &[("query", query.to_string())])
            .await?;
        Ok(v["results"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|p| {
                Some(Person {
                    id: p["id"].as_u64()?,
                    name: p["name"].as_str()?.to_string(),
                    role: p["known_for_department"]
                        .as_str()
                        .unwrap_or_default()
                        .to_string(),
                })
            })
            .take(8)
            .collect())
    }

    /// A series as TMDB knows it today (for its `next_episode_to_air`), cached for a day under `tv:<id>`.
    pub async fn tv(&self, conn: &crate::db::Db, id: u64) -> Result<Value> {
        self.fresh_get(
            conn,
            &format!("tv:{id}"),
            &format!("tv/{id}"),
            &[],
            LIST_SECS,
        )
        .await
    }

    /// This week's trending films and series (TMDB's `trending/all/week`, people left out by the callers), titles in
    /// `language` ("de-DE"), cached for a day.
    pub async fn trending(&self, conn: &crate::db::Db, language: &str) -> Result<Value> {
        self.fresh_get(
            conn,
            &format!("trending:{language}"),
            "trending/all/week",
            &[("language", language.to_string())],
            LIST_SECS,
        )
        .await
    }

    /// The most popular films or [series] (TMDB's `discover`), of one genre (TMDB's id) or all, cached for a day.
    pub async fn discover(
        &self,
        conn: &crate::db::Db,
        series: bool,
        genre: Option<u32>,
        language: &str,
    ) -> Result<Value> {
        let kind = if series { "tv" } else { "movie" };
        let mut query = vec![
            ("language", language.to_string()),
            ("sort_by", "popularity.desc".to_string()),
        ];
        if let Some(g) = genre {
            query.push(("with_genres", g.to_string()));
        }
        let g = genre.map(|g| g.to_string()).unwrap_or_default();
        self.fresh_get(
            conn,
            &format!("discover:{kind}:{g}:{language}"),
            &format!("discover/{kind}"),
            &query,
            LIST_SECS,
        )
        .await
    }

    /// TMDB's genres for films or [series] (`genres`: id and name in `language`), cached like a page.
    pub async fn genres(
        &self,
        conn: &crate::db::Db,
        series: bool,
        language: &str,
    ) -> Result<Value> {
        let kind = if series { "tv" } else { "movie" };
        self.fresh_get(
            conn,
            &format!("genres:{kind}:{language}"),
            &format!("genre/{kind}/list"),
            &[("language", language.to_string())],
            KEEP_SECS,
        )
        .await
    }

    /// Where to watch a title by its TMDB id (one the catalogue needn't have), cached for a day as `{WATCH: …}`,
    /// the shape a page's answer has, so [watch_providers] reads both.
    pub async fn providers(&self, conn: &crate::db::Db, series: bool, id: u64) -> Result<Value> {
        let kind = if series { "tv" } else { "movie" };
        let v = self
            .fresh_get(
                conn,
                &format!("watch:{kind}:{id}"),
                &format!("{kind}/{id}/{WATCH}"),
                &[],
                LIST_SECS,
            )
            .await?;
        Ok(serde_json::json!({ WATCH: v }))
    }

    /// The streaming services TMDB knows for series in `region` (`watch/providers/tv`: names, logos, priority),
    /// cached 30 days: the start page's service tiles take their logos from it ([service_logo]).
    pub async fn services(&self, conn: &crate::db::Db, region: &str) -> Result<Value> {
        let region = region.to_uppercase();
        self.fresh_get(
            conn,
            &format!("services:{region}"),
            "watch/providers/tv",
            &[("watch_region", region.clone())],
            KEEP_SECS,
        )
        .await
    }

    /// `path`'s answer from the cache under `key` while fresh, else asked and kept; TMDB's 404 is kept as `{}`.
    async fn cached_get(&self, conn: &crate::db::Db, key: &str, path: &str) -> Result<Value> {
        self.fresh_get(conn, key, path, &[], KEEP_SECS).await
    }

    /// [Self::cached_get] with a query and a shorter freshness for lists that change daily.
    async fn fresh_get(
        &self,
        conn: &crate::db::Db,
        key: &str,
        path: &str,
        query: &[(&str, String)],
        max_age: i64,
    ) -> Result<Value> {
        if let Some(v) = cached_for(conn, key, max_age)? {
            return Ok(v);
        }
        let v = match self.get(path, query).await {
            Err(TmdbError::Http(404)) => Value::Object(Default::default()),
            r => r?,
        };
        store(conn, key, &v)?;
        Ok(v)
    }
}

/// TMDB's cached answer for `key` (an item's key, `person:<id>`), while younger than [KEEP_SECS].
fn cached(conn: &crate::db::Db, key: &str) -> Result<Option<Value>> {
    cached_for(conn, key, KEEP_SECS)
}

/// [cached] for answers that go stale sooner (`max_age` seconds).
pub(crate) fn cached_for(conn: &crate::db::Db, key: &str, max_age: i64) -> Result<Option<Value>> {
    let data: Option<String> = conn
        .read()
        .query_row(
            "SELECT data FROM tmdb WHERE key = ?1 AND fetched_at > ?2",
            params![key, now() - max_age],
            |r| r.get(0),
        )
        .optional()?;
    Ok(data.and_then(|d| serde_json::from_str(&d).ok()))
}

pub(crate) fn store(conn: &crate::db::Db, key: &str, v: &Value) -> Result<()> {
    conn.lock().execute(
        "INSERT INTO tmdb (key, data, fetched_at) VALUES (?1, ?2, ?3)
         ON CONFLICT (key) DO UPDATE SET data = ?2, fetched_at = ?3",
        params![key, v.to_string(), now()],
    )?;
    Ok(())
}

/// An episode as TMDB knows it: its number in the season, name, plot and still (a frame, 16:9, empty when none).
#[derive(Debug, Default, Clone, PartialEq)]
pub struct EpisodeFacts {
    pub number: u32,
    pub title: String,
    pub plot: String,
    pub still: String,
}

/// Stills are shown small, beside an episode's name.
const STILLS: &str = "https://image.tmdb.org/t/p/w300";

/// The episodes of a season answer ([Tmdb::season]); none for `{}`.
pub fn season_episodes(v: &Value) -> Vec<EpisodeFacts> {
    let text = |v: &Value| v.as_str().unwrap_or_default().trim().to_string();
    v["episodes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|e| {
            Some(EpisodeFacts {
                number: e["episode_number"].as_u64()? as u32,
                title: text(&e["name"]),
                plot: text(&e["overview"]),
                still: e["still_path"]
                    .as_str()
                    .map(|p| format!("{STILLS}{p}"))
                    .unwrap_or_default(),
            })
        })
        .collect()
}

/// Someone on a page: TMDB's person id, the name, and the role (the job for directors, else the character).
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Person {
    pub id: u64,
    pub name: String,
    pub role: String,
}

/// A title TMDB names (a recommendation, a person's credit), to look up in the catalogue (Library::in_catalogue).
#[derive(Debug, Clone, PartialEq)]
pub struct TitleRef {
    pub series: bool,
    pub title: String,
    pub original: String,
    pub year: Option<u32>,
}

/// Films name a title `title` and `release_date`, series `name` and `first_air_date`.
fn title_ref(r: &Value, series: bool) -> TitleRef {
    let text = |a: &str, b: &str| r[a].as_str().or(r[b].as_str()).unwrap_or_default();
    TitleRef {
        series,
        title: text("title", "name").to_string(),
        original: text("original_title", "original_name").to_string(),
        year: text("release_date", "first_air_date")
            .get(..4)
            .and_then(|y| y.parse().ok()),
    }
}

/// TMDB's answer as the page's facts.
fn details(v: &Value) -> Details {
    let text = |k: &str| v[k].as_str().unwrap_or_default().to_string();
    let names = |list: &Value, take: usize| {
        list.as_array()
            .into_iter()
            .flatten()
            .filter_map(|x| x["name"].as_str())
            .take(take)
            .collect::<Vec<_>>()
            .join(", ")
    };
    let crew = v["credits"]["crew"].as_array().cloned().unwrap_or_default();
    let directors: Vec<&Value> = crew.iter().filter(|c| c["job"] == "Director").collect();
    let director = directors
        .iter()
        .filter_map(|c| c["name"].as_str())
        .collect::<Vec<_>>()
        .join(", ");
    // The same people as `director` and `cast`, with their ids: the page's links to their titles.
    let cast = v["credits"]["cast"].as_array().cloned().unwrap_or_default();
    let mut people: Vec<Person> = directors
        .into_iter()
        .map(|c| (c, c["job"].as_str()))
        .chain(cast.iter().take(6).map(|c| (c, c["character"].as_str())))
        .filter_map(|(c, role)| {
            Some(Person {
                id: c["id"].as_u64()?,
                name: c["name"].as_str()?.to_string(),
                role: role.unwrap_or_default().to_string(),
            })
        })
        .collect();
    // Someone who directs and acts shows once, as director (the chips are keyed by id).
    let mut seen = std::collections::HashSet::new();
    people.retain(|p| seen.insert(p.id));
    let trailer = v["videos"]["results"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|t| t["site"] == "YouTube" && t["type"] == "Trailer")
        .and_then(|t| t["key"].as_str())
        .map(crate::xtream::trailer_id)
        .unwrap_or_default();
    let minutes = v["runtime"]
        .as_u64()
        .or_else(|| v["episode_run_time"][0].as_u64());
    Details {
        plot: text("overview"),
        genre: names(&v["genres"], 3),
        cast: names(&v["credits"]["cast"], 6),
        director,
        release: [text("release_date"), text("first_air_date")].concat(),
        duration_secs: minutes.filter(|m| *m > 0).map(|m| m as u32 * 60),
        rating: v["vote_average"].as_f64().filter(|r| *r > 0.0),
        backdrop: v["backdrop_path"]
            .as_str()
            .map(|p| format!("{IMAGES}{p}"))
            .unwrap_or_default(),
        trailer,
        tmdb_id: v["id"].as_u64(),
        people,
    }
}

/// A title of a TMDB list (trending, discover) as Discover shows it, whether or not the catalogue has it.
#[derive(Debug, Clone, PartialEq)]
pub struct Listed {
    pub id: u64,
    pub title: TitleRef,
    pub poster: String,
    pub plot: String,
    pub rating: Option<f64>,
}

/// Posters in Discover's grid.
const POSTERS: &str = "https://image.tmdb.org/t/p/w342";

/// The poster of a cached movie or series answer ([Tmdb::details]); "" without one.
pub fn poster(v: &Value) -> String {
    v["poster_path"]
        .as_str()
        .map(|p| format!("{POSTERS}{p}"))
        .unwrap_or_default()
}

/// The films and series of a list answer in TMDB's order; `trending/all` names each one's `media_type` (people are
/// left out), `discover` is of one kind ([series]).
pub fn listed(v: &Value, series: bool) -> Vec<Listed> {
    v["results"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|r| {
            let series = match r["media_type"].as_str() {
                Some("movie") => false,
                Some("tv") => true,
                Some(_) => return None,
                None => series,
            };
            Some(Listed {
                id: r["id"].as_u64()?,
                title: title_ref(r, series),
                poster: r["poster_path"]
                    .as_str()
                    .map(|p| format!("{POSTERS}{p}"))
                    .unwrap_or_default(),
                plot: r["overview"].as_str().unwrap_or_default().to_string(),
                rating: r["vote_average"].as_f64().filter(|r| *r > 0.0),
            })
        })
        .collect()
}

/// TMDB's genres in a [Tmdb::genres] answer: (id, name).
pub fn genre_list(v: &Value) -> Vec<(u32, String)> {
    v["genres"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|g| Some((g["id"].as_u64()? as u32, g["name"].as_str()?.to_string())))
        .collect()
}

/// The recommendations in a cached answer for a movie or a [series], best first (of the same kind).
pub fn recommendations(v: &Value, series: bool) -> Vec<TitleRef> {
    v["recommendations"]["results"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|r| title_ref(r, series))
        .collect()
}

/// A streaming service offering a title in one way (`kind`: "stream" for a subscription, free or with ads, "rent"
/// or "buy").
#[derive(Debug, Clone, PartialEq)]
pub struct Service {
    pub name: String,
    pub logo: String,
    pub kind: String,
}

/// Where to watch a title in `region` (ISO 3166-1, "DE") from a cached answer: TMDB's watch page (JustWatch's data,
/// which must be credited where it shows) and the services, streaming first, each by TMDB's priority, each service
/// once per kind. None when the region lists nothing.
pub fn watch_providers(v: &Value, region: &str) -> Option<(String, Vec<Service>)> {
    let r = &v[WATCH]["results"][region.to_uppercase()];
    let link = r["link"].as_str()?.to_string();
    let mut out: Vec<Service> = Vec::new();
    for (kinds, kind) in [
        (&["flatrate", "free", "ads"][..], "stream"),
        (&["rent"][..], "rent"),
        (&["buy"][..], "buy"),
    ] {
        let mut these: Vec<(i64, Service)> = kinds
            .iter()
            .flat_map(|k| r[*k].as_array().into_iter().flatten())
            .filter_map(|p| {
                Some((
                    p["display_priority"].as_i64().unwrap_or(i64::MAX),
                    Service {
                        name: p["provider_name"].as_str()?.to_string(),
                        logo: p["logo_path"]
                            .as_str()
                            .map(|l| format!("{LOGOS}{l}"))
                            .unwrap_or_default(),
                        kind: kind.to_string(),
                    },
                ))
            })
            .collect();
        these.sort_by_key(|(prio, _)| *prio);
        for (_, s) in these {
            if !out.iter().any(|o| o.kind == s.kind && o.name == s.name) {
                out.push(s);
            }
        }
    }
    (!out.is_empty()).then_some((link, out))
}

/// The logo of the streaming service a provider group is named after, from [Tmdb::services]' answer, or None.
/// Providers name groups by service in short ("Series: Netflix", "Disney", "HBO", "Apple"), so the group's clean
/// name (letters and digits only, lower case) must equal a service's, or be its start with only a usual suffix left
/// ("Disney" → Disney Plus, "Amazon Prime" → Amazon Prime Video, "HBO" → HBO Max, "Apple" → Apple TV Plus). An
/// exact name wins; among suffix matches TMDB's display priority decides. "Other", "Anime", "Germany": none.
pub fn service_logo(v: &Value, group: &str) -> Option<String> {
    const SUFFIXES: [&str; 5] = ["plus", "video", "max", "tvplus", "tv"];
    let squash = |s: &str| -> String {
        s.chars()
            .filter(|c| c.is_alphanumeric())
            .flat_map(char::to_lowercase)
            .collect()
    };
    let want = squash(&crate::tracking::group_parts(group).0);
    if want.is_empty() {
        return None;
    }
    let mut best: Option<(bool, i64, String)> = None; // (exact, priority, logo)
    for p in v["results"].as_array().into_iter().flatten() {
        let (Some(name), Some(logo)) = (p["provider_name"].as_str(), p["logo_path"].as_str())
        else {
            continue;
        };
        if logo.is_empty() {
            continue; // a service without a picture: its group shows the name instead
        }
        let have = squash(name);
        let exact = have == want;
        let suffixed = have
            .strip_prefix(want.as_str())
            .is_some_and(|rest| SUFFIXES.contains(&rest));
        if !exact && !suffixed {
            continue;
        }
        let prio = p["display_priority"].as_i64().unwrap_or(i64::MAX);
        if best
            .as_ref()
            .is_none_or(|(e, bp, _)| (exact && !*e) || (exact == *e && prio < *bp))
        {
            best = Some((exact, prio, format!("{LOGOS}{logo}")));
        }
    }
    best.map(|(_, _, logo)| logo)
}

/// The collection a cached movie answer belongs to: (TMDB's collection id, its name).
pub fn collection_of(v: &Value) -> Option<(u64, String)> {
    let c = &v["belongs_to_collection"];
    Some((c["id"].as_u64()?, c["name"].as_str()?.to_string()))
}

/// A collection's films in release order (undated last).
pub fn collection_parts(v: &Value) -> Vec<TitleRef> {
    let mut parts: Vec<TitleRef> = v["parts"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|r| title_ref(r, false))
        .collect();
    parts.sort_by_key(|p| p.year.unwrap_or(u32::MAX));
    parts
}

/// A person's films and series from their combined credits, newest first (undated last); as actor and as crew,
/// so a director's films are there too. Talk shows and the like are in it as well: the catalogue decides.
pub fn person_titles(v: &Value) -> Vec<TitleRef> {
    let mut all: Vec<TitleRef> = ["cast", "crew"]
        .iter()
        .flat_map(|k| v[*k].as_array().into_iter().flatten())
        .filter_map(|r| match r["media_type"].as_str() {
            Some("movie") => Some(title_ref(r, false)),
            Some("tv") => Some(title_ref(r, true)),
            _ => None,
        })
        .collect();
    all.sort_by_key(|a| std::cmp::Reverse(a.year)); // stable: TMDB's order within a year; None sorts last
    all.dedup();
    all
}

/// The panel's facts first; TMDB fills what the panel left empty.
pub fn merge(panel: Details, tmdb: Details) -> Details {
    let or = |a: String, b: String| if a.trim().is_empty() { b } else { a };
    Details {
        plot: or(panel.plot, tmdb.plot),
        genre: or(panel.genre, tmdb.genre),
        cast: or(panel.cast, tmdb.cast),
        director: or(panel.director, tmdb.director),
        release: or(panel.release, tmdb.release),
        duration_secs: panel.duration_secs.or(tmdb.duration_secs),
        rating: panel.rating.or(tmdb.rating),
        backdrop: or(panel.backdrop, tmdb.backdrop),
        trailer: or(panel.trailer, tmdb.trailer),
        tmdb_id: panel.tmdb_id.or(tmdb.tmdb_id),
        // Only TMDB knows the people's ids.
        people: tmdb.people,
    }
}

fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_tmdb::{KEY, MockTmdb};

    fn cache() -> crate::db::Db {
        crate::db::Db::new(crate::db::open(std::path::Path::new(":memory:")).unwrap()).unwrap()
    }

    fn wanted<'a>(key: &'a str, name: &'a str, series: bool) -> Wanted<'a> {
        Wanted {
            key,
            name,
            series,
            id: None,
            release: false,
        }
    }

    /// New, because nothing owns TMDB matching: only an unambiguous hit counts, the panel's id wins, a series isn't
    /// a film, and the cleaned title is searched. Extended: where to watch comes with the answer; people by name.
    #[tokio::test]
    async fn matches_only_what_is_unambiguous() {
        let mock = MockTmdb::start().await;
        let t = Tmdb::new(&mock.base(), KEY);
        let db = cache();
        for (name, series, id, want) in [
            (
                "DE - Die Reise nach München (2019) 4K",
                false,
                None,
                Some(1001),
            ),
            ("Die Reise nach München (1972)", false, None, Some(1002)),
            ("Die Reise nach München", false, None, None), // two films of that name
            ("Planet Wissen", true, None, Some(2001)),
            ("Planet Wissen", false, None, Some(1004)),
            ("Grösse und Strasse", false, Some(1003), Some(1003)), // the panel knows it
            ("Nothing like this", false, None, None),
        ] {
            let key = format!("{name}{series}");
            let w = Wanted {
                id,
                ..wanted(&key, name, series)
            };
            let d = t.details(&db, &w).await.unwrap();
            assert_eq!(d.tmdb_id, want, "{name}");
            if want.is_some() {
                assert!(
                    !d.plot.is_empty() && d.backdrop.starts_with(IMAGES) && d.trailer.is_empty()
                );
                assert_eq!(
                    (d.duration_secs, d.cast.split(", ").count()),
                    (Some(97 * 60), 6)
                );
                // The director first, then the leading six, with the ids their pages need.
                assert_eq!(d.people.len(), 7);
                assert_eq!(
                    d.people[0],
                    Person {
                        id: 900,
                        name: "Director X".into(),
                        role: "Director".into()
                    }
                );
                assert_eq!((d.people[1].id, d.people[1].role.as_str()), (500, "Role 0"));
                // Someone who directs and acts is one chip (the page keys them by id).
                let both = details(&serde_json::json!({"credits": {
                    "crew": [{"id": 5, "name": "Both", "job": "Director"}],
                    "cast": [{"id": 5, "name": "Both", "character": "Self"}, {"id": 6, "name": "Other"}],
                }}));
                let ids: Vec<u64> = both.people.iter().map(|p| p.id).collect();
                assert_eq!(ids, [5, 6]);
                // Where to watch, from the same answer: streaming before rent and buy, by priority, each once; a
                // region without services is none.
                let data: String = db
                    .lock()
                    .query_row("SELECT data FROM tmdb WHERE key = ?1", [&key], |r| r.get(0))
                    .unwrap();
                let v: Value = serde_json::from_str(&data).unwrap();
                let (link, services) = watch_providers(&v, "de").unwrap();
                assert!(link.contains("locale=DE"));
                let got: Vec<(&str, &str)> = services
                    .iter()
                    .map(|s| (s.name.as_str(), s.kind.as_str()))
                    .collect();
                assert_eq!(
                    got,
                    [
                        ("Netflix", "stream"),
                        ("ARD Mediathek", "stream"),
                        ("Apple TV", "rent"),
                        ("Apple TV", "buy")
                    ]
                );
                assert!(services[0].logo.starts_with(LOGOS));
                assert!(watch_providers(&v, "US").is_none());
            }
        }
        // People by name (search everywhere): what they're known for, nobody for an unknown name.
        let people = t.people("director").await.unwrap();
        assert_eq!(
            people,
            [Person {
                id: 900,
                name: "Director X".into(),
                role: "Directing".into()
            }]
        );
        assert!(t.people("nobody").await.unwrap().is_empty());
    }

    /// New, because nothing owns naming a group's service: short group names find their service's logo, an exact
    /// name beats a longer one, and groups that aren't services find none.
    #[test]
    fn groups_named_after_a_service_get_its_logo() {
        let v = serde_json::json!({"results": [
            {"provider_name": "Netflix", "logo_path": "/nf.png", "display_priority": 3},
            {"provider_name": "Netflix Kids", "logo_path": "/nfk.png", "display_priority": 1},
            {"provider_name": "Disney Plus", "logo_path": "/dp.png", "display_priority": 2},
            {"provider_name": "Amazon Prime Video", "logo_path": "/apv.png", "display_priority": 1},
            {"provider_name": "HBO Max", "logo_path": "/hbo.png", "display_priority": 9},
            {"provider_name": "Apple TV Plus", "logo_path": "/atv.png", "display_priority": 4},
            {"provider_name": "Animal Planet", "logo_path": "/ap.png", "display_priority": 5},
        ]});
        for (group, logo) in [
            ("Series: Netflix", Some("/nf.png")),
            ("Series: Disney", Some("/dp.png")),
            ("Series: Amazon Prime", Some("/apv.png")),
            ("HBO", Some("/hbo.png")),
            ("Series: Apple", Some("/atv.png")),
            ("Series: Anime", None),
            ("Series: Other", None),
            ("Series: Germany", None),
            ("", None),
        ] {
            assert_eq!(
                service_logo(&v, group),
                logo.map(|l| format!("{LOGOS}{l}")),
                "{group}"
            );
        }
        assert_eq!(service_logo(&serde_json::json!({}), "Netflix"), None);
    }

    /// A lookup is kept (also a miss); a refused key keeps nothing; one 429 is waited out; an answer from before
    /// recommendations is renewed once.
    #[tokio::test]
    async fn caches_and_respects_the_limits() {
        let mock = MockTmdb::start().await;
        let db = cache();
        let bad = Tmdb::new(&mock.base(), "wrong");
        assert!(matches!(
            bad.details(&db, &wanted("movie:1", "Planet Wissen", false))
                .await,
            Err(TmdbError::Key)
        ));
        let t = Tmdb::new(&mock.base(), KEY);
        mock.rate_limit(1);
        for _ in 0..2 {
            let d = t
                .details(&db, &wanted("movie:1", "Planet Wissen", false))
                .await
                .unwrap();
            assert_eq!(d.tmdb_id, Some(1004));
            t.details(&db, &wanted("movie:2", "Nothing like this", false))
                .await
                .unwrap();
        }
        // 1 refused + 1 throttled + search and details for the hit + one search for the miss; the second round: none.
        assert_eq!(mock.requests(), 5);
        // A hit cached before answers carried recommendations is asked again once (search and details), then kept.
        db.lock()
            .execute(
                "INSERT INTO tmdb (key, data, fetched_at) VALUES ('movie:3', '{\"id\":1004}', ?1)",
                [now()],
            )
            .unwrap();
        for _ in 0..2 {
            t.details(&db, &wanted("movie:3", "Planet Wissen", false))
                .await
                .unwrap();
        }
        assert_eq!(mock.requests(), 7);
        let data: String = db
            .lock()
            .query_row("SELECT data FROM tmdb WHERE key = 'movie:3'", [], |r| {
                r.get(0)
            })
            .unwrap();
        let recs = recommendations(&serde_json::from_str(&data).unwrap(), false);
        assert_eq!(
            recs[0],
            TitleRef {
                series: false,
                title: "Die Reise nach München".into(),
                original: "The Journey to Munich".into(),
                year: Some(2019),
            }
        );
        assert_eq!(recs.len(), 3);
        // A person's credits: asked once, then kept; newest first; an unknown person is an empty answer, kept too.
        for _ in 0..2 {
            let titles = person_titles(&t.person(&db, 500).await.unwrap());
            assert_eq!(titles.len(), 6);
            assert_eq!((titles[0].year, titles[0].series), (Some(2019), false));
            assert!(person_titles(&t.person(&db, 7).await.unwrap()).is_empty());
        }
        assert_eq!(mock.requests(), 9);
    }

    #[test]
    fn the_panel_wins_where_it_has_something() {
        let panel = Details {
            plot: "Panel".into(),
            ..Default::default()
        };
        let tmdb = Details {
            plot: "TMDB".into(),
            genre: "Drama".into(),
            rating: Some(7.0),
            ..Default::default()
        };
        let d = merge(panel, tmdb);
        assert_eq!(
            (d.plot.as_str(), d.genre.as_str(), d.rating),
            ("Panel", "Drama", Some(7.0))
        );
    }
}
