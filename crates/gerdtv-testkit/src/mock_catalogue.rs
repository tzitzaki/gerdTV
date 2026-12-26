//! A mock for the direct ARD, ARTE and ZDF catalogue endpoints (`gerdtv_core::catalogue`).
//!
//! One local HTTP server serves all three broadcasters by path prefix (`/ard`, `/arte`, `/zdf-site`, `/zdf-api`),
//! using synthetic data only (every media and image address sits on `https://cdn.example.invalid`, plus one
//! deliberately non-https address to verify URL sanitising). Tests can fail any source individually, expire ZDF's
//! active token to exercise one-shot renewal, or reject all ZDF tokens to verify renewal does not loop.

use crate::http::{self, Handler, Request, Server};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

struct State {
    fail_ard: bool,
    fail_arte: bool,
    fail_zdf: bool,
    zdf_token_version: u32,
    zdf_reject_all: bool,
    zdf_site_hits: u32,
    requests: Vec<String>,
}

impl State {
    fn new() -> State {
        State {
            fail_ard: false,
            fail_arte: false,
            fail_zdf: false,
            zdf_token_version: 1,
            zdf_reject_all: false,
            zdf_site_hits: 0,
            requests: Vec::new(),
        }
    }
}

/// The answer to a request under one of the four prefixes, for the integration tests' panel (mock_xc.rs); None: not
/// the catalogue's.
pub(crate) fn answer(req: &Request) -> Option<(u16, &'static str, String)> {
    ["/ard/", "/arte/", "/zdf-site/", "/zdf-api/"]
        .iter()
        .any(|p| req.path.starts_with(p))
        .then(|| handle(&Mutex::new(State::new()), req))
}

pub struct MockCatalogue {
    server: Server,
    state: Arc<Mutex<State>>,
}

impl MockCatalogue {
    pub async fn start() -> MockCatalogue {
        let state = Arc::new(Mutex::new(State::new()));
        let st = state.clone();
        let handler: Handler = Arc::new(move |req, stream| {
            let st = st.clone();
            Box::pin(async move {
                let (status, ctype, body) = handle(&st, &req);
                http::respond(stream, status, ctype, body.as_bytes()).await;
            })
        });
        MockCatalogue {
            server: Server::start(handler).await,
            state,
        }
    }

    pub fn ard(&self) -> String {
        self.server.url("/ard")
    }

    pub fn arte(&self) -> String {
        self.server.url("/arte")
    }

    pub fn zdf_site(&self) -> String {
        self.server.url("/zdf-site")
    }

    pub fn zdf_api(&self) -> String {
        self.server.url("/zdf-api")
    }

    pub fn set_fail_ard(&self, fail: bool) {
        self.state.lock().unwrap().fail_ard = fail;
    }

    pub fn set_fail_arte(&self, fail: bool) {
        self.state.lock().unwrap().fail_arte = fail;
    }

    pub fn set_fail_zdf(&self, fail: bool) {
        self.state.lock().unwrap().fail_zdf = fail;
    }

    /// Advances ZDF's expected token version so any previously scraped token receives HTTP 401 and a fresh scrape
    /// yields the new valid token.
    pub fn expire_zdf_token(&self) {
        self.state.lock().unwrap().zdf_token_version += 1;
    }

    /// Forces `zdf_api` to answer HTTP 401 even for freshly scraped tokens (tests the single-retry cap).
    pub fn set_zdf_reject_all(&self, reject: bool) {
        self.state.lock().unwrap().zdf_reject_all = reject;
    }

    pub fn zdf_site_hits(&self) -> u32 {
        self.state.lock().unwrap().zdf_site_hits
    }

    pub fn requests(&self) -> Vec<String> {
        self.state.lock().unwrap().requests.clone()
    }
}

fn handle(state: &Mutex<State>, req: &Request) -> (u16, &'static str, String) {
    let mut st = state.lock().unwrap();
    st.requests.push(req.path.clone());
    let host = req.header("host").unwrap_or("127.0.0.1");

    if let Some(sub) = req.path.strip_prefix("/ard") {
        if st.fail_ard {
            return (
                503,
                "application/json",
                r#"{"error":"ard down"}"#.to_string(),
            );
        }
        let ard_base = format!("http://{host}/ard");
        return handle_ard(&ard_base, sub, req);
    }
    if let Some(sub) = req.path.strip_prefix("/arte") {
        if st.fail_arte {
            return (
                503,
                "application/json",
                r#"{"error":"arte down"}"#.to_string(),
            );
        }
        return handle_arte(sub, req);
    }
    if req.path.starts_with("/zdf-site") {
        if st.fail_zdf {
            return (503, "text/html", "zdf down".to_string());
        }
        st.zdf_site_hits += 1;
        let v = st.zdf_token_version;
        return (200, "text/html; charset=utf-8", zdf_home_html(v));
    }
    if let Some(sub) = req.path.strip_prefix("/zdf-api") {
        if st.fail_zdf {
            return (
                503,
                "application/json",
                r#"{"error":"zdf down"}"#.to_string(),
            );
        }
        let valid_v = st.zdf_token_version;
        let reject_all = st.zdf_reject_all;
        drop(st);
        return handle_zdf_api(sub, req, valid_v, reject_all);
    }
    (
        404,
        "application/json",
        r#"{"error":"not found"}"#.to_string(),
    )
}

