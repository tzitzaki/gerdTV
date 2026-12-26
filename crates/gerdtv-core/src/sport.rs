//! The Sport page: sport programmes from the user's guide, football fixtures from free APIs, and on which of the
//! user's live channels each one runs.
//!
//! Why heuristics: measured on a real provider guide, programmes carry no category at all. Sport shows up only as
//! channels named like sport channels ("Sport Kanal 1", "Eurosport 2", "DAZN 1") and titles like
//! "Bundesliga: FC Bayern München - Borussia Dortmund" (a third with a "Competition: " prefix); sometimes the pairing
//! is only in the description, and repeats, magazines and highlights run on the same channels. So:
//! - [kind_of] guesses the sport from keywords, [sport_channel] spots sport channels by name, [not_an_event] spots
//!   repeats and studio shows, [pairing] / [competition] read "Competition: Home - Away" titles.
//! - [fixture_matches] finds a fixture in the guide by both team names around kickoff (title, sub-title or the start
//!   of the description), whatever the channel is called.
//! - [listing] combines both for a time window, one [Event] per match or sport programme.
//!
//! All text comparisons run on [crate::db::fold]ed text (lower case, accents removed; ß stays ß, so both "fussball"
//! and "fußball" are keywords). Debug hints: a fixture without channels usually means the guide spells a team
//! differently (fold doesn't turn "ü" into "ue", "Muenchen" isn't "München") or the programme starts more than 45 min
//! before / 15 min after kickoff; a sport programme missing from the page usually means its channel name has none of
//! [SPORT_CHANNELS]' words and its guide has no category, or its title has a marker of [not_an_event].

use crate::db::{Follow, fold};
use crate::epg::{Genre, Programme, genre_of};
use rusqlite::Connection;
use std::collections::{HashMap, HashSet};

const HOUR: i64 = 3600;

/// The sport an event belongs to (the page's filter chips and icons).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SportKind {
    Football,
    Tennis,
    Motorsport,
    IceHockey,
    Basketball,
    Handball,
    WinterSports,
    Darts,
    AmericanFootball,
    Combat,
    Cycling,
    Golf,
    Other,
}

/// Whether `word` appears in `text` starting at a word boundary (start, or after a non-alphanumeric character); with
/// `whole` it must end at one too. "fußball" is in "frauen-fußball", "del" isn't a whole word of "delta".
fn has_word(text: &str, word: &str, whole: bool) -> bool {
    text.match_indices(word).any(|(i, _)| {
        let before = text[..i]
            .chars()
            .next_back()
            .is_none_or(|c| !c.is_alphanumeric());
        let after = text[i + word.len()..]
            .chars()
            .next()
            .is_none_or(|c| !c.is_alphanumeric());
        before && (!whole || after)
    })
}

/// A keyword in folded text. Short tokens (≤ 3 characters: "f1", "del", "ski") and keywords ending in a single
/// character ("serie a", "ligue 1", "formel 1") must be whole words, or "Delta" would be DEL, "Skiurlaub" ski and
/// "Serie am Abend" Serie A. Longer ones may start a longer word ("bundesligaspiel", "darts-wm").
fn keyword(text: &str, kw: &str) -> bool {
    let whole = kw.chars().count() <= 3
        || kw
            .rsplit(' ')
            .next()
            .is_some_and(|w| w.chars().count() == 1);
    has_word(text, kw, whole)
}

/// The keywords per sport, checked in this order (the first hit wins): the sports with words of their own first, and
/// football last, because its words are the generic ones of competitions that other sports share ("Handball-Bundesliga",
/// "PDC World Darts Championship", "EHF Champions League"). American football comes before it anyway ("american
/// football" contains "football"), darts before motorsport ("Darts Grand Prix"). The ice hockey league is "penny del"
/// or "del2", never a bare "del" (Spanish titles: "Copa del Rey").
const KINDS: &[(SportKind, &[&str])] = &[
    (
        SportKind::AmericanFootball,
        &["nfl", "american football", "super bowl"],
    ),
    (
        SportKind::IceHockey,
        &[
            "eishockey",
            "ice hockey",
            "nhl",
            "penny del",
            "del2",
            "hockey",
        ],
    ),
    (SportKind::Darts, &["darts", "pdc"]),
    (SportKind::Handball, &["handball", "hbl", "ehf"]),
    (
        SportKind::Basketball,
        &["basketball", "nba", "bbl", "euroleague"],
    ),
    (
        SportKind::Tennis,
        &["tennis", "atp", "wta", "davis cup", "wimbledon"],
    ),
    (
        SportKind::WinterSports,
        &[
            "ski",
            "biathlon",
            "skispringen",
            "ski jumping",
            "langlauf",
            "rodeln",
            "bob",
            "eiskunstlauf",
            "snowboard",
        ],
    ),
    (
        SportKind::Combat,
        &["boxen", "boxing", "ufc", "mma", "wrestling", "wwe"],
    ),
    (
        SportKind::Cycling,
        &["radsport", "cycling", "tour de", "giro", "vuelta"],
    ),
    (SportKind::Golf, &["golf", "pga"]),
    (
        SportKind::Motorsport,
        &[
            "formel 1",
            "formula 1",
            "f1",
            "motogp",
            "nascar",
            "dtm",
            "indycar",
            "rallye",
            "rally",
            "grand prix",
            "le mans",
        ],
    ),
    (
        SportKind::Football,
        &[
            "fussball",
            "fußball",
            "soccer",
            "football",
            "bundesliga",
            "2. liga",
            "3. liga",
            "dfb-pokal",
            "pokal",
            "copa",
            "premier league",
            "champions league",
            "europa league",
            "conference league",
            "laliga",
            "la liga",
            "serie a",
            "ligue 1",
            "eredivisie",
            "primeira liga",
            "championship",
            "uefa",
            "fifa",
            "em-qualifikation",
            "wm-qualifikation",
        ],
    ),
];

