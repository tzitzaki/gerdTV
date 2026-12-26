//! ZDF Mediathek catalogue client (after Zapp Next, github.com/YONN2222/zapp-next-ios, GPL-3.0).
//!
//! Scrapes the anonymous visitor tokens from `zdf_site` (`www.zdf.de`), caches them in memory per base URL (never
//! logged), sends them exclusively to `zdf_api` (`api.zdf.de`, redirects disabled) for GraphQL queries and PTMD
//! stream lookups, and renews once on HTTP 401/403 or expiry.

use super::{
    Bases, CatError, MAX_RESPONSE_BYTES, MAX_SHOWS_PER_ROW, Page, Season, SeriesPage, Show, Source,
    SourceRow, Video, choose_rows, http_client, is_safe_id, is_variant_title, make_key, now_utc,
    parse_iso, safe_url, season_number_from_title, text,
};
use serde_json::{Value, json};
use std::collections::HashMap;
use tokio::sync::Mutex;
use tokio::task::JoinSet;

/// Cap on extra season fetches per series so daily shows with dozens of year-buckets stay bounded.
const MAX_EXTRA_SEASONS: usize = 20;

/// Process-wide in-memory session cache keyed by `zdf_site` base URL so tests with distinct mocks stay isolated.
static SESSIONS: Mutex<Option<HashMap<String, ZdfSession>>> = Mutex::const_new(None);

#[derive(Clone)]
struct ZdfSession {
    api_token: String,
    video_token: String,
    expires_at: i64,
    app_id: String,
    web_app_id: String,
    player_id: String,
    home_canonical: String,
}

// Redact tokens even in debug formatting so they can never slip into logs or panics.
impl std::fmt::Debug for ZdfSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ZdfSession")
            .field("api_token", &"<redacted>")
            .field("video_token", &"<redacted>")
            .field("expires_at", &self.expires_at)
            .field("app_id", &self.app_id)
            .field("web_app_id", &self.web_app_id)
            .field("player_id", &self.player_id)
            .field("home_canonical", &self.home_canonical)
            .finish()
    }
}

// ---------------------------------------------------------------------------
// GraphQL queries (matching ZdfQueries.swift verbatim; ZDF rejects unused fragments)
// ---------------------------------------------------------------------------

const VIDEO_FRAGMENTS: &str = "\
fragment Img on ImagePropertyConnection { layouts { dim384X216 dim768X432 dim1280X720 dim1920X1080 } }
fragment Vid on Video {
  canonical title editorialDate contentType currentMediaType
  teaser { title description imageWithoutLogo { ...Img } }
  episodeInfo { episodeNumber }
  smartCollection { title }
  contentOwner { title }
  availability { fskBlocked vod { visibleTo fsk } }
  currentMedia { nodes {
    ptmdTemplate
    ... on VodMedia { vodMediaType duration geoLocation }
    ... on LiveMedia { tvService }
  } }
}";

const TEASER_FRAGMENTS_TAIL: &str = "\
fragment Teaser on TeaserDocument {
  __typename
  ... on Video { ...Vid }
  ... on ISmartCollection {
    canonical title teaser { title description imageWithoutLogo { ...Img } } contentOwner { title }
  }
  ... on ISeriesSmartCollection { countSeasons }
  ... on MovieSmartCollection { video { ...Vid } }
}";

fn query_home() -> String {
    format!(
        "\
query Home($canonical: String!, $rows: Int, $teasers: Int) {{
  curatedCollectionByCanonical(canonical: $canonical) {{
    modules(first: $rows) {{ nodes {{
      __typename
      ... on StaticHorizontalCluster {{ id title items(first: $teasers) {{ nodes {{ ...Teaser }} }} }}
    }} }}
  }}
}}

{VIDEO_FRAGMENTS}
{TEASER_FRAGMENTS_TAIL}"
    )
}

fn query_category() -> String {
    format!(
        "\
query Category($collectionId: String!, $input: MetaCollectionContentInput!) {{
  metaCollectionContent(collectionId: $collectionId, input: $input) {{
    tabs {{ id label }}
    pageInfo {{ hasNextPage endCursor }}
    smartCollections {{ ...Teaser }}
  }}
}}

{VIDEO_FRAGMENTS}
{TEASER_FRAGMENTS_TAIL}"
    )
}

