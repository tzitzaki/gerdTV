//! ARTE Mediathek catalogue client (after Zapp Next, github.com/YONN2222/zapp-next-ios, GPL-3.0).
//!
//! Talks to `api.arte.tv/api/emac/v4/de/web` (pages, collections, search) and
//! `api.arte.tv/api/player/v2/config/de` (streams). No API key or login is required.

use super::{
    Bases, CatError, MAX_SHOWS_PER_ROW, Page, Season, SeriesPage, Show, Source, SourceRow, Video,
    choose_rows, get_json, is_safe_id, make_key, now_utc, parse_iso, percent_encode, row_group,
    safe_url, season_number_from_title, text,
};
use serde_json::Value;

// ARTE's image server only accepts fixed dimensions; 768x432 is the 16:9 card size and 300x450 its 2:3 portrait.
const LANDSCAPE_SIZE: &str = "768x432";
const PORTRAIT_SIZE: &str = "300x450";

const SKIPPED_TEMPLATES: &[&str] = &["slider-square", "single-newsletter", "text-linear"];
const PERSONAL_ZONES: &[&str] = &["favorites", "resume-watching"];
const COLLECTION_KINDS: &[&str] = &["TV_SERIES", "MAGAZINE", "TOPIC"];

pub(crate) async fn page(
    client: &reqwest::Client,
    b: &Bases,
    page: Page,
) -> Result<Vec<SourceRow>, CatError> {
    let code = match page {
        // ARTE has no dedicated kids page; only kids rows are kept below.
        Page::Home | Page::Kids => "HOME",
        Page::Series => "SER",
        Page::Films => "CIN",
        Page::Documentaries => "DOR",
    };
    let base = b.arte.trim_end_matches('/');
    let url = format!("{base}/api/emac/v4/de/web/pages/{code}/");
    let answer = get_json(client, &url).await?;

    let mut rows: Vec<SourceRow> = answer["zones"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|z| map_zone(b, z))
        .collect();
    if page == Page::Kids {
        rows.retain(|r| row_group(&r.title, &r.id).is_some_and(|(k, _)| k == "kids"));
    }
    Ok(choose_rows(
        rows,
        page,
        |r| r.title.as_str(),
        |r| r.id.as_str(),
    ))
}

