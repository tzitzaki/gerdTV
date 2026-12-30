//! Direct Mediathek catalogue for ARD, ARTE and ZDF: browse rows, series/seasons, playable streams and search,
//! after Zapp Next, github.com/YONN2222/zapp-next-ios, GPL-3.0.
//!
//! Each source has its own module (`ard`, `arte`, `zdf`) matching its public web API; this module owns the shared
//! public types, key parsing/encoding, URL and timestamp hygiene, Zapp's row-grouping/joining rules, season/episode
//! sorting and search relevance ranking.
//!
//! Debug hints:
//! - Keys have the shape `<source>:<series|video>:<id>` (`ard`, `arte`, `zdf`). Ids are percent-encoded before
//!   entering any URL path so untrusted keys cannot escape into another path or host.
//! - Only `https://` URLs (or the configured test bases) leave this module as `image`, `poster`, `url` or `subtitles`.
//! - ZDF scrapes short-lived anonymous tokens from `zdf_site` and keeps them in memory only, never logged; a 401/403
//!   on `zdf_api` triggers a single renewal.

mod ard;
mod arte;
mod zdf;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::hash_map::Entry;
use std::collections::{HashMap, HashSet};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// At most this many rows are loaded from each source per page (Zapp's `RowGroups.maximumRows`).
pub(crate) const MAX_ROWS_PER_SOURCE: usize = 14;
/// Uncategorised rows kept when a source offers more than [MAX_ROWS_PER_SOURCE] rows.
const MAX_UNKNOWN_ROWS: usize = 4;
/// At most this many shows are kept per source row (Zapp's `itemsPerRow`).
pub(crate) const MAX_SHOWS_PER_ROW: usize = 24;
/// Maximum combined search hits returned across all three sources.
const MAX_SEARCH_RESULTS: usize = 60;
/// Cap on a single JSON/HTML response so a misbehaving server cannot exhaust memory.
const MAX_RESPONSE_BYTES: usize = 16 << 20;

/// Base addresses of the three broadcasters. [Default] holds the real `https://` origins; tests pass the mock's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bases {
    pub ard: String,
    pub arte: String,
    pub zdf_site: String,
    pub zdf_api: String,
}

/// Where everything goes instead ([set_base]).
static MOCK: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

/// Points the three broadcasters at one mock for this process: the integration tests' panel serves them too
/// (mock_catalogue.rs), so no test reaches them over the network.
pub fn set_base(url: &str) {
    *MOCK.lock().unwrap() = Some(url.to_string());
}