fn query_series() -> String {
    format!(
        "\
query Series($canonical: String!, $seasonIndex: Int = 0, $first: Int = 24, $after: Cursor) {{
  smartCollectionByCanonical(canonical: $canonical) {{
    teaser {{ description }}
    ... on ISeriesSmartCollection {{
      seasonList: seasons {{ nodes {{ number title }} }}
      seasons(first: 1, offset: $seasonIndex) {{ nodes {{
        episodes(first: $first, after: $after, sortBy: [{{field: EDITORIAL_DATE, direction: DESC}}]) {{
          pageInfo {{ hasNextPage endCursor }}
          nodes {{ ...Vid }}
        }}
      }} }}
    }}
  }}
}}

{VIDEO_FRAGMENTS}"
    )
}

fn query_video() -> String {
    format!(
        "\
query Video($canonical: String!) {{
  videoByCanonical(canonical: $canonical) {{ ...Vid sharingUrl }}
}}

{VIDEO_FRAGMENTS}"
    )
}

fn query_search() -> String {
    format!(
        "\
query Search($query: String!, $first: Int) {{
  searchDocuments(query: $query, first: $first) {{
    results {{ item {{ ...Teaser }} }}
  }}
}}

{VIDEO_FRAGMENTS}
{TEASER_FRAGMENTS_TAIL}"
    )
}

// ---------------------------------------------------------------------------
// Public source entry points
// ---------------------------------------------------------------------------

pub(crate) async fn page(
    site_client: &reqwest::Client,
    b: &Bases,
    page: Page,
) -> Result<Vec<SourceRow>, CatError> {
    let api_client = http_client(false);
    match page {
        Page::Home => {
            let session = current_session(site_client, b).await?;
            load_home(site_client, &api_client, b, &session.home_canonical, page).await
        }
        Page::Series => load_category(site_client, &api_client, b, "pub-form-10010", page).await,
        Page::Films => load_category(site_client, &api_client, b, "pub-form-10004", page).await,
        Page::Documentaries => {
            load_category(site_client, &api_client, b, "pub-form-10003", page).await
        }
        Page::Kids => {
            load_home(
                site_client,
                &api_client,
                b,
                "curated-collection-zdftivi-startseite-100",
                page,
            )
            .await
        }
    }
}

pub(crate) async fn series(
    site_client: &reqwest::Client,
    b: &Bases,
    id: &str,
) -> Result<SeriesPage, CatError> {
    let api_client = http_client(false);
    let q = query_series();
    let first = gql(
        site_client,
        &api_client,
        b,
        &q,
        |_| json!({ "canonical": id, "seasonIndex": 0, "first": 100 }),
    )
    .await?;

    let season_list = first["seasonList"]["nodes"]
        .as_array()
        .filter(|s| !s.is_empty())
        .ok_or(CatError::Parse("ZDF series has no seasons"))?;

    let mut meta: Vec<(usize, Option<u32>, String)> = season_list
        .iter()
        .enumerate()
        .map(|(i, s)| {
            let num = s["number"].as_u64().map(|n| n as u32);
            let t = text(&s["title"]);
            let title = if !t.is_empty() {
                t
            } else {
                format!("Staffel {}", num.unwrap_or((i + 1) as u32))
            };
            let resolved = num.or_else(|| season_number_from_title(&title));
            (i, resolved, title)
        })
        .collect();

    // Load the remaining seasons concurrently (season 0 already arrived in `first`).
    let mut episodes_by_idx: HashMap<usize, Vec<Show>> = HashMap::new();
    let first_eps = extract_season_episodes(b, &first, meta[0].1);
    let sample_ep = first_eps.first().cloned();
    episodes_by_idx.insert(0, first_eps);

    let mut set = JoinSet::new();
    for &(idx, snum, _) in meta.iter().skip(1).take(MAX_EXTRA_SEASONS) {
        let sc = site_client.clone();
        let ac = api_client.clone();
        let bases = b.clone();
        let q = q.clone();
        let cid = id.to_string();
        set.spawn(async move {
            let res = gql(
                &sc,
                &ac,
                &bases,
                &q,
                |_| json!({ "canonical": cid, "seasonIndex": idx, "first": 100 }),
            )
            .await
            .map(|v| extract_season_episodes(&bases, &v, snum));
            (idx, res)
        });
    }
    while let Some(joined) = set.join_next().await {
        if let Ok((idx, res)) = joined {
            match res {
                Ok(eps) => {
                    episodes_by_idx.insert(idx, eps);
                }
                Err(e) => tracing::warn!("catalogue: zdf season {idx} failed: {e}"),
            }
        }
    }

    // ZDF returns newest seasons first; reversing restores chronological order even for unnumbered seasons.
    meta.reverse();
    let mut seasons = Vec::new();
    for (idx, _, title) in meta {
        if let Some(episodes) = episodes_by_idx.remove(&idx)
            && !episodes.is_empty()
        {
            seasons.push(Season { title, episodes });
        }
    }

    let first_ep_ref = sample_ep
        .as_ref()
        .or_else(|| seasons.first().and_then(|s| s.episodes.first()));
    let show = Show {
        key: make_key(Source::Zdf, true, id),
        series: true,
        title: first_ep_ref
            .map(|e| e.subtitle.clone())
            .filter(|t| !t.is_empty())
            .unwrap_or_else(|| id.to_string()),
        subtitle: String::new(),
        description: text(&first["teaser"]["description"]),
        channel: first_ep_ref
            .map(|e| e.channel.clone())
            .filter(|c| !c.is_empty())
            .unwrap_or_else(|| "ZDF".to_string()),
        image: first_ep_ref.map(|e| e.image.clone()).unwrap_or_default(),
        poster: String::new(),
        duration: 0,
        available_until: None,
        ..Show::default()
    };

    Ok(SeriesPage { show, seasons })
}