pub(crate) async fn series(
    client: &reqwest::Client,
    b: &Bases,
    id: &str,
) -> Result<SeriesPage, CatError> {
    let base = b.arte.trim_end_matches('/');
    let url = format!(
        "{base}/api/emac/v4/de/web/collections/{}/",
        percent_encode(id)
    );
    let collection = get_json(client, &url).await?;
    let zones = collection["zones"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or(&[]);

    let header = zones
        .iter()
        .find(|z| {
            z["code"]
                .as_str()
                .is_some_and(|c| c.starts_with("collection_content_"))
        })
        .and_then(|z| z["content"]["data"].as_array()?.first());

    let header_title = header.map(|h| text(&h["title"])).unwrap_or_default();
    let show = Show {
        key: make_key(Source::Arte, true, id),
        series: true,
        title: header_title.clone(),
        subtitle: header.map(|h| text(&h["subtitle"])).unwrap_or_default(),
        description: header
            .map(|h| text(&h["shortDescription"]))
            .unwrap_or_default(),
        channel: "ARTE".to_string(),
        image: header
            .and_then(|h| h["mainImage"]["url"].as_str())
            .map(|u| arte_image(b, u, LANDSCAPE_SIZE))
            .unwrap_or_default(),
        poster: String::new(),
        duration: 0,
        available_until: None,
        ..Show::default()
    };

    let zones_with_videos: Vec<&Value> = zones
        .iter()
        .filter(|z| {
            z["content"]["data"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|t| t["kind"]["code"].as_str() == Some("SHOW"))
        })
        .collect();
    let subcollections: Vec<&Value> = zones_with_videos
        .iter()
        .copied()
        .filter(|z| is_season_zone(z))
        .collect();
    let chosen_zones = if !subcollections.is_empty() {
        subcollections
    } else {
        zones_with_videos
            .into_iter()
            .filter(|z| {
                z["code"]
                    .as_str()
                    .is_some_and(|c| c.starts_with("collection_videos_"))
            })
            .collect()
    };

    let mut seasons = Vec::new();
    for zone in chosen_zones {
        let ztitle = if is_season_zone(zone) {
            text(&zone["title"])
        } else {
            header_title.clone()
        };
        let season_title = if ztitle.is_empty() {
            header_title.clone()
        } else {
            ztitle
        };
        let snum = season_number_from_title(&season_title);
        let episodes: Vec<Show> = zone["content"]["data"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|t| map_episode(b, t, snum))
            .collect();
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
    let base = b.arte.trim_end_matches('/');
    let url = format!("{base}/api/player/v2/config/de/{}", percent_encode(id));
    let config = get_json(client, &url).await?;
    let attrs = config
        .pointer("/data/attributes")
        .filter(|v| v.is_object())
        .ok_or(CatError::Parse("missing ARTE player attributes"))?;

    if attrs.pointer("/restriction/geoblocking/restrictedArea") == Some(&Value::Bool(true)) {
        return Err(CatError::NoStream);
    }
    if is_outside_timeslot(&attrs["restriction"]["timeSlot"], now_utc()) {
        return Err(CatError::NoStream);
    }

    let stream_url = select_stream(b, &attrs["streams"]).ok_or(CatError::NoStream)?;
    let meta = &attrs["metadata"];
    let title = text(&meta["title"]);
    if title.is_empty() {
        return Err(CatError::Parse("missing ARTE video title"));
    }
    let image = meta["images"]
        .as_array()
        .and_then(|imgs| imgs.first())
        .and_then(|img| img["url"].as_str())
        .or_else(|| meta["mainImage"]["url"].as_str())
        .map(|u| arte_image(b, u, LANDSCAPE_SIZE))
        .unwrap_or_default();
    let series_key = meta["parentCollectionId"]
        .as_str()
        .or_else(|| meta["collectionId"].as_str())
        .filter(|cid| is_safe_id(cid))
        .map(|cid| make_key(Source::Arte, true, cid))
        .unwrap_or_default();

    Ok(Video {
        show: Show {
            key: make_key(Source::Arte, false, id),
            series: false,
            title,
            subtitle: text(&meta["subtitle"]),
            description: text(&meta["description"]),
            channel: "ARTE".to_string(),
            image,
            poster: String::new(),
            duration: meta["duration"]["seconds"].as_u64().unwrap_or(0) as u32,
            available_until: attrs["rights"]["end"].as_str().and_then(parse_iso),
            ..Show::default()
        },
        url: stream_url,
        // ARTE bundles WebVTT subtitle tracks inside its HLS master playlist.
        subtitles: String::new(),
        series_key,
    })
}

pub(crate) async fn search(
    client: &reqwest::Client,
    b: &Bases,
    query: &str,
) -> Result<Vec<Show>, CatError> {
    let base = b.arte.trim_end_matches('/');
    let url = format!(
        "{base}/api/emac/v4/de/web/pages/SEARCH/?page=1&query={}",
        percent_encode(query)
    );
    let page = get_json(client, &url).await?;
    Ok(page["zones"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|z| z["content"]["data"].as_array().into_iter().flatten())
        .filter_map(|t| map_teaser(b, t, false))
        .collect())
}

// ---------------------------------------------------------------------------
// Mapping & stream selection
// ---------------------------------------------------------------------------

fn map_zone(b: &Bases, zone: &Value) -> Option<SourceRow> {
    let template = zone["displayOptions"]["template"]
        .as_str()
        .unwrap_or_default();
    let code = zone["code"].as_str().unwrap_or_default();
    if SKIPPED_TEMPLATES.contains(&template)
        || template.starts_with("event-")
        || PERSONAL_ZONES.contains(&code)
    {
        return None;
    }
    let with_portrait = template.ends_with("portrait");
    let mut shows: Vec<Show> = zone["content"]["data"]
        .as_array()?
        .iter()
        .filter_map(|t| map_teaser(b, t, with_portrait))
        .collect();
    shows.truncate(MAX_SHOWS_PER_ROW);
    let title = text(&zone["title"]);
    if code.is_empty() || title.is_empty() || shows.is_empty() {
        return None;
    }
    Some(SourceRow {
        id: code.to_string(),
        title,
        shows,
    })
}

fn map_teaser(b: &Bases, teaser: &Value, with_portrait: bool) -> Option<Show> {
    let kind_code = teaser["kind"]["code"].as_str().unwrap_or_default();
    let is_collection = teaser["kind"]["isCollection"].as_bool() == Some(true);
    let series = if kind_code == "SHOW" && !is_collection {
        false
    } else if COLLECTION_KINDS.contains(&kind_code) && is_collection {
        true
    } else {
        return None;
    };

    let id = teaser["programId"].as_str()?;
    let title = text(&teaser["title"]);
    if !is_safe_id(id) || title.is_empty() {
        return None;
    }
    let img_tpl = teaser["mainImage"]["url"].as_str();
    Some(Show {
        key: make_key(Source::Arte, series, id),
        series,
        title,
        subtitle: text(&teaser["subtitle"]),
        description: text(&teaser["shortDescription"]),
        channel: "ARTE".to_string(),
        image: img_tpl
            .map(|u| arte_image(b, u, LANDSCAPE_SIZE))
            .unwrap_or_default(),
        poster: if with_portrait {
            img_tpl
                .map(|u| arte_image(b, u, PORTRAIT_SIZE))
                .unwrap_or_default()
        } else {
            String::new()
        },
        duration: teaser["duration"].as_u64().unwrap_or(0) as u32,
        available_until: teaser["availability"]["end"].as_str().and_then(parse_iso),
        ..Show::default()
    })
}

fn map_episode(b: &Bases, teaser: &Value, season_num: Option<u32>) -> Option<Show> {
    let mut show = map_teaser(b, teaser, false)?;
    if show.series {
        return None;
    }
    let ep_num = teaser["episodeInfo"]["episode"].as_u64().map(|n| n as u32);
    // Numbered ARTE episodes carry the series name in `title` and their own title in `subtitle`.
    if ep_num.is_some() && !show.subtitle.is_empty() {
        show.title = std::mem::take(&mut show.subtitle);
    }
    show.subtitle.clear();
    show.season = season_num;
    show.episode = ep_num;
    Some(show)
}

fn is_season_zone(zone: &Value) -> bool {
    zone["code"]
        .as_str()
        .is_some_and(|c| c.starts_with("collection_subcollection_"))
}

fn is_outside_timeslot(slot: &Value, now: i64) -> bool {
    let Some(start) = slot["startDate"].as_str().and_then(parse_iso) else {
        return false;
    };
    let Some(end) = slot["endDate"].as_str().and_then(parse_iso) else {
        return false;
    };
    now < start || now > end
}

/// Picks the best ARTE stream (`ArteMediaSelection`): German non-AD audio first, then German subtitles, then other
/// non-AD versions, broken by `slot`. Pure audio-description or sign-language streams are never returned.
fn select_stream(b: &Bases, streams: &Value) -> Option<String> {
    let mut candidates: Vec<(u8, i64, String)> = Vec::new();
    for stream in streams.as_array().into_iter().flatten() {
        let url = stream["url"]
            .as_str()
            .map(|u| safe_url(b, u))
            .unwrap_or_default();
        if url.is_empty() {
            continue;
        }
        let versions = stream["versions"]
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        if !versions.is_empty() && versions.iter().all(is_ad_or_sign_version) {
            continue;
        }
        let rank = if versions
            .iter()
            .any(|v| v["audioLanguage"].as_str() == Some("de") && !is_ad_or_sign_version(v))
        {
            0
        } else if versions
            .iter()
            .any(|v| v["subtitleLanguage"].as_str() == Some("de") && !is_ad_or_sign_version(v))
        {
            1
        } else {
            2
        };
        let slot = stream["slot"].as_i64().unwrap_or(0);
        candidates.push((rank, slot, url));
    }
    candidates.sort_by_key(|(rank, slot, _)| (*rank, *slot));
    candidates.into_iter().next().map(|(_, _, url)| url)
}

fn is_ad_or_sign_version(v: &Value) -> bool {
    if v["audioDescription"].as_bool() == Some(true) {
        return true;
    }
    let code = v["code"].as_str().unwrap_or_default();
    code.contains("AD") || code.contains("DGS") || code.contains("LSF")
}

fn arte_image(b: &Bases, template: &str, size: &str) -> String {
    safe_url(b, &template.replace("__SIZE__", size))
}