/// The sport of a text the caller joins from what it has (category, title, competition, channel name), by German and
/// English keywords ([KINDS]); [SportKind::Other] when none fits.
pub fn kind_of(text: &str) -> SportKind {
    let t = fold(text);
    KINDS
        .iter()
        .find(|(_, words)| words.iter().any(|w| keyword(&t, w)))
        .map_or(SportKind::Other, |(k, _)| *k)
}

/// Words of sport channels' names (besides "sport" anywhere in the name, which covers "Eurosport", "Sport1",
/// "Sportdigital", "Sky Sport …"). Also the SQL prefilter of [listing] (one LIKE per word), so no quotes here.
const SPORT_CHANNELS: &[&str] = &[
    "sport",
    "sports",
    "dazn",
    "eurosport",
    "bein",
    "sky sport",
    "magenta sport",
    "setanta",
    "espn",
    "tnt sports",
    "arena sport",
    "sportdigital",
    "bundesliga",
    "laola",
    "motorvision",
    "golf",
    "tennis",
    "f1",
];

/// Whether a channel's name marks a sport channel: "sport" anywhere, or a word of [SPORT_CHANNELS] starting a word
/// ("DAZN 1", "beIN Sports", "Laola1"; "f1" only as a whole word).
pub fn sport_channel(name: &str) -> bool {
    let n = fold(name);
    n.contains("sport") || SPORT_CHANNELS.iter().any(|w| keyword(&n, w))
}

/// Markers of programmes that aren't a live event: repeats, studio shows, highlights, magazines, news. Matched
/// anywhere in the word, because German glues them on ("Sportstudio", "Fußballmagazin", "Sportnachrichten").
const NOT_EVENTS: &[&str] = &[
    "wiederholung",
    "(wdh",
    "wdh.",
    "highlights",
    "zusammenfassung",
    "magazin",
    "talk",
    "vorbericht",
    "nachbericht",
    "analyse",
    "studio",
    "news",
    "nachrichten",
    "replay",
    "classics",
    "klassiker",
    "dokumentation",
    "doku",
    "teleshopping",
    "sendepause",
    "best of",
    "re-live",
    "relive",
    "reportage",
    "preview",
    "review",
];

/// Whether a title (with its sub-title, joined by the caller) says it's a repeat or a studio show rather than the
/// event itself: "Bundesliga: A - B (Wdh.)", "Das aktuelle Sportstudio", "Highlights der Woche".
pub fn not_an_event(text: &str) -> bool {
    let t = fold(text);
    NOT_EVENTS.iter().any(|m| t.contains(m))
}

/// What separates the two sides of a match, in the order they are tried (the first one found wins, not the leftmost).
/// Also the SQL prefilter of [listing].
const SEPARATORS: [&str; 7] = [" - ", " – ", " — ", " vs. ", " vs ", " v ", " gegen "];

/// Splits off a "Competition: " (or "Competition | ") prefix: the text up to the first ": " or " | ", when it is at
/// most 40 characters and the rest still has a separator. Otherwise "Tom & Jerry - Die Serie: Folge 3" would lose
/// its first part. Returns (prefix, rest).
fn split_prefix(text: &str) -> (Option<&str>, &str) {
    let text = text.trim();
    let cut = [": ", " | "]
        .iter()
        .filter_map(|m| text.find(m).map(|i| (i, m.len())))
        .min();
    if let Some((i, len)) = cut {
        let (head, rest) = (text[..i].trim(), text[i + len..].trim());
        let rest_low = rest.to_ascii_lowercase();
        if !head.is_empty()
            && head.chars().count() <= 40
            && SEPARATORS.iter().any(|s| rest_low.contains(s))
        {
            return (Some(head), rest);
        }
    }
    (None, text)
}

/// Removes trailing bracket parts: "Chelsea (Live) [HD]" → "Chelsea".
fn strip_brackets(mut s: &str) -> &str {
    loop {
        s = s.trim();
        let open = match s.chars().last() {
            Some(')') => '(',
            Some(']') => '[',
            _ => return s,
        };
        match s.rfind(open) {
            Some(i) => s = &s[..i],
            None => return s,
        }
    }
}