// ---------------------------------------------------------------------------
// ARD synthetic fixtures
// ---------------------------------------------------------------------------

fn handle_ard(base: &str, path: &str, req: &Request) -> (u16, &'static str, String) {
    let json_ok = |v: Value| (200, "application/json", v.to_string());

    if path == "/page-gateway/pages/ard/home" {
        return json_ok(json!({
            "widgets": [
                {
                    "id": "w-crime",
                    "type": "gridlist",
                    "title": "Krimis | Spannung",
                    "pagination": { "totalElements": 5 },
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/asset/w-crime") } }
                },
                {
                    "id": "w-merkzettel",
                    "type": "gridlist",
                    "title": "Merkzettel",
                    "pagination": { "totalElements": 2 },
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/asset/w-merkzettel") } }
                },
                {
                    "id": "w-ticker",
                    "type": "gridlist",
                    "title": "Sport-Ticker",
                    "pagination": { "totalElements": 2 },
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/asset/w-ticker") } }
                },
                {
                    "id": "w-broken",
                    "type": "gridlist",
                    "title": "Kultur",
                    "pagination": { "totalElements": 2 },
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/asset/w-broken") } }
                },
                {
                    "id": "w-docs",
                    "type": "gridlist",
                    "title": "Dokus",
                    "pagination": { "totalElements": 2 },
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/asset/w-docs") } }
                }
            ]
        }));
    }

    if path == "/page-gateway/pages/ard/editorial/serien" {
        return json_ok(json!({
            "widgets": [{
                "id": "w-ser-crime",
                "type": "gridlist",
                "title": "Krimis",
                "pagination": { "totalElements": 1 },
                "links": {
                    "self": { "href": format!("{base}/page-gateway/widgets/ard/asset/w-ser-crime") }
                }
            }]
        }));
    }

    if path == "/page-gateway/widgets/ard/asset/w-ser-crime" {
        let img = "https://cdn.example.invalid/ard/ser1_{width}.jpg";
        return json_ok(json!({
            "teasers": [
                ard_teaser(base, "ard-ser-1", "show", "Nordkrimi", "WDR Fernsehen", 0, img, "EPISODE", None)
            ]
        }));
    }

    if path == "/page-gateway/widgets/ard/asset/w-crime" {
        let cdn = "https://cdn.example.invalid/ard";
        return json_ok(json!({
            "teasers": [
                ard_teaser(
                    base, "ard-ser-1", "show", "Nordkrimi", "WDR Fernsehen", 0,
                    &format!("{cdn}/ser1_{{width}}.jpg"), "EPISODE", None,
                ),
                ard_teaser(
                    base, "ard-vid-1", "ondemand", "Flussfahrt | Ein Fall", "Das Erste", 5400,
                    &format!("{cdn}/vid1_{{width}}.jpg"), "EPISODE", Some("2027-06-15T21:59:59Z"),
                ),
                ard_teaser(
                    base, "ard-live-1", "live", "Tagesschau Live", "ARD", 0,
                    &format!("{cdn}/live_{{width}}.jpg"), "EVENT", None,
                ),
                ard_teaser(
                    base, "ard-trl-1", "ondemand", "Vorschau", "ARD", 45,
                    &format!("{cdn}/trl_{{width}}.jpg"), "EXTRA_TRAILER", None,
                ),
                ard_teaser(
                    base, "ard-ad-1", "ondemand", "Flussfahrt (Audiodeskription)", "ARD", 5400,
                    &format!("{cdn}/ad_{{width}}.jpg"), "EPISODE", None,
                )
            ]
        }));
    }

    if path == "/page-gateway/widgets/ard/asset/w-docs" {
        return json_ok(json!({
            "teasers": [
                // Duplicate of row 1: must be dropped from row 2 by page deduplication.
                ard_teaser(
                    base, "ard-vid-1", "ondemand", "Flussfahrt", "Das Erste", 5400,
                    "https://cdn.example.invalid/ard/vid1_{width}.jpg", "EPISODE", None,
                ),
                // Non-https image URL: must be stripped to "".
                ard_teaser(
                    base, "ard-vid-2", "ondemand", "Alpenflug", "BR", 2700,
                    "http://insecure.example.invalid/ard/vid2_{width}.jpg", "EPISODE", None,
                )
            ]
        }));
    }

    if path == "/page-gateway/widgets/ard/asset/w-broken" {
        return (
            500,
            "application/json",
            r#"{"error":"widget failed"}"#.to_string(),
        );
    }

    if path == "/page-gateway/pages/ard/grouping/ard-ser-1" {
        let cdn = "https://cdn.example.invalid/ard";
        let ad_href =
            format!("{base}/page-gateway/widgets/ard/s?seasonNumber=1&withAudiodescription=true");
        return json_ok(json!({
            "title": "Nordkrimi",
            "synopsis": "Ermittlungen an der Küste.",
            "publicationService": { "name": "WDR Fernsehen" },
            "image": { "src": format!("{cdn}/ser1_{{width}}.jpg") },
            "widgets": [
                {
                    "compilationType": "itemsOfSeason",
                    "title": "Staffel 2",
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/s?seasonNumber=2") } },
                    "teasers": [
                        ard_teaser(
                            base, "ard-ep-21", "ondemand", "Folge 1: Sturmflut", "WDR", 2700,
                            &format!("{cdn}/ep21_{{width}}.jpg"), "EPISODE", None,
                        )
                    ]
                },
                {
                    "compilationType": "itemsOfSeason",
                    "title": "Staffel 1 (Audiodeskription)",
                    "links": { "self": { "href": ad_href } },
                    "teasers": [
                        ard_teaser(
                            base, "ard-ep-ad", "ondemand", "Am Hafen (S01/E01)", "WDR", 2700,
                            &format!("{cdn}/ad_{{width}}.jpg"), "EPISODE", None,
                        )
                    ]
                },
                {
                    "compilationType": "itemsOfSeason",
                    "title": "Staffel 1",
                    "links": { "self": { "href": format!("{base}/page-gateway/widgets/ard/s?seasonNumber=1") } },
                    "teasers": [
                        ard_teaser(
                            base, "ard-ep-12", "ondemand", "Im Nebel (S01/E02)", "WDR", 2650,
                            &format!("{cdn}/ep12_{{width}}.jpg"), "EPISODE", None,
                        ),
                        ard_teaser(
                            base, "ard-ep-11", "ondemand", "Am Hafen (S01/E01)", "WDR", 2700,
                            &format!("{cdn}/ep11_{{width}}.jpg"), "EPISODE", None,
                        ),
                        ard_teaser(
                            base, "ard-ep-extra", "ondemand", "Making Of", "WDR", 300,
                            &format!("{cdn}/ex_{{width}}.jpg"), "EXTRA_CLIP", None,
                        )
                    ]
                }
            ]
        }));
    }

    if path == "/page-gateway/pages/ard/item/ard-vid-1" {
        return json_ok(json!({
            "widgets": [{
                "type": "player_ondemand",
                "title": "Flussfahrt | Ein Fall",
                "synopsis": "Spannende Ermittlung am Fluss.",
                "availableTo": "2027-06-15T21:59:59Z",
                "publicationService": { "name": "Das Erste" },
                "show": { "id": "ard-ser-1", "title": "Nordkrimi" },
                "image": { "src": "https://cdn.example.invalid/ard/vid1_{width}.jpg" },
                "mediaCollection": {
                    "embedded": {
                        "meta": { "durationSeconds": 5400, "seriesTitle": "Nordkrimi" },
                        "streams": [
                            {
                                "kind": "sign-language",
                                "media": [{
                                    "url": "https://cdn.example.invalid/ard/vid1_dgs.mp4",
                                    "mimeType": "video/mp4",
                                    "maxHResolutionPx": 1920,
                                    "audios": [{ "kind": "standard", "languageCode": "deu" }]
                                }]
                            },
                            {
                                "kind": "main",
                                "media": [
                                    {
                                        "url": "https://cdn.example.invalid/ard/vid1_ad.mp4",
                                        "mimeType": "video/mp4",
                                        "maxHResolutionPx": 1920,
                                        "audios": [{ "kind": "audio-description", "languageCode": "deu" }]
                                    },
                                    {
                                        "url": "https://cdn.example.invalid/ard/vid1_eng.mp4",
                                        "mimeType": "video/mp4",
                                        "maxHResolutionPx": 1920,
                                        "audios": [{ "kind": "standard", "languageCode": "eng" }]
                                    },
                                    {
                                        "url": "https://cdn.example.invalid/ard/vid1_2160.mp4",
                                        "mimeType": "video/mp4",
                                        "maxHResolutionPx": 3840,
                                        "audios": [{ "kind": "standard", "languageCode": "deu" }]
                                    },
                                    {
                                        "url": "https://cdn.example.invalid/ard/vid1_720.mp4",
                                        "mimeType": "video/mp4",
                                        "maxHResolutionPx": 1280,
                                        "audios": [{ "kind": "standard", "languageCode": "deu" }]
                                    },
                                    {
                                        "url": "https://cdn.example.invalid/ard/vid1_1080.mp4",
                                        "mimeType": "video/mp4",
                                        "maxHResolutionPx": 1920,
                                        "audios": [{ "kind": "standard", "languageCode": "deu" }]
                                    },
                                    {
                                        "url": "https://cdn.example.invalid/ard/vid1.m3u8",
                                        "mimeType": "application/vnd.apple.mpegurl",
                                        "audios": [{ "kind": "standard", "languageCode": "deu" }]
                                    }
                                ]
                            }
                        ],
                        "subtitles": [{
                            "kind": "closed-captions",
                            "languageCode": "deu",
                            "sources": [{
                                "kind": "webvtt",
                                "url": "https://cdn.example.invalid/ard/vid1_de.vtt"
                            }]
                        }]
                    }
                }
            }]
        }));
    }

    if path == "/page-gateway/pages/ard/item/ard-vid-hls" {
        return json_ok(json!({
            "widgets": [{
                "type": "player_ondemand",
                "title": "Nur HLS",
                "publicationService": { "name": "ARD" },
                "mediaCollection": {
                    "embedded": {
                        "meta": { "durationSeconds": 1800 },
                        "streams": [{
                            "kind": "main",
                            "media": [
                                {
                                    "url": "https://cdn.example.invalid/ard/hls_ad.mp4",
                                    "mimeType": "video/mp4",
                                    "maxHResolutionPx": 1280,
                                    "audios": [{ "kind": "audio-description", "languageCode": "deu" }]
                                },
                                {
                                    "url": "https://cdn.example.invalid/ard/hls_only.m3u8",
                                    "mimeType": "application/vnd.apple.mpegurl",
                                    "audios": [{ "kind": "standard", "languageCode": "deu" }]
                                }
                            ]
                        }]
                    }
                }
            }]
        }));
    }

    if path == "/page-gateway/widgets/ard/search/grouping" {
        let _ = req.param("searchString");
        return json_ok(json!({
            "teasers": [
                ard_teaser(
                    base, "s-exact", "show", "Löwenzähne", "ARD", 0,
                    "https://cdn.example.invalid/ard/s1_{width}.jpg", "EPISODE", None,
                )
            ]
        }));
    }

    if path == "/page-gateway/widgets/ard/search/vod" {
        return json_ok(json!({
            "teasers": [
                ard_teaser(
                    base, "v-prefix", "ondemand", "Löwenzähne im Garten", "ARD", 1200,
                    "https://cdn.example.invalid/ard/v1_{width}.jpg", "EPISODE", None,
                )
            ]
        }));
    }

    if path == "/search-system/search/vods/ard" {
        return json_ok(json!({ "teasers": [] }));
    }

    (
        404,
        "application/json",
        r#"{"error":"ard not found"}"#.to_string(),
    )
}