impl Default for Bases {
    fn default() -> Self {
        if let Some(mock) = MOCK.lock().unwrap().as_deref() {
            return Self {
                ard: format!("{mock}/ard"),
                arte: format!("{mock}/arte"),
                zdf_site: format!("{mock}/zdf-site"),
                zdf_api: format!("{mock}/zdf-api"),
            };
        }
        Self {
            ard: "https://api.ardmediathek.de".to_string(),
            arte: "https://api.arte.tv".to_string(),
            zdf_site: "https://www.zdf.de".to_string(),
            zdf_api: "https://api.zdf.de".to_string(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Source {
    Ard,
    Arte,
    Zdf,
}

impl Source {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Source::Ard => "ard",
            Source::Arte => "arte",
            Source::Zdf => "zdf",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Page {
    Home,
    Series,
    Films,
    Documentaries,
    Kids,
}

/// Also stored as JSON for the titles the user keeps (kept_shows.rs): a field another version doesn't know is ignored
/// or empty.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Show {
    pub key: String,
    pub series: bool,
    pub title: String,
    pub subtitle: String,
    pub description: String,
    /// Broadcaster label as shown on cards ("WDR", "ZDFneo", "ARTE").
    pub channel: String,
    /// 16:9 picture about 640 px wide, `""` when none.
    pub image: String,
    /// Portrait picture, `""` when none.
    pub poster: String,
    /// Duration in seconds, `0` when unknown.
    pub duration: u32,
    /// Expiry timestamp in UTC seconds, when announced.
    pub available_until: Option<i64>,
    pub season: Option<u32>,
    pub episode: Option<u32>,
    /// The video's address where it is known from the start: a film of MediathekView's list (key `mvw:video:<id>`),
    /// which this module can't look up. `""` for its own titles.
    pub url: String,
    /// An episode from its series' page ([`series`]): the series' key, so the next one is found (kept_shows.rs).
    /// `""` for anything else.
    pub part_of: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    pub title: String,
    pub shows: Vec<Show>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Season {
    pub title: String,
    pub episodes: Vec<Show>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SeriesPage {
    pub show: Show,
    pub seasons: Vec<Season>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Video {
    pub show: Show,
    pub url: String,
    /// URL of a German subtitle file mpv can read (vtt/srt; FFmpeg has no TTML), `""` when none.
    pub subtitles: String,
}

#[derive(Debug, thiserror::Error)]
pub enum CatError {
    #[error("catalogue answered HTTP {0}")]
    Http(u16),
    #[error("network error: {0}")]
    Network(String),
    #[error("unexpected answer from the catalogue: {0}")]
    Parse(&'static str),
    #[error("malformed catalogue key")]
    BadKey,
    #[error("no playable stream available")]
    NoStream,
}

/// A raw row returned by one source before cross-source grouping and deduplication.
pub(crate) struct SourceRow {
    pub id: String,
    pub title: String,
    pub shows: Vec<Show>,
}

/// Loads one catalogue page from ARD, ZDF and ARTE in parallel, joining equivalent rows in turn and keeping each show
/// only in its first row. Fails only when every source fails.
pub async fn page(b: &Bases, page: Page) -> Result<Vec<Row>, CatError> {
    let client = http_client(true);
    let (ard_res, zdf_res, arte_res) = tokio::join!(
        ard::page(&client, b, page),
        zdf::page(&client, b, page),
        arte::page(&client, b, page),
    );
    let mut ok_count = 0usize;
    let mut first_err = None;
    let mut unwrap_source = |name: &str, res: Result<Vec<SourceRow>, CatError>| match res {
        Ok(rows) => {
            ok_count += 1;
            rows
        }
        Err(e) => {
            tracing::warn!("catalogue: {name} page {page:?} failed: {e}");
            if first_err.is_none() {
                first_err = Some(e);
            }
            Vec::new()
        }
    };
    let ard_rows = unwrap_source("ard", ard_res);
    let zdf_rows = unwrap_source("zdf", zdf_res);
    let arte_rows = unwrap_source("arte", arte_res);
    if ok_count == 0 {
        return Err(first_err.unwrap_or(CatError::Parse("no catalogue source available")));
    }
    Ok(join_rows([ard_rows, zdf_rows, arte_rows]))
}

/// Loads a series page (metadata, seasons and episodes) for a `<source>:series:<id>` key.
pub async fn series(b: &Bases, key: &str) -> Result<SeriesPage, CatError> {
    let (source, id) = parse_key(key, true)?;
    let client = http_client(true);
    let mut page = match source {
        Source::Ard => ard::series(&client, b, id).await?,
        Source::Arte => arte::series(&client, b, id).await?,
        Source::Zdf => zdf::series(&client, b, id).await?,
    };
    page.seasons.retain(|s| !s.episodes.is_empty());
    sort_seasons(&mut page.seasons);
    for episode in page.seasons.iter_mut().flat_map(|s| &mut s.episodes) {
        episode.part_of = key.to_string();
    }
    Ok(page)
}

/// Resolves one playable video URL (preferring progressive MP4 up to 1080p in German, else HLS) and optional German
/// subtitles for a `<source>:video:<id>` key.
pub async fn video(b: &Bases, key: &str) -> Result<Video, CatError> {
    let (source, id) = parse_key(key, false)?;
    let client = http_client(true);
    match source {
        Source::Ard => ard::video(&client, b, id).await,
        Source::Arte => arte::video(&client, b, id).await,
        Source::Zdf => zdf::video(&client, b, id).await,
    }
}

/// Searches ARD, ZDF and ARTE in parallel, returning up to 60 deduplicated hits ranked by Zapp's `SearchRelevance`
/// with series before videos on ties.
pub async fn search(b: &Bases, query: &str) -> Result<Vec<Show>, CatError> {
    let q = query.trim();
    if q.is_empty() {
        return Ok(Vec::new());
    }
    let client = http_client(true);
    let (ard_res, zdf_res, arte_res) = tokio::join!(
        ard::search(&client, b, q),
        zdf::search(&client, b, q),
        arte::search(&client, b, q),
    );
    let mut ok_count = 0usize;
    let mut first_err = None;
    let mut unwrap_source = |name: &str, res: Result<Vec<Show>, CatError>| match res {
        Ok(items) => {
            ok_count += 1;
            items
        }
        Err(e) => {
            tracing::warn!("catalogue: {name} search failed: {e}");
            if first_err.is_none() {
                first_err = Some(e);
            }
            Vec::new()
        }
    };
    let ard_items = unwrap_source("ard", ard_res);
    let zdf_items = unwrap_source("zdf", zdf_res);
    let arte_items = unwrap_source("arte", arte_res);
    if ok_count == 0 {
        return Err(first_err.unwrap_or(CatError::Parse("no catalogue source available")));
    }

    // Interleave across sources (ARD, ZDF, ARTE) and deduplicate by key before ranking so ties keep a fair mix.
    let mut seen = HashSet::new();
    let mut items: Vec<Show> = interleave([ard_items, zdf_items, arte_items])
        .into_iter()
        .filter(|s| seen.insert(s.key.clone()))
        .collect();
    // Series come before videos at the same relevance rank (and within equal title matches), matching Zapp's
    // `SearchRelevance` + series-first order.
    let wanted = search_words(q);
    items.sort_by_key(|s| (search_rank(s, &wanted), !s.series));
    items.truncate(MAX_SEARCH_RESULTS);
    Ok(items)
}

// ---------------------------------------------------------------------------
// Shared key, HTTP, URL, timestamp and text helpers
// ---------------------------------------------------------------------------

pub(crate) fn make_key(source: Source, series: bool, id: &str) -> String {
    let kind = if series { "series" } else { "video" };
    format!("{}:{kind}:{id}", source.as_str())
}

/// Validates `<source>:<series|video>:<id>` and rejects path traversal (`/` or `..`), empty ids and control chars.
fn parse_key(key: &str, want_series: bool) -> Result<(Source, &str), CatError> {
    let mut parts = key.splitn(3, ':');
    let source = match parts.next() {
        Some("ard") => Source::Ard,
        Some("arte") => Source::Arte,
        Some("zdf") => Source::Zdf,
        _ => return Err(CatError::BadKey),
    };
    let is_series = match parts.next() {
        Some("series") => true,
        Some("video") => false,
        _ => return Err(CatError::BadKey),
    };
    let id = parts.next().ok_or(CatError::BadKey)?;
    if is_series != want_series || !is_safe_id(id) {
        return Err(CatError::BadKey);
    }
    Ok((source, id))
}

/// Rejects empty ids, dot-segments and path separators so a key can never escape its URL path even before encoding.
pub(crate) fn is_safe_id(id: &str) -> bool {
    !id.is_empty()
        && id != "."
        && id != ".."
        && !id.contains('/')
        && !id.contains('\\')
        && !id.contains("..")
        && !id
            .bytes()
            .any(|b| b.is_ascii_control() || b.is_ascii_whitespace())
}

/// Percent-encodes every byte outside RFC 3986 unreserved (`A-Za-z0-9-._~`) so an id or query value can never alter
/// the URL path, query delimiters or host. `+` becomes `%2B` (broadcasters read `+` as space).
pub(crate) fn percent_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// The catalogues' clients (connect timeout 10 s, request timeout 20 s), one per redirect rule.
/// ZDF API calls pass `follow_redirects = false` so `api-auth` tokens can never be forwarded to another host.
pub(crate) fn http_client(follow_redirects: bool) -> reqwest::Client {
    use std::sync::OnceLock;
    static FOLLOWS: OnceLock<reqwest::Client> = OnceLock::new();
    static STAYS: OnceLock<reqwest::Client> = OnceLock::new();
    let limits = |b: reqwest::ClientBuilder| {
        b.connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(20))
    };
    if follow_redirects {
        crate::net::shared(&FOLLOWS, limits)
    } else {
        crate::net::shared(&STAYS, |b| {
            limits(b).redirect(reqwest::redirect::Policy::none())
        })
    }
}

/// GETs a JSON document, mapping transport errors via `net::error_text` (no URLs in messages) and non-2xx to `Http`.
pub(crate) async fn get_json(client: &reqwest::Client, url: &str) -> Result<Value, CatError> {
    let net = |e: reqwest::Error| CatError::Network(crate::net::error_text(e));
    let res = client.get(url).send().await.map_err(net)?;
    if !res.status().is_success() {
        return Err(CatError::Http(res.status().as_u16()));
    }
    serde_json::from_slice(&read_body(res).await?).map_err(|_| CatError::Parse("invalid JSON"))
}

/// The body, read piece by piece so that one over [MAX_RESPONSE_BYTES] never gets into memory whole.
pub(crate) async fn read_body(mut res: reqwest::Response) -> Result<Vec<u8>, CatError> {
    let net = |e: reqwest::Error| CatError::Network(crate::net::error_text(e));
    let mut body = Vec::new();
    while let Some(chunk) = res.chunk().await.map_err(net)? {
        if body.len() + chunk.len() > MAX_RESPONSE_BYTES {
            return Err(CatError::Parse("response too large"));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

/// Returns `url` if it is an `https://` address or sits under one of `b`'s configured bases (for local mocks);
/// anything else becomes `""`.
pub(crate) fn safe_url(b: &Bases, raw: &str) -> String {
    let u = raw.trim();
    if u.is_empty()
        || u.bytes()
            .any(|c| c.is_ascii_control() || c.is_ascii_whitespace())
    {
        return String::new();
    }
    if let Ok(parsed) = reqwest::Url::parse(u)
        && parsed.scheme() == "https"
        && parsed.host_str().is_some_and(|h| !h.is_empty())
    {
        return u.to_string();
    }
    for base in [&b.ard, &b.arte, &b.zdf_site, &b.zdf_api] {
        if matches_base(base, u) {
            return u.to_string();
        }
    }
    String::new()
}

/// True when `candidate` has the exact same scheme, host, port and base path prefix as `base`.
/// Prevents host spoofing (`api.ardmediathek.de.evil`) and userinfo tricks (`https://api.ardmediathek.de@evil`).
pub(crate) fn matches_base(base: &str, candidate: &str) -> bool {
    let base_trimmed = base.trim_end_matches('/');
    let (Ok(b_url), Ok(c_url)) = (
        reqwest::Url::parse(base_trimmed),
        reqwest::Url::parse(candidate),
    ) else {
        return false;
    };
    if b_url.scheme() != c_url.scheme()
        || b_url.host_str() != c_url.host_str()
        || b_url.port_or_known_default() != c_url.port_or_known_default()
        || !c_url.username().is_empty()
        || c_url.password().is_some()
    {
        return false;
    }
    let b_path = b_url.path().trim_end_matches('/');
    if b_path.is_empty() {
        return true;
    }
    let c_path = c_url.path();
    c_path == b_path
        || c_path
            .strip_prefix(b_path)
            .is_some_and(|r| r.starts_with('/'))
}

/// Parses an ISO 8601 timestamp (`2027-05-01T21:59:59Z`, with optional `.fractional` and `±hh:mm`/`±hhmm` offset)
/// into UTC seconds using `epg::parse_time`.
pub(crate) fn parse_iso(raw: &str) -> Option<i64> {
    let s = raw.trim();
    // Cut by bytes below.
    if !s.is_ascii() {
        return None;
    }
    let (date, rest) = s.split_once('T').or_else(|| s.split_once('t'))?;
    let db = date.as_bytes();
    if db.len() != 10 || db[4] != b'-' || db[7] != b'-' {
        return None;
    }
    let rb = rest.as_bytes();
    if rb.len() < 8 || rb[2] != b':' || rb[5] != b':' {
        return None;
    }
    let digits = format!(
        "{}{}{}{}{}{}",
        &date[0..4],
        &date[5..7],
        &date[8..10],
        &rest[0..2],
        &rest[3..5],
        &rest[6..8]
    );
    let mut tail = &rest[8..];
    if let Some(after_dot) = tail.strip_prefix('.') {
        let n = after_dot.bytes().take_while(u8::is_ascii_digit).count();
        tail = &after_dot[n..];
    }
    let off = if tail.eq_ignore_ascii_case("z") {
        "+0000".to_string()
    } else if (tail.starts_with('+') || tail.starts_with('-'))
        && tail.len() == 6
        && tail.as_bytes()[3] == b':'
    {
        format!("{}{}", &tail[0..3], &tail[4..6])
    } else if (tail.starts_with('+') || tail.starts_with('-')) && tail.len() == 5 {
        tail.to_string()
    } else {
        return None;
    };
    crate::epg::parse_time(&format!("{digits} {off}"))
}

pub(crate) fn now_utc() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

pub(crate) fn text(v: &Value) -> String {
    v.as_str().unwrap_or_default().trim().to_string()
}

/// The first of `values` with a text in it: a source may send a preferred title that is there but blank.
pub(crate) fn first_text(values: &[&Value]) -> Option<String> {
    values.iter().map(|v| text(v)).find(|t| !t.is_empty())
}

/// Zapp's `VariantTitles.isVariantTitle`: audio description, sign language, clear speech and OV/OmU cards are
/// skipped because versions belong in the player, not as separate cards.
pub(crate) fn is_variant_title(title: &str) -> bool {
    const MARKERS: [&str; 7] = [
        "audiodeskription",
        "gebärdensprache",
        "hörfassung",
        "klare sprache",
        "originalversion",
        "ov",
        "omu",
    ];
    let mut rest = title;
    while let Some(open) = rest.find('(') {
        let after = &rest[open + 1..];
        let Some(close) = after.find(')') else { break };
        let inside = after[..close].to_lowercase();
        let trimmed = inside.strip_prefix("mit ").unwrap_or(&inside);
        if MARKERS.iter().any(|m| {
            trimmed
                .strip_prefix(m)
                .is_some_and(|tail| tail.chars().next().is_none_or(|c| !c.is_alphanumeric()))
        }) {
            return true;
        }
        rest = &after[close + 1..];
    }
    false
}

// ---------------------------------------------------------------------------
// Zapp RowGroups & RowJoiner
// ---------------------------------------------------------------------------

struct RowGroup {
    key: &'static str,
    display: &'static str,
    titles: &'static [&'static str],
}

/// Broadcaster row titles that mean the same thing across ARD, ZDF and ARTE (after Zapp's `RowGroups`).
const ROW_GROUPS: &[RowGroup] = &[
    RowGroup {
        key: "highlights",
        display: "Highlights",
        titles: &[
            "highlights",
            "tipps",
            "unsere tipps",
            "empfehlungen",
            "empfohlen",
            "top-tipps",
            "ausgewählt",
            "best of",
            "das beste",
            "aktuell",
            "im fokus",
            "entdecken",
        ],
    },
    RowGroup {
        key: "most_watched",
        display: "Meistgesehen",
        titles: &[
            "meistgesehen",
            "beliebt",
            "beliebt bei euch",
            "meistgesehene sendungen",
            "top 10",
            "most viewed",
            "beliebte sendungen",
            "gerade angesagt",
            "im trend",
            "angesagt",
            "meistgesehen in der ard mediathek",
            "meistgesehen im zdf",
            "am häufigsten gesehen",
        ],
    },
    RowGroup {
        key: "new",
        display: "Neu",
        titles: &[
            "neu",
            "neu in der mediathek",
            "neuheiten",
            "neu im angebot",
            "neue folgen",
            "gerade erschienen",
            "frisch eingetroffen",
            "neu bei arte",
            "neu im zdf",
            "neu in der ard mediathek",
            "kürzlich hinzugefügt",
        ],
    },
    RowGroup {
        key: "last_chance",
        display: "Letzte Chance",
        titles: &[
            "letzte chance",
            "nur noch kurz verfügbar",
            "bald nicht mehr verfügbar",
            "nur noch kurze zeit",
            "nur noch wenige tage",
        ],
    },
    RowGroup {
        key: "top_series",
        display: "Serien",
        titles: &[
            "serien",
            "beliebte serien",
            "top-serien",
            "neue serien",
            "alle serien",
            "serien-tipps",
            "serien-highlights",
            "serien zum bingen",
        ],
    },
    RowGroup {
        key: "top_films",
        display: "Filme",
        titles: &[
            "filme",
            "spielfilme",
            "beliebte filme",
            "top-filme",
            "neue filme",
            "alle filme",
            "film-tipps",
            "film-highlights",
            "kino",
            "kinofilme",
            "filmabend",
            "fernsehfilme",
        ],
    },
    RowGroup {
        key: "top_docs",
        display: "Dokus & Reportagen",
        titles: &[
            "dokus",
            "dokumentationen",
            "dokus & reportagen",
            "doku & reportage",
            "dokus und reportagen",
            "beliebte dokus",
            "top-dokus",
            "neue dokus",
            "reportagen",
            "doku-tipps",
            "doku-highlights",
            "doku-serien",
            "dokuserien",
        ],
    },
    RowGroup {
        key: "crime",
        display: "Krimi & Thriller",
        titles: &[
            "krimi",
            "krimis",
            "krimi & thriller",
            "krimi und thriller",
            "thriller",
            "spannung",
            "krimis & thriller",
            "tatort & co.",
            "krimi-serien",
            "krimi-filme",
            "krimi & spannung",
        ],
    },
    RowGroup {
        key: "comedy",
        display: "Comedy & Satire",
        titles: &[
            "comedy",
            "satire",
            "comedy & satire",
            "comedy und satire",
            "kabarett",
            "komödie",
            "komödien",
            "humor",
            "lustiges",
            "unterhaltung & comedy",
            "show & comedy",
        ],
    },
    RowGroup {
        key: "drama",
        display: "Drama",
        titles: &[
            "drama",
            "dramen",
            "drama-serien",
            "dramaserien",
            "drama-filme",
            "liebe & drama",
            "familie & drama",
            "gefühl",
            "romantik",
        ],
    },
    RowGroup {
        key: "history",
        display: "Geschichte",
        titles: &[
            "geschichte",
            "zeitgeschichte",
            "historisches",
            "history",
            "geschichte & politik",
            "damals",
        ],
    },
    RowGroup {
        key: "nature",
        display: "Natur & Tiere",
        titles: &[
            "natur",
            "natur & tiere",
            "natur und tiere",
            "tiere",
            "natur & umwelt",
            "umwelt",
            "umwelt & natur",
            "tierwelt",
            "erde & natur",
            "reisen & natur",
        ],
    },
    RowGroup {
        key: "science",
        display: "Wissen & Technik",
        titles: &[
            "wissen",
            "wissenschaft",
            "wissen & technik",
            "wissen und technik",
            "forschung",
            "technik",
            "gesundheit",
            "wissenschaft & technik",
            "entdeckung",
        ],
    },
    RowGroup {
        key: "society",
        display: "Gesellschaft & Politik",
        titles: &[
            "gesellschaft",
            "politik",
            "politik & gesellschaft",
            "gesellschaft & politik",
            "aktuelles & gesellschaft",
            "wirtschaft",
            "wirtschaft & gesellschaft",
            "weltgeschehen",
            "nachrichten",
            "info",
            "information",
        ],
    },
    RowGroup {
        key: "culture",
        display: "Kultur & Musik",
        titles: &[
            "kultur",
            "musik",
            "kultur & musik",
            "kultur und musik",
            "kunst",
            "kunst & kultur",
            "konzerte",
            "popkultur",
            "bühne",
            "kino & kultur",
            "arte concert",
        ],
    },
    RowGroup {
        key: "scifi",
        display: "Sci-Fi & Mystery",
        titles: &[
            "sci-fi",
            "science-fiction",
            "science fiction",
            "mystery",
            "fantasy",
            "sci-fi & fantasy",
            "sci-fi & mystery",
            "mystery & fantasy",
        ],
    },
    RowGroup {
        key: "sport",
        display: "Sport",
        titles: &[
            "sport",
            "sport-dokus",
            "sportschau",
            "sportstudio",
            "fußball",
        ],
    },
    RowGroup {
        key: "travel",
        display: "Reisen & Entdecken",
        titles: &[
            "reisen",
            "reisen & entdecken",
            "reisen und entdecken",
            "urlaub",
            "länder & menschen",
            "entdecken & erleben",
        ],
    },
    RowGroup {
        key: "kids",
        display: "Kinder",
        titles: &[
            "kinder",
            "für kinder",
            "kids",
            "kika",
            "zdftivi",
            "familie",
            "kinder & familie",
            "kinderfilme",
            "kinderserien",
            "märchen",
            "vorschule",
            "junior",
        ],
    },
];

/// Rows skipped across all sources: live streams, sport tickers, personal "my list"/"continue watching" and trailers.
const SKIPPED_ROW_TITLES: &[&str] = &[
    "live",
    "livestreams",
    "livestream",
    "im tv",
    "jetzt im tv",
    "jetzt live",
    "tv-programm",
    "sendung verpasst",
    "programm",
    "tv-livestreams",
    "ard live",
    "zdf live",
    "sport-ticker",
    "sportticker",
    "sport im livestream",
    "sportschau live",
    "sportstudio live",
    "meine liste",
    "merkzettel",
    "mein merkzettel",
    "weiterschauen",
    "zuletzt gesehen",
    "für dich",
    "für sie",
    "empfehlungen für dich",
    "meine ard",
    "mein zdf",
    "meine favoriten",
    "favoriten",
    "trailer",
    "vorschau",
    "shorts",
];

/// `"Comedy"` for `"Comedy | Lustige Serien"` (Zapp's `RowGroups.shownTitle`).
pub(crate) fn shown_title(title: &str) -> &str {
    title.split(" | ").next().unwrap_or(title).trim()
}

pub(crate) fn is_skipped_row(title: &str) -> bool {
    if title.rsplit_once(" | ").map(|(_, tail)| tail.trim()) == Some("Trailer") {
        return true;
    }
    let base = shown_title(title).to_lowercase();
    base.is_empty() || SKIPPED_ROW_TITLES.contains(&base.as_str())
}

pub(crate) fn row_group(title: &str, _id: &str) -> Option<(&'static str, &'static str)> {
    let matched = shown_title(title).to_lowercase();
    ROW_GROUPS
        .iter()
        .find(|g| g.titles.contains(&matched.as_str()))
        .map(|g| (g.key, g.display))
}

/// Selects up to [MAX_ROWS_PER_SOURCE] rows worth loading from one source (Zapp's `RowGroups.choose`), dropping
/// live/ticker/personal/trailer rows. When a source offers more than 14 rows on non-kids pages, known groups win
/// and at most [MAX_UNKNOWN_ROWS] unknown rows are kept; relative source order is preserved.
pub(crate) fn choose_rows<T>(
    items: Vec<T>,
    page: Page,
    title_of: impl Fn(&T) -> &str,
    id_of: impl Fn(&T) -> &str,
) -> Vec<T> {
    let usable: Vec<T> = items
        .into_iter()
        .filter(|x| !is_skipped_row(title_of(x)))
        .collect();
    if page == Page::Kids || usable.len() <= MAX_ROWS_PER_SOURCE {
        return usable.into_iter().take(MAX_ROWS_PER_SOURCE).collect();
    }
    let unknown_budget = usable
        .iter()
        .filter(|x| row_group(title_of(x), id_of(x)).is_none())
        .count()
        .min(MAX_UNKNOWN_ROWS);
    let known_budget = MAX_ROWS_PER_SOURCE - unknown_budget;
    let (mut known, mut unknown) = (0usize, 0usize);
    let mut out = Vec::with_capacity(MAX_ROWS_PER_SOURCE);
    for item in usable {
        if row_group(title_of(&item), id_of(&item)).is_some() {
            if known < known_budget {
                known += 1;
                out.push(item);
            }
        } else if unknown < unknown_budget {
            unknown += 1;
            out.push(item);
        }
    }
    out
}

/// First element of every list, then second of every list, and so on (Zapp's `interleave`).
fn interleave<T, const N: usize>(lists: [Vec<T>; N]) -> Vec<T> {
    let mut iters: [_; N] = lists.map(Vec::into_iter);
    let mut out = Vec::new();
    loop {
        let mut any = false;
        for it in &mut iters {
            if let Some(item) = it.next() {
                out.push(item);
                any = true;
            }
        }
        if !any {
            break;
        }
    }
    out
}

fn interleave_vec<T>(lists: Vec<Vec<T>>) -> Vec<T> {
    let mut iters: Vec<_> = lists.into_iter().map(Vec::into_iter).collect();
    let mut out = Vec::new();
    loop {
        let mut any = false;
        for it in &mut iters {
            if let Some(item) = it.next() {
                out.push(item);
                any = true;
            }
        }
        if !any {
            break;
        }
    }
    out
}

/// Takes rows in turn from ARD, ZDF and ARTE (`ard 1, zdf 1, arte 1, ard 2, ...`), joins rows whose titles mean the
/// same (Zapp's `RowJoiner` / `RowGroups`) with their shows interleaved in turn, and keeps each show key only in its
/// first row.
fn join_rows(rows_per_source: [Vec<SourceRow>; 3]) -> Vec<Row> {
    let mut order: Vec<String> = Vec::new();
    let mut titles: HashMap<String, String> = HashMap::new();
    let mut buckets: HashMap<String, Vec<Vec<Show>>> = HashMap::new();

    for row in interleave(rows_per_source) {
        if row.shows.is_empty() || is_skipped_row(&row.title) {
            continue;
        }
        let (key, display) = match row_group(&row.title, &row.id) {
            Some((k, d)) => (k.to_string(), d.to_string()),
            None => {
                let shown = shown_title(&row.title);
                (format!("topic:{}", shown.to_lowercase()), shown.to_string())
            }
        };
        match buckets.entry(key) {
            Entry::Occupied(mut e) => e.get_mut().push(row.shows),
            Entry::Vacant(e) => {
                order.push(e.key().clone());
                titles.insert(e.key().clone(), display);
                e.insert(vec![row.shows]);
            }
        }
    }

    let mut seen_shows = HashSet::new();
    let mut out = Vec::with_capacity(order.len());
    for key in order {
        // Drop shows already placed in an earlier row before interleaving so a duplicate at index 0 does not
        // cost that source its turn in this row.
        let lists: Vec<Vec<Show>> = buckets
            .remove(&key)
            .unwrap_or_default()
            .into_iter()
            .map(|shows| {
                shows
                    .into_iter()
                    .filter(|s| !seen_shows.contains(&s.key))
                    .collect()
            })
            .collect();
        let shows: Vec<Show> = interleave_vec(lists)
            .into_iter()
            .filter(|s| seen_shows.insert(s.key.clone()))
            .collect();
        if !shows.is_empty() {
            out.push(Row {
                title: titles.remove(&key).unwrap_or_default(),
                shows,
            });
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Season & episode ordering
// ---------------------------------------------------------------------------

/// Extracts a season number from a title: `"Staffel 2"` wins over any other number (e.g. `"1922 - Staffel 1"`).
pub(crate) fn season_number_from_title(title: &str) -> Option<u32> {
    if let Some(pos) = title.find("Staffel ") {
        let digits: String = title[pos + "Staffel ".len()..]
            .chars()
            .take_while(char::is_ascii_digit)
            .collect();
        if let Ok(n) = digits.parse() {
            return Some(n);
        }
    }
    let digits: String = title
        .chars()
        .skip_while(|c| !c.is_ascii_digit())
        .take_while(char::is_ascii_digit)
        .collect();
    digits.parse().ok()
}

/// Orders seasons ascending by season number (unnumbered last, preserving order) and orders episodes ascending
/// whenever the source numbered them, leaving unnumbered lists in source order.
fn sort_seasons(seasons: &mut [Season]) {
    seasons.sort_by_key(|s| {
        s.episodes
            .iter()
            .find_map(|e| e.season)
            .or_else(|| season_number_from_title(&s.title))
            .unwrap_or(u32::MAX)
    });
    for season in seasons {
        if season.episodes.iter().any(|e| e.episode.is_some()) {
            season
                .episodes
                .sort_by_key(|e| e.episode.unwrap_or(u32::MAX));
        } else {
            // Magazines, the news: every source lists the newest first; oldest first here like the numbered ones, so
            // the last is always the newest (kept_shows.rs and the series' page count on it).
            season.episodes.reverse();
        }
    }
}

// ---------------------------------------------------------------------------
// Zapp SearchRelevance
// ---------------------------------------------------------------------------

/// Lower-cased, diacritic-folded words (`"Löwenzähne"` and `"lowenzahne"`, `"ß"` and `"ss"` match).
fn search_words(text: &str) -> Vec<String> {
    let folded = crate::db::fold(text).replace('ß', "ss");
    folded
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

fn text_rank(name: &str, wanted: &[String]) -> u8 {
    let words = search_words(name);
    if words == wanted {
        return 0;
    }
    if words.starts_with(wanted) {
        return 1;
    }
    if wanted.iter().all(|w| words.contains(w)) {
        return 2;
    }
    if wanted
        .iter()
        .all(|w| words.iter().any(|word| word.contains(w.as_str())))
    {
        return 3;
    }
    4
}

/// Zapp's `SearchRelevance.rank`: smaller is better; subtitle counts half a step less than title.
fn search_rank(show: &Show, wanted: &[String]) -> u8 {
    let title = text_rank(&show.title, wanted) * 2;
    let subtitle = text_rank(&show.subtitle, wanted) * 2 + 1;
    title.min(subtitle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::mock_catalogue::MockCatalogue;

    fn mock_bases(mock: &MockCatalogue) -> Bases {
        Bases {
            ard: mock.ard(),
            arte: mock.arte(),
            zdf_site: mock.zdf_site(),
            zdf_api: mock.zdf_api(),
        }
    }

    #[tokio::test]
    async fn page_joins_rows_deduplicates_and_survives_source_failure() {
        let mock = MockCatalogue::start().await;
        let bases = mock_bases(&mock);

        let rows = page(&bases, Page::Home).await.unwrap();
        // Equivalent rows ("Krimis | Spannung", "Krimi & Thriller", "Krimi") join into one row, shows interleaved.
        let crime = rows
            .iter()
            .find(|r| r.title == "Krimi & Thriller")
            .expect("joined crime row");
        assert_eq!(
            crime
                .shows
                .iter()
                .map(|s| s.key.as_str())
                .collect::<Vec<_>>(),
            [
                "ard:series:ard-ser-1",
                "zdf:series:zdf-ser-1",
                "arte:series:arte-ser-1",
                "ard:video:ard-vid-1",
                "zdf:video:zdf-vid-1",
                "arte:video:arte-vid-1",
            ]
        );
        // ARTE portrait template sets poster; non-https URLs are stripped to "".
        assert!(
            crime.shows[2]
                .poster
                .starts_with("https://cdn.example.invalid/")
        );
        assert!(crime.shows[0].image.contains("640"));
        // Live streams, trailers, AD variants and skipped rows ("Merkzettel", "Sport-Ticker", "Weiterschauen",
        // "favorites") never appear.
        assert!(!rows.iter().any(|r| r.title.contains("Merkzettel")
            || r.title.contains("Sport-Ticker")
            || r.title.contains("Weiterschauen")));
        // ard:video:ard-vid-1 also sits in ARD's Dokus row, but must appear only in its first row (crime).
        let docs = rows
            .iter()
            .find(|r| r.title == "Dokus & Reportagen")
            .expect("joined docs row");
        assert!(!docs.shows.iter().any(|s| s.key == "ard:video:ard-vid-1"));
        assert_eq!(
            docs.shows
                .iter()
                .map(|s| s.key.as_str())
                .collect::<Vec<_>>(),
            ["ard:video:ard-vid-2", "zdf:video:zdf-vid-2"]
        );
        // Non-https image on ard-vid-2 becomes "".
        assert_eq!(docs.shows[0].image, "");

        // Category page (Series) also exercises ZDF's tab-based category API and ARD/ARTE editorial pages.
        let ser_rows = page(&bases, Page::Series).await.unwrap();
        let ser_crime = ser_rows
            .iter()
            .find(|r| r.title == "Krimi & Thriller")
            .expect("series page crime row");
        assert_eq!(
            ser_crime
                .shows
                .iter()
                .map(|s| s.key.as_str())
                .collect::<Vec<_>>(),
            [
                "ard:series:ard-ser-1",
                "zdf:series:zdf-ser-1",
                "arte:series:arte-ser-1"
            ]
        );

        // One failing source is omitted while the other two still succeed.
        mock.set_fail_ard(true);
        let partial = page(&bases, Page::Home).await.unwrap();
        assert!(!partial.is_empty());
        assert!(
            !partial
                .iter()
                .flat_map(|r| &r.shows)
                .any(|s| s.key.starts_with("ard:"))
        );

        // All sources failing returns an error.
        mock.set_fail_arte(true);
        mock.set_fail_zdf(true);
        assert!(matches!(
            page(&bases, Page::Home).await,
            Err(CatError::Http(503))
        ));
    }

    #[tokio::test]
    async fn each_source_loads_ordered_series_and_selects_best_video() {
        let mock = MockCatalogue::start().await;
        let bases = mock_bases(&mock);

        // ARD series: seasons delivered out of order + AD variant widget; episodes out of order with (S01/E0x).
        let ard_s = series(&bases, "ard:series:ard-ser-1").await.unwrap();
        assert_eq!(ard_s.show.title, "Nordkrimi");
        assert_eq!(ard_s.show.channel, "WDR");
        assert_eq!(
            ard_s
                .seasons
                .iter()
                .map(|s| s.title.as_str())
                .collect::<Vec<_>>(),
            ["Staffel 1", "Staffel 2"]
        );
        assert_eq!(
            ard_s.seasons[0]
                .episodes
                .iter()
                .map(|e| (e.episode, e.title.as_str()))
                .collect::<Vec<_>>(),
            [(Some(1), "Am Hafen"), (Some(2), "Im Nebel")]
        );

        // ARTE series: subcollections out of order, numbered episodes take subtitle as own title.
        let arte_s = series(&bases, "arte:series:arte-ser-1").await.unwrap();
        assert_eq!(arte_s.show.title, "Rue du Nord");
        assert_eq!(
            arte_s
                .seasons
                .iter()
                .map(|s| s.title.as_str())
                .collect::<Vec<_>>(),
            ["Staffel 1", "Staffel 2"]
        );
        assert_eq!(
            arte_s.seasons[0]
                .episodes
                .iter()
                .map(|e| (e.episode, e.title.as_str()))
                .collect::<Vec<_>>(),
            [(Some(1), "Ankunft"), (Some(2), "Spuren")]
        );

        // ZDF series: newest season first on the wire, episodes in DESC order -> both returned ascending.
        let zdf_s = series(&bases, "zdf:series:zdf-ser-1").await.unwrap();
        assert_eq!(zdf_s.show.title, "Hafenwache");
        assert_eq!(
            zdf_s
                .seasons
                .iter()
                .map(|s| s.title.as_str())
                .collect::<Vec<_>>(),
            ["Staffel 1", "Staffel 2"]
        );
        assert_eq!(
            zdf_s.seasons[0]
                .episodes
                .iter()
                .map(|e| e.episode)
                .collect::<Vec<_>>(),
            [Some(1), Some(2)]
        );

        // ARD video: picks German 1080p MP4 (skips 2160p, AD, sign-language, OV), reads WebVTT & available_until.
        let ard_v = video(&bases, "ard:video:ard-vid-1").await.unwrap();
        assert_eq!(ard_v.url, "https://cdn.example.invalid/ard/vid1_1080.mp4");
        assert_eq!(
            ard_v.subtitles,
            "https://cdn.example.invalid/ard/vid1_de.vtt"
        );
        assert_eq!(
            ard_v.show.available_until,
            parse_iso("2027-06-15T21:59:59Z")
        );
        // Falls back to German HLS when only HLS + AD MP4 exist.
        let ard_hls = video(&bases, "ard:video:ard-vid-hls").await.unwrap();
        assert_eq!(ard_hls.url, "https://cdn.example.invalid/ard/hls_only.m3u8");

        // ARTE video: skips German AD slot 1 and French slot 2, picks German non-AD slot 4.
        let arte_v = video(&bases, "arte:video:arte-vid-1").await.unwrap();
        assert_eq!(arte_v.url, "https://cdn.example.invalid/arte/vid1_de.m3u8");
        assert_eq!(
            arte_v.show.available_until,
            parse_iso("2027-07-01T22:00:00Z")
        );

        // ZDF video: skips restricted MP4, AD and 2160p, picks German 1080p progressive MP4 + WebVTT + expiry.
        let zdf_v = video(&bases, "zdf:video:zdf-vid-1").await.unwrap();
        assert_eq!(zdf_v.url, "https://cdn.example.invalid/zdf/vid1_1080.mp4");
        assert_eq!(
            zdf_v.subtitles,
            "https://cdn.example.invalid/zdf/vid1_de.vtt"
        );
        assert_eq!(
            zdf_v.show.available_until,
            parse_iso("2027-08-10T23:59:59+02:00")
        );
    }

    /// Numbered episodes by number; unnumbered ones (magazines), which every source lists newest first, oldest first.
    #[test]
    fn a_seasons_last_episode_is_its_newest() {
        let season = |numbers: [Option<u32>; 3]| Season {
            title: "2027".into(),
            episodes: numbers
                .into_iter()
                .zip(["c", "b", "a"])
                .map(|(episode, title)| Show {
                    title: title.into(),
                    episode,
                    ..Show::default()
                })
                .collect(),
        };
        let mut seasons = [season([None; 3]), season([Some(3), Some(2), Some(1)])];
        sort_seasons(&mut seasons);
        for s in &seasons {
            let titles: Vec<&str> = s.episodes.iter().map(|e| e.title.as_str()).collect();
            assert_eq!(titles, ["a", "b", "c"]);
        }
    }

    #[tokio::test]
    async fn zdf_renews_rejected_token_once() {
        let mock = MockCatalogue::start().await;
        let bases = mock_bases(&mock);

        // First call scrapes ZDF's home page once.
        let _ = video(&bases, "zdf:video:zdf-vid-1").await.unwrap();
        assert_eq!(mock.zdf_site_hits(), 1);
        // Second call reuses the cached session.
        let _ = video(&bases, "zdf:video:zdf-vid-1").await.unwrap();
        assert_eq!(mock.zdf_site_hits(), 1);

        // Expire the active token on the mock: the 401 triggers one re-scrape and succeeds.
        mock.expire_zdf_token();
        let v = video(&bases, "zdf:video:zdf-vid-1").await.unwrap();
        assert_eq!(v.url, "https://cdn.example.invalid/zdf/vid1_1080.mp4");
        assert_eq!(mock.zdf_site_hits(), 2);

        // If the renewed token is also rejected, ZDF stops after a single retry instead of looping.
        mock.set_zdf_reject_all(true);
        let err = video(&bases, "zdf:video:zdf-vid-1").await.unwrap_err();
        assert!(matches!(err, CatError::Http(401)));
        assert_eq!(mock.zdf_site_hits(), 3);
    }

    #[tokio::test]
    async fn search_ranks_by_relevance_with_series_before_videos() {
        let mock = MockCatalogue::start().await;
        let bases = mock_bases(&mock);

        // Blank query returns empty without calling the network.
        assert!(search(&bases, "   ").await.unwrap().is_empty());
        assert!(mock.requests().is_empty());

        let hits = search(&bases, "lowenzahne").await.unwrap();
        let keys: Vec<&str> = hits.iter().map(|s| s.key.as_str()).collect();
        assert_eq!(
            keys,
            [
                // Exact title match: series before video ("Löwenzähne" folds to "lowenzahne").
                "ard:series:s-exact",
                "arte:video:v-exact",
                // Subtitle exact match beats prefix title match (rank 1 vs rank 2).
                "zdf:video:v-sub-exact",
                // Prefix title match.
                "ard:video:v-prefix",
                // Substring match last.
                "arte:video:v-substr",
            ]
        );
        // ZDF drops items owned by ARD/ARTE so other sources own them.
        assert!(!keys.contains(&"zdf:video:v-ard-copy"));
    }

    #[tokio::test]
    async fn bad_keys_and_path_traversal_ids_are_rejected_or_encoded() {
        let mock = MockCatalogue::start().await;
        let bases = mock_bases(&mock);

        for bad in [
            "",
            "ard",
            "ard:video",
            "ard:video:",
            "foo:video:123",
            "ard:live:123",
            "ard:series:ard-ser-1", // wrong kind for video()
            "ard:video:a/b",
            "arte:video:../secret",
            "zdf:video:..",
            "ard:video:a\\b",
        ] {
            assert!(
                matches!(video(&bases, bad).await, Err(CatError::BadKey)),
                "video({bad:?})"
            );
        }
        assert!(matches!(
            series(&bases, "ard:video:ard-vid-1").await,
            Err(CatError::BadKey)
        ));
        assert!(matches!(
            series(&bases, "arte:series:../other").await,
            Err(CatError::BadKey)
        ));
        // None of the rejected keys ever touched the network.
        assert!(mock.requests().is_empty());

        // Special characters like '?' and '#' are percent-encoded inside the single path segment.
        let err = video(&bases, "ard:video:id?evil=1#frag").await.unwrap_err();
        assert!(matches!(err, CatError::Http(404)));
        assert!(
            mock.requests()
                .iter()
                .any(|p| p == "/ard/page-gateway/pages/ard/item/id%3Fevil%3D1%23frag"),
            "unexpected paths: {:?}",
            mock.requests()
        );
    }

    #[tokio::test]
    #[ignore]
    async fn live_catalogue() {
        let bases = Bases::default();
        let rows = page(&bases, Page::Home).await.expect("live Home page");
        assert!(!rows.is_empty(), "Home returned no rows");

        for src in [Source::Ard, Source::Arte, Source::Zdf] {
            let from_src: Vec<&Show> = rows
                .iter()
                .flat_map(|r| r.shows.iter())
                .filter(|s| s.key.starts_with(src.as_str()))
                .collect();
            assert!(!from_src.is_empty(), "{src:?} returned no shows on Home");

            let ser = from_src
                .iter()
                .find(|s| s.series)
                .unwrap_or_else(|| panic!("{src:?} returned no series on Home"));
            let sp = series(&bases, &ser.key)
                .await
                .unwrap_or_else(|e| panic!("{src:?} series {}: {e}", ser.key));
            assert!(
                !ser.key.ends_with(&sp.show.title),
                "{src:?} series {} has no title",
                ser.key
            );
            assert!(
                !sp.seasons.is_empty(),
                "{src:?} series {} had no seasons",
                ser.key
            );

            let vid_key = from_src
                .iter()
                .find(|s| !s.series)
                .map(|s| s.key.as_str())
                .or_else(|| {
                    sp.seasons
                        .iter()
                        .flat_map(|s| s.episodes.iter())
                        .next()
                        .map(|e| e.key.as_str())
                })
                .unwrap_or_else(|| panic!("{src:?} had no video on Home or in first series"));
            let v = video(&bases, vid_key)
                .await
                .unwrap_or_else(|e| panic!("{src:?} video {vid_key}: {e}"));
            assert!(
                v.url.starts_with("https://"),
                "{src:?} video {vid_key} had no https url"
            );
        }
    }
}