pub(crate) async fn video(
    site_client: &reqwest::Client,
    b: &Bases,
    id: &str,
) -> Result<Video, CatError> {
    let api_client = http_client(false);
    let q = query_video();
    let v = gql(
        site_client,
        &api_client,
        b,
        &q,
        |_| json!({ "canonical": id }),
    )
    .await?;

    if v["availability"]["fskBlocked"].as_bool() == Some(true) {
        return Err(CatError::NoStream);
    }
    let media = main_media(&v).ok_or(CatError::NoStream)?;
    let ptmd_template = media["ptmdTemplate"].as_str().ok_or(CatError::NoStream)?;

    let ptmd = fetch_ptmd(site_client, &api_client, b, ptmd_template).await?;
    let stream_url = select_stream(b, &ptmd).ok_or(CatError::NoStream)?;
    let subtitles = select_subtitle(b, &ptmd);

    let title = v["teaser"]["title"]
        .as_str()
        .or_else(|| v["title"].as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(CatError::Parse("missing ZDF video title"))?
        .to_string();
    let series_title = text(&v["smartCollection"]["title"]);
    let subtitle = if series_title == title {
        String::new()
    } else {
        series_title
    };
    let channel = media["tvService"]
        .as_str()
        .or_else(|| v["contentOwner"]["title"].as_str())
        .map(map_channel)
        .filter(|c| !c.is_empty())
        .unwrap_or_else(|| "ZDF".to_string());
    let duration = media["duration"]
        .as_u64()
        .or_else(|| {
            ptmd["attributes"]["duration"]["value"]
                .as_u64()
                .map(|ms| ms / 1000)
        })
        .unwrap_or(0) as u32;
    let series_key = v["smartCollection"]["canonical"]
        .as_str()
        .filter(|c| is_safe_id(c))
        .map(|c| make_key(Source::Zdf, true, c))
        .unwrap_or_default();

    Ok(Video {
        show: Show {
            key: make_key(Source::Zdf, false, id),
            series: false,
            title,
            subtitle,
            description: text(&v["teaser"]["description"]),
            channel,
            image: landscape_image(b, &v["teaser"]),
            poster: String::new(),
            duration,
            available_until: v["availability"]["vod"]["visibleTo"]
                .as_str()
                .and_then(parse_iso),
            ..Show::default()
        },
        url: stream_url,
        subtitles,
        series_key,
    })
}

pub(crate) async fn search(
    site_client: &reqwest::Client,
    b: &Bases,
    query: &str,
) -> Result<Vec<Show>, CatError> {
    let api_client = http_client(false);
    let q = query_search();
    let res = gql(
        site_client,
        &api_client,
        b,
        &q,
        |_| json!({ "query": query, "first": MAX_SHOWS_PER_ROW }),
    )
    .await?;

    Ok(res["results"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|r| r.get("item"))
        .filter(|teaser| {
            // ARD and ARTE deliver their own catalogues directly (matching `ZdfSource.search`).
            let owner = teaser["contentOwner"]["title"]
                .as_str()
                .unwrap_or_default()
                .to_uppercase();
            !owner.starts_with("ARD") && !owner.starts_with("ARTE")
        })
        .filter_map(|t| map_teaser(b, t))
        .collect())
}

// ---------------------------------------------------------------------------
// Home & category pages
// ---------------------------------------------------------------------------

async fn load_home(
    site_client: &reqwest::Client,
    api_client: &reqwest::Client,
    b: &Bases,
    canonical: &str,
    page: Page,
) -> Result<Vec<SourceRow>, CatError> {
    let q = query_home();
    // ZDF refuses more than 26 teasers per module.
    let home = gql(
        site_client,
        api_client,
        b,
        &q,
        |_| json!({ "canonical": canonical, "rows": 30, "teasers": 26 }),
    )
    .await?;

    let rows: Vec<SourceRow> = home["modules"]["nodes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| {
            if m["__typename"].as_str() != Some("StaticHorizontalCluster") {
                return None;
            }
            let id = text(&m["id"]);
            let title = text(&m["title"]);
            if id.is_empty() || title.is_empty() {
                return None;
            }
            let mut shows: Vec<Show> = m["items"]["nodes"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|t| map_teaser(b, t))
                .collect();
            shows.truncate(MAX_SHOWS_PER_ROW);
            (!shows.is_empty()).then_some(SourceRow { id, title, shows })
        })
        .collect();
    Ok(choose_rows(
        rows,
        page,
        |r| r.title.as_str(),
        |r| r.id.as_str(),
    ))
}