#[allow(clippy::too_many_arguments)]
fn ard_teaser(
    base: &str,
    id: &str,
    kind: &str,
    title: &str,
    channel: &str,
    duration: u32,
    image: &str,
    asset: &str,
    available_to: Option<&str>,
) -> Value {
    let target = if kind == "show" {
        format!("{base}/page-gateway/pages/ard/grouping/{id}")
    } else {
        format!("{base}/page-gateway/pages/ard/item/{id}")
    };
    json!({
        "type": kind,
        "coreAssetType": asset,
        "mediumTitle": title,
        "longTitle": title,
        "duration": duration,
        "availableTo": available_to,
        "publicationService": { "name": channel },
        "images": { "aspect16x9": { "src": image } },
        "links": { "target": { "id": id, "href": target } }
    })
}

// ---------------------------------------------------------------------------
// ARTE synthetic fixtures
// ---------------------------------------------------------------------------

fn handle_arte(path: &str, _req: &Request) -> (u16, &'static str, String) {
    let json_ok = |v: Value| (200, "application/json", v.to_string());

    if path == "/api/emac/v4/de/web/pages/HOME/" {
        return json_ok(json!({
            "zones": [
                {
                    "code": "favorites",
                    "title": "Meine Liste",
                    "displayOptions": { "template": "slider-landscape" },
                    "content": { "data": [arte_teaser("arte-fav", "SHOW", false, "Favorit", "", 1000)] }
                },
                {
                    "code": "hero",
                    "title": "Hero",
                    "displayOptions": { "template": "slider-square" },
                    "content": { "data": [arte_teaser("arte-hero", "SHOW", false, "Hero", "", 1000)] }
                },
                {
                    "code": "z-crime",
                    "title": "Krimi",
                    "displayOptions": { "template": "slider-portrait" },
                    "content": {
                        "data": [
                            arte_teaser("arte-ser-1", "TV_SERIES", true, "Rue du Nord", "", 0),
                            arte_teaser("arte-vid-1", "SHOW", false, "Der Brief", "", 3600)
                        ]
                    }
                },
                {
                    "code": "z-culture",
                    "title": "Kultur",
                    "displayOptions": { "template": "slider-landscape" },
                    "content": {
                        "data": [arte_teaser("arte-vid-2", "SHOW", false, "Klangwelt", "", 3100)]
                    }
                }
            ]
        }));
    }

    if path == "/api/emac/v4/de/web/pages/SER/" {
        return json_ok(json!({
            "zones": [{
                "code": "z-ser-crime",
                "title": "Krimi",
                "displayOptions": { "template": "slider-portrait" },
                "content": {
                    "data": [arte_teaser("arte-ser-1", "TV_SERIES", true, "Rue du Nord", "", 0)]
                }
            }]
        }));
    }

    if path == "/api/emac/v4/de/web/collections/arte-ser-1/" {
        return json_ok(json!({
            "zones": [
                {
                    "code": "collection_content_1",
                    "title": "Header",
                    "content": {
                        "data": [{
                            "programId": "arte-ser-1",
                            "kind": { "code": "TV_SERIES", "isCollection": true },
                            "title": "Rue du Nord",
                            "shortDescription": "Französische Krimiserie.",
                            "mainImage": { "url": "https://cdn.example.invalid/arte/ser1___SIZE__.jpg" }
                        }]
                    }
                },
                {
                    "code": "collection_subcollection_2",
                    "title": "Staffel 2",
                    "content": {
                        "data": [{
                            "programId": "arte-ep-21",
                            "kind": { "code": "SHOW", "isCollection": false },
                            "title": "Rue du Nord",
                            "subtitle": "Rückkehr",
                            "duration": 2900,
                            "episodeInfo": { "episode": 1 },
                            "mainImage": { "url": "https://cdn.example.invalid/arte/ep21___SIZE__.jpg" }
                        }]
                    }
                },
                {
                    "code": "collection_subcollection_1",
                    "title": "Staffel 1",
                    "content": {
                        "data": [
                            {
                                "programId": "arte-ep-12",
                                "kind": { "code": "SHOW", "isCollection": false },
                                "title": "Rue du Nord",
                                "subtitle": "Spuren",
                                "duration": 2900,
                                "episodeInfo": { "episode": 2 },
                                "mainImage": { "url": "https://cdn.example.invalid/arte/ep12___SIZE__.jpg" }
                            },
                            {
                                "programId": "arte-ep-11",
                                "kind": { "code": "SHOW", "isCollection": false },
                                "title": "Rue du Nord",
                                "subtitle": "Ankunft",
                                "duration": 2900,
                                "episodeInfo": { "episode": 1 },
                                "mainImage": { "url": "https://cdn.example.invalid/arte/ep11___SIZE__.jpg" }
                            }
                        ]
                    }
                }
            ]
        }));
    }

    if path == "/api/player/v2/config/de/arte-vid-1" {
        return json_ok(json!({
            "data": {
                "attributes": {
                    "metadata": {
                        "title": "Der Brief",
                        "subtitle": "Kammerspiel",
                        "description": "Ein geheimnisvoller Brief.",
                        "duration": { "seconds": 3600 }
                    },
                    "rights": {
                        "begin": "2026-01-01T00:00:00Z",
                        "end": "2027-07-01T22:00:00Z"
                    },
                    "restriction": {
                        "geoblocking": { "restrictedArea": false }
                    },
                    "streams": [
                        {
                            "url": "https://cdn.example.invalid/arte/vid1_ad.m3u8",
                            "slot": 1,
                            "versions": [{ "code": "VA-AD", "audioLanguage": "de", "audioDescription": true }]
                        },
                        {
                            "url": "https://cdn.example.invalid/arte/vid1_fr.m3u8",
                            "slot": 2,
                            "versions": [{ "code": "VF", "audioLanguage": "fr", "audioDescription": false }]
                        },
                        {
                            "url": "https://cdn.example.invalid/arte/vid1_omu.m3u8",
                            "slot": 3,
                            "versions": [{
                                "code": "VOF-STA",
                                "audioLanguage": "fr",
                                "subtitleLanguage": "de",
                                "audioDescription": false
                            }]
                        },
                        {
                            "url": "https://cdn.example.invalid/arte/vid1_de.m3u8",
                            "slot": 4,
                            "versions": [{ "code": "VA", "audioLanguage": "de", "audioDescription": false }]
                        }
                    ]
                }
            }
        }));
    }

    if path == "/api/emac/v4/de/web/pages/SEARCH/" {
        return json_ok(json!({
            "zones": [{
                "code": "search",
                "title": "Search",
                "content": {
                    "data": [
                        arte_teaser("v-substr", "SHOW", false, "Superlowenzahne", "", 1500),
                        arte_teaser("v-exact", "SHOW", false, "Löwenzähne", "", 2400)
                    ]
                }
            }]
        }));
    }

    (
        404,
        "application/json",
        r#"{"error":"arte not found"}"#.to_string(),
    )
}

