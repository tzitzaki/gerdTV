//! ARD Mediathek catalogue client (after Zapp Next, github.com/YONN2222/zapp-next-ios, GPL-3.0).
//!
//! Talks to `api.ardmediathek.de/page-gateway` (plus `search-system/search/vods/ard` for exact-title search).
//! Every page returns lightweight widget headers (`embedded=false`); the chosen rows are then loaded concurrently
//! (`embedded=true&pageNumber=0&pageSize=24`). Every link coming back from ARD is checked against `b.ard` before
//! fetching so a rogue `links.self.href` can never redirect us to another host.

use super::{
    Bases, CatError, MAX_SHOWS_PER_ROW, Page, Season, SeriesPage, Show, Source, SourceRow, Video,
    choose_rows, get_json, is_safe_id, is_variant_title, make_key, matches_base, parse_iso,
    percent_encode, safe_url, season_number_from_title, text,
};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use tokio::task::JoinSet;

const LANDSCAPE_WIDTH: &str = "640";
const PORTRAIT_WIDTH: &str = "720";
const SEARCH_PAGE_SIZE: usize = 100;

const ROW_WIDGET_TYPES: &[&str] = &["gridlist", "extended_gridlist", "round"];

const VARIANT_PARAMS: &[&str] = &[
    "withAudiodescription",
    "withOriginalversion",
    "withOriginalWithSubtitle",
];

const CHANNELS: &[&str] = &[
    "ARD",
    "ARD-alpha",
    "ZDF",
    "ZDFneo",
    "ZDFinfo",
    "SWR",
    "NDR",
    "BR",
    "DW",
    "3sat",
    "SR",
    "SRF",
    "MDR",
    "KiKA",
    "HR",
    "RBB",
    "ORF",
    "WDR",
    "PHOENIX",
    "ZDF-tivi",
    "ONE",
    "tagesschau24",
];

