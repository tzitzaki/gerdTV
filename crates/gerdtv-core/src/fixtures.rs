//! Free fixture lists for the Sport page (sport.rs matches them against the user's guide): which matches are coming,
//! with both teams' names, so a programme titled only "FC Bayern München - Borussia Dortmund" on any channel is found
//! and labelled with its competition.
//!
//! Sources (owner decision: free ones only; no broadcaster data, the user's own guide says where a match runs):
//! - OpenLigaDB (https://api.openligadb.de, no key): the German leagues in [LEAGUES], a whole season per request
//!   (`GET /getmatchdata/<league>/<season>`, ~300 matches, ~300 KB). The site also hosts leagues its users made;
//!   only the official shortcuts are asked.
//! - football-data.org (https://api.football-data.org, v4, the user's own free token in `X-Auth-Token`): the free
//!   plan's competitions in [FD_COMPETITIONS] for the next days (`GET /v4/matches?dateFrom&dateTo&competitions`).
//!   The free plan allows 10 requests a minute; one request per refresh. Its Bundesliga is left out (OpenLigaDB has it).
//!
//! Each source is kept in memory for [KEEP] and asked again after that; a failed request keeps its last answer, so a
//! short outage doesn't empty the page. Debugging an empty list: `curl https://api.openligadb.de/getmatchdata/bl1/<season>`
//! (season = the year it started), and for football-data.org the token (HTTP 403) or the rate limit (HTTP 429).

use crate::sport::{Fixture, SportKind, Team};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Duration;

pub const OPENLIGADB: &str = "https://api.openligadb.de";
pub const FOOTBALL_DATA: &str = "https://api.football-data.org";

/// OpenLigaDB's official league shortcuts: (shortcut, the competition's name as the page shows it, sport).
pub const LEAGUES: [(&str, &str, SportKind); 5] = [
    ("bl1", "Bundesliga", SportKind::Football),
    ("bl2", "2. Bundesliga", SportKind::Football),
    ("bl3", "3. Liga", SportKind::Football),
    ("dfb", "DFB-Pokal", SportKind::Football),
    ("del", "DEL", SportKind::IceHockey),
];

/// football-data.org's free competitions without the Bundesliga (OpenLigaDB's): Champions League, Premier League,
/// LaLiga, Serie A, Ligue 1, Eredivisie, Primeira Liga, Championship, Brazil's Série A, World Cup, Euro.
const FD_COMPETITIONS: &str = "CL,PL,PD,SA,FL1,DED,PPL,ELC,BSA,WC,EC";

/// How long an answer is used before asking again.
const KEEP: i64 = 6 * 3600;

/// After a failed request, how long until the source is asked again (its last answer, if any, is used meanwhile):
/// a wrong token or a rate limit shouldn't be asked on every page open.
const RETRY: i64 = 10 * 60;

/// A season's file is ~300 KB; anything far bigger is not a fixture list.
const MAX_BYTES: usize = 8 << 20;

#[derive(Debug, thiserror::Error)]
pub enum FixturesError {
    #[error("fixtures answered HTTP {0}")]
    Http(u16),
    #[error("network error: {0}")]
    Network(String),
    #[error("unexpected answer from the fixture list")]
    Parse,
}

/// Per source key, when it was fetched and what it said: process-wide, so every screen shares one answer.
type Cache = HashMap<String, (i64, Vec<Fixture>)>;