async fn load_category(
    site_client: &reqwest::Client,
    api_client: &reqwest::Client,
    b: &Bases,
    collection_id: &str,
    page: Page,
) -> Result<Vec<SourceRow>, CatError> {
    let q = query_category();
    let overview = gql(site_client, api_client, b, &q, |s| {
        json!({
            "collectionId": collection_id,
            "input": {
                "appId": s.web_app_id,
                "pagination": { "first": MAX_SHOWS_PER_ROW },
                "user": { "abGroup": "gruppe-a", "userSegment": "segment_0" }
            }
        })
    })
    .await?;

    let tabs: Vec<(String, String)> = overview["tabs"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|t| {
            let id = text(&t["id"]);
            let label = text(&t["label"]);
            (!id.is_empty() && !label.is_empty()).then_some((id, label))
        })
        .collect();
    let chosen = choose_rows(tabs, page, |t| t.1.as_str(), |t| t.0.as_str());
    if chosen.is_empty() {
        return Ok(Vec::new());
    }

    let mut set = JoinSet::new();
    for (idx, (tab_id, label)) in chosen.into_iter().enumerate() {
        let sc = site_client.clone();
        let ac = api_client.clone();
        let bases = b.clone();
        let q = q.clone();
        let cid = collection_id.to_string();
        set.spawn(async move {
            let res = gql(&sc, &ac, &bases, &q, |s| {
                json!({
                    "collectionId": cid,
                    "input": {
                        "appId": s.web_app_id,
                        "tabId": tab_id,
                        "pagination": { "first": MAX_SHOWS_PER_ROW },
                        "user": { "abGroup": "gruppe-a", "userSegment": "segment_0" }
                    }
                })
            })
            .await
            .map(|cat| {
                let mut shows: Vec<Show> = cat["smartCollections"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|t| map_teaser(&bases, t))
                    .collect();
                shows.truncate(MAX_SHOWS_PER_ROW);
                SourceRow {
                    id: tab_id,
                    title: label,
                    shows,
                }
            });
            (idx, res)
        });
    }

    let mut loaded = Vec::new();
    let mut first_err = None;
    while let Some(joined) = set.join_next().await {
        if let Ok((idx, res)) = joined {
            match res {
                Ok(row) if !row.shows.is_empty() => loaded.push((idx, row)),
                Ok(_) => {}
                Err(e) => {
                    tracing::warn!("catalogue: zdf tab {idx} failed: {e}");
                    if first_err.is_none() {
                        first_err = Some(e);
                    }
                }
            }
        }
    }
    if loaded.is_empty()
        && let Some(e) = first_err
    {
        return Err(e);
    }
    loaded.sort_by_key(|(idx, _)| *idx);
    Ok(loaded.into_iter().map(|(_, r)| r).collect())
}