/// The two sides of a match from a title-like text: "Bundesliga: FC Bayern München - Borussia Dortmund" →
/// ("FC Bayern München", "Borussia Dortmund"). A side must look like a team or player: 2–40 characters, at most 5
/// words, a letter, no ": " (that's an episode title: "Tom & Jerry - Die Serie: Folge 3"). None otherwise, e.g. for
/// "Formel 1 - Großer Preis von Abu Dhabi - Rennen" (the right side has 7 words). Separators are found ignoring
/// ASCII case ("Arsenal VS Chelsea"); ASCII lower-casing keeps the byte offsets, so the original text is sliced.
pub fn pairing(text: &str) -> Option<(String, String)> {
    let (_, rest) = split_prefix(text);
    let low = rest.to_ascii_lowercase();
    let (i, len) = SEPARATORS
        .iter()
        .find_map(|s| low.find(s).map(|i| (i, s.len())))?;
    let side = |s: &str| -> Option<String> {
        let s = strip_brackets(s);
        let n = s.chars().count();
        ((2..=40).contains(&n)
            && s.split_whitespace().count() <= 5
            && s.chars().any(char::is_alphabetic)
            && !s.contains(": "))
        .then(|| s.to_string())
    };
    Some((side(&rest[..i])?, side(&rest[i + len..])?))
}

/// The competition prefix of a title when [pairing]'s rule strips one: "Bundesliga" from "Bundesliga: A - B". None
/// for a title without a pairing after the prefix ("Formel 1: Großer Preis von Abu Dhabi").
pub fn competition(text: &str) -> Option<String> {
    split_prefix(text).0.map(str::to_string)
}

/// A team (or player) of a fixture.
#[derive(Debug, Clone, PartialEq)]
pub struct Team {
    pub name: String,
    /// The API's short name ("Bayern", "BVB"), or empty.
    pub short: String,
}

/// A fixture from a free football API.
#[derive(Debug, Clone, PartialEq)]
pub struct Fixture {
    pub id: String,
    pub kind: SportKind,
    pub competition: String,
    /// UTC seconds
    pub kickoff: i64,
    pub home: Team,
    pub away: Team,
}

/// Whether a team is named in folded text: its full name, or its short name (from 3 characters: "FC" alone says
/// nothing), as whole words ("Bayer" isn't "Bayern").
fn team_in(team: &Team, folded_text: &str) -> bool {
    let name = fold(team.name.trim());
    let short = fold(team.short.trim());
    (!name.is_empty() && has_word(folded_text, &name, true))
        || (short.chars().count() >= 3 && has_word(folded_text, &short, true))
}

/// Whether a programme shows a fixture: it starts between 45 min before and 15 min after kickoff (pre-match coverage
/// starts early, a guide can be a bit late), and both teams are named in its title, sub-title or the first 300
/// characters of its description (some guides put the pairing only there).
pub fn fixture_matches(f: &Fixture, p: &Programme) -> bool {
    if p.start < f.kickoff - 45 * 60 || p.start > f.kickoff + 15 * 60 {
        return false;
    }
    let desc: String = p.desc.chars().take(300).collect();
    let text = fold(&format!("{} {} {desc}", p.title, p.sub_title));
    team_in(&f.home, &text) && team_in(&f.away, &text)
}

/// One event on the Sport page: a fixture or a sport programme, and the user's channels that show it.
#[derive(Debug, Clone, PartialEq)]
pub struct Event {
    pub kind: SportKind,
    /// The fixture's competition, else the title's prefix ([competition]), else "".
    pub competition: String,
    /// "Home – Away" (en dash) for fixtures and pairings, else the programme title.
    pub title: String,
    /// Fixture: the home and away teams' full names; pairing programme: the two sides from the title; else "".
    pub home: String,
    pub away: String,
    /// Fixture: kickoff and kickoff + 2 h (also when programmes matched); programme: its own times.
    pub start: i64,
    pub stop: i64,
    pub fixture: bool,
    /// Matches one of the user's followed teams, competitions or words (db::followed).
    pub followed: bool,
    /// Programmes showing it, with the live channel that plays each (favourites first, one per guide channel).
    pub on: Vec<(Programme, crate::db::Hit)>,
    /// A fixture not found by name: programmes of a sport channel running at kickoff whose title names the competition
    /// (e.g. "Bundesliga live", "Konferenz"). Empty for programme events.
    pub maybe: Vec<(Programme, crate::db::Hit)>,
}