/// The fixtures between `from` and `to` (UTC seconds, by kick-off) of every source: OpenLigaDB always,
/// football-data.org with a token. Sources that fail are skipped (their last answer is used when there is one).
pub async fn upcoming(
    openligadb: &str,
    football_data: &str,
    token: Option<&str>,
    now: i64,
    from: i64,
    to: i64,
) -> Vec<Fixture> {
    static CACHE: Mutex<Option<Cache>> = Mutex::new(None);
    let mut sources: Vec<String> = LEAGUES
        .iter()
        .map(|(l, ..)| format!("{openligadb}|{l}"))
        .collect();
    // Trimmed: a pasted token's newline would be an invalid header.
    if let Some(t) = token.map(str::trim).filter(|t| !t.is_empty()) {
        // The token is part of the key: another token may see other competitions.
        sources.push(format!("{football_data}|fd|{t}"));
    }
    let mut out = Vec::new();
    for key in sources {
        let cached = CACHE
            .lock()
            .unwrap()
            .get_or_insert_with(HashMap::new)
            .get(&key)
            .cloned();
        let list = match cached {
            // (0..KEEP): a clock set back doesn't keep an answer forever.
            Some((at, list)) if (0..KEEP).contains(&(now - at)) => list,
            old => {
                let fetched = if let Some(rest) = key.strip_prefix(&format!("{football_data}|fd|"))
                {
                    football_data_matches(football_data, rest, from, to).await
                } else {
                    let league = key.rsplit('|').next().unwrap_or_default();
                    openligadb_season(openligadb, league, season_of(now)).await
                };
                match fetched {
                    Ok(list) => {
                        CACHE
                            .lock()
                            .unwrap()
                            .get_or_insert_with(HashMap::new)
                            .insert(key, (now, list.clone()));
                        list
                    }
                    Err(e) => {
                        tracing::warn!("fixtures: {e}");
                        let list = old.map(|(_, l)| l).unwrap_or_default();
                        // Stamped so the next request waits RETRY, not KEEP.
                        CACHE
                            .lock()
                            .unwrap()
                            .get_or_insert_with(HashMap::new)
                            .insert(key, (now - KEEP + RETRY, list.clone()));
                        list
                    }
                }
            }
        };
        out.extend(
            list.into_iter()
                .filter(|f| f.kickoff >= from && f.kickoff < to),
        );
    }
    out.sort_by_key(|f| f.kickoff);
    out
}

/// The season a date belongs to as OpenLigaDB names it: the year it started (July on).
fn season_of(now: i64) -> i64 {
    let (y, m, _) = crate::epg::civil_from_days(now.div_euclid(86_400));
    if m >= 7 { y } else { y - 1 }
}

/// "2026-12-12T14:30:00Z" (both APIs' UTC times) → UTC seconds, through the guide's own time parser.
fn iso_utc(s: &str) -> Option<i64> {
    let digits: String = s.chars().filter(char::is_ascii_digit).take(14).collect();
    if !s.ends_with('Z') || digits.len() != 14 {
        return None;
    }
    crate::epg::parse_time(&format!("{digits} +0000"))
}

async fn get_json(url: &str, token: Option<&str>) -> Result<Value, FixturesError> {
    let network = |e: reqwest::Error| FixturesError::Network(crate::net::error_text(e));
    static HTTP: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    let mut req = crate::net::shared(&HTTP, |b| {
        b.connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(30))
    })
    .get(url);
    if let Some(t) = token {
        req = req.header("X-Auth-Token", t);
    }
    let res = req.send().await.map_err(network)?;
    if !res.status().is_success() {
        return Err(FixturesError::Http(res.status().as_u16()));
    }
    let body = res.bytes().await.map_err(network)?;
    if body.len() > MAX_BYTES {
        return Err(FixturesError::Parse);
    }
    serde_json::from_slice(&body).map_err(|_| FixturesError::Parse)
}

fn text(v: &Value) -> String {
    v.as_str().unwrap_or_default().trim().to_string()
}

/// One OpenLigaDB league's season, the matches not finished yet.
async fn openligadb_season(
    base: &str,
    league: &str,
    season: i64,
) -> Result<Vec<Fixture>, FixturesError> {
    let Some((_, name, kind)) = LEAGUES.iter().find(|(l, ..)| *l == league) else {
        return Ok(vec![]);
    };
    let v = get_json(
        &format!(
            "{}/getmatchdata/{league}/{season}",
            base.trim_end_matches('/')
        ),
        None,
    )
    .await?;
    let team = |t: &Value| Team {
        name: text(&t["teamName"]),
        short: text(&t["shortName"]),
    };
    Ok(v.as_array()
        .ok_or(FixturesError::Parse)?
        .iter()
        .filter(|m| m["matchIsFinished"].as_bool() != Some(true))
        .filter_map(|m| {
            Some(Fixture {
                id: format!("oldb:{}", m["matchID"].as_i64()?),
                kind: *kind,
                competition: (*name).to_string(),
                kickoff: iso_utc(m["matchDateTimeUTC"].as_str()?)?,
                home: team(&m["team1"]),
                away: team(&m["team2"]),
            })
        })
        // A placeholder pairing ("TBD") before a cup draw names no team.
        .filter(|f| !f.home.name.is_empty() && !f.away.name.is_empty())
        .collect())
}