// ---------------------------------------------------------------------------
// Authenticated API calls & session scraping
// ---------------------------------------------------------------------------

async fn gql(
    site_client: &reqwest::Client,
    api_client: &reqwest::Client,
    b: &Bases,
    query: &str,
    variables: impl Fn(&ZdfSession) -> Value,
) -> Result<Value, CatError> {
    let url = format!("{}/graphql", b.zdf_api.trim_end_matches('/'));
    let data = with_session(site_client, b, |session| {
        let body = json!({ "query": query, "variables": variables(&session) }).to_string();
        let req = api_client
            .post(&url)
            .header("api-auth", format!("Bearer {}", session.api_token))
            .header("zdf-app-id", &session.app_id)
            .header("content-type", "application/json")
            .header("cache-control", "no-cache")
            .body(body);
        send_json(req)
    })
    .await?;

    if let Some(errs) = data["errors"].as_array()
        && !errs.is_empty()
    {
        let msgs: Vec<&str> = errs.iter().filter_map(|e| e["message"].as_str()).collect();
        if !msgs.is_empty() {
            tracing::warn!("catalogue: zdf graphql errors: {}", msgs.join("; "));
        }
    }

    data["data"]
        .as_object()
        .and_then(|obj| obj.values().find(|v| !v.is_null()))
        .cloned()
        .ok_or(CatError::Parse("ZDF GraphQL returned no data"))
}

async fn fetch_ptmd(
    site_client: &reqwest::Client,
    api_client: &reqwest::Client,
    b: &Bases,
    ptmd_template: &str,
) -> Result<Value, CatError> {
    // Only relative paths under `zdf_api` are allowed so the video token can never be sent to another host.
    if !ptmd_template.starts_with('/')
        || ptmd_template.starts_with("//")
        || ptmd_template.contains("..")
        || ptmd_template
            .bytes()
            .any(|c| c.is_ascii_control() || c.is_ascii_whitespace())
    {
        return Err(CatError::Parse("unexpected ZDF ptmdTemplate"));
    }
    let api_base = b.zdf_api.trim_end_matches('/');
    with_session(site_client, b, |session| {
        let path = ptmd_template.replace("{playerId}", &session.player_id);
        let url = format!("{api_base}{path}");
        let req = api_client
            .get(url)
            .header("api-auth", format!("Bearer {}", session.video_token))
            .header("cache-control", "no-cache");
        send_json(req)
    })
    .await
}

/// Runs an authenticated ZDF API request, renewing the cached session at most once on HTTP 401/403.
async fn with_session<F, Fut>(
    site_client: &reqwest::Client,
    b: &Bases,
    call: F,
) -> Result<Value, CatError>
where
    F: Fn(ZdfSession) -> Fut,
    Fut: std::future::Future<Output = Result<Value, CatError>>,
{
    let session = current_session(site_client, b).await?;
    match call(session.clone()).await {
        Err(CatError::Http(401 | 403)) => {
            discard_session(b, &session).await;
            let fresh = current_session(site_client, b).await?;
            call(fresh).await
        }
        other => other,
    }
}

async fn send_json(req: reqwest::RequestBuilder) -> Result<Value, CatError> {
    let net = |e: reqwest::Error| CatError::Network(crate::net::error_text(e));
    let res = req.send().await.map_err(net)?;
    if !res.status().is_success() {
        return Err(CatError::Http(res.status().as_u16()));
    }
    let body = res.bytes().await.map_err(net)?;
    if body.len() > MAX_RESPONSE_BYTES {
        return Err(CatError::Parse("ZDF response too large"));
    }
    serde_json::from_slice(&body).map_err(|_| CatError::Parse("invalid ZDF JSON"))
}

async fn current_session(site_client: &reqwest::Client, b: &Bases) -> Result<ZdfSession, CatError> {
    let key = b.zdf_site.trim_end_matches('/').to_string();
    // Hold the mutex across a miss so concurrent requests for the same base scrape the home page only once.
    let mut guard = SESSIONS.lock().await;
    let map = guard.get_or_insert_with(HashMap::new);
    if let Some(s) = map.get(&key)
        && s.expires_at > now_utc()
    {
        return Ok(s.clone());
    }
    let net = |e: reqwest::Error| CatError::Network(crate::net::error_text(e));
    let url = format!("{key}/");
    let res = site_client
        .get(&url)
        .header("cache-control", "no-cache")
        .send()
        .await
        .map_err(net)?;
    if !res.status().is_success() {
        return Err(CatError::Http(res.status().as_u16()));
    }
    let bytes = res.bytes().await.map_err(net)?;
    if bytes.len() > MAX_RESPONSE_BYTES {
        return Err(CatError::Parse("ZDF home page too large"));
    }
    let html = String::from_utf8_lossy(&bytes);
    let session = parse_session(&html)?;
    map.insert(key, session.clone());
    Ok(session)
}