fn arte_teaser(
    id: &str,
    code: &str,
    is_collection: bool,
    title: &str,
    subtitle: &str,
    duration: u32,
) -> Value {
    json!({
        "programId": id,
        "kind": { "code": code, "isCollection": is_collection },
        "title": title,
        "subtitle": subtitle,
        "shortDescription": format!("Kurztext zu {title}."),
        "duration": duration,
        "mainImage": { "url": format!("https://cdn.example.invalid/arte/{id}___SIZE__.jpg") }
    })
}

// ---------------------------------------------------------------------------
// ZDF synthetic fixtures
// ---------------------------------------------------------------------------

/// Emulates ZDF's real home page script payload with `\"`-escaped JSON quotes.
fn zdf_home_html(version: u32) -> String {
    let payload = format!(
        concat!(
            r#"{{"appToken":{{"apiToken":"tok-api-v{v}","expiresAt":"2099-01-01T00:00:00Z"}},"#,
            r#""videoToken":{{"apiToken":"tok-vid-v{v}","expiresAt":"2099-01-01T00:00:00Z"}},"#,
            r#""contentAggregator":{{"appId":"zdf-agg-1"}},"appId":"zdf-web-1","#,
            r#""ptmdPlayerId":"ngplayer_2_5","collection":{{"canonical":"mt2025-startseite-100"}}}}"#,
        ),
        v = version
    );
    let escaped = payload.replace('"', "\\\"");
    format!(
        r#"<!doctype html><html><body><script>self.__next_f.push([1,"{escaped}"])</script></body></html>"#
    )
}