/// football-data.org's free competitions on the UTC days from `from` to `to` (whole days, one more at the end in case
/// `dateTo` is exclusive), the ones still to be played or running.
async fn football_data_matches(
    base: &str,
    token: &str,
    from: i64,
    to: i64,
) -> Result<Vec<Fixture>, FixturesError> {
    let date = |t: i64| {
        let (y, m, d) = crate::epg::civil_from_days(t.div_euclid(86_400));
        format!("{y:04}-{m:02}-{d:02}")
    };
    let v = get_json(
        &format!(
            "{}/v4/matches?competitions={FD_COMPETITIONS}&dateFrom={}&dateTo={}",
            base.trim_end_matches('/'),
            date(from),
            date(to + 86_400)
        ),
        Some(token),
    )
    .await?;
    let team = |t: &Value| Team {
        name: text(&t["name"]),
        short: text(&t["shortName"]),
    };
    Ok(v["matches"]
        .as_array()
        .ok_or(FixturesError::Parse)?
        .iter()
        .filter(|m| {
            !matches!(
                m["status"].as_str(),
                Some("FINISHED" | "POSTPONED" | "CANCELLED" | "SUSPENDED" | "AWARDED")
            )
        })
        .filter_map(|m| {
            Some(Fixture {
                id: format!("fd:{}", m["id"].as_i64()?),
                kind: SportKind::Football,
                competition: text(&m["competition"]["name"]),
                kickoff: iso_utc(m["utcDate"].as_str()?)?,
                home: team(&m["homeTeam"]),
                away: team(&m["awayTeam"]),
            })
        })
        .filter(|f| !f.home.name.is_empty() && !f.away.name.is_empty())
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_fixtures::{MockFixtures, TOKEN};

    #[test]
    fn seasons_start_in_july_and_times_parse() {
        // 2026-12-12 is in the season that started in 2026; 2027-03-01 still in it; 2027-07-01 in the next.
        for (date, season) in [
            ("2026-12-12T00:00:00Z", 2026),
            ("2027-03-01T00:00:00Z", 2026),
            ("2027-07-01T00:00:00Z", 2027),
        ] {
            assert_eq!(season_of(iso_utc(date).unwrap()), season, "{date}");
        }
        assert_eq!(iso_utc("1970-01-01T01:00:00Z"), Some(3600));
        assert_eq!(iso_utc("2026-12-12 14:30"), None, "only UTC times with a Z");
    }

    #[tokio::test]
    async fn both_sources_upcoming_only_and_kept_after_a_failure() {
        let mock = MockFixtures::start().await;
        // The mock's matches sit around this moment (mock_fixtures.rs: NOW).
        let now = gerdtv_testkit::mock_fixtures::NOW;
        let all = upcoming(
            &mock.base(),
            &mock.base(),
            Some(TOKEN),
            now,
            now - 3 * 3600,
            now + 3 * 86_400,
        )
        .await;
        let titles: Vec<String> = all
            .iter()
            .map(|f| format!("{} {}-{}", f.competition, f.home.short, f.away.short))
            .collect();
        // Finished and far-away matches left out, a cup placeholder without teams dropped, both sources sorted by kick-off.
        assert_eq!(
            titles,
            [
                "Bundesliga Nordstadt-Südhafen",
                "DEL Eisbären-Pinguine",
                "Premier League Northtown-Southport",
            ]
        );
        assert_eq!(all[1].kind, SportKind::IceHockey);
        // No token: only OpenLigaDB. A wrong token: football-data.org is skipped, not an error.
        let without = upcoming(
            &mock.base(),
            &mock.base(),
            None,
            now,
            now - 3 * 3600,
            now + 3 * 86_400,
        )
        .await;
        assert_eq!(without.len(), 2);
        let wrong = upcoming(
            &mock.base(),
            &mock.base(),
            Some("wrong"),
            now,
            now - 3 * 3600,
            now + 3 * 86_400,
        )
        .await;
        assert_eq!(wrong.len(), 2);
        // Gone offline after KEEP: the request fails, the last answer is still used.
        let base = mock.base();
        drop(mock);
        let later = upcoming(
            &base,
            &base,
            None,
            now + KEEP + 1,
            now - 3 * 3600,
            now + 3 * 86_400,
        )
        .await;
        assert_eq!(later.len(), 2);
    }
}
