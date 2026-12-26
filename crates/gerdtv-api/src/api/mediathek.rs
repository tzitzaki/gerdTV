//! Bridge surface for the Mediathek: the broadcasters' own catalogue (gerdtv_core::catalogue: pages, series, videos),
//! the films of MediathekView's list (gerdtv_core::mediathek) and what the user keeps of both (kept_shows.rs).
//! (`tile`: Dart has `show` as a keyword.) Every key here is an item key (`mediathek:<source>:<series|video>:<id>`), as in resume, My list and downloads.

use super::library::Library;
use gerdtv_core::kept_shows::{KeptList, PREFIX};
use gerdtv_core::{catalogue as core, mediathek};

/// One film of MediathekView's list; `url` plays in the player, `website` is its page at the broadcaster.
pub struct MediathekFilm {
    pub id: String,
    pub channel: String,
    pub topic: String,
    pub title: String,
    pub description: String,
    /// Broadcast time, UTC seconds.
    pub timestamp: i64,
    pub duration: u32,
    pub url: String,
    pub website: String,
}

/// The catalogue's pages.
pub enum MtPage {
    Home,
    Series,
    Films,
    Documentaries,
    Kids,
}

/// A series or a video as its tile shows it.
#[derive(Clone)]
pub struct MtShow {
    pub key: String,
    pub series: bool,
    pub title: String,
    pub subtitle: String,
    pub description: String,
    /// "WDR", "ZDFneo", "ARTE".
    pub channel: String,
    /// 16:9 and portrait pictures, "" when none.
    pub image: String,
    pub poster: String,
    /// Seconds, 0 unknown.
    pub duration: u32,
    /// The last moment it can be watched, UTC seconds.
    pub available_until: Option<i64>,
    pub season: Option<u32>,
    pub episode: Option<u32>,
    /// Its video's address when that is known already (a film of MediathekView's list); else `mt_video` finds it.
    pub url: String,
    /// An episode from its series' page: the series' key; "" for anything else.
    pub part_of: String,
}

pub struct MtRow {
    pub title: String,
    pub shows: Vec<MtShow>,
}

pub struct MtSeason {
    pub title: String,
    pub episodes: Vec<MtShow>,
}

pub struct MtSeries {
    pub tile: MtShow,
    pub seasons: Vec<MtSeason>,
}

/// What plays a video.
pub struct MtVideo {
    pub tile: MtShow,
    pub url: String,
    /// A German subtitle file, "" when none.
    pub subtitles: String,
}

/// The user's lists of Mediathek titles.
pub enum MtList {
    Started,
    Watchlist,
    Followed,
}

/// A kept title and where it was left (seconds; 0 and 0: not started).
pub struct MtKept {
    pub tile: MtShow,
    pub position: u32,
    pub duration: u32,
}

/// New episodes of a followed series: the newest one's title and how many.
pub struct NewEpisodes {
    pub series_key: String,
    pub series: String,
    pub episode: String,
    pub count: u32,
}

impl From<core::Show> for MtShow {
    fn from(s: core::Show) -> Self {
        MtShow {
            key: format!("{PREFIX}{}", s.key),
            series: s.series,
            title: s.title,
            subtitle: s.subtitle,
            description: s.description,
            channel: s.channel,
            image: s.image,
            poster: s.poster,
            duration: s.duration,
            available_until: s.available_until,
            season: s.season,
            episode: s.episode,
            url: s.url,
            part_of: match s.part_of.as_str() {
                "" => s.part_of,
                key => format!("{PREFIX}{key}"),
            },
        }
    }
}

impl From<MtShow> for core::Show {
    fn from(s: MtShow) -> Self {
        core::Show {
            key: bare(&s.key).to_string(),
            series: s.series,
            title: s.title,
            subtitle: s.subtitle,
            description: s.description,
            channel: s.channel,
            image: s.image,
            poster: s.poster,
            duration: s.duration,
            available_until: s.available_until,
            season: s.season,
            episode: s.episode,
            url: s.url,
            part_of: bare(&s.part_of).to_string(),
        }
    }
}

/// The catalogue's own key of an item key.
fn bare(key: &str) -> &str {
    key.strip_prefix(PREFIX).unwrap_or(key)
}

fn shows(list: Vec<core::Show>) -> Vec<MtShow> {
    list.into_iter().map(MtShow::from).collect()
}

/// Points the catalogue at a mock for this process (the integration tests' panel).
#[flutter_rust_bridge::frb(sync)]
pub fn set_mediathek_base(url: String) {
    core::set_base(&url);
}