fn handle_zdf_api(
    path: &str,
    req: &Request,
    valid_v: u32,
    reject_all: bool,
) -> (u16, &'static str, String) {
    let json_ok = |v: Value| (200, "application/json", v.to_string());
    let auth = req.header("api-auth").unwrap_or_default();

    if path == "/graphql" {
        let want = format!("Bearer tok-api-v{valid_v}");
        if reject_all || auth != want || req.header("zdf-app-id") != Some("zdf-agg-1") {
            return (
                401,
                "application/json",
                r#"{"error":"unauthorized"}"#.to_string(),
            );
        }
        let body: Value = serde_json::from_str(&req.body).unwrap_or_default();
        let query = body["query"].as_str().unwrap_or_default();
        let vars = &body["variables"];

        if query.starts_with("query Home") {
            let ser1_img = "https://cdn.example.invalid/zdf/ser1.jpg";
            let vid1 = zdf_video_node(
                "zdf-vid-1",
                "Nachtzug",
                "ZDF",
                "",
                5200,
                None,
                Some("2027-08-10T23:59:59+02:00"),
                "VOD",
            );
            let live1 = zdf_video_node(
                "zdf-live-1",
                "ZDF Livestream",
                "ZDF",
                "",
                0,
                None,
                None,
                "LIVE",
            );
            let cont = zdf_video_node("zdf-cont", "Alt", "ZDF", "", 1000, None, None, "VOD");
            let vid2 = zdf_video_node(
                "zdf-vid-2",
                "Meeresgrund",
                "3sat",
                "",
                2600,
                None,
                None,
                "VOD",
            );
            return json_ok(json!({
                "data": {
                    "curatedCollectionByCanonical": {
                        "modules": {
                            "nodes": [
                                {
                                    "__typename": "StaticHorizontalCluster",
                                    "id": "m-crime",
                                    "title": "Krimi & Thriller",
                                    "items": {
                                        "nodes": [
                                            {
                                                "__typename": "SeriesSmartCollection",
                                                "canonical": "zdf-ser-1",
                                                "title": "Hafenwache",
                                                "countSeasons": 2,
                                                "contentOwner": { "title": "ZDFneo" },
                                                "teaser": {
                                                    "title": "Hafenwache",
                                                    "description": "Krimiserie am Hafen.",
                                                    "imageWithoutLogo": {
                                                        "layouts": { "dim768X432": ser1_img }
                                                    }
                                                }
                                            },
                                            vid1,
                                            live1
                                        ]
                                    }
                                },
                                {
                                    "__typename": "StaticHorizontalCluster",
                                    "id": "m-continue",
                                    "title": "Weiterschauen",
                                    "items": { "nodes": [cont] }
                                },
                                {
                                    "__typename": "StaticHorizontalCluster",
                                    "id": "m-docs",
                                    "title": "Dokus & Reportagen",
                                    "items": { "nodes": [vid2] }
                                }
                            ]
                        }
                    }
                }
            }));
        }

        if query.starts_with("query Category") {
            let tab_id = vars["input"]["tabId"].as_str();
            if tab_id.is_none() {
                return json_ok(json!({
                    "data": {
                        "metaCollectionContent": {
                            "tabs": [{ "id": "tab-crime", "label": "Krimi & Thriller" }],
                            "pageInfo": { "hasNextPage": false, "endCursor": null },
                            "smartCollections": []
                        }
                    }
                }));
            }
            return json_ok(json!({
                "data": {
                    "metaCollectionContent": {
                        "tabs": [],
                        "pageInfo": { "hasNextPage": false, "endCursor": null },
                        "smartCollections": [{
                            "__typename": "SeriesSmartCollection",
                            "canonical": "zdf-ser-1",
                            "title": "Hafenwache",
                            "countSeasons": 2,
                            "contentOwner": { "title": "ZDFneo" },
                            "teaser": {
                                "title": "Hafenwache",
                                "description": "Krimiserie am Hafen.",
                                "imageWithoutLogo": {
                                    "layouts": { "dim768X432": "https://cdn.example.invalid/zdf/ser1.jpg" }
                                }
                            }
                        }]
                    }
                }
            }));
        }

        if query.starts_with("query Series") {
            let sidx = vars["seasonIndex"].as_u64().unwrap_or(0);
            let eps = if sidx == 0 {
                // Season index 0 is Staffel 2 (ZDF returns newest season first).
                vec![zdf_video_node(
                    "zdf-ep-21",
                    "Ebbe",
                    "ZDFneo",
                    "Hafenwache",
                    2600,
                    Some(1),
                    None,
                    "VOD",
                )]
            } else {
                // Season index 1 is Staffel 1, episodes in DESC order (2 then 1).
                vec![
                    zdf_video_node(
                        "zdf-ep-12",
                        "Flut",
                        "ZDFneo",
                        "Hafenwache",
                        2600,
                        Some(2),
                        None,
                        "VOD",
                    ),
                    zdf_video_node(
                        "zdf-ep-11",
                        "Nebel",
                        "ZDFneo",
                        "Hafenwache",
                        2600,
                        Some(1),
                        None,
                        "VOD",
                    ),
                ]
            };
            return json_ok(json!({
                "data": {
                    "smartCollectionByCanonical": {
                        "teaser": { "title": "Hafenwache", "description": "Krimiserie am Hafen." },
                        "seasonList": {
                            "nodes": [
                                { "number": 2, "title": "Staffel 2" },
                                { "number": 1, "title": "Staffel 1" }
                            ]
                        },
                        "seasons": {
                            "nodes": [{
                                "episodes": {
                                    "pageInfo": { "hasNextPage": false, "endCursor": null },
                                    "nodes": eps
                                }
                            }]
                        }
                    }
                }
            }));
        }

        if query.starts_with("query Video") {
            let cid = vars["canonical"].as_str().unwrap_or_default();
            if cid == "zdf-vid-1" {
                let node = zdf_video_node(
                    "zdf-vid-1",
                    "Nachtzug",
                    "ZDF",
                    "",
                    5200,
                    None,
                    Some("2027-08-10T23:59:59+02:00"),
                    "VOD",
                );
                return json_ok(json!({ "data": { "videoByCanonical": node } }));
            }
            return json_ok(json!({ "data": { "videoByCanonical": null } }));
        }

        if query.starts_with("query Search") {
            let sub = zdf_video_node(
                "v-sub-exact",
                "Folge 7",
                "ZDF",
                "Löwenzähne",
                1800,
                None,
                None,
                "VOD",
            );
            let ard_copy = zdf_video_node(
                "v-ard-copy",
                "Löwenzähne",
                "ARD",
                "",
                1800,
                None,
                None,
                "VOD",
            );
            return json_ok(json!({
                "data": {
                    "searchDocuments": {
                        "results": [
                            { "item": sub },
                            // Owned by ARD -> ZDF search must drop it.
                            { "item": ard_copy }
                        ]
                    }
                }
            }));
        }
    }

    if path == "/tmd/ngplayer_2_5/vod/ptmd/mediathek/zdf-vid-1" {
        let want = format!("Bearer tok-vid-v{valid_v}");
        if reject_all || auth != want {
            return (
                401,
                "application/json",
                r#"{"error":"unauthorized"}"#.to_string(),
            );
        }
        let track = |cls: &str, file: &str| {
            json!({
                "tracks": [{
                    "class": cls,
                    "language": "deu",
                    "uri": format!("https://cdn.example.invalid/zdf/{file}")
                }]
            })
        };
        return json_ok(json!({
            "attributes": { "duration": { "value": 5200000 }, "geoLocation": { "value": "none" } },
            "priorityList": [{
                "formitaeten": [
                    {
                        "mimeType": "video/mp4",
                        "facets": ["progressive", "restriction_useragent"],
                        "qualities": [{
                            "quality": "fhd",
                            "highestVerticalResolution": 1080,
                            "audio": track("main", "restricted.mp4")
                        }]
                    },
                    {
                        "mimeType": "video/mp4",
                        "facets": ["progressive"],
                        "qualities": [
                            {
                                "quality": "fhd",
                                "highestVerticalResolution": 1080,
                                "audio": track("ad", "vid1_ad.mp4")
                            },
                            {
                                "quality": "uhd",
                                "highestVerticalResolution": 2160,
                                "audio": track("main", "vid1_2160.mp4")
                            },
                            {
                                "quality": "hd",
                                "highestVerticalResolution": 720,
                                "audio": track("main", "vid1_720.mp4")
                            },
                            {
                                "quality": "fhd",
                                "highestVerticalResolution": 1080,
                                "audio": track("main", "vid1_1080.mp4")
                            }
                        ]
                    },
                    {
                        "mimeType": "application/x-mpegURL",
                        "facets": ["hbbtv"],
                        "qualities": [{
                            "quality": "auto",
                            "audio": track("main", "vid1.m3u8")
                        }]
                    }
                ]
            }],
            "captions": [{
                "format": "webvtt",
                "language": "deu",
                "class": "hoh",
                "uri": "https://cdn.example.invalid/zdf/vid1_de.vtt"
            }]
        }));
    }

    (
        404,
        "application/json",
        r#"{"error":"zdf not found"}"#.to_string(),
    )
}

#[allow(clippy::too_many_arguments)]
fn zdf_video_node(
    canonical: &str,
    title: &str,
    owner: &str,
    collection: &str,
    duration: u32,
    episode_num: Option<u32>,
    visible_to: Option<&str>,
    media_type: &str,
) -> Value {
    json!({
        "__typename": "Video",
        "canonical": canonical,
        "title": title,
        "contentType": "EPISODE",
        "currentMediaType": media_type,
        "teaser": {
            "title": title,
            "description": format!("Beschreibung für {title}."),
            "imageWithoutLogo": {
                "layouts": {
                    "dim768X432": format!("https://cdn.example.invalid/zdf/{canonical}.jpg")
                }
            }
        },
        "episodeInfo": { "episodeNumber": episode_num },
        "smartCollection": { "title": collection },
        "contentOwner": { "title": owner },
        "availability": { "fskBlocked": false, "vod": { "visibleTo": visible_to, "fsk": "none" } },
        "currentMedia": {
            "nodes": [{
                "ptmdTemplate": format!("/tmd/{{playerId}}/vod/ptmd/mediathek/{canonical}"),
                "vodMediaType": "DEFAULT",
                "duration": duration,
                "geoLocation": "NONE"
            }]
        }
    })
}