/// Whether `e` matches any pre-folded, non-empty entry in `follow`:
/// - Team: equals, or appears as a whole word in, `home`, `away` or a fixture's `short` team names (whole words so
///   "Bayer" doesn't match "Bayern", as in [team_in]).
/// - Competition: equals `e.competition` (folded).
/// - Word: [keyword] in the title, competition and both sides' full names (folded).
fn is_followed(e: &Event, shorts: (&str, &str), follow: &[(Follow, String)]) -> bool {
    let sides: Vec<String> = [e.home.as_str(), e.away.as_str(), shorts.0, shorts.1]
        .into_iter()
        .map(|s| fold(s.trim()))
        .filter(|s| !s.is_empty())
        .collect();
    let comp = fold(e.competition.trim());
    // The sides' full names too: a fixture's title shows short names ("BVB – Bayern"), a word may be in the long one.
    let text = fold(&format!(
        "{} {} {} {}",
        e.title, e.competition, e.home, e.away
    ));
    follow.iter().any(|(kind, needle)| match kind {
        Follow::Team => sides
            .iter()
            .any(|s| s == needle || has_word(s, needle, true)),
        Follow::Competition => !comp.is_empty() && comp == *needle,
        Follow::Word => keyword(&text, needle),
        // Not sport's: series and Mediathek searches (kept_shows.rs).
        Follow::Series | Follow::Search => false,
    })
}

/// A programme of a sport channel or with a sport category, not a repeat or studio show: may show a match. The base
/// of [is_sport_programme] and of a fixture's `maybe` candidates.
fn sporty(p: &Programme, h: &crate::db::Hit) -> bool {
    (genre_of(&p.category) == Some(Genre::Sport) || sport_channel(&h.name))
        && !not_an_event(&format!("{} {}", p.title, p.sub_title))
}

/// A sport programme of its own on the page: [sporty], at most 5 h (longer is a channel's day-long loop), and either a
/// pairing in the title, the word "live" in it, or a sport category. A sport channel's other shows stay out.
fn is_sport_programme(p: &Programme, h: &crate::db::Hit) -> bool {
    sporty(p, h)
        && p.stop - p.start <= 5 * HOUR
        && (pairing(&p.title).is_some()
            || has_word(&fold(&p.title), "live", true)
            || genre_of(&p.category) == Some(Genre::Sport))
}