async fn discard_session(b: &Bases, rejected: &ZdfSession) {
    let key = b.zdf_site.trim_end_matches('/');
    let mut guard = SESSIONS.lock().await;
    if let Some(map) = guard.as_mut()
        && let Some(cur) = map.get(key)
        && cur.api_token == rejected.api_token
        && cur.video_token == rejected.video_token
    {
        map.remove(key);
    }
}

/// Scrapes `appToken`, `videoToken`, `contentAggregator.appId`, `zdf-web-*` appId, `ptmdPlayerId` and optional
/// `collection.canonical` from ZDF's home HTML (where script strings escape quotes as `\"`).
fn parse_session(html: &str) -> Result<ZdfSession, CatError> {
    let text = html.replace("\\\"", "\"");
    let (api_token, api_exp) = find_token(&text, "appToken")?;
    let (video_token, video_exp) = find_token(&text, "videoToken")?;
    let app_id = find_value(&text, "\"contentAggregator\":{\"appId\":\"")
        .ok_or(CatError::Parse("ZDF home page has no appId"))?;
    let web_app_id =
        find_web_app_id(&text).ok_or(CatError::Parse("ZDF home page has no web appId"))?;
    let player_id = find_value(&text, "\"ptmdPlayerId\":\"")
        .ok_or(CatError::Parse("ZDF home page has no playerId"))?;
    let home_canonical =
        find_value(&text, "\"collection\":{\"canonical\":\"").unwrap_or_else(|| {
            tracing::warn!("catalogue: ZDF home page names no start collection, using default");
            "mt2025-startseite-100".to_string()
        });
    Ok(ZdfSession {
        api_token,
        video_token,
        expires_at: api_exp.min(video_exp),
        app_id,
        web_app_id,
        player_id,
        home_canonical,
    })
}

fn is_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'~' | b'+' | b'/' | b'=' | b'-')
}

fn find_value(text: &str, prefix: &str) -> Option<String> {
    let mut rest = text;
    while let Some(pos) = rest.find(prefix) {
        let after = &rest[pos + prefix.len()..];
        let n = after.bytes().take_while(|&b| is_token_byte(b)).count();
        if n > 0 && after.as_bytes().get(n) == Some(&b'"') {
            return Some(after[..n].to_string());
        }
        rest = after;
    }
    None
}

fn find_web_app_id(text: &str) -> Option<String> {
    const PREFIX: &str = "\"appId\":\"zdf-web-";
    let mut rest = text;
    while let Some(pos) = rest.find(PREFIX) {
        let after = &rest[pos + PREFIX.len()..];
        let n = after
            .bytes()
            .take_while(|b| b.is_ascii_alphanumeric() || *b == b'-')
            .count();
        if n > 0 && after.as_bytes().get(n) == Some(&b'"') {
            return Some(format!("zdf-web-{}", &after[..n]));
        }
        rest = after;
    }
    None
}

fn find_token(text: &str, name: &str) -> Result<(String, i64), CatError> {
    let prefix = format!("\"{name}\":{{\"apiToken\":\"");
    let mut rest = text;
    while let Some(pos) = rest.find(&prefix) {
        let after = &rest[pos + prefix.len()..];
        let tok_len = after.bytes().take_while(|&b| is_token_byte(b)).count();
        if tok_len > 0
            && let Some(exp_rest) = after[tok_len..].strip_prefix("\",\"expiresAt\":\"")
            && let Some(quote) = exp_rest.find('"')
        {
            let exp = parse_iso(&exp_rest[..quote])
                .ok_or(CatError::Parse("ZDF home page has unreadable token expiry"))?;
            return Ok((after[..tok_len].to_string(), exp));
        }
        rest = after;
    }
    Err(CatError::Parse("ZDF home page missing token"))
}