/// A page's rows, the three broadcasters' joined; one that doesn't answer is left out.
pub async fn mt_page(page: MtPage) -> Result<Vec<MtRow>, String> {
    let page = match page {
        MtPage::Home => core::Page::Home,
        MtPage::Series => core::Page::Series,
        MtPage::Films => core::Page::Films,
        MtPage::Documentaries => core::Page::Documentaries,
        MtPage::Kids => core::Page::Kids,
    };
    let rows = core::page(&core::Bases::default(), page)
        .await
        .map_err(|e| e.to_string())?;
    Ok(rows
        .into_iter()
        .map(|r| MtRow {
            title: r.title,
            shows: shows(r.shows),
        })
        .collect())
}

pub async fn mt_series(key: String) -> Result<MtSeries, String> {
    let s = core::series(&core::Bases::default(), bare(&key))
        .await
        .map_err(|e| e.to_string())?;
    Ok(MtSeries {
        tile: s.show.into(),
        seasons: s
            .seasons
            .into_iter()
            .map(|s| MtSeason {
                title: s.title,
                episodes: shows(s.episodes),
            })
            .collect(),
    })
}

/// A video's address, asked just before it plays or is downloaded.
pub async fn mt_video(key: String) -> Result<MtVideo, String> {
    let v = core::video(&core::Bases::default(), bare(&key))
        .await
        .map_err(|e| e.to_string())?;
    Ok(MtVideo {
        tile: v.show.into(),
        url: v.url,
        subtitles: v.subtitles,
    })
}

/// Series and videos of the three catalogues, the best matches first.
pub async fn mt_search(query: String) -> Result<Vec<MtShow>, String> {
    core::search(&core::Bases::default(), &query)
        .await
        .map(shows)
        .map_err(|e| e.to_string())
}

impl Library {
    /// Keeps what the title's tile shows; before it goes on a list or starts playing.
    pub fn mt_keep(&self, tile: MtShow) -> Result<(), String> {
        self.0.keep_show(&tile.into()).map_err(|e| e.to_string())
    }

    /// The episode after this one in its series, named and kept like one started there; None after the last.
    pub async fn mt_next(&self, key: String) -> Result<Option<MtShow>, String> {
        self.0
            .next_show(&core::Bases::default(), &key)
            .await
            .map(|n| n.map(MtShow::from))
            .map_err(|e| e.to_string())
    }

    /// The user's Mediathek titles on `list`: started ones last watched first, My list newest first, followed series
    /// by name.
    pub fn mt_kept(&self, list: MtList) -> Result<Vec<MtKept>, String> {
        let list = match list {
            MtList::Started => KeptList::Started,
            MtList::Watchlist => KeptList::Watchlist,
            MtList::Followed => KeptList::Followed,
        };
        let kept = self.0.kept_shows(list).map_err(|e| e.to_string())?;
        Ok(kept
            .into_iter()
            .map(|k| MtKept {
                tile: k.show.into(),
                position: k.position,
                duration: k.duration,
            })
            .collect())
    }

    /// The followed series' item keys, the provider's and the Mediathek's.
    #[flutter_rust_bridge::frb(sync)]
    pub fn series_follows(&self) -> Result<Vec<String>, String> {
        self.0
            .follows_of(gerdtv_core::db::Follow::Series)
            .map_err(|e| e.to_string())
    }

    /// The Mediathek searches shown as rows, by name.
    #[flutter_rust_bridge::frb(sync)]
    pub fn mt_searches(&self) -> Result<Vec<String>, String> {
        self.0
            .follows_of(gerdtv_core::db::Follow::Search)
            .map_err(|e| e.to_string())
    }

    /// Looks at every followed series, the provider's and the Mediathek's, for episodes new since this device's last
    /// look.
    pub async fn check_follows(&self) -> Result<Vec<NewEpisodes>, String> {
        let found = self
            .0
            .check_follows(&core::Bases::default())
            .await
            .map_err(|e| e.to_string())?;
        Ok(found
            .into_iter()
            .map(|n| NewEpisodes {
                series_key: n.series_key,
                series: n.series,
                episode: n.episode,
                count: n.count as u32,
            })
            .collect())
    }
}

/// Films matching `query` in title or programme (empty: the newest), of one broadcaster when `channel` is set,
/// newest first; `size` films from `offset`.
pub async fn mediathek_search(
    query: String,
    channel: Option<String>,
    offset: u32,
    size: u32,
) -> Result<Vec<MediathekFilm>, String> {
    let films = mediathek::search(mediathek::BASE, &query, channel.as_deref(), offset, size)
        .await
        .map_err(|e| e.to_string())?;
    Ok(films
        .into_iter()
        .map(|f| MediathekFilm {
            id: f.id,
            channel: f.channel,
            topic: f.topic,
            title: f.title,
            description: f.description,
            timestamp: f.timestamp,
            duration: f.duration,
            url: f.url,
            website: f.website,
        })
        .collect())
}