/// The Sport page for [from, to): the fixtures in it (kickoff + 2 h after `from`, kickoff before `to`) with the
/// programmes that show them, and the sport programmes of the guide that show no fixture. Hidden groups left out;
/// one programme per guide channel and start (an HD and an SD twin show once, the favourite or first one).
/// Order: by start, fixtures before programmes, then by title.
///
/// Debugging: run the SELECT below by hand (with the window's numbers) to see which rows reach the rules; a row
/// that is there but missing on the page failed [fixture_matches] or [is_sport_programme].
pub fn listing(
    conn: &Connection,
    from: i64,
    to: i64,
    fixtures: &[Fixture],
    follow: &[(Follow, String)],
) -> rusqlite::Result<Vec<Event>> {
    use crate::epg::{COLS, COLS_LEN, row};
    let fixtures: Vec<&Fixture> = fixtures
        .iter()
        .filter(|f| f.kickoff + 2 * HOUR > from && f.kickoff < to)
        .collect();
    // SQL prefilter, so a big guide's window gives few rows: what the rules below can possibly take. A categorised
    // programme (genre_of runs in Rust), a pairing-like title, a sport channel's programme, and any programme starting
    // in a fixture's window (fixture_matches reads sub-titles and prose descriptions too: "… empfängt …"). Rust
    // decides; this only narrows. The kick-offs are numbers from the fixture lists, never text.
    let mut any = vec!["p.category <> ''".to_string()];
    any.extend(SEPARATORS.iter().map(|s| format!("p.title LIKE '%{s}%'")));
    any.extend(
        SPORT_CHANNELS
            .iter()
            .map(|w| format!("i.name LIKE '%{w}%'")),
    );
    let kickoffs: std::collections::BTreeSet<i64> = fixtures.iter().map(|f| f.kickoff).collect();
    any.extend(
        kickoffs
            .iter()
            .map(|k| format!("p.start BETWEEN {} AND {}", k - 45 * 60, k + 15 * 60)),
    );
    // p.start > from − 6 h keeps the channel index's range bounded (no programme is longer than 6 h here, as on_at).
    // Not prepare_cached: the kick-offs make each call's statement its own.
    let mut st = conn.prepare(&format!(
        "SELECT {COLS}, {}, (i.key IN (SELECT key FROM favourites)) AS fav, i.position
         FROM items i JOIN item_epg e ON e.item_key = i.key
         JOIN programmes p ON p.channel = e.channel AND p.stop > ?1 AND p.start < ?2 AND p.start > ?1 - 21600
         WHERE i.kind = 0 AND ({}) {}
         ORDER BY p.start, fav DESC, i.position",
        crate::db::HIT_COLS,
        any.join(" OR "),
        crate::db::visible_and(conn, "i")?
    ))?;
    let mut rows = st.query([from, to])?;
    let mut seen = HashSet::new();
    let mut found: Vec<(Programme, crate::db::Hit)> = Vec::new();
    // Each item's place in favourites-first order, to sort `on` and `maybe` (rows come by start first).
    let mut rank: HashMap<String, (bool, i64)> = HashMap::new();
    while let Some(r) = rows.next()? {
        let p = row(r)?;
        if !seen.insert((p.channel.clone(), p.start)) {
            continue; // a twin of a row already taken (same guide channel)
        }
        let h = crate::db::hit_at(r, COLS_LEN)?;
        let fav: bool = r.get(COLS_LEN + crate::db::HIT_LEN)?;
        rank.insert(
            h.key.clone(),
            (!fav, r.get(COLS_LEN + crate::db::HIT_LEN + 1)?),
        );
        found.push((p, h));
    }

    let side = |t: &Team| {
        if t.short.is_empty() {
            t.name.clone()
        } else {
            t.short.clone()
        }
    };
    // The fixtures' events come first, at the same index as in `fixtures`.
    let mut events: Vec<Event> = fixtures
        .iter()
        .map(|f| Event {
            kind: f.kind,
            competition: f.competition.clone(),
            title: format!("{} – {}", side(&f.home), side(&f.away)),
            home: f.home.name.clone(),
            away: f.away.name.clone(),
            start: f.kickoff,
            stop: f.kickoff + 2 * HOUR,
            fixture: true,
            followed: false,
            on: vec![],
            maybe: vec![],
        })
        .collect();
    // Programme events by (folded title, start): the same match on several channels is one event.
    let mut by_title: HashMap<(String, i64), usize> = HashMap::new();
    for (p, h) in &found {
        // A repeat or studio show naming both teams (a "Vorbericht" before kickoff) isn't the match. A conference
        // naming several pairings shows each of them.
        let event = !not_an_event(&format!("{} {}", p.title, p.sub_title));
        let mut shown = false;
        for (i, f) in fixtures.iter().enumerate() {
            if event && fixture_matches(f, p) {
                shown = true;
                if !events[i].on.iter().any(|(q, _)| q.channel == p.channel) {
                    events[i].on.push((p.clone(), h.clone()));
                }
            }
        }
        if shown {
            continue;
        }
        if !is_sport_programme(p, h) {
            continue;
        }
        let key = (fold(&p.title), p.start);
        if let Some(&i) = by_title.get(&key) {
            events[i].on.push((p.clone(), h.clone()));
            continue;
        }
        by_title.insert(key, events.len());
        let (title, home, away) = match pairing(&p.title) {
            Some((a, b)) => (format!("{a} – {b}"), a, b),
            None => (p.title.clone(), String::new(), String::new()),
        };
        events.push(Event {
            kind: kind_of(&format!("{} {} {}", p.category, p.title, h.name)),
            competition: competition(&p.title).unwrap_or_default(),
            title,
            home,
            away,
            start: p.start,
            stop: p.stop,
            fixture: false,
            followed: false,
            on: vec![(p.clone(), h.clone())],
            maybe: vec![],
        });
    }
    // Fixtures nobody named: what may show them (a conference, "Bundesliga live"), never repeats or studio shows,
    // never a programme that already shows another fixture or names another pairing. The competition counts as a
    // whole ("3. liga") or by a word of its own (from 3 letters, "del" as a whole word; the generic ones left out,
    // so "UEFA Champions League" looks for "champions", not "uefa").
    let claimed: HashSet<(String, i64)> = events[..fixtures.len()]
        .iter()
        .flat_map(|e| e.on.iter().map(|(p, _)| (p.channel.clone(), p.start)))
        .collect();
    const GENERIC: [&str; 9] = [
        "uefa", "fifa", "league", "liga", "cup", "pokal", "the", "der", "die",
    ];
    for (i, f) in fixtures.iter().enumerate() {
        if !events[i].on.is_empty() {
            continue;
        }
        let comp = fold(&f.competition);
        let words: Vec<&str> = comp
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| {
                w.chars().filter(|c| c.is_alphabetic()).count() >= 3 && !GENERIC.contains(w)
            })
            .collect();
        events[i].maybe = found
            .iter()
            .filter(|(p, h)| {
                let title = fold(&p.title);
                p.start <= f.kickoff
                    && f.kickoff < p.stop
                    && sporty(p, h)
                    && !claimed.contains(&(p.channel.clone(), p.start))
                    && pairing(&p.title).is_none()
                    // Another sport's programme never ("Handball-Bundesliga live", a "PENNY DEL Konferenz" for a
                    // football fixture); a title naming no sport ("Konferenz") may.
                    && matches!(kind_of(&p.title), k if k == f.kind || k == SportKind::Other)
                    && ((!comp.is_empty() && title.contains(&comp))
                        || title.contains("konferenz")
                        || words.iter().any(|w| keyword(&title, w)))
            })
            .cloned()
            .collect();
        // One chip per channel, also where the guide has overlapping programmes on it.
        let mut seen = HashSet::new();
        events[i]
            .maybe
            .retain(|(p, _)| seen.insert(p.channel.clone()));
    }
    // Mark followed events before sorting (while `events[..fixtures.len()]` still lines up with `fixtures` so we
    // also match a fixture's `short` team names). Empty names never match.
    let follow: Vec<(Follow, String)> = follow
        .iter()
        .map(|(k, name)| (*k, fold(name.trim())))
        .filter(|(_, name)| !name.is_empty())
        .collect();
    if !follow.is_empty() {
        for (i, e) in events.iter_mut().enumerate() {
            let shorts = fixtures
                .get(i)
                .map_or(("", ""), |f| (f.home.short.as_str(), f.away.short.as_str()));
            e.followed = is_followed(e, shorts, &follow);
        }
    }
    for e in &mut events {
        e.on.sort_by_key(|(_, h)| rank[&h.key]);
        e.maybe.sort_by_key(|(_, h)| rank[&h.key]);
    }
    events.sort_by(|a, b| {
        a.start
            .cmp(&b.start)
            .then(b.fixture.cmp(&a.fixture))
            .then_with(|| a.title.cmp(&b.title))
    });
    Ok(events)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::params;
    use std::path::Path;

    #[test]
    fn kinds_come_from_german_and_english_keywords() {
        for (text, kind) in [
            ("Bundesliga", SportKind::Football),
            ("Frauen-Fußball: Testspiel", SportKind::Football),
            ("NFL: Chiefs - Bills", SportKind::AmericanFootball),
            ("Super Bowl LX", SportKind::AmericanFootball),
            ("Eishockey: PENNY DEL", SportKind::IceHockey),
            // Generic competition words don't make it football when the sport says otherwise.
            ("PDC World Darts Championship", SportKind::Darts),
            ("Darts Grand Prix", SportKind::Darts),
            ("Handball-Bundesliga: A - B", SportKind::Handball),
            ("Copa del Rey: Real - Betis", SportKind::Football),
            ("Tennis: ATP Finals", SportKind::Tennis),
            ("Formel 1: Großer Preis", SportKind::Motorsport),
            ("NBA: Lakers - Celtics", SportKind::Basketball),
            ("Handball-EM", SportKind::Handball),
            ("Biathlon Weltcup", SportKind::WinterSports),
            ("Darts-WM", SportKind::Darts),
            ("UFC 300", SportKind::Combat),
            ("Tour de France", SportKind::Cycling),
            ("Golf: The Masters", SportKind::Golf),
            // Short tokens only as whole words: not DEL, not ski.
            ("Delta Airlines", SportKind::Other),
            ("Skiurlaub in Tirol", SportKind::Other),
        ] {
            assert_eq!(kind_of(text), kind, "{text}");
        }
    }

    #[test]
    fn sport_channels_and_non_events_by_name() {
        for (name, sport) in [
            ("Eurosport 1 HD", true),
            ("Sport Kanal 1", true),
            ("DE: DAZN 2", true),
            ("beIN Sports 3", true),
            ("Laola1", true),
            ("F1 TV", true),
            ("Erstes Programm", false),
            ("Kanal F12", false),
        ] {
            assert_eq!(sport_channel(name), sport, "{name}");
        }
        for (title, not_event) in [
            ("Bundesliga: A-Stadt - B-Dorf (Wdh.)", true),
            ("Das aktuelle Sportstudio", true),
            ("Highlights der Woche", true),
            ("Bundesliga live", false),
            ("Arsenal vs. Chelsea", false),
        ] {
            assert_eq!(not_an_event(title), not_event, "{title}");
        }
    }

    #[test]
    fn pairings_and_competitions_from_titles() {
        let some = |a: &str, b: &str| Some((a.to_string(), b.to_string()));
        for (title, pair, comp) in [
            (
                "Bundesliga: FC Bayern München - Borussia Dortmund",
                some("FC Bayern München", "Borussia Dortmund"),
                Some("Bundesliga"),
            ),
            (
                "Arsenal vs. Chelsea (Live)",
                some("Arsenal", "Chelsea"),
                None,
            ),
            (
                "Premier League | Leeds v Fulham [HD]",
                some("Leeds", "Fulham"),
                Some("Premier League"),
            ),
            // The prefix isn't stripped (no separator after it), and a side with ": " is an episode title.
            ("Tom & Jerry - Die Serie: Folge 3", None, None),
            // The right side "Großer Preis von Abu Dhabi - Rennen" has 7 words: no pairing.
            ("Formel 1 - Großer Preis von Abu Dhabi - Rennen", None, None),
            ("Tagesschau", None, None),
            ("A - B", None, None),
        ] {
            assert_eq!(pairing(title), pair, "{title}");
            assert_eq!(competition(title).as_deref(), comp, "{title}");
        }
    }

    /// Items: 1 "Sport Kanal 1" (s1), 2 "Sport Kanal 2" (s2, made a favourite), 3 "Erstes Programm" (e1),
    /// 4 "Sport Kanal 3" (s3, in a hidden group), 5 "Sport Kanal 4" (s4).
    fn guide(rows: &[(&str, i64, i64, &str, &str, &str)]) -> Connection {
        let mut c = crate::db::open(Path::new(":memory:")).unwrap();
        let pl = "#EXTM3U\n\
            #EXTINF:-1 group-title=\"Sport\",Sport Kanal 1\nhttp://h.example.invalid/live/u/p/1.ts\n\
            #EXTINF:-1 group-title=\"Sport\",Sport Kanal 2\nhttp://h.example.invalid/live/u/p/2.ts\n\
            #EXTINF:-1 group-title=\"Allgemein\",Erstes Programm\nhttp://h.example.invalid/live/u/p/3.ts\n\
            #EXTINF:-1 group-title=\"Versteckt\",Sport Kanal 3\nhttp://h.example.invalid/live/u/p/4.ts\n\
            #EXTINF:-1 group-title=\"Sport\",Sport Kanal 4\nhttp://h.example.invalid/live/u/p/5.ts\n";
        crate::db::import_m3u(&mut c, pl.as_bytes(), &[]).unwrap();
        for (key, ch) in [
            ("live:1", "s1"),
            ("live:2", "s2"),
            ("live:3", "e1"),
            ("live:4", "s3"),
            ("live:5", "s4"),
        ] {
            c.execute(
                "INSERT INTO item_epg (item_key, channel) VALUES (?1, ?2)",
                [key, ch],
            )
            .unwrap();
        }
        for (ch, start, stop, title, desc, category) in rows {
            c.execute(
                "INSERT INTO programmes (channel, start, stop, title, sub_title, descr, category, episode, icon, source)
                 VALUES (?1, ?2, ?3, ?4, '', ?5, ?6, '', '', 1)",
                params![ch, start, stop, title, desc, category],
            )
            .unwrap();
        }
        crate::db::set_listed(&c, crate::db::UserList::Favourites, "live:2", true).unwrap();
        crate::db::set_group_hidden(&c, crate::db::Kind::Live, "Versteckt", true).unwrap();
        c
    }

    #[test]
    fn listing_finds_fixtures_and_sport_programmes_on_the_users_channels() {
        let t = 1_800_000_000; // kickoff of the first two fixtures
        let m = 60;
        let c = guide(&[
            // Fixture 1 on two channels; the favourite (s2) starts later but comes first.
            (
                "s1",
                t - 30 * m,
                t + 2 * HOUR,
                "Bundesliga: FC Beispielstadt - SV Musterdorf",
                "",
                "",
            ),
            (
                "s2",
                t - 15 * m,
                t + 2 * HOUR,
                "Bundesliga: FC Beispielstadt - SV Musterdorf",
                "",
                "",
            ),
            // Fixture 2 only in the description's prose, on a channel that isn't a sport channel.
            (
                "e1",
                t - 10 * m,
                t + 2 * HOUR,
                "Fußball live",
                "Northbridge United empfängt die Southport Rovers.",
                "",
            ),
            // A hidden group's channel: never listed.
            ("s3", t, t + 2 * HOUR, "Eishockey live", "", ""),
            // Fixture 3 isn't named anywhere; "Bundesliga live" runs at its kickoff (and is a programme event), and
            // another pairing at the same time isn't a "maybe".
            ("s4", t + 150 * m, t + 5 * HOUR, "Bundesliga live", "", ""),
            // An overlapping programme on that channel (a broken guide): still one "maybe" chip.
            ("s4", t + 170 * m, t + 5 * HOUR, "Bundesliga live", "", ""),
            // Another sport's league of the same name (a programme event of its own): no "maybe" for the football
            // fixture.
            (
                "s1",
                t + 150 * m,
                t + 5 * HOUR,
                "Handball-Bundesliga live",
                "",
                "",
            ),
            (
                "s2",
                t + 150 * m,
                t + 5 * HOUR,
                "Bundesliga: Gamma - Delta",
                "",
                "",
            ),
            // A conference names fixtures 5 and 6: it shows both.
            (
                "s1",
                t + 9 * HOUR,
                t + 11 * HOUR,
                "Konferenz",
                "Omega Stadt - Psi Dorf, Rho Berg - Tau Tal",
                "",
            ),
            // A repeat at the same time: neither an event nor a "maybe".
            (
                "s1",
                t + 3 * HOUR,
                t + 5 * HOUR,
                "Bundesliga: FC Gammastadt - Deltaburg 04 (Wdh.)",
                "",
                "",
            ),
            // News on a channel that isn't a sport channel.
            ("e1", t + 3 * HOUR, t + 4 * HOUR, "Nachrichten", "", "News"),
            // The same match on two channels at the same time: one event.
            (
                "s1",
                t + 6 * HOUR,
                t + 8 * HOUR,
                "ATP Finals: Spieler Eins - Spieler Zwei",
                "",
                "",
            ),
            (
                "s4",
                t + 6 * HOUR,
                t + 8 * HOUR,
                "ATP Finals: Spieler Eins - Spieler Zwei",
                "",
                "",
            ),
        ]);
        let team = |name: &str| Team {
            name: name.into(),
            short: String::new(),
        };
        let fixture = |id: &str, comp: &str, kickoff: i64, home: &str, away: &str| Fixture {
            id: id.into(),
            kind: SportKind::Football,
            competition: comp.into(),
            kickoff,
            home: team(home),
            away: team(away),
        };
        let fixtures = [
            fixture("1", "Bundesliga", t, "FC Beispielstadt", "SV Musterdorf"),
            Fixture {
                away: Team {
                    name: "Southport Rovers".into(),
                    short: "SPR".into(),
                },
                ..fixture(
                    "2",
                    "Premier League",
                    t,
                    "Northbridge United",
                    "Southport Rovers",
                )
            },
            // Shown by its short name; a followed word in the long one still finds it.
            Fixture {
                home: Team {
                    name: "Alpha Kickers".into(),
                    short: "AK".into(),
                },
                ..fixture(
                    "3",
                    "1. Bundesliga",
                    t + 3 * HOUR,
                    "Alpha Kickers",
                    "Beta Wanderers",
                )
            },
            fixture("5", "Bundesliga", t + 9 * HOUR, "Omega Stadt", "Psi Dorf"),
            fixture("6", "Bundesliga", t + 9 * HOUR, "Rho Berg", "Tau Tal"),
            // Long over before the window: skipped.
            fixture(
                "4",
                "Bundesliga",
                t - 5 * HOUR,
                "Alpha Kickers",
                "SV Musterdorf",
            ),
        ];
        // A team matching Fixture 2's away side by short name, a competition matching Bundesliga fixtures and the
        // pairing programme "Gamma – Delta", a word matching only the tennis title, a word in Fixture 3's long team
        // name (its title shows "AK"), a partial team name that must not match "Alpha Kickers", and an empty entry
        // that never matches.
        let follow = [
            (Follow::Team, "spr".to_string()),
            (Follow::Team, "Alph".to_string()),
            (Follow::Competition, "Bundesliga".to_string()),
            (Follow::Word, "Spieler".to_string()),
            (Follow::Word, "kickers".to_string()),
            (Follow::Word, "  ".to_string()),
        ];
        let events = listing(&c, t - HOUR, t + 12 * HOUR, &fixtures, &follow).unwrap();
        let keys = |v: &[(Programme, crate::db::Hit)]| -> Vec<String> {
            v.iter().map(|(_, h)| h.key.clone()).collect()
        };
        let got: Vec<(&str, bool, Vec<String>, Vec<String>)> = events
            .iter()
            .map(|e| (e.title.as_str(), e.fixture, keys(&e.on), keys(&e.maybe)))
            .collect();
        let k = |v: &[&str]| -> Vec<String> { v.iter().map(|s| s.to_string()).collect() };
        assert_eq!(
            got,
            [
                (
                    "FC Beispielstadt – SV Musterdorf",
                    true,
                    k(&["live:2", "live:1"]),
                    k(&[])
                ),
                ("Northbridge United – SPR", true, k(&["live:3"]), k(&[])),
                ("Bundesliga live", false, k(&["live:5"]), k(&[])),
                ("Gamma – Delta", false, k(&["live:2"]), k(&[])),
                ("Handball-Bundesliga live", false, k(&["live:1"]), k(&[])),
                ("Bundesliga live", false, k(&["live:5"]), k(&[])),
                ("AK – Beta Wanderers", true, k(&[]), k(&["live:5"])),
                (
                    "Spieler Eins – Spieler Zwei",
                    false,
                    k(&["live:1", "live:5"]),
                    k(&[])
                ),
                ("Omega Stadt – Psi Dorf", true, k(&["live:1"]), k(&[])),
                ("Rho Berg – Tau Tal", true, k(&["live:1"]), k(&[])),
            ]
        );
        let followed: Vec<&str> = events
            .iter()
            .filter(|e| e.followed)
            .map(|e| e.title.as_str())
            .collect();
        assert_eq!(
            followed,
            [
                "FC Beispielstadt – SV Musterdorf",
                "Northbridge United – SPR",
                "Gamma – Delta",
                "AK – Beta Wanderers",
                "Spieler Eins – Spieler Zwei",
                "Omega Stadt – Psi Dorf",
                "Rho Berg – Tau Tal",
            ]
        );
        // Fixture keeps the full team names even when `short` is shown in `title`.
        assert_eq!(
            (events[1].home.as_str(), events[1].away.as_str()),
            ("Northbridge United", "Southport Rovers")
        );
        // Pairing programme splits the two sides; non-pairing programme leaves them empty.
        assert_eq!(
            (events[3].home.as_str(), events[3].away.as_str()),
            ("Gamma", "Delta")
        );
        assert_eq!((events[2].home.as_str(), events[2].away.as_str()), ("", ""));
        let tennis = &events[7];
        assert_eq!(
            (tennis.kind, tennis.competition.as_str()),
            (SportKind::Tennis, "ATP Finals")
        );
    }
}