// ---------------------------------------------------------------------------
// Mapping & stream selection
// ---------------------------------------------------------------------------

fn map_teaser(b: &Bases, teaser: &Value) -> Option<Show> {
    let kind = teaser["__typename"].as_str().unwrap_or_default();
    if kind == "Video" {
        return map_video_teaser(b, teaser);
    }
    if kind == "MovieSmartCollection" {
        let played = map_video_teaser(b, &teaser["video"])?;
        let mut film = map_collection_teaser(b, teaser, false, Some(&played.key))?;
        film.duration = played.duration;
        film.available_until = played.available_until;
        return Some(film);
    }
    if kind.ends_with("SmartCollection") {
        return map_collection_teaser(b, teaser, true, None);
    }
    None
}

fn map_video_teaser(b: &Bases, video: &Value) -> Option<Show> {
    if video["contentType"].as_str() == Some("TRAILER")
        || is_variant_title(video["title"].as_str().unwrap_or_default())
    {
        return None;
    }
    // Live items are left out per spec.
    if video["currentMediaType"]
        .as_str()
        .is_some_and(|t| t.contains("LIVE"))
    {
        return None;
    }
    let id = video["canonical"].as_str()?;
    let title = video["teaser"]["title"]
        .as_str()
        .or_else(|| video["title"].as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())?;
    if !is_safe_id(id) {
        return None;
    }
    let media = main_media(video);
    let series_title = text(&video["smartCollection"]["title"]);
    let subtitle = if series_title == title {
        String::new()
    } else {
        series_title
    };
    Some(Show {
        key: make_key(Source::Zdf, false, id),
        series: false,
        title: title.to_string(),
        subtitle,
        description: text(&video["teaser"]["description"]),
        channel: video["contentOwner"]["title"]
            .as_str()
            .map(map_channel)
            .unwrap_or_default(),
        image: landscape_image(b, &video["teaser"]),
        poster: String::new(),
        duration: media.and_then(|m| m["duration"].as_u64()).unwrap_or(0) as u32,
        available_until: video["availability"]["vod"]["visibleTo"]
            .as_str()
            .and_then(parse_iso),
        ..Show::default()
    })
}

fn map_collection_teaser(
    b: &Bases,
    teaser: &Value,
    series: bool,
    override_key: Option<&str>,
) -> Option<Show> {
    let key = match override_key {
        Some(k) => k.to_string(),
        None => {
            let id = teaser["canonical"].as_str()?;
            if !is_safe_id(id) {
                return None;
            }
            make_key(Source::Zdf, series, id)
        }
    };
    let title = teaser["teaser"]["title"]
        .as_str()
        .or_else(|| teaser["title"].as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())?;
    Some(Show {
        key,
        series,
        title: title.to_string(),
        subtitle: String::new(),
        description: text(&teaser["teaser"]["description"]),
        channel: teaser["contentOwner"]["title"]
            .as_str()
            .map(map_channel)
            .unwrap_or_default(),
        image: landscape_image(b, &teaser["teaser"]),
        poster: String::new(),
        duration: 0,
        available_until: None,
        ..Show::default()
    })
}

fn extract_season_episodes(b: &Bases, series: &Value, season_num: Option<u32>) -> Vec<Show> {
    series["seasons"]["nodes"]
        .as_array()
        .and_then(|n| n.first())
        .and_then(|s| s["episodes"]["nodes"].as_array())
        .into_iter()
        .flatten()
        .filter_map(|v| {
            let mut show = map_video_teaser(b, v)?;
            show.season = season_num;
            show.episode = v["episodeInfo"]["episodeNumber"].as_u64().map(|n| n as u32);
            Some(show)
        })
        .collect()
}

fn main_media(video: &Value) -> Option<&Value> {
    let nodes = video["currentMedia"]["nodes"].as_array()?;
    nodes
        .iter()
        .find(|m| m["vodMediaType"].as_str() == Some("DEFAULT"))
        .or_else(|| nodes.first())
}