pub(crate) async fn page(
    client: &reqwest::Client,
    b: &Bases,
    page: Page,
) -> Result<Vec<SourceRow>, CatError> {
    let path = match page {
        Page::Home => "ard/home",
        Page::Series => "ard/editorial/serien",
        Page::Films => "ard/editorial/filme",
        Page::Documentaries => "ard/editorial/dokus",
        Page::Kids => "kika/home",
    };
    let base = b.ard.trim_end_matches('/');
    let url = format!("{base}/page-gateway/pages/{path}?embedded=false");
    let answer = get_json(client, &url).await?;

    // Collect non-empty row widgets whose `self` link belongs to our ARD base.
    let widgets: Vec<(String, String, String)> = answer["widgets"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|w| {
            let kind = w["type"].as_str()?;
            if !ROW_WIDGET_TYPES.contains(&kind) {
                return None;
            }
            if w["pagination"]["totalElements"].as_u64() == Some(0) {
                return None;
            }
            let href = w["links"]["self"]["href"].as_str()?;
            if !matches_base(&b.ard, href) {
                return None;
            }
            let title = text(&w["title"]);
            let id = text(&w["id"]);
            Some((id, title, href.to_string()))
        })
        .collect();

    let chosen = choose_rows(widgets, page, |w| w.1.as_str(), |w| w.0.as_str());
    if chosen.is_empty() {
        return Ok(Vec::new());
    }

    // Fetch all chosen rows concurrently while keeping their original order via index.
    let mut set = JoinSet::new();
    for (idx, (id, title, href)) in chosen.into_iter().enumerate() {
        let client = client.clone();
        let bases = b.clone();
        let row_url = set_query_params(
            &href,
            &[
                ("embedded", "true"),
                ("pageNumber", "0"),
                ("pageSize", &MAX_SHOWS_PER_ROW.to_string()),
            ],
        );
        set.spawn(async move {
            let res = get_json(&client, &row_url).await.map(|v| {
                let mut shows = map_teasers(&bases, &v["teasers"]);
                shows.truncate(MAX_SHOWS_PER_ROW);
                SourceRow { id, title, shows }
            });
            (idx, res)
        });
    }

    let mut loaded: Vec<(usize, SourceRow)> = Vec::new();
    let mut first_err = None;
    while let Some(joined) = set.join_next().await {
        if let Ok((idx, res)) = joined {
            match res {
                Ok(row) if !row.shows.is_empty() => loaded.push((idx, row)),
                Ok(_) => {}
                Err(e) => {
                    tracing::warn!("catalogue: ard row {idx} failed: {e}");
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

pub(crate) async fn series(
    client: &reqwest::Client,
    b: &Bases,
    id: &str,
) -> Result<SeriesPage, CatError> {
    let base = b.ard.trim_end_matches('/');
    let url = format!(
        "{base}/page-gateway/pages/ard/grouping/{}?seasoned=true",
        percent_encode(id)
    );
    let page = get_json(client, &url).await?;

    let widgets: Vec<&Value> = page["widgets"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|w| !is_variant_list(&b.ard, w))
        .collect();
    let mut season_widgets: Vec<&Value> = widgets
        .iter()
        .copied()
        .filter(|w| w["compilationType"].as_str() == Some("itemsOfSeason"))
        .collect();
    if season_widgets.is_empty() {
        season_widgets = widgets
            .into_iter()
            .filter(|w| w["compilationType"].as_str() == Some("itemsOfShow"))
            .collect();
    }

    let raw_title = text(&page["title"]);
    let fallback_title = season_widgets
        .first()
        .and_then(|w| w["teasers"].as_array()?.first())
        .and_then(|t| t["show"]["title"].as_str())
        .unwrap_or_default();
    let title = main_title(if raw_title.is_empty() {
        fallback_title
    } else {
        &raw_title
    });
    let channel = page["publicationService"]["name"]
        .as_str()
        .map(map_channel)
        .unwrap_or_else(|| "ARD".to_string());
    let show = Show {
        key: make_key(Source::Ard, true, id),
        series: true,
        title: title.clone(),
        subtitle: String::new(),
        description: text(&page["synopsis"]),
        channel,
        image: ard_image(b, &page["image"], LANDSCAPE_WIDTH),
        poster: String::new(),
        duration: 0,
        available_until: None,
        ..Show::default()
    };

    let mut seasons = Vec::new();
    for widget in season_widgets {
        let snum = season_number_param(widget);
        let wtitle = text(&widget["title"]);
        let season_title = if !wtitle.is_empty() {
            wtitle
        } else if let Some(n) = snum {
            format!("Staffel {n}")
        } else {
            title.clone()
        };
        let resolved_snum = snum.or_else(|| season_number_from_title(&season_title));
        let episodes = map_episodes(b, &widget["teasers"], resolved_snum);
        if !episodes.is_empty() {
            seasons.push(Season {
                title: season_title,
                episodes,
            });
        }
    }

    Ok(SeriesPage { show, seasons })
}

pub(crate) async fn video(
    client: &reqwest::Client,
    b: &Bases,
    id: &str,
) -> Result<Video, CatError> {
    let base = b.ard.trim_end_matches('/');
    let url = format!(
        "{base}/page-gateway/pages/ard/item/{}?embedded=true&mcV6=true",
        percent_encode(id)
    );
    let page = get_json(client, &url).await?;

    let player = page["widgets"]
        .as_array()
        .and_then(|ws| {
            ws.iter()
                .find(|w| w["type"].as_str().is_some_and(|t| t.starts_with("player_")))
        })
        .ok_or(CatError::Parse("missing ARD player widget"))?;

    let playback = &player["mediaCollection"]["embedded"];
    if player["blockedByFsk"].as_bool() == Some(true)
        || playback["meta"]["maturityContentRating"]["isBlocked"].as_bool() == Some(true)
    {
        return Err(CatError::NoStream);
    }

    let stream_url = select_stream(b, playback).ok_or(CatError::NoStream)?;
    let subtitles = select_subtitle(b, playback);

    let title = main_title(&text(&player["title"]));
    let raw_series = player["show"]["title"]
        .as_str()
        .or_else(|| playback["meta"]["seriesTitle"].as_str())
        .map(main_title)
        .unwrap_or_default();
    let subtitle = if raw_series == title {
        String::new()
    } else {
        raw_series
    };
    let channel = player["publicationService"]["name"]
        .as_str()
        .or_else(|| page["publicationService"]["name"].as_str())
        .map(map_channel)
        .unwrap_or_else(|| "ARD".to_string());
    let image = [&player["image"], &page["image"]]
        .into_iter()
        .map(|img| ard_image(b, img, LANDSCAPE_WIDTH))
        .find(|u| !u.is_empty())
        .unwrap_or_default();
    let duration = playback["meta"]["durationSeconds"]
        .as_u64()
        .or_else(|| player["duration"].as_u64())
        .unwrap_or(0) as u32;
    let available_until = player["availableTo"]
        .as_str()
        .or_else(|| playback["meta"]["availableTo"].as_str())
        .and_then(parse_iso);
    let series_key = player["show"]["id"]
        .as_str()
        .or_else(|| player["show"]["links"]["target"]["id"].as_str())
        .filter(|sid| is_safe_id(sid))
        .map(|sid| make_key(Source::Ard, true, sid))
        .unwrap_or_default();

    Ok(Video {
        show: Show {
            key: make_key(Source::Ard, false, id),
            series: false,
            title,
            subtitle,
            description: text(&player["synopsis"]),
            channel,
            image,
            poster: String::new(),
            duration,
            available_until,
            ..Show::default()
        },
        url: stream_url,
        subtitles,
        series_key,
    })
}

/// Runs ARD's grouping search, VOD search and exact-title search in parallel (matching `ArdSource.search`).
/// Exact-title search is additive: its failure is logged and does not fail the rest.
pub(crate) async fn search(
    client: &reqwest::Client,
    b: &Bases,
    query: &str,
) -> Result<Vec<Show>, CatError> {
    let base = b.ard.trim_end_matches('/');
    let q = percent_encode(query);
    let series_url = format!(
        "{base}/page-gateway/widgets/ard/search/grouping\
         ?searchString={q}&pageNumber=0&pageSize={SEARCH_PAGE_SIZE}&embedded=true"
    );
    let vod_url = format!(
        "{base}/page-gateway/widgets/ard/search/vod\
         ?searchString={q}&pageNumber=0&pageSize={SEARCH_PAGE_SIZE}&embedded=true"
    );
    let title_url = format!(
        "{base}/search-system/search/vods/ard?query={q}&pageNumber=0&pageSize={MAX_SHOWS_PER_ROW}&platform=MEDIA_THEK"
    );

    let (series_res, vod_res, title_res) = tokio::join!(
        get_json(client, &series_url),
        get_json(client, &vod_url),
        get_json(client, &title_url),
    );
    let series_json = series_res?;
    let vod_json = vod_res?;
    let title_teasers = match title_res {
        Ok(v) => v["teasers"].as_array().cloned().unwrap_or_default(),
        Err(e) => {
            tracing::warn!("catalogue: ard title search failed: {e}");
            Vec::new()
        }
    };

    let mut all = Vec::new();
    if let Some(arr) = series_json["teasers"].as_array() {
        all.extend(arr.iter());
    }
    all.extend(title_teasers.iter());
    if let Some(arr) = vod_json["teasers"].as_array() {
        all.extend(arr.iter());
    }

    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for teaser in all {
        if let Some(show) = map_teaser(b, teaser)
            && seen.insert(show.key.clone())
        {
            out.push(show);
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Mapping & stream selection
// ---------------------------------------------------------------------------

fn map_teasers(b: &Bases, teasers: &Value) -> Vec<Show> {
    let mut seen = HashSet::new();
    teasers
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|t| map_teaser(b, t))
        .filter(|s| seen.insert(s.key.clone()))
        .collect()
}

fn map_teaser(b: &Bases, teaser: &Value) -> Option<Show> {
    let id = teaser["links"]["target"]["id"].as_str()?;
    let href = teaser["links"]["target"]["href"].as_str()?;
    if !is_safe_id(id) || !matches_base(&b.ard, href) {
        return None;
    }
    if teaser["coreAssetType"].as_str() == Some("EXTRA_TRAILER") {
        return None;
    }
    let full_title = teaser["mediumTitle"]
        .as_str()
        .or_else(|| teaser["shortTitle"].as_str())
        .or_else(|| teaser["longTitle"].as_str())?;
    if is_variant_title(full_title) {
        return None;
    }
    // Live teasers are excluded per spec.
    let series = match teaser["type"].as_str()? {
        "show" => true,
        "ondemand" => false,
        "poster" => reqwest::Url::parse(href)
            .ok()
            .and_then(|u| {
                u.path_segments()
                    .map(|mut p| p.any(|seg| seg == "grouping"))
            })
            .unwrap_or(false),
        _ => return None,
    };

    let title = main_title(full_title);
    if title.is_empty() {
        return None;
    }
    let show_title = teaser["show"]["title"].as_str().map(main_title);
    let subtitle = if show_title.as_deref() == Some(title.as_str()) {
        title_addition(full_title)
    } else {
        show_title
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| title_addition(full_title))
    };

    Some(Show {
        key: make_key(Source::Ard, series, id),
        series,
        title,
        subtitle,
        description: String::new(),
        channel: teaser["publicationService"]["name"]
            .as_str()
            .map(map_channel)
            .unwrap_or_default(),
        image: ard_image(b, &teaser["images"]["aspect16x9"], LANDSCAPE_WIDTH),
        poster: ard_image(b, &teaser["images"]["aspect3x4"], PORTRAIT_WIDTH),
        duration: teaser["duration"].as_u64().unwrap_or(0) as u32,
        available_until: if series {
            None
        } else {
            teaser["availableTo"].as_str().and_then(parse_iso)
        },
        ..Show::default()
    })
}

fn map_episodes(b: &Bases, teasers: &Value, season_num: Option<u32>) -> Vec<Show> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for teaser in teasers.as_array().into_iter().flatten() {
        if teaser["coreAssetType"].as_str() != Some("EPISODE") {
            continue;
        }
        let Some(mut show) = map_teaser(b, teaser) else {
            continue;
        };
        if show.series || !seen.insert(show.key.clone()) {
            continue;
        }
        let titles = [
            teaser["longTitle"].as_str(),
            teaser["mediumTitle"].as_str(),
            teaser["shortTitle"].as_str(),
        ];
        let ep_num = titles
            .into_iter()
            .flatten()
            .find_map(extract_episode_number);
        let cleaned = strip_episode_number(&show.title);
        if !cleaned.is_empty() {
            show.title = cleaned;
        }
        show.season = season_num;
        show.episode = ep_num;
        out.push(show);
    }
    out
}

/// Picks the playable URL from ARD's mcV6 playback block (`ArdVersions.standard`):
/// only `stream.kind == "main"` and `audio.kind == "standard"` (never AD or sign language), German (`deu`)
/// preferred, best progressive MP4 up to 1080p preferred over HLS.
fn select_stream(b: &Bases, playback: &Value) -> Option<String> {
    struct Entry {
        mime: String,
        width: u32,
        height: Option<u32>,
        url: String,
    }
    let mut by_lang: BTreeMap<String, Vec<Entry>> = BTreeMap::new();
    for stream in playback["streams"].as_array().into_iter().flatten() {
        if stream["kind"].as_str().unwrap_or("main") != "main" {
            continue;
        }
        for media in stream["media"].as_array().into_iter().flatten() {
            let mime = media["mimeType"].as_str().unwrap_or_default();
            if mime != "video/mp4" && mime != "application/vnd.apple.mpegurl" {
                continue;
            }
            let url = media["url"]
                .as_str()
                .map(|u| safe_url(b, u))
                .unwrap_or_default();
            if url.is_empty() {
                continue;
            }
            let audio = media["audios"].as_array().and_then(|a| a.first());
            let audio_kind = audio.and_then(|a| a["kind"].as_str()).unwrap_or("standard");
            if audio_kind != "standard" {
                continue;
            }
            let lang = audio
                .and_then(|a| a["languageCode"].as_str())
                .unwrap_or("deu")
                .to_string();
            by_lang.entry(lang).or_default().push(Entry {
                mime: mime.to_string(),
                width: media["maxHResolutionPx"].as_u64().unwrap_or(0) as u32,
                height: media["maxVResolutionPx"].as_u64().map(|v| v as u32),
                url,
            });
        }
    }

    let chosen = by_lang
        .remove("deu")
        .or_else(|| by_lang.into_values().next())?;

    // Best progressive MP4 up to 1080p (maxVResolutionPx <= 1080 when present, else maxHResolutionPx <= 1920).
    let best_mp4 = chosen
        .iter()
        .filter(|e| {
            e.mime == "video/mp4"
                && match e.height {
                    Some(h) => h <= 1080,
                    None => e.width <= 1920,
                }
        })
        .max_by_key(|e| (e.height.unwrap_or(0), e.width))
        .map(|e| e.url.clone());

    best_mp4.or_else(|| {
        chosen
            .iter()
            .rev()
            .find(|e| e.mime == "application/vnd.apple.mpegurl")
            .map(|e| e.url.clone())
    })
}

/// Picks a German subtitle URL mpv can read (WebVTT, then SRT; non-CC before CC).
fn select_subtitle(b: &Bases, playback: &Value) -> String {
    let mut best: Option<(u8, String)> = None;
    for sub in playback["subtitles"].as_array().into_iter().flatten() {
        let lang = sub["languageCode"].as_str().unwrap_or("deu");
        if !lang.eq_ignore_ascii_case("deu") && !lang.eq_ignore_ascii_case("de") {
            continue;
        }
        let cc_penalty: u8 = u8::from(sub["kind"].as_str() == Some("closed-captions"));
        for src in sub["sources"].as_array().into_iter().flatten() {
            let fmt_rank = match src["kind"].as_str().unwrap_or_default() {
                "webvtt" => 0,
                "srt" => 1,
                _ => continue,
            };
            let url = src["url"]
                .as_str()
                .map(|u| safe_url(b, u))
                .unwrap_or_default();
            if url.is_empty() {
                continue;
            }
            let rank = fmt_rank * 2 + cc_penalty;
            if best.as_ref().is_none_or(|(r, _)| rank < *r) {
                best = Some((rank, url));
            }
        }
    }
    best.map(|(_, u)| u).unwrap_or_default()
}

fn is_variant_list(ard_base: &str, widget: &Value) -> bool {
    let Some(href) = widget["links"]["self"]["href"].as_str() else {
        return true;
    };
    if !matches_base(ard_base, href) {
        return true;
    }
    let Ok(url) = reqwest::Url::parse(href) else {
        return true;
    };
    url.query_pairs()
        .any(|(k, v)| VARIANT_PARAMS.contains(&k.as_ref()) && v == "true")
}

fn season_number_param(widget: &Value) -> Option<u32> {
    let href = widget["links"]["self"]["href"].as_str()?;
    let url = reqwest::Url::parse(href).ok()?;
    url.query_pairs()
        .find(|(k, _)| k == "seasonNumber")
        .and_then(|(_, v)| v.parse().ok())
}

/// Parses `(S01/E03)` or leading `Folge 3` (matching `ArdSeasonMapping.episodeNumber`).
fn extract_episode_number(title: &str) -> Option<u32> {
    if let Some(ep) = find_season_episode_tag(title).map(|(_, _, ep)| ep) {
        return Some(ep);
    }
    if let Some(rest) = title.strip_prefix("Folge ") {
        let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
        if let Ok(n) = digits.parse() {
            return Some(n);
        }
    }
    None
}

/// Finds `(S<digits>/E<digits>)` and returns `(byte_start, byte_end, episode_number)`.
fn find_season_episode_tag(s: &str) -> Option<(usize, usize, u32)> {
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'(' && i + 4 < bytes.len() && bytes[i + 1] == b'S' {
            let mut j = i + 2;
            let s_start = j;
            while j < bytes.len() && bytes[j].is_ascii_digit() {
                j += 1;
            }
            if j > s_start && j + 2 < bytes.len() && bytes[j] == b'/' && bytes[j + 1] == b'E' {
                j += 2;
                let e_start = j;
                while j < bytes.len() && bytes[j].is_ascii_digit() {
                    j += 1;
                }
                if j > e_start
                    && j < bytes.len()
                    && bytes[j] == b')'
                    && let Ok(ep) = s[e_start..j].parse()
                {
                    return Some((i, j + 1, ep));
                }
            }
        }
        i += 1;
    }
    None
}

/// Removes leading `"Folge 3: "` / `"Folge 3 - "` and trailing/inline `" (S05/E03)"` so titles stay clean.
fn strip_episode_number(title: &str) -> String {
    let mut s = title.to_string();
    if let Some(rest) = s.strip_prefix("Folge ") {
        let digits_len = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digits_len > 0 {
            let after_num = rest[digits_len..].trim_start();
            if let Some(sep) = after_num.chars().next()
                && matches!(sep, ':' | '·' | '|' | '–' | '-')
            {
                s = after_num[sep.len_utf8()..].trim_start().to_string();
            }
        }
    }
    while let Some((start, end, _)) = find_season_episode_tag(&s) {
        let before = s[..start].trim_end();
        let after = s[end..].trim_start();
        s = if before.is_empty() || after.is_empty() {
            format!("{before}{after}")
        } else {
            format!("{before} {after}")
        };
    }
    s.trim().to_string()
}

fn main_title(full: &str) -> String {
    full.split(" | ").next().unwrap_or(full).trim().to_string()
}

fn title_addition(full: &str) -> String {
    full.split_once(" | ")
        .map(|(_, rest)| rest.trim().to_string())
        .unwrap_or_default()
}

fn ard_image(b: &Bases, image: &Value, width: &str) -> String {
    image["src"]
        .as_str()
        .map(|src| safe_url(b, &src.replace("{width}", width)))
        .unwrap_or_default()
}

/// Normalises ARD publisher names (`"Das Erste"` -> `"ARD"`, `"WDR Fernsehen"` -> `"WDR"`, …).
fn map_channel(publisher: &str) -> String {
    let simplify = |s: &str| {
        s.to_lowercase()
            .chars()
            .filter(|c| !matches!(c, ' ' | '-'))
            .collect::<String>()
    };
    let mut name = simplify(publisher);
    if let Some(stripped) = name.strip_suffix("fernsehen") {
        name = stripped.to_string();
    }
    match name.as_str() {
        "daserste" => "ARD".to_string(),
        "arte" => "ARTE".to_string(),
        "funk" => "Funk.net".to_string(),
        "radiobremen" => "rbtv".to_string(),
        _ => CHANNELS
            .iter()
            .find(|c| simplify(c) == name)
            .map(|c| (*c).to_string())
            .unwrap_or_else(|| publisher.to_string()),
    }
}

/// Replaces or appends query parameters on an existing URL, preserving any other parameters.
fn set_query_params(raw: &str, params: &[(&str, &str)]) -> String {
    let Ok(mut url) = reqwest::Url::parse(raw) else {
        return raw.to_string();
    };
    let existing: Vec<(String, String)> = url
        .query_pairs()
        .filter(|(k, _)| !params.iter().any(|(pk, _)| pk == k))
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    let mut query = String::new();
    for (k, v) in existing
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .chain(params.iter().copied())
    {
        if !query.is_empty() {
            query.push('&');
        }
        query.push_str(&percent_encode(k));
        query.push('=');
        query.push_str(&percent_encode(v));
    }
    url.set_query(if query.is_empty() { None } else { Some(&query) });
    url.into()
}