/// Picks the best playable stream from ZDF's PTMD (`ZdfVersions`):
/// only `class == "main"` (no `ad` audio description, no `ks`, and DGS sign language is never requested), German
/// (`deu`) preferred, best progressive MP4 (without `restriction_useragent`) up to 1080p preferred over HLS.
fn select_stream(b: &Bases, ptmd: &Value) -> Option<String> {
    struct Entry {
        lang: String,
        adaptive: bool,
        height: u32,
        url: String,
    }
    let mut entries = Vec::new();
    for prio in ptmd["priorityList"].as_array().into_iter().flatten() {
        for fmt in prio["formitaeten"].as_array().into_iter().flatten() {
            let mime = fmt["mimeType"].as_str().unwrap_or_default();
            let facets: Vec<&str> = fmt["facets"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .collect();
            let adaptive = mime == "application/x-mpegURL";
            let file = mime == "video/mp4"
                && facets.contains(&"progressive")
                && !facets.contains(&"restriction_useragent");
            if !adaptive && !file {
                continue;
            }
            for q in fmt["qualities"].as_array().into_iter().flatten() {
                if adaptive && q["quality"].as_str() != Some("auto") {
                    continue;
                }
                let height = q["highestVerticalResolution"]
                    .as_u64()
                    .map(|v| v as u32)
                    .unwrap_or_else(|| quality_height(q["quality"].as_str()));
                for track in q["audio"]["tracks"].as_array().into_iter().flatten() {
                    if track["class"].as_str().unwrap_or("main") != "main" {
                        continue;
                    }
                    let url = track["uri"]
                        .as_str()
                        .map(|u| safe_url(b, u))
                        .unwrap_or_default();
                    if url.is_empty() {
                        continue;
                    }
                    let lang = track["language"].as_str().unwrap_or("deu").to_string();
                    entries.push(Entry {
                        lang,
                        adaptive,
                        height,
                        url,
                    });
                }
            }
        }
    }

    let chosen_lang = entries
        .iter()
        .find(|e| e.lang == "deu")
        .or_else(|| entries.first())?
        .lang
        .clone();
    let in_lang: Vec<&Entry> = entries.iter().filter(|e| e.lang == chosen_lang).collect();

    let best_mp4 = in_lang
        .iter()
        .filter(|e| !e.adaptive && e.height <= 1080)
        .max_by_key(|e| e.height)
        .map(|e| e.url.clone());

    best_mp4.or_else(|| in_lang.iter().find(|e| e.adaptive).map(|e| e.url.clone()))
}

fn quality_height(q: Option<&str>) -> u32 {
    match q {
        Some("low") => 270,
        Some("med" | "medium") => 360,
        Some("high" | "veryhigh") => 540,
        Some("hd") => 720,
        Some("fhd") => 1080,
        Some("uhd") => 2160,
        _ => 0,
    }
}

/// Picks a German subtitle URL from PTMD captions (WebVTT preferred over SRT/TTML, standard before HoH).
fn select_subtitle(b: &Bases, ptmd: &Value) -> String {
    let mut best: Option<(u8, String)> = None;
    for cap in ptmd["captions"].as_array().into_iter().flatten() {
        let lang = cap["language"].as_str().unwrap_or("deu");
        if !lang.eq_ignore_ascii_case("deu") && !lang.eq_ignore_ascii_case("de") {
            continue;
        }
        let fmt_rank = match cap["format"].as_str().unwrap_or_default() {
            "webvtt" => 0,
            "srt" => 1,
            _ => continue,
        };
        let url = cap["uri"]
            .as_str()
            .map(|u| safe_url(b, u))
            .unwrap_or_default();
        if url.is_empty() {
            continue;
        }
        let hoh_penalty = u8::from(cap["class"].as_str() == Some("hoh"));
        let rank = fmt_rank * 2 + hoh_penalty;
        if best.as_ref().is_none_or(|(r, _)| rank < *r) {
            best = Some((rank, url));
        }
    }
    best.map(|(_, u)| u).unwrap_or_default()
}

/// Prefers 768x432 (close to 640 px wide for catalogue cards), falling back to 1280, 384 and 1920.
fn landscape_image(b: &Bases, teaser: &Value) -> String {
    let layouts = &teaser["imageWithoutLogo"]["layouts"];
    for field in ["dim768X432", "dim1280X720", "dim384X216", "dim1920X1080"] {
        if let Some(u) = layouts[field].as_str() {
            let clean = safe_url(b, u);
            if !clean.is_empty() {
                return clean;
            }
        }
    }
    String::new()
}

fn map_channel(name: &str) -> String {
    match name.to_lowercase().as_str() {
        "3sat" => "3sat".to_string(),
        "phoenix" => "PHOENIX".to_string(),
        _ => name.to_string(),
    }
}
