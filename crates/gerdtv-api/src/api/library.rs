//! Bridge surface for profiles and the library (logic: gerdtv_core::library). Errors cross as messages that are
//! already free of credentials (gerdtv_core redacts at the source).

use gerdtv_core::db::{Follow, Kind as CoreKind, Mood as CoreMood, Sort, UserList};
use gerdtv_core::library as core;
use std::collections::HashMap;
use std::path::PathBuf;

pub enum ItemKind {
    Live,
    Movie,
    Episode,
    Series,
}

fn to_core(k: ItemKind) -> CoreKind {
    match k {
        ItemKind::Live => CoreKind::Live,
        ItemKind::Movie => CoreKind::Movie,
        ItemKind::Episode => CoreKind::Episode,
        ItemKind::Series => CoreKind::Series,
    }
}

fn from_core(k: CoreKind) -> ItemKind {
    match k {
        CoreKind::Live => ItemKind::Live,
        CoreKind::Movie => ItemKind::Movie,
        CoreKind::Episode => ItemKind::Episode,
        CoreKind::Series => ItemKind::Series,
    }
}

/// Which programmes a search lists (core `epg::When`): running, still to come, or ended.
pub enum ProgrammeWhen {
    Live,
    Upcoming,
    Earlier,
}

pub enum SourceKind {
    Xtream,
    M3uUrl,
    M3uFile,
    /// No provider yet (setup skipped).
    None,
}

/// A profile's non-secret settings (secrets stay in the app's secure storage).
pub struct ProfileInfo {
    pub id: String,
    pub name: String,
    pub source: SourceKind,
    pub server: String,
    pub user_agent: String,
    pub max_connections: Option<u32>,
}

impl From<core::Profile> for ProfileInfo {
    fn from(p: core::Profile) -> Self {
        ProfileInfo {
            id: p.id,
            name: p.name,
            source: match p.source {
                core::SourceKind::Xtream => SourceKind::Xtream,
                core::SourceKind::M3uUrl => SourceKind::M3uUrl,
                core::SourceKind::M3uFile => SourceKind::M3uFile,
                core::SourceKind::None => SourceKind::None,
            },
            server: p.server,
            user_agent: p.user_agent,
            max_connections: p.max_connections,
        }
    }
}

fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

pub fn list_profiles(dir: String) -> Result<Vec<ProfileInfo>, String> {
    Ok(core::load_profiles(&PathBuf::from(dir))
        .map_err(err)?
        .into_iter()
        .map(Into::into)
        .collect())
}

/// An app-wide setting (`<dir>/app.json`, not per profile), or None when never set.
#[flutter_rust_bridge::frb(sync)]
pub fn app_setting(dir: String, key: String) -> Result<Option<String>, String> {
    core::app_setting(&PathBuf::from(dir), &key).map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_app_setting(dir: String, key: String, value: String) -> Result<(), String> {
    core::set_app_setting(&PathBuf::from(dir), &key, &value).map_err(err)
}

impl From<ProfileInfo> for core::Profile {
    fn from(profile: ProfileInfo) -> Self {
        core::Profile {
            id: profile.id,
            name: profile.name,
            source: match profile.source {
                SourceKind::Xtream => core::SourceKind::Xtream,
                SourceKind::M3uUrl => core::SourceKind::M3uUrl,
                SourceKind::M3uFile => core::SourceKind::M3uFile,
                SourceKind::None => core::SourceKind::None,
            },
            server: profile.server,
            user_agent: profile.user_agent,
            max_connections: profile.max_connections,
            updated_at: 0,
            account: String::new(),
            removed_at: 0,
        }
    }
}

/// Adds (empty id) or replaces a profile; returns it with its id.
pub fn save_profile(dir: String, profile: ProfileInfo) -> Result<ProfileInfo, String> {
    Ok(core::save_profile(&PathBuf::from(dir), profile.into())
        .map_err(err)?
        .into())
}

/// Tests a login without storing anything (Settings → Streaming → Edit saves only a working one).
pub async fn check_login(profile: ProfileInfo, secrets: Vec<String>) -> Result<(), String> {
    core::check_login(&profile.into(), &secrets)
        .await
        .map_err(err)
}

/// A profile folded into another of the same account ([fold_duplicates]).
pub struct FoldedProfile {
    pub from: String,
    pub into: String,
    /// `from` had the newest settings, which `into` now has: its login replaces `into`'s (the password may differ).
    pub newest: bool,
}

/// Self-heal at start (core `fold_duplicates`): profiles of one account under several ids become one; `logins` are
/// the stored logins by profile id. The app moves each `from`'s secrets to its `into`.
pub fn fold_duplicates(
    dir: String,
    logins: HashMap<String, Vec<String>>,
) -> Result<Vec<FoldedProfile>, String> {
    let logins = logins.into_iter().collect();
    Ok(core::fold_duplicates(&PathBuf::from(dir), &logins)
        .map_err(err)?
        .into_iter()
        .map(|(from, into, newest)| FoldedProfile { from, into, newest })
        .collect())
}

/// Removes a profile; one with a provider stays as a removal mark, so the removal reaches the other devices.
pub fn delete_profile(dir: String, id: String) -> Result<(), String> {
    core::delete_profile(&PathBuf::from(dir), &id).map_err(err)
}

/// Removes a profile whose first sync failed, without a removal mark (core `discard_profile`): it never reached
/// another device, and a mark would remove its account's copies there.
pub fn discard_profile(dir: String, id: String) -> Result<(), String> {
    core::discard_profile(&PathBuf::from(dir), &id).map_err(err)
}

// The struct-level attribute lets frb read the fields' defaults (and strips them for rustc).
#[flutter_rust_bridge::frb(non_opaque)]
pub struct CategoryInfo {
    pub id: String,
    pub name: String,
    pub count: u32,
    /// The name for showing ("VOD AT | Drama" is "Drama", tracking::group_parts) and its country ("AT", else "").
    /// Defaults so callers in Dart (tests' fakes) may leave them out; empty `title` means show `name`.
    #[frb(default = "")]
    pub title: String,
    #[frb(default = "")]
    pub country: String,
}

/// A group narrowed to one genre or decade, as the group id `items` takes (core library.rs FACET).
fn facet_id(facet: &str, value: &str, category: &str) -> String {
    let sep = core::FACET_SEP;
    format!("{}{facet}{sep}{value}{sep}{category}", core::FACET)
}

/// One letter of the A–Z rail ([Library::group_letters]).
pub struct LetterInfo {
    pub letter: String,
    pub offset: u32,
}

impl CategoryInfo {
    fn new(id: String, name: String, count: u32) -> Self {
        let (title, country) = gerdtv_core::tracking::group_parts(&name);
        CategoryInfo {
            id,
            name,
            count,
            title,
            country,
        }
    }
}

/// A movie's or series' page details (gerdtv_core::xtream::Details); empty strings and None where the panel has
/// nothing.
pub struct ItemDetails {
    pub plot: String,
    pub genre: String,
    pub cast: String,
    pub director: String,
    pub release: String,
    pub duration_secs: Option<u32>,
    pub rating: Option<f64>,
    pub backdrop: String,
    /// The trailer's YouTube video id, "" when there is none.
    pub trailer: String,
    /// Directors and leading cast with TMDB ids (their pages: LibraryApi::person); empty without TMDB.
    pub people: Vec<PersonInfo>,
}

/// Skip segments of an episode (gerdtv_core::segments): recap and intro windows and where the end credits start,
/// all in milliseconds from the start of the stream (None when unknown).
pub struct SegmentsInfo {
    pub recap_start_ms: Option<i64>,
    pub recap_end_ms: Option<i64>,
    pub intro_start_ms: Option<i64>,
    pub intro_end_ms: Option<i64>,
    pub credits_ms: Option<i64>,
}

/// A movie's collection (TMDB): its name and its films that the catalogue has, oldest first, this one included.
pub struct CollectionInfo {
    pub name: String,
    pub items: Vec<ItemInfo>,
}

/// Where to watch a title (JustWatch's data through TMDB): TMDB's watch page and the services.
pub struct WatchInfo {
    pub link: String,
    pub services: Vec<WatchService>,
}

/// A streaming service: its name, logo URL and `kind` ("stream", "rent" or "buy").
pub struct WatchService {
    pub name: String,
    pub logo: String,
    pub kind: String,
}

/// Someone on a page: TMDB's person id, the name, and the role (the job for directors, else the character).
pub struct PersonInfo {
    pub id: i64,
    pub name: String,
    pub role: String,
}

impl From<gerdtv_core::tmdb::Person> for PersonInfo {
    fn from(p: gerdtv_core::tmdb::Person) -> Self {
        PersonInfo {
            id: p.id as i64,
            name: p.name,
            role: p.role,
        }
    }
}

/// People by name (TMDB, the search everywhere page): `role` is what they're known for ("Acting").
pub async fn tmdb_people(tmdb_key: String, query: String) -> Result<Vec<PersonInfo>, String> {
    let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
    Ok(t.people(&query)
        .await
        .map_err(|e| e.to_string())?
        .into_iter()
        .map(PersonInfo::from)
        .collect())
}

/// One recording; `state`: scheduled, recording, done, refused, failed or skipped.
pub struct RecordingInfo {
    pub id: i64,
    pub item_key: String,
    pub title: String,
    /// UTC seconds, lead and lag included.
    pub start: i64,
    pub stop: i64,
    pub state: String,
    /// A path, or (Android) the document's content URI.
    pub file: String,
    pub message: String,
    pub bytes: u64,
}

/// One download; `state`: queued, running, paused (by the user), done, refused or failed.
#[flutter_rust_bridge::frb(non_opaque)]
pub struct DownloadInfo {
    pub key: String,
    /// An episode (then its series' key, '' for M3U groups without one, name and numbers), else a movie or a catch-up
    /// programme.
    pub episode: bool,
    #[frb(default = "")]
    pub series_key: String,
    #[frb(default = "")]
    pub series: String,
    #[frb(default = 0)]
    pub season: u32,
    #[frb(default = 0)]
    pub number: u32,
    pub title: String,
    pub logo: String,
    #[frb(default = "")]
    pub plot: String,
    /// '' the provider; `until:<unix seconds>` a catch-up programme's end; else another device's address.
    #[frb(default = "")]
    pub source: String,
    #[frb(default = "queued")]
    pub state: String,
    /// A name in the app's own folder, or a path (desktop).
    #[frb(default = "")]
    pub file: String,
    #[frb(default = "")]
    pub message: String,
    #[frb(default = 0)]
    pub bytes: i64,
    /// 0 while unknown.
    #[frb(default = 0)]
    pub size: i64,
    /// Running, but the line is down.
    #[frb(default = false)]
    pub waiting: bool,
    /// Added by the series' rule.
    #[frb(default = false)]
    pub auto_: bool,
}

/// A series whose next unwatched episodes are kept downloaded.
pub struct DownloadRule {
    pub series_key: String,
    pub series: String,
}

/// Where a download comes from (it holds the login: never log it) and its file's ending.
pub struct DownloadSource {
    pub url: String,
    pub ending: String,
}

/// What a Simkl or Trakt import took; `token` is set when it had to be refreshed (store it).
pub struct WatchImport {
    pub watched: u32,
    pub positions: u32,
    pub waiting: u32,
    pub token: Option<String>,
}

// The struct-level attribute lets frb read the fields' defaults (and strips them for rustc).
#[flutter_rust_bridge::frb(non_opaque)]
pub struct ItemInfo {
    pub key: String,
    pub kind: ItemKind,
    pub name: String,
    pub category: String,
    pub logo: String,
    pub number: Option<u32>,
    /// Live channels: catch-up days (0 = none).
    pub archive_days: u32,
    /// The group's name; filled by search only.
    pub group: String,
    /// The name taken apart for showing (tracking::name_parts): the clean title ("CH | Classic Krimi (2020) HEVC" is
    /// "Classic Krimi"), the year (0: none), the country prefix ("CH", else "") and the quality tags ("HEVC 4K", by
    /// spaces). Sorting, search and matching keep using `name`. Defaults so Dart callers (tests' fakes) may leave
    /// them out; an empty `title` means show `name`.
    #[frb(default = "")]
    pub title: String,
    #[frb(default = 0)]
    pub year: u32,
    #[frb(default = "")]
    pub country: String,
    #[frb(default = "")]
    pub tags: String,
    /// Added by the provider in the last 7 days (Xtream Codes movies and series): the tile's "New".
    #[frb(default = false)]
    pub fresh: bool,
    /// The provider's rating, 0–10 (0: none): the tile's star.
    #[frb(default = 0.0)]
    pub rating: f64,
}

/// How long a title counts as new on its tile.
const FRESH_SECS: i64 = 7 * 24 * 3600;

impl From<gerdtv_core::db::Hit> for ItemInfo {
    fn from(h: gerdtv_core::db::Hit) -> Self {
        let p = gerdtv_core::tracking::name_parts(&h.name);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs() as i64);
        ItemInfo {
            key: h.key,
            kind: from_core(h.kind),
            name: h.name,
            category: h.category,
            logo: h.logo,
            number: h.number,
            archive_days: h.archive_days,
            group: h.group,
            title: p.title,
            year: p.year.unwrap_or(0),
            country: p.country,
            tags: p.tags.join(" "),
            fresh: h.added.is_some_and(|a| now - a < FRESH_SECS),
            rating: h.rating.unwrap_or(0.0),
        }
    }
}

pub struct KindCount {
    pub kind: ItemKind,
    pub count: u32,
}

/// One page of search results. `seq` echoes the caller's sequence number, so the UI drops answers to keystrokes
/// that are no longer current (the list never flickers back).
pub struct SearchPage {
    pub seq: u64,
    pub hits: Vec<ItemInfo>,
    /// Per-kind totals over every section; only on the first page (offset 0).
    pub counts: Vec<KindCount>,
    /// Groups whose name matches; only on the first page of a whole-section search.
    pub groups: Vec<GroupHit>,
}

/// A group and whether the user hid it.
pub struct GroupVisibility {
    pub group: CategoryInfo,
    pub hidden: bool,
}

/// A country the provider's groups name, with its number of groups and whether the user switched it off.
pub struct CountryInfo {
    pub code: String,
    pub groups: u32,
    pub hidden: bool,
}

/// One episode on a series' page: season and number (0 when the provider names none), where it was left and its
/// length (seconds, 0 when not started or finished), and TMDB's name, plot and still (empty without).
pub struct EpisodeInfo {
    pub item: ItemInfo,
    pub season: u32,
    pub number: u32,
    pub position: u32,
    pub duration: u32,
    pub title: String,
    pub plot: String,
    pub still: String,
}

/// Where to watch as the app shows it (a page's or a Discover title's).
fn watch_info((link, services): (String, Vec<gerdtv_core::tmdb::Service>)) -> WatchInfo {
    WatchInfo {
        link,
        services: services
            .into_iter()
            .map(|s| WatchService {
                name: s.name,
                logo: s.logo,
                kind: s.kind,
            })
            .collect(),
    }
}

/// A title of TMDB's lists on Discover: TMDB's id, kind, title, year (0: unknown), poster, plot, rating, and the
/// catalogue's item when it has it.
pub struct DiscoverTitle {
    pub id: u64,
    pub series: bool,
    pub title: String,
    pub year: u32,
    pub poster: String,
    pub plot: String,
    pub rating: Option<f64>,
    pub item: Option<ItemInfo>,
}

/// A followed series' next episode as TMDB dates it: the series, the air date ("2026-12-14"), season and number.
pub struct ComingUp {
    pub item: ItemInfo,
    pub air_date: String,
    pub season: u32,
    pub number: u32,
}

/// "Because you watched X": X and the titles like it.
pub struct BecauseRow {
    pub title: ItemInfo,
    pub items: Vec<ItemInfo>,
}

/// One of TMDB's genres (Discover's chips).
pub struct TmdbGenre {
    pub id: u32,
    pub name: String,
}

/// A tile of Continue watching with where it was left (seconds; 0 and 0: a series' next episode, not started).
#[flutter_rust_bridge::frb(non_opaque)]
pub struct ResumeItem {
    pub item: ItemInfo,
    pub position: u32,
    pub duration: u32,
    /// An episode's series by its clean name ('' for a movie), its season and number (0: not known). Defaults so
    /// Dart callers (tests' fakes) may leave them out.
    #[frb(default = "")]
    pub show: String,
    #[frb(default = 0)]
    pub season: u32,
    #[frb(default = 0)]
    pub episode: u32,
    /// The next episode, not started yet, begins a new season.
    #[frb(default = false)]
    pub new_season: bool,
}

/// A mood for "What should I watch?" (core `db::Mood`).
pub enum Mood {
    Any,
    Funny,
    Exciting,
    Scary,
    Heart,
    Family,
    Real,
}

impl From<Mood> for CoreMood {
    fn from(m: Mood) -> Self {
        match m {
            Mood::Any => CoreMood::Any,
            Mood::Funny => CoreMood::Funny,
            Mood::Exciting => CoreMood::Exciting,
            Mood::Scary => CoreMood::Scary,
            Mood::Heart => CoreMood::Heart,
            Mood::Family => CoreMood::Family,
            Mood::Real => CoreMood::Real,
        }
    }
}

/// One title suggested by "What should I watch?", with its runtime in seconds when known.
pub struct Pick {
    pub item: ItemInfo,
    pub duration_secs: Option<u32>,
}

/// "Your week" (Settings → Playback): seconds watched on each of the last 7 local days, oldest first, and the
/// channels watched most in them.
pub struct WatchWeek {
    pub days: Vec<i64>,
    pub channels: Vec<WatchedChannel>,
    /// Movies, and series with their episodes summed.
    pub titles: Vec<WatchedChannel>,
}

/// "Your year": a calendar year's watch time, monthly totals, counts, highlights and top channels/titles.
pub struct WatchYear {
    pub total_secs: i64,
    pub months: Vec<i64>,
    pub movies: u32,
    pub series: u32,
    /// Local day (days since 1970-01-01) with the most watch time; None when nothing was watched.
    pub busiest_day: Option<i64>,
    pub busiest_secs: i64,
    pub streak: u32,
    pub channels: Vec<WatchedChannel>,
    pub titles: Vec<WatchedChannel>,
}

pub struct WatchedChannel {
    pub item: ItemInfo,
    pub secs: i64,
}

fn watched_channels(top: Vec<(gerdtv_core::db::Hit, i64)>) -> Vec<WatchedChannel> {
    top.into_iter()
        .map(|(h, secs)| WatchedChannel {
            item: h.into(),
            secs,
        })
        .collect()
}

/// A group whose name matches a search (opens like a group in the browse list).
#[flutter_rust_bridge::frb(non_opaque)]
pub struct GroupHit {
    pub kind: ItemKind,
    pub id: String,
    pub name: String,
    pub count: u32,
    /// The name for showing (tracking::group_parts), as CategoryInfo's; empty means show `name`.
    #[frb(default = "")]
    pub title: String,
}

pub struct SyncSummary {
    pub entries: u32,
    pub removed: u32,
    pub categories: u32,
    pub max_connections: Option<u32>,
    pub active_connections: Option<u32>,
}

/// One stream_health row.
pub struct HealthInfo {
    pub at: i64,
    pub key: String,
    pub name: String,
    pub trigger: String,
    pub attempts: u32,
    pub recovered: bool,
    pub secs: u32,
}

/// One guide source as Settings → Guide shows it (the provider's built-in guide first, its URL left empty).
pub struct GuideSourceInfo {
    pub id: i64,
    pub url: String,
    pub builtin: bool,
    /// UTC seconds of the last successful import; 0 = never.
    pub last_fetch: i64,
    /// Empty when the last import worked, else what went wrong (free of credentials).
    pub status: String,
    pub channels: u32,
    pub programmes: u32,
    /// How many of the profile's channels show this source's programmes.
    pub matched: u32,
    pub offset_hours: i32,
}

impl From<core::GuideSource> for GuideSourceInfo {
    fn from(g: core::GuideSource) -> Self {
        GuideSourceInfo {
            id: g.id,
            url: g.url,
            builtin: g.builtin,
            last_fetch: g.last_fetch,
            status: g.status,
            channels: g.channels,
            programmes: g.programmes,
            matched: g.matched,
            offset_hours: g.offset_hours as i32,
        }
    }
}

/// A guide programme; times are UTC seconds.
pub struct ProgrammeInfo {
    pub id: i64,
    pub channel: String,
    pub start: i64,
    pub stop: i64,
    pub title: String,
    pub sub_title: String,
    pub desc: String,
    pub category: String,
    pub episode: String,
    /// The guide's picture URL (`<icon src>`), empty when it has none.
    pub icon: String,
    /// Film or sport by its category (epg::genre_of); in the guide's window by epg::programme_genre (a sport channel's
    /// programme without a category too). None for anything else.
    pub genre: Option<ProgrammeGenre>,
}

impl From<gerdtv_core::epg::Programme> for ProgrammeInfo {
    fn from(p: gerdtv_core::epg::Programme) -> Self {
        let genre = gerdtv_core::epg::genre_of(&p.category).map(Into::into);
        ProgrammeInfo {
            id: p.id,
            channel: p.channel,
            start: p.start,
            stop: p.stop,
            title: p.title,
            sub_title: p.sub_title,
            desc: p.desc,
            category: p.category,
            genre,
            episode: p.episode,
            icon: p.icon,
        }
    }
}

/// What is on a channel now and next (either may be missing).
pub struct NowNext {
    pub now: Option<ProgrammeInfo>,
    pub next: Option<ProgrammeInfo>,
}

/// The kinds of programme Home's "on now" rows pick (from the guide's category).
pub enum ProgrammeGenre {
    Film,
    Sport,
}

impl From<gerdtv_core::epg::Genre> for ProgrammeGenre {
    fn from(g: gerdtv_core::epg::Genre) -> Self {
        match g {
            gerdtv_core::epg::Genre::Film => ProgrammeGenre::Film,
            gerdtv_core::epg::Genre::Sport => ProgrammeGenre::Sport,
        }
    }
}

/// A programme running on one of the profile's channels (Home's "on now" rows).
pub struct OnNow {
    pub programme: ProgrammeInfo,
    pub channel: ItemInfo,
}

/// A sport as the Sport page groups it (core: sport::SportKind, from the programme's words or the fixture's league).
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

/// What a follow is: sport's three, a series (its item key) or a Mediathek search (core `db::Follow`).
pub enum FollowKind {
    Team,
    Competition,
    Word,
    Series,
    Search,
}

impl From<FollowKind> for Follow {
    fn from(k: FollowKind) -> Self {
        match k {
            FollowKind::Team => Follow::Team,
            FollowKind::Competition => Follow::Competition,
            FollowKind::Word => Follow::Word,
            FollowKind::Series => Follow::Series,
            FollowKind::Search => Follow::Search,
        }
    }
}

impl From<Follow> for FollowKind {
    fn from(k: Follow) -> Self {
        match k {
            Follow::Team => FollowKind::Team,
            Follow::Competition => FollowKind::Competition,
            Follow::Word => FollowKind::Word,
            Follow::Series => FollowKind::Series,
            Follow::Search => FollowKind::Search,
        }
    }
}

/// One team, competition or word followed on the Sport page.
pub struct Followed {
    pub kind: FollowKind,
    pub name: String,
}

/// One event on the Sport page: a fixture of the free lists or a sport programme of the guide, with the channels
/// that show it (`channels`, favourites first) and, for a fixture no programme names, the channels that may show it
/// (`maybe`: a sport channel running a programme named after the competition at kick-off).
pub struct SportEvent {
    pub kind: SportKind,
    pub competition: String,
    /// "Home – Away" for fixtures and pairings, else the programme's title.
    pub title: String,
    /// Fixture: the home and away teams' full names; pairing programme: the two sides from the title; else "".
    pub home: String,
    pub away: String,
    pub start: i64,
    pub stop: i64,
    pub fixture: bool,
    /// Matches one of the user's followed teams, competitions or words.
    pub followed: bool,
    pub channels: Vec<OnNow>,
    pub maybe: Vec<OnNow>,
}

/// One channel's programmes in a time window (the guide grid's row).
pub struct GuideRow {
    pub programmes: Vec<ProgrammeInfo>,
}

/// A programme search hit with the live channel that shows it (ready to play).
pub struct ProgrammeHit {
    pub programme: ProgrammeInfo,
    pub item: ItemInfo,
}

/// A reminder for a guide programme: the channel, start and stop (UTC seconds) and the title.
pub struct ReminderInfo {
    pub item_key: String,
    pub start: i64,
    pub stop: i64,
    pub title: String,
}

/// A series rule: every programme titled `title` on the channel gets a reminder, or with `record` a recording.
pub struct SeriesRuleInfo {
    pub item_key: String,
    pub title: String,
    pub record: bool,
}

/// A series rule with its channel (None: gone from the catalogue), for the list.
pub struct SeriesRuleRow {
    pub rule: SeriesRuleInfo,
    pub channel: Option<ItemInfo>,
}

/// A rule's programme that still needs its reminder or recording, with the channel (None: gone from the
/// catalogue).
pub struct RuleDue {
    pub rule: SeriesRuleInfo,
    pub channel: Option<ItemInfo>,
    pub programme: ProgrammeInfo,
}

impl From<core::SeriesRule> for SeriesRuleInfo {
    fn from(r: core::SeriesRule) -> Self {
        SeriesRuleInfo {
            item_key: r.item_key,
            title: r.title,
            record: r.record,
        }
    }
}

/// A channel by id and name: a live item without a guide, or a guide channel to map it to.
pub struct ChannelRef {
    pub id: String,
    pub name: String,
}

/// A live channel mapped to a guide channel by hand.
pub struct MappedChannel {
    pub id: String,
    pub name: String,
    pub guide: String,
}

fn refs(v: Vec<(String, String)>) -> Vec<ChannelRef> {
    v.into_iter()
        .map(|(id, name)| ChannelRef { id, name })
        .collect()
}

/// An open profile.
#[flutter_rust_bridge::frb(opaque)]
pub struct Library(pub(crate) core::Library);

/// Points Pluto TV's boot call elsewhere for this process (gerdtv_core::free): the integration tests use their mock
/// panel, so they never reach Pluto over the network.
#[flutter_rust_bridge::frb(sync)]
pub fn set_pluto_boot_url(url: String) {
    gerdtv_core::free::set_boot_url(&url);
}

impl Library {
    /// Opens a profile's cached catalogue at once; `secrets` from secure storage (see gerdtv_core::library).
    pub fn open(dir: String, profile_id: String, secrets: Vec<String>) -> Result<Library, String> {
        core::Library::open(&PathBuf::from(dir), &profile_id, secrets)
            .map(Library)
            .map_err(err)
    }

    pub async fn sync(&self) -> Result<SyncSummary, String> {
        let r = self.0.sync().await.map_err(err)?;
        Ok(SyncSummary {
            entries: r.stats.entries as u32,
            removed: r.stats.removed as u32,
            categories: r.stats.categories as u32,
            max_connections: r.account.as_ref().map(|a| a.max_connections),
            active_connections: r.account.as_ref().map(|a| a.active_connections),
        })
    }

    /// `sort`: the list's sort setting ("name_asc", "name_desc"; anything else is provider order).
    pub fn categories(&self, kind: ItemKind, sort: String) -> Result<Vec<CategoryInfo>, String> {
        Ok(self
            .0
            .categories(to_core(kind), Sort::parse(&sort))
            .map_err(err)?
            .into_iter()
            .map(|c| CategoryInfo::new(c.id, c.name, c.count as u32))
            .collect())
    }

    pub fn items(
        &self,
        kind: ItemKind,
        category: String,
        sort: String,
        limit: u32,
        offset: u32,
    ) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .items(
                to_core(kind),
                &category,
                Sort::parse(&sort),
                limit as usize,
                offset as usize,
            )
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// A series' episodes in order (Xtream Codes fetches them now; M3U has them already).
    pub async fn episodes(&self, series_key: String) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .episodes(&series_key)
            .await
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// A series' page: its episodes with season, number, where each was left and, with a TMDB key, TMDB's name,
    /// plot and still per episode (asked once per season; the series must have matched TMDB on its page first).
    pub async fn episode_guide(
        &self,
        series_key: String,
        tmdb_key: Option<String>,
    ) -> Result<Vec<EpisodeInfo>, String> {
        let tmdb = tmdb_key
            .filter(|k| !k.trim().is_empty())
            .map(|k| gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &k));
        Ok(self
            .0
            .episode_guide(&series_key, tmdb.as_ref())
            .await
            .map_err(err)?
            .into_iter()
            .map(|e| EpisodeInfo {
                item: e.hit.into(),
                season: e.season,
                number: e.number,
                position: e.position,
                duration: e.duration,
                title: e.facts.title,
                plot: e.facts.plot,
                still: e.facts.still,
            })
            .collect())
    }

    /// The service's ("simkl" or "trakt") watched marks and paused positions since the last import (at most every
    /// 30 min unless `force`). `token`: the stored JSON. None: not due or nothing changed.
    pub async fn watch_import(
        &self,
        service: String,
        client_id: String,
        client_secret: String,
        token: String,
        force: bool,
    ) -> Result<Option<WatchImport>, String> {
        let c = crate::api::tracking::client(&service, client_id, client_secret)?;
        let mut t = gerdtv_core::tracking::Token::from_json(&token)
            .ok_or("the stored token can't be read: link again")?;
        let fresh = gerdtv_core::tracking::refresh(&c, &t).await.map_err(err)?;
        if let Some(n) = &fresh {
            t = n.clone();
        }
        Ok(self
            .0
            .watch_import(&c, &t, force)
            .await
            .map_err(err)?
            .map(|n| WatchImport {
                watched: n.watched as u32,
                positions: n.positions as u32,
                waiting: n.waiting as u32,
                token: fresh.map(|f| f.to_json()),
            }))
    }

    /// OpenSubtitles' search for an item (not for the app: api::subtitles calls it).
    #[flutter_rust_bridge::frb(ignore)]
    pub(crate) fn search_for_subtitles(
        &self,
        key: &str,
        languages: &str,
    ) -> Result<Option<gerdtv_core::opensubtitles::Search>, String> {
        self.0.subtitle_search(key, languages).map_err(err)
    }

    /// Every download, the running one as it is now.
    #[flutter_rust_bridge::frb(sync)]
    pub fn downloads(&self) -> Result<Vec<DownloadInfo>, String> {
        let all = self.0.downloads().map_err(err)?;
        Ok(all
            .into_iter()
            .map(|d| {
                let e = d.episode_of;
                let episode = e.is_some();
                let e = e.unwrap_or_default();
                DownloadInfo {
                    key: d.key,
                    episode,
                    series_key: e.series_key,
                    series: e.series,
                    season: e.season,
                    number: e.episode,
                    title: d.title,
                    logo: d.logo,
                    plot: d.plot,
                    source: d.source,
                    state: d.state,
                    file: d.file,
                    message: d.message,
                    bytes: d.bytes as i64,
                    size: d.size as i64,
                    waiting: d.waiting,
                    auto_: d.auto,
                }
            })
            .collect())
    }

    /// Puts a title on the list (state, file and sizes are the core's); an unfinished one is tried again.
    pub fn add_download(&self, d: DownloadInfo) -> Result<(), String> {
        let episode_of = d.episode.then_some(gerdtv_core::library::EpisodeOf {
            series_key: d.series_key,
            series: d.series,
            season: d.season,
            episode: d.number,
        });
        self.0
            .add_download(&gerdtv_core::library::DownloadRow {
                key: d.key,
                episode_of,
                title: d.title,
                logo: d.logo,
                plot: d.plot,
                source: d.source,
                auto: d.auto_,
                ..Default::default()
            })
            .map_err(err)
    }

    /// For the file's name, and for a downloader outside the core (iOS).
    pub fn download_source(&self, key: String) -> Result<DownloadSource, String> {
        let (url, ending) = self.0.download_source(&key).map_err(err)?;
        Ok(DownloadSource { url, ending })
    }

    /// Starts or goes on with a download into `path`, noted as `file`; another running one pauses.
    pub async fn start_download(
        &self,
        key: String,
        path: String,
        file: String,
    ) -> Result<(), String> {
        self.0
            .start_download(&key, std::path::Path::new(&path), &file)
            .await
            .map_err(err)
    }

    /// Lets go of the provider connection at once; the download stays queued. Async: ending the task needs the
    /// bridge's runtime.
    pub async fn pause_download(&self) -> Result<(), String> {
        self.0.pause_download().await.map_err(err)
    }

    /// Notes a download that ended; the key of the one still running. `folder`: the app's own downloads folder.
    pub async fn check_download(&self, folder: String) -> Result<Option<String>, String> {
        self.0
            .check_download(std::path::Path::new(&folder))
            .await
            .map_err(err)
    }

    /// The address that plays the running download of `key` (one connection for both), else None.
    pub async fn play_download(&self, key: String) -> Result<Option<String>, String> {
        self.0.play_download(&key).await.map_err(err)
    }

    /// As FilmStream.ahead, for the download being played.
    #[flutter_rust_bridge::frb(sync)]
    pub fn download_ahead(&self) -> f64 {
        self.0.download_ahead()
    }

    /// Paused by the user, queued again, or what a downloader outside the core reports (done, failed).
    pub async fn set_download(
        &self,
        key: String,
        state: String,
        message: String,
        bytes: i64,
    ) -> Result<(), String> {
        self.0
            .set_download(&key, &state, &message, bytes as u64)
            .await
            .map_err(err)
    }

    /// Deletes a download with its file.
    pub async fn delete_download(
        &self,
        key: String,
        folder: String,
        by_user: bool,
    ) -> Result<(), String> {
        self.0
            .delete_download(&key, std::path::Path::new(&folder), by_user)
            .await
            .map_err(err)
    }

    /// Finished downloads watched since they were added: they go.
    pub fn watched_downloads(&self) -> Result<Vec<String>, String> {
        self.0.watched_downloads().map_err(err)
    }

    /// Keeps a series' next unwatched episodes downloaded, or no longer.
    pub fn set_download_rule(
        &self,
        series_key: String,
        series: String,
        on: bool,
    ) -> Result<(), String> {
        self.0
            .set_download_rule(&series_key, &series, on)
            .map_err(err)
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn download_rules(&self) -> Result<Vec<DownloadRule>, String> {
        let rules = self.0.download_rules().map_err(err)?;
        Ok(rules
            .into_iter()
            .map(|(series_key, series)| DownloadRule { series_key, series })
            .collect())
    }

    /// Adds the episodes the rules ask for (asks the provider for the series' episodes).
    pub async fn fill_download_rules(&self) -> Result<(), String> {
        self.0.fill_download_rules().await.map_err(err)
    }

    /// Plans a recording of a channel (UTC seconds, lead and lag included); its id.
    pub fn schedule_recording(
        &self,
        item_key: String,
        title: String,
        start: i64,
        stop: i64,
    ) -> Result<i64, String> {
        self.0
            .schedule_recording(&item_key, &title, start, stop)
            .map_err(err)
    }

    /// Every recording, newest first, a running one with its size so far.
    #[flutter_rust_bridge::frb(sync)]
    pub fn recordings(&self) -> Result<Vec<RecordingInfo>, String> {
        Ok(self
            .0
            .recordings()
            .map_err(err)?
            .into_iter()
            .map(|r| RecordingInfo {
                id: r.id,
                item_key: r.item_key,
                title: r.title,
                start: r.start,
                stop: r.stop,
                state: r.state,
                file: r.file,
                message: r.message,
                bytes: r.bytes,
            })
            .collect())
    }

    /// Starts a recording into a new file at `path` (desktop). Async: the recording's task needs the bridge's tokio
    /// runtime (a sync call has none, and spawning there aborted the app).
    pub async fn start_recording_path(&self, id: i64, path: String) -> Result<(), String> {
        let file = std::fs::File::create(&path).map_err(err)?;
        self.0.start_recording(id, file, &path).await.map_err(err)
    }

    /// Starts a recording into an open file descriptor from the system's folder picker (Android); this takes it over.
    /// `place`: the document's content URI, to play and delete it later.
    #[cfg(unix)]
    pub async fn start_recording_fd(&self, id: i64, fd: i32, place: String) -> Result<(), String> {
        use std::os::fd::FromRawFd;
        // SAFETY: Android's ParcelFileDescriptor.detachFd hands the descriptor over; nothing else closes it.
        let file = unsafe { std::fs::File::from_raw_fd(fd) };
        self.0.start_recording(id, file, &place).await.map_err(err)
    }

    /// Notes recordings that ended by themselves; how many still run.
    pub fn check_recordings(&self) -> Result<u32, String> {
        self.0.check_recordings().map(|n| n as u32).map_err(err)
    }

    /// Stops a running recording, or skips a planned one.
    pub async fn stop_recording(&self, id: i64) -> Result<(), String> {
        self.0.stop_recording(id).await.map_err(err)
    }

    /// Forgets a recording (the app deletes its file).
    pub async fn delete_recording(&self, id: i64) -> Result<(), String> {
        self.0.delete_recording(id).await.map_err(err)
    }

    /// What Trakt and Simkl get told for a movie or episode (None: nothing to track).
    pub fn track_item(&self, key: String) -> Result<Option<super::tracking::TrackItem>, String> {
        Ok(self
            .0
            .track_info(&key)
            .map_err(err)?
            .map(|t| super::tracking::TrackItem {
                movie: t.movie,
                name: t.name,
                year: t.year,
                show: t.show,
                season: t.season,
                number: t.number,
                tmdb: t.tmdb,
            }))
    }

    /// What the tracking services are told for `action` ("start", "pause", "stop") at `position` of `duration`
    /// (seconds): the action and the progress in % (core Library::track_step: a stop marks it as watched there only
    /// when it is finished here).
    pub fn track_step(
        &self,
        key: String,
        action: String,
        position: u32,
        duration: u32,
    ) -> Result<(String, f64), String> {
        let action = super::tracking::action(&action);
        let (action, progress) = self
            .0
            .track_step(&key, action, position, duration)
            .map_err(err)?;
        Ok((super::tracking::action_name(action).into(), progress))
    }

    /// Skip segments (recap, intro, end credits) of an episode from TheIntroDB and IntroDB; empty for non-episodes
    /// or when unknown. With a TMDB key, IntroDB is asked too (via TMDB's IMDb id).
    pub async fn segments(
        &self,
        key: String,
        duration_ms: i64,
        tmdb_key: Option<String>,
    ) -> Result<SegmentsInfo, String> {
        let duration_ms = u64::try_from(duration_ms).unwrap_or(0);
        let client = gerdtv_core::segments::SegmentsClient::new(
            gerdtv_core::segments::THEINTRODB,
            gerdtv_core::segments::INTRODB,
        );
        let tmdb = tmdb_key
            .filter(|k| !k.trim().is_empty())
            .map(|k| gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &k));
        let s = self
            .0
            .segments(&key, duration_ms, &client, tmdb.as_ref())
            .await
            .map_err(err)?;
        Ok(SegmentsInfo {
            recap_start_ms: s.recap.map(|r| r.start_ms as i64),
            recap_end_ms: s.recap.map(|r| r.end_ms as i64),
            intro_start_ms: s.intro.map(|i| i.start_ms as i64),
            intro_end_ms: s.intro.map(|i| i.end_ms as i64),
            credits_ms: s.credits_ms.map(|c| c as i64),
        })
    }

    /// A movie's or series' details, from the panel when the page opens; with the user's TMDB key also from TMDB,
    /// for what the panel leaves empty.
    pub async fn details(
        &self,
        key: String,
        tmdb_key: Option<String>,
    ) -> Result<ItemDetails, String> {
        let tmdb = tmdb_key
            .filter(|k| !k.trim().is_empty())
            .map(|k| gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &k));
        let d = self.0.details(&key, tmdb.as_ref()).await.map_err(err)?;
        Ok(ItemDetails {
            plot: d.plot,
            genre: d.genre,
            cast: d.cast,
            director: d.director,
            release: d.release,
            duration_secs: d.duration_secs,
            rating: d.rating,
            backdrop: d.backdrop,
            trailer: d.trailer,
            people: d.people.into_iter().map(PersonInfo::from).collect(),
        })
    }

    /// The collection row on a movie's page, asked after its details (they cache TMDB's answer); None without one.
    /// Home's "New episodes": per followed series the next episode, when the provider added it after the last one
    /// was watched.
    pub fn new_episodes(&self, limit: u32) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .new_episodes(limit as usize)
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Home's "Coming up": followed series with TMDB's date of their next episode, soonest first.
    pub async fn coming_up(&self, tmdb_key: String) -> Result<Vec<ComingUp>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .coming_up(&t)
            .await
            .map_err(err)?
            .into_iter()
            .map(|(hit, air_date, season, number)| ComingUp {
                item: hit.into(),
                air_date,
                season,
                number,
            })
            .collect())
    }

    /// Home's "Because you watched X": the title finished last and its recommendations the catalogue has.
    pub async fn because(
        &self,
        tmdb_key: String,
        limit: u32,
    ) -> Result<Option<BecauseRow>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .because(&t, limit as usize)
            .await
            .map_err(err)?
            .map(|(title, items)| BecauseRow {
                title: title.into(),
                items: items.into_iter().map(Into::into).collect(),
            }))
    }

    /// Home's "Trending this week": TMDB's trending films and series that the catalogue has.
    pub async fn trending(
        &self,
        tmdb_key: String,
        language: String,
        limit: u32,
    ) -> Result<Vec<ItemInfo>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .trending(&t, &language, limit as usize)
            .await
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Discover: TMDB's popular films or series of a genre (None: this week's trending), each with the catalogue's
    /// title when it has it.
    pub async fn discover(
        &self,
        tmdb_key: String,
        series: bool,
        genre: Option<u32>,
        language: String,
    ) -> Result<Vec<DiscoverTitle>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .discover(&t, series, genre, &language)
            .await
            .map_err(err)?
            .into_iter()
            .map(|(l, hit)| DiscoverTitle {
                id: l.id,
                series: l.title.series,
                title: l.title.title,
                year: l.title.year.unwrap_or(0),
                poster: l.poster,
                plot: l.plot,
                rating: l.rating,
                item: hit.map(Into::into),
            })
            .collect())
    }

    /// TMDB's genres of films or series (Discover's chips).
    pub async fn tmdb_genres(
        &self,
        tmdb_key: String,
        series: bool,
        language: String,
    ) -> Result<Vec<TmdbGenre>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .tmdb_genres(&t, series, &language)
            .await
            .map_err(err)?
            .into_iter()
            .map(|(id, name)| TmdbGenre { id, name })
            .collect())
    }

    /// Where a Discover title streams in `region`, by its TMDB id.
    pub async fn watch_by_id(
        &self,
        tmdb_key: String,
        series: bool,
        id: u64,
        region: String,
    ) -> Result<Option<WatchInfo>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .watch_by_id(&t, series, id, &region)
            .await
            .map_err(err)?
            .map(watch_info))
    }

    pub async fn collection(
        &self,
        key: String,
        tmdb_key: String,
    ) -> Result<Option<CollectionInfo>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .collection(&key, &t)
            .await
            .map_err(err)?
            .map(|(name, items)| CollectionInfo {
                name,
                items: items.into_iter().map(Into::into).collect(),
            }))
    }

    /// Where to watch a movie or series in `region` (the device's country, "DE"), asked after its details (they cache
    /// TMDB's answer); None without one. JustWatch's data: the page credits it.
    pub fn watch(&self, key: String, region: String) -> Result<Option<WatchInfo>, String> {
        Ok(self.0.watch(&key, &region).map_err(err)?.map(watch_info))
    }

    /// A person's page: their films and series that the catalogue has, newest first (TMDB's credits, cached 30
    /// days; needs the user's TMDB key).
    pub async fn person(&self, id: i64, tmdb_key: String) -> Result<Vec<ItemInfo>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        Ok(self
            .0
            .person(id as u64, &t, 40)
            .await
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Search as the user types: a section (`kinds`; empty = all kinds), or one group of it (`category`).
    pub fn search(
        &self,
        seq: u64,
        query: String,
        kinds: Vec<ItemKind>,
        category: Option<String>,
        limit: u32,
        offset: u32,
    ) -> Result<SearchPage, String> {
        let kinds: Vec<_> = kinds.into_iter().map(to_core).collect();
        let (hits, counts, groups) = self
            .0
            .search(
                &query,
                &kinds,
                category.as_deref(),
                limit as usize,
                offset as usize,
            )
            .map_err(err)?;
        Ok(SearchPage {
            seq,
            hits: hits.into_iter().map(Into::into).collect(),
            counts: counts
                .into_iter()
                .map(|(k, n)| KindCount {
                    kind: from_core(k),
                    count: n as u32,
                })
                .collect(),
            groups: groups
                .into_iter()
                .map(|g| GroupHit {
                    kind: from_core(g.kind),
                    title: gerdtv_core::tracking::group_parts(&g.name).0,
                    id: g.id,
                    name: g.name,
                    count: g.count as u32,
                })
                .collect(),
        })
    }

    /// Remembers a search whose result the user opened; `section` is "live", "movies", "series" or "guide".
    pub fn record_search(&self, section: String, query: String) -> Result<(), String> {
        self.0.record_search(&section, &query).map_err(err)
    }

    /// Marks or unmarks a favourite (the star, a long press, a long OK). Not sync, like every write here but
    /// [Library::set_setting]: the UI thread would wait for a sync's or a guide's write in progress.
    pub fn set_favourite(&self, key: String, favourite: bool) -> Result<(), String> {
        self.0
            .set_listed(UserList::Favourites, &key, favourite)
            .map_err(err)
    }

    /// A section's favourites (`kinds`; empty = all) in the section's item `sort`: the Favourites group.
    pub fn favourites(&self, kinds: Vec<ItemKind>, sort: String) -> Result<Vec<ItemInfo>, String> {
        self.listed(UserList::Favourites, kinds, sort)
    }

    /// Puts a movie or series on My list or takes it off (a page's My list button, an item's menu).
    pub fn set_watchlist(&self, key: String, listed: bool) -> Result<(), String> {
        self.0
            .set_listed(UserList::Watchlist, &key, listed)
            .map_err(err)
    }

    /// My list's items of `kinds` in the section's item `sort` (Home's row, the sections' My list group).
    pub fn watchlist(&self, kinds: Vec<ItemKind>, sort: String) -> Result<Vec<ItemInfo>, String> {
        self.listed(UserList::Watchlist, kinds, sort)
    }

    #[flutter_rust_bridge::frb(ignore)]
    fn listed(
        &self,
        list: UserList,
        kinds: Vec<ItemKind>,
        sort: String,
    ) -> Result<Vec<ItemInfo>, String> {
        let kinds: Vec<_> = kinds.into_iter().map(to_core).collect();
        Ok(self
            .0
            .listed(list, &kinds, Sort::parse(&sort))
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// How far a movie or episode played (seconds); kept from 2 min, dropped once finished (continue watching).
    /// True when that marked it as watched. Not sync, like everything written while something plays: the UI thread
    /// would wait for a sync's write in progress.
    pub fn save_progress(&self, key: String, position: u32, duration: u32) -> Result<bool, String> {
        self.0.save_progress(&key, position, duration).map_err(err)
    }

    /// A new group of the user's own; its category id.
    pub fn create_group(&self, kind: ItemKind, name: String) -> Result<String, String> {
        self.0.create_group(to_core(kind), &name).map_err(err)
    }

    pub fn delete_group(&self, category: String) -> Result<(), String> {
        self.0.delete_group(&category).map_err(err)
    }

    /// Names a group; empty: the provider's name again, from the next sync.
    pub fn rename_group(
        &self,
        kind: ItemKind,
        category: String,
        name: String,
    ) -> Result<(), String> {
        self.0
            .rename_group(to_core(kind), &category, &name)
            .map_err(err)
    }

    /// Names an item; empty: the provider's name again.
    pub fn rename_item(&self, key: String, name: String) -> Result<(), String> {
        self.0.rename_item(&key, &name).map_err(err)
    }

    /// The groups' order, top to bottom.
    pub fn set_group_order(&self, kind: ItemKind, ids: Vec<String>) -> Result<(), String> {
        self.0.set_group_order(to_core(kind), &ids).map_err(err)
    }

    /// Adds an item to a group of the user's own, or removes it.
    pub fn set_group_member(
        &self,
        category: String,
        key: String,
        member: bool,
    ) -> Result<(), String> {
        self.0
            .set_group_member(&category, &key, member)
            .map_err(err)
    }

    /// The order of an own group's items.
    pub fn set_item_order(&self, category: String, keys: Vec<String>) -> Result<(), String> {
        self.0.set_item_order(&category, &keys).map_err(err)
    }

    /// Marks a movie or episode as watched or not.
    pub fn set_watched(&self, key: String, watched: bool) -> Result<(), String> {
        self.0.set_watched(&key, watched).map_err(err)
    }

    /// Every watched movie's and episode's key, for the lists' check marks.
    #[flutter_rust_bridge::frb(sync)]
    pub fn watched_keys(&self) -> Result<Vec<String>, String> {
        self.0.watched_keys().map_err(err)
    }

    /// The episode after this one in its series; None after the last.
    pub async fn next_episode(&self, key: String) -> Result<Option<ItemInfo>, String> {
        Ok(self
            .0
            .next_episode(&key)
            .await
            .map_err(err)?
            .map(Into::into))
    }

    /// Where to resume an item (seconds), if it was left part-way.
    #[flutter_rust_bridge::frb(sync)]
    pub fn resume_position(&self, key: String) -> Result<Option<u32>, String> {
        self.0.resume_position(&key).map_err(err)
    }

    /// The continue-watching row of a section: started, unfinished items, last watched first.
    pub fn continue_watching(
        &self,
        kinds: Vec<ItemKind>,
        limit: u32,
    ) -> Result<Vec<ResumeItem>, String> {
        let kinds: Vec<_> = kinds.into_iter().map(to_core).collect();
        Ok(self
            .0
            .continue_watching(&kinds, limit as usize)
            .map_err(err)?
            .into_iter()
            .map(|c| ResumeItem {
                item: c.hit.into(),
                position: c.position,
                duration: c.duration,
                show: c.show,
                season: c.season,
                episode: c.episode,
                new_season: c.new_season,
            })
            .collect())
    }

    /// The live channels played last, newest first (the Android TV home screen).
    pub fn recent_channels(&self, limit: u32) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .recent_channels(limit as usize)
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Adds watched seconds to the local `day` (days since 1970-01-01 of the local date): the app's tick.
    pub fn add_watch_time(&self, day: i64, key: String, secs: i64) -> Result<(), String> {
        self.0.add_watch_time(day, &key, secs).map_err(err)
    }

    /// "Your week" up to the local `today`, with the five channels and the five titles watched most.
    pub fn watch_week(&self, today: i64) -> Result<WatchWeek, String> {
        let (days, channels, titles) = self.0.watch_week(today, 5).map_err(err)?;
        Ok(WatchWeek {
            days,
            channels: watched_channels(channels),
            titles: watched_channels(titles),
        })
    }

    /// "Your year" across the calendar year's 13 local-day month boundaries, with the `top` channels and titles.
    pub fn watch_year(&self, months: Vec<i64>, top: u32) -> Result<WatchYear, String> {
        let y = self.0.watch_year(&months, top as usize).map_err(err)?;
        Ok(WatchYear {
            total_secs: y.total_secs,
            months: y.months,
            movies: y.movies,
            series: y.series,
            busiest_day: y.busiest.map(|(day, _)| day),
            busiest_secs: y.busiest.map(|(_, secs)| secs).unwrap_or(0),
            streak: y.streak,
            channels: watched_channels(y.channels),
            titles: watched_channels(y.titles),
        })
    }

    /// Takes an item (a series with its episodes) out of Your week, Continue watching and the recent channels.
    pub fn forget_watched(&self, key: String) -> Result<(), String> {
        self.0.forget_watched(&key).map_err(err)
    }

    /// The Premiumize cloud as a library: every file (one listall), sorted into films and series, titles in a
    /// language the user doesn't speak last.
    pub async fn pm_library(
        &self,
        token: String,
    ) -> Result<crate::api::premiumize::PmLibrary, String> {
        let pm = gerdtv_core::premiumize::Premiumize::new(gerdtv_core::premiumize::BASE, &token);
        let files = pm.all_files().await.map_err(crate::api::premiumize::err)?;
        Ok(self.0.cloud_library(&files).map_err(err)?.into())
    }

    /// A cloud title's poster, backdrop and plot from TMDB (cached 30 days per title).
    pub async fn pm_art(
        &self,
        tmdb_key: String,
        title: String,
        year: Option<u32>,
        series: bool,
    ) -> Result<crate::api::premiumize::PmArt, String> {
        let tmdb = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        let (poster, backdrop, plot) = self
            .0
            .cloud_art(&tmdb, &title, year, series)
            .await
            .map_err(err)?;
        Ok(crate::api::premiumize::PmArt {
            poster,
            backdrop,
            plot,
        })
    }

    /// Started, unfinished cloud files, last watched first (the Premiumize page's and Home's Continue watching).
    #[flutter_rust_bridge::frb(sync)]
    pub fn pm_resume(&self) -> Result<Vec<crate::api::premiumize::PmResume>, String> {
        self.resumes_with("premiumize:")
    }

    /// Every started, unfinished movie, episode and cloud file: the tiles' progress bar and "Stopped at" (read once
    /// per profile, Session.resumes).
    #[flutter_rust_bridge::frb(sync)]
    pub fn resumes(&self) -> Result<Vec<crate::api::premiumize::PmResume>, String> {
        self.resumes_with("")
    }

    fn resumes_with(&self, prefix: &str) -> Result<Vec<crate::api::premiumize::PmResume>, String> {
        Ok(self
            .0
            .resumes(prefix)
            .map_err(err)?
            .into_iter()
            .map(
                |(key, position, duration)| crate::api::premiumize::PmResume {
                    key,
                    position,
                    duration,
                },
            )
            .collect())
    }

    /// The languages the user speaks (ISO 639-1: the device's plus English): titles in others sink in the rows that
    /// rank (gerdtv_core::lang). Kept in memory; the app sets them on every open.
    #[flutter_rust_bridge::frb(sync)]
    pub fn set_preferred_languages(&self, languages: Vec<String>) {
        self.0.set_preferred_languages(languages)
    }

    /// A section's newest titles by the provider's date added (the Android TV rows' "Recently added").
    pub fn recently_added(&self, kind: ItemKind, limit: u32) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .recently_added(to_core(kind), limit as usize)
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Something started playing: search ranks recently watched items first.
    pub fn touch_recent(&self, key: String) -> Result<(), String> {
        self.0.touch_recent(&key).map_err(err)
    }

    /// Every non-empty group of a kind with whether the user hid it (Settings → Hidden groups).
    pub fn all_groups(&self, kind: ItemKind) -> Result<Vec<GroupVisibility>, String> {
        Ok(self
            .0
            .all_categories(to_core(kind), Sort::Provider)
            .map_err(err)?
            .into_iter()
            .map(|(c, hidden)| GroupVisibility {
                group: CategoryInfo::new(c.id, c.name, c.count as u32),
                hidden,
            })
            .collect())
    }

    /// Hides a group everywhere (lists, search, the guide, favourites, continue watching) or shows it again.
    pub fn set_group_hidden(
        &self,
        kind: ItemKind,
        category: String,
        hidden: bool,
    ) -> Result<(), String> {
        self.0
            .set_group_hidden(to_core(kind), &category, hidden)
            .map_err(err)
    }

    /// A section's genres: clean group names that several of its groups share, each as one group across them
    /// (`items` lists it); above Movies' and Series' rows.
    pub fn genres(&self, kind: ItemKind) -> Result<Vec<CategoryInfo>, String> {
        Ok(self
            .0
            .genres(to_core(kind))
            .map_err(err)?
            .into_iter()
            .map(|c| CategoryInfo::new(c.id, c.name, c.count as u32))
            .collect())
    }

    /// The library page's genre rows: one group's genres with at least `min` titles, most titles first (Xtream
    /// Codes series; movies have none). Each as a group: `id` the faceted group id `items` lists
    /// (core FACET), `name` the genre, `count` its titles.
    pub fn group_genres(
        &self,
        kind: ItemKind,
        category: String,
        min: u32,
    ) -> Result<Vec<CategoryInfo>, String> {
        Ok(self
            .0
            .group_genres(to_core(kind), &category, min as usize)
            .map_err(err)?
            .into_iter()
            .map(|(g, n)| CategoryInfo::new(facet_id("genre", &g, &category), g, n as u32))
            .collect())
    }

    /// The library page's decade rows (movies): `name` the decade's first year ("1990"), newest first.
    pub fn group_decades(
        &self,
        kind: ItemKind,
        category: String,
        min: u32,
    ) -> Result<Vec<CategoryInfo>, String> {
        Ok(self
            .0
            .group_decades(to_core(kind), &category, min as usize)
            .map_err(err)?
            .into_iter()
            .map(|(d, n)| {
                CategoryInfo::new(
                    facet_id("decade", &d.to_string(), &category),
                    d.to_string(),
                    n as u32,
                )
            })
            .collect())
    }

    /// The A–Z rail beside a group's titles sorted by name: each first letter ("#" for digits and signs) and the
    /// offset its titles start at.
    pub fn group_letters(
        &self,
        kind: ItemKind,
        category: String,
    ) -> Result<Vec<LetterInfo>, String> {
        Ok(self
            .0
            .group_letters(to_core(kind), &category)
            .map_err(err)?
            .into_iter()
            .map(|(letter, offset)| LetterInfo {
                letter,
                offset: offset as u32,
            })
            .collect())
    }

    /// The service tiles' logos: per group name the streaming service's logo URL it is named after, '' for none.
    pub async fn service_logos(
        &self,
        tmdb_key: String,
        region: String,
        groups: Vec<String>,
    ) -> Result<Vec<String>, String> {
        let t = gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &tmdb_key);
        self.0
            .service_logos(&t, &region, &groups)
            .await
            .map_err(err)
    }

    /// The countries the groups name, A–Z (Settings → Content countries).
    #[flutter_rust_bridge::frb(sync)]
    pub fn countries(&self) -> Result<Vec<CountryInfo>, String> {
        Ok(self
            .0
            .countries()
            .map_err(err)?
            .into_iter()
            .map(|(code, groups, hidden)| CountryInfo {
                code,
                groups: groups as u32,
                hidden,
            })
            .collect())
    }

    /// Switches a country's groups off everywhere (also the ones later syncs bring) or on again.
    pub fn set_country_hidden(&self, country: String, hidden: bool) -> Result<(), String> {
        self.0.set_country_hidden(&country, hidden).map_err(err)
    }

    /// Every favourite's key, for the stars in the lists.
    #[flutter_rust_bridge::frb(sync)]
    pub fn favourite_keys(&self) -> Result<Vec<String>, String> {
        self.0.listed_keys(UserList::Favourites).map_err(err)
    }

    /// Every key on My list (the pages' My list buttons, the items' menus).
    #[flutter_rust_bridge::frb(sync)]
    pub fn watchlist_keys(&self) -> Result<Vec<String>, String> {
        self.0.listed_keys(UserList::Watchlist).map_err(err)
    }

    /// "Not interested": the suggestions (spotlight, dice, picks, trending, similar) leave the title out.
    pub fn set_not_interested(&self, key: String, on: bool) -> Result<(), String> {
        self.0
            .set_listed(UserList::NotInterested, &key, on)
            .map_err(err)
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn not_interested_keys(&self) -> Result<Vec<String>, String> {
        self.0.listed_keys(UserList::NotInterested).map_err(err)
    }

    /// A movie's other versions (4K, HD, languages), itself included; empty when it has only one.
    pub fn versions(&self, key: String) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .versions(&key)
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// The same channel in another quality or group, for one whose stream stays dead.
    pub fn same_channel(&self, key: String, limit: u32) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .same_channel(&key, limit as usize)
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Whether the last sync is too old (or there was none).
    #[flutter_rust_bridge::frb(sync)]
    pub fn sync_due(&self) -> Result<bool, String> {
        self.0.sync_due().map_err(err)
    }

    /// Fetches the episodes that another device's user data names (Continue watching), where they are missing.
    pub async fn fetch_shows(&self) -> Result<(), String> {
        self.0.fetch_shows().await.map_err(err)
    }

    /// The section's newest searches, newest first (the field's suggestions while empty).
    #[flutter_rust_bridge::frb(sync)]
    pub fn recent_searches(&self, section: String, limit: u32) -> Result<Vec<String>, String> {
        self.0
            .recent_searches(&section, limit as usize)
            .map_err(err)
    }

    /// Logs a recovery episode (the watchdog's Health command).
    pub fn record_health(
        &self,
        key: String,
        trigger: String,
        attempts: u32,
        recovered: bool,
        secs: u32,
    ) -> Result<(), String> {
        self.0
            .record_health(&key, &trigger, attempts, recovered, secs)
            .map_err(err)
    }

    /// The newest stream_health rows (Settings → Playback → Stream health).
    pub fn health(&self, limit: u32) -> Result<Vec<HealthInfo>, String> {
        Ok(self
            .0
            .health(limit as usize)
            .map_err(err)?
            .into_iter()
            .map(|h| HealthInfo {
                at: h.at,
                key: h.key,
                name: h.name,
                trigger: h.trigger,
                attempts: h.attempts,
                recovered: h.recovered,
                secs: h.secs,
            })
            .collect())
    }

    /// A profile setting (None = never set). Keys: "buffer_preset", "adaptive_buffer", "timeshift_secs".
    #[flutter_rust_bridge::frb(sync)]
    pub fn setting(&self, key: String) -> Result<Option<String>, String> {
        self.0.setting(&key).map_err(err)
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn set_setting(&self, key: String, value: String) -> Result<(), String> {
        self.0.set_setting(&key, &value).map_err(err)
    }

    /// The buffer for an item: its override, else the profile's preset, else Balanced.
    #[flutter_rust_bridge::frb(sync)]
    pub fn buffer_for(&self, key: String) -> Result<super::playback::BufferChoice, String> {
        self.0
            .buffer_for(&key)
            .map(super::playback::choice)
            .map_err(err)
    }

    /// Whether the item has its own buffer (else it follows the profile's preset).
    #[flutter_rust_bridge::frb(sync)]
    pub fn has_channel_buffer(&self, key: String) -> Result<bool, String> {
        Ok(self.0.channel_buffer(&key).map_err(err)?.is_some())
    }

    /// Sets the item's own buffer; `preset` None clears it (back to the profile's preset).
    pub fn set_channel_buffer(
        &self,
        key: String,
        preset: Option<super::playback::BufferPreset>,
        custom_seconds: u32,
    ) -> Result<(), String> {
        self.0
            .set_channel_buffer(
                &key,
                preset.map(|p| super::playback::from_choice(p, custom_seconds)),
            )
            .map_err(err)
    }

    /// Adaptive mode: one step more buffer for this item; returns the new choice.
    #[flutter_rust_bridge::frb(sync)]
    pub fn raise_buffer(&self, key: String) -> Result<super::playback::BufferChoice, String> {
        self.0
            .raise_buffer(&key)
            .map(super::playback::choice)
            .map_err(err)
    }

    /// The item's last measured video bitrate (bit/s, 0 = unknown).
    #[flutter_rust_bridge::frb(sync)]
    pub fn bitrate(&self, key: String) -> Result<u64, String> {
        self.0.bitrate(&key).map_err(err)
    }

    pub fn set_bitrate(&self, key: String, bps: u64) -> Result<(), String> {
        self.0.set_bitrate(&key, bps).map_err(err)
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn prefer_hls(&self, key: String) -> Result<bool, String> {
        self.0.prefer_hls(&key).map_err(err)
    }

    pub fn set_prefer_hls(&self, key: String, hls: bool) -> Result<(), String> {
        self.0.set_prefer_hls(&key, hls).map_err(err)
    }

    /// Call before [stream_url] when playing: a Pluto TV channel needs a fresh session first (gerdtv_core::free).
    pub async fn prepare_stream(&self, key: String) -> Result<(), String> {
        self.0.prepare_stream(&key).await.map_err(err)
    }

    /// Fetches Pluto TV's channels into the catalogue; the app calls it after each sync (keeps the old ones on failure).
    pub async fn sync_pluto(&self) -> Result<(), String> {
        self.0.sync_pluto().await.map_err(err)
    }

    /// The play URL (holds credentials: pass it straight to the player, never log or show it).
    #[flutter_rust_bridge::frb(sync)]
    pub fn stream_url(&self, key: String, prefer_hls: bool) -> Result<String, String> {
        self.0
            .stream_url(&key, if prefer_hls { "m3u8" } else { "ts" })
            .map_err(err)
    }

    /// Apple platforms, live channels: reads the channel's TS into a local HLS for AVPlayer (gerdtv_core::hls) with
    /// `window_secs` of timeshift, at most `max_bytes` on disk under `cache_dir`; returns once the playlist has its
    /// first segments. Fails (with the message to show) when the provider sends HLS already, refuses the stream,
    /// sends nothing for 20 s, or the cache folder can't be written.
    pub async fn start_local_hls(
        &self,
        key: String,
        cache_dir: String,
        window_secs: u32,
        max_bytes: u64,
    ) -> Result<crate::api::hls::LocalHlsStream, String> {
        use gerdtv_core::hls;
        use std::sync::atomic::{AtomicU64, Ordering};
        static STARTS: AtomicU64 = AtomicU64::new(0);
        let url = self.0.stream_url(&key, "ts").map_err(err)?;
        if url.split('?').next().unwrap_or("").ends_with(".m3u8") {
            return Err("The provider sends this channel as HLS already.".into());
        }
        let cache = PathBuf::from(cache_dir);
        let n = STARTS.fetch_add(1, Ordering::SeqCst);
        if n == 0 {
            hls::sweep(&cache); // segments a crash or kill left behind
        }
        let stream = hls::LocalHls::start(
            url,
            &self.0.profile().user_agent,
            hls::stream_dir(&cache, n),
            window_secs as f64,
            max_bytes,
        )
        .await
        .map_err(|e| e.to_string())?;
        // Only a playlist with segments: AVPlayer gives up on an empty one ("Playback Stopped").
        stream.ready().await.map_err(|e| e.to_string())?;
        Ok(crate::api::hls::LocalHlsStream(std::sync::Mutex::new(
            stream,
        )))
    }

    /// Casts a channel, movie or episode to `device` (gerdtv_core::cast): the provider's address first; live TV that
    /// the device doesn't play then goes through gerdTV's own HLS on this device's network address.
    pub async fn cast_start(
        &self,
        device: crate::api::cast::CastDeviceInfo,
        key: String,
        title: String,
        cache_dir: String,
    ) -> Result<crate::api::cast::CastHandle, String> {
        let casting = self
            .0
            .cast_start(&device.device()?, &key, &title, &PathBuf::from(cache_dir))
            .await
            .map_err(err)?;
        Ok(crate::api::cast::CastHandle(casting))
    }

    // The guide (logic: gerdtv_core::epg). Settings → Guide, now/next in lists, the grid and programme search.

    /// The guide sources, the provider's first.
    pub fn guide_sources(&self) -> Result<Vec<GuideSourceInfo>, String> {
        Ok(self
            .0
            .guide_sources()
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn add_guide_url(&self, url: String) -> Result<(), String> {
        self.0.add_guide_url(&url).map_err(err)
    }

    /// An extra source's own time offset in hours (applied by the next refresh).
    pub fn set_guide_offset(&self, id: i64, hours: i32) -> Result<(), String> {
        self.0.set_guide_offset(id, hours as i64).map_err(err)
    }

    pub fn remove_guide_source(&self, id: i64) -> Result<(), String> {
        self.0.remove_guide_source(id).map_err(err)
    }

    /// Downloads and imports every source, keeping `days_ahead` days (7 desktop, 3 phone and TV) and 2 back.
    pub async fn refresh_guide(
        &self,
        days_ahead: u32,
        force: bool,
    ) -> Result<Vec<GuideSourceInfo>, String> {
        Ok(self
            .0
            .refresh_guide(days_ahead as i64, force)
            .await
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Seconds since the oldest successful import (None: never); the app refreshes when it is over 12 h.
    pub fn guide_due(&self) -> Result<bool, String> {
        self.0.guide_due().map_err(err)
    }

    /// Now and next for each item key, in the same order.
    pub fn now_next(&self, keys: Vec<String>) -> Result<Vec<NowNext>, String> {
        Ok(self
            .0
            .now_next(&keys)
            .map_err(err)?
            .into_iter()
            .map(|(now, next)| NowNext {
                now: now.map(Into::into),
                next: next.map(Into::into),
            })
            .collect())
    }

    /// The Sport page: sport now and in the next `days`, with the free fixture lists placed on the channels
    /// (`football_data`: the user's football-data.org token, or None for OpenLigaDB's leagues only).
    pub async fn sport(
        &self,
        football_data: Option<String>,
        days: u32,
    ) -> Result<Vec<SportEvent>, String> {
        use gerdtv_core::sport::SportKind as K;
        let pairs = |v: Vec<(gerdtv_core::epg::Programme, gerdtv_core::db::Hit)>| {
            v.into_iter()
                .map(|(p, h)| OnNow {
                    programme: p.into(),
                    channel: h.into(),
                })
                .collect()
        };
        Ok(self
            .0
            .sport(football_data.as_deref(), i64::from(days))
            .await
            .map_err(err)?
            .into_iter()
            .map(|e| SportEvent {
                kind: match e.kind {
                    K::Football => SportKind::Football,
                    K::Tennis => SportKind::Tennis,
                    K::Motorsport => SportKind::Motorsport,
                    K::IceHockey => SportKind::IceHockey,
                    K::Basketball => SportKind::Basketball,
                    K::Handball => SportKind::Handball,
                    K::WinterSports => SportKind::WinterSports,
                    K::Darts => SportKind::Darts,
                    K::AmericanFootball => SportKind::AmericanFootball,
                    K::Combat => SportKind::Combat,
                    K::Cycling => SportKind::Cycling,
                    K::Golf => SportKind::Golf,
                    K::Other => SportKind::Other,
                },
                competition: e.competition,
                title: e.title,
                home: e.home,
                away: e.away,
                start: e.start,
                stop: e.stop,
                fixture: e.fixture,
                followed: e.followed,
                channels: pairs(e.on),
                maybe: pairs(e.maybe),
            })
            .collect())
    }

    /// Follows (`on`) or unfollows a team, competition or word on the Sport page, a series or a Mediathek search.
    pub fn set_followed(&self, kind: FollowKind, name: String, on: bool) -> Result<(), String> {
        self.0.set_followed(kind.into(), &name, on).map_err(err)
    }

    /// Whether `name` is followed as `kind`, in any spelling that folds alike (the core matches folded names, so the
    /// Sport page's menu asks here rather than comparing strings itself).
    #[flutter_rust_bridge::frb(sync)]
    pub fn follows(&self, kind: FollowKind, name: String) -> Result<bool, String> {
        self.0.follows(kind.into(), &name).map_err(err)
    }

    /// What the user follows on the Sport page, by kind and name.
    #[flutter_rust_bridge::frb(sync)]
    pub fn followed(&self) -> Result<Vec<Followed>, String> {
        Ok(self
            .0
            .followed()
            .map_err(err)?
            .into_iter()
            .map(|(kind, name)| Followed {
                kind: kind.into(),
                name,
            })
            .collect())
    }

    /// What runs at `at` (UTC seconds) on the live channels, favourites first, one per guide channel, at most
    /// `limit`; with `genre` only films or sport.
    pub fn on_now(
        &self,
        at: i64,
        genre: Option<ProgrammeGenre>,
        limit: u32,
    ) -> Result<Vec<OnNow>, String> {
        let genre = genre.map(|g| match g {
            ProgrammeGenre::Film => gerdtv_core::epg::Genre::Film,
            ProgrammeGenre::Sport => gerdtv_core::epg::Genre::Sport,
        });
        Ok(self
            .0
            .on_at(at, genre, limit as usize)
            .map_err(err)?
            .into_iter()
            .map(|(p, h)| OnNow {
                programme: p.into(),
                channel: h.into(),
            })
            .collect())
    }

    /// "Missed it?": films of the last 7 days on channels whose archive still plays them, newest first.
    pub fn missed(&self, limit: u32) -> Result<Vec<OnNow>, String> {
        Ok(self
            .0
            .missed(limit as usize)
            .map_err(err)?
            .into_iter()
            .map(|(p, h)| OnNow {
                programme: p.into(),
                channel: h.into(),
            })
            .collect())
    }

    /// "More like this": TMDB's recommendations for a movie or series that the catalogue has (at most 12), from the
    /// answer `details` cached; empty before that or without a TMDB key.
    pub fn similar(&self, key: String) -> Result<Vec<ItemInfo>, String> {
        Ok(self
            .0
            .similar(&key, 12)
            .map_err(err)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// A random unwatched, not started pick of `kind`, leaning to the better rated (a favourite first for live).
    pub fn surprise(&self, kind: ItemKind) -> Result<Option<ItemInfo>, String> {
        Ok(self.0.surprise(to_core(kind)).map_err(err)?.map(Into::into))
    }

    /// "What should I watch?": up to `count` unwatched picks of `kind` matching `mood`; movies with `max_minutes`
    /// check runtimes via `details` (panel / TMDB cache) until enough fit.
    pub async fn pick(
        &self,
        kind: ItemKind,
        mood: Mood,
        max_minutes: Option<u32>,
        tmdb_key: Option<String>,
        count: u32,
    ) -> Result<Vec<Pick>, String> {
        let tmdb = tmdb_key
            .filter(|k| !k.trim().is_empty())
            .map(|k| gerdtv_core::tmdb::Tmdb::new(gerdtv_core::tmdb::BASE, &k));
        Ok(self
            .0
            .pick(
                to_core(kind),
                mood.into(),
                max_minutes,
                tmdb.as_ref(),
                count as usize,
            )
            .await
            .map_err(err)?
            .into_iter()
            .map(|(h, duration_secs)| Pick {
                item: h.into(),
                duration_secs,
            })
            .collect())
    }

    /// Home's spotlight for the local `day` (days since 1970-01-01 of the local date): an unwatched, well-rated new
    /// movie or series, the same all day.
    pub fn spotlight(&self, day: i64) -> Result<Option<ItemInfo>, String> {
        Ok(self.0.spotlight(day).map_err(err)?.map(Into::into))
    }

    /// Each item key's programmes overlapping `from`..`to` (UTC seconds), in the same order.
    pub fn guide_window(
        &self,
        keys: Vec<String>,
        from: i64,
        to: i64,
    ) -> Result<Vec<GuideRow>, String> {
        Ok(self
            .0
            .guide_window(&keys, from, to)
            .map_err(err)?
            .into_iter()
            .map(|v| GuideRow {
                // The stripe and filter's genre on the channel (epg::programme_genre), not the category's alone.
                programmes: v
                    .into_iter()
                    .map(|(p, g)| ProgrammeInfo {
                        genre: g.map(Into::into),
                        ..p.into()
                    })
                    .collect(),
            })
            .collect())
    }

    pub fn programme(&self, id: i64) -> Result<Option<ProgrammeInfo>, String> {
        Ok(self.0.programme(id).map_err(err)?.map(Into::into))
    }

    /// Programmes whose title, sub-title, description or channel name match, title hits first: running or upcoming
    /// soonest first, or the ended ones most recent first; `category` limits them to one group's channels.
    pub fn search_programmes(
        &self,
        query: String,
        limit: u32,
        when: ProgrammeWhen,
        category: Option<String>,
    ) -> Result<Vec<ProgrammeHit>, String> {
        let when = match when {
            ProgrammeWhen::Live => gerdtv_core::epg::When::Live,
            ProgrammeWhen::Upcoming => gerdtv_core::epg::When::Upcoming,
            ProgrammeWhen::Earlier => gerdtv_core::epg::When::Earlier,
        };
        Ok(self
            .0
            .search_programmes(&query, limit as usize, when, category.as_deref())
            .map_err(err)?
            .into_iter()
            .map(|(p, hit)| ProgrammeHit {
                programme: p.into(),
                item: hit.into(),
            })
            .collect())
    }

    /// Live channels without a guide match, in provider order (the mapping screen); an empty query lists all,
    /// otherwise those whose name contains it.
    pub fn unmatched_channels(
        &self,
        limit: u32,
        offset: u32,
        query: String,
    ) -> Result<Vec<ChannelRef>, String> {
        Ok(refs(
            self.0
                .unmatched_channels(limit as usize, offset as usize, &query)
                .map_err(err)?,
        ))
    }

    /// Guide channels an unmatched channel may be, best first.
    pub fn suggest_guide_channels(
        &self,
        item_key: String,
        limit: u32,
    ) -> Result<Vec<ChannelRef>, String> {
        Ok(refs(
            self.0
                .suggest_guide_channels(&item_key, limit as usize)
                .map_err(err)?,
        ))
    }

    /// The channels mapped by hand, with their guide channel's name.
    pub fn mapped_channels(&self) -> Result<Vec<MappedChannel>, String> {
        let rows = self.0.mapped_channels().map_err(err)?;
        Ok(rows
            .into_iter()
            .map(|(id, name, guide)| MappedChannel { id, name, guide })
            .collect())
    }

    /// Guide channels whose name or id contains the query.
    pub fn find_guide_channels(
        &self,
        query: String,
        limit: u32,
    ) -> Result<Vec<ChannelRef>, String> {
        Ok(refs(
            self.0
                .find_guide_channels(&query, limit as usize)
                .map_err(err)?,
        ))
    }

    /// The catch-up URL of a programme on a live channel, or None (no archive, out of reach, not started, not
    /// Xtream Codes). Holds credentials: pass it straight to the player, never log or show it.
    #[flutter_rust_bridge::frb(sync)]
    pub fn catchup_url(
        &self,
        key: String,
        start: i64,
        stop: i64,
    ) -> Result<Option<String>, String> {
        self.0.catchup_url(&key, start, stop).map_err(err)
    }

    /// One item by its key (a reminder's channel); None when it is gone from the catalogue.
    pub fn item(&self, key: String) -> Result<Option<ItemInfo>, String> {
        Ok(self.0.item(&key).map_err(err)?.map(Into::into))
    }

    /// Reminders still to come, soonest first.
    pub fn reminders(&self) -> Result<Vec<ReminderInfo>, String> {
        Ok(self
            .0
            .reminders()
            .map_err(err)?
            .into_iter()
            .map(|r| ReminderInfo {
                item_key: r.item_key,
                start: r.start,
                stop: r.stop,
                title: r.title,
            })
            .collect())
    }

    /// Moves with every row written to the profile's database (core Library::changes): the same number means the user
    /// data's export would be the same too.
    pub fn changes(&self) -> Result<i64, String> {
        self.0.changes().map_err(err)
    }

    /// Sets or clears a reminder.
    /// The profile's user data as JSON, for a file the user keeps (no secrets).
    pub fn export_user_data(&self) -> Result<String, String> {
        self.0.export_user_data().map_err(err)
    }

    /// Merges an exported file; returns how many entries were new or newer. The error says why a file is refused.
    pub fn import_user_data(&self, json: String) -> Result<usize, String> {
        let n = self.0.import_user_data(&json).map_err(|e| e.to_string())?;
        Ok(n.favourites
            + n.watchlist
            + n.not_interested
            + n.show_last
            + n.recents
            + n.guide_map
            + n.reminders
            + n.settings
            + n.channel_buffers
            + n.guide_urls
            + n.resume
            + n.hidden_groups
            + n.followed
            + n.kept_shows
            + n.search_history
            + n.watched
            + n.own_groups
            + n.own_names
            + n.removed)
    }

    pub fn set_reminder(&self, reminder: ReminderInfo, on: bool) -> Result<(), String> {
        let r = core::Reminder {
            item_key: reminder.item_key,
            start: reminder.start,
            stop: reminder.stop,
            title: reminder.title,
        };
        self.0.set_reminder(&r, on).map_err(err)
    }

    /// The series rules with their channels, by title.
    #[flutter_rust_bridge::frb(sync)]
    pub fn series_rules(&self) -> Result<Vec<SeriesRuleRow>, String> {
        // One joined query for the whole list (a sync call on the UI thread: no lookup per rule).
        Ok(self
            .0
            .series_rules_with_channels()
            .map_err(err)?
            .into_iter()
            .map(|(r, channel)| SeriesRuleRow {
                channel: channel.map(Into::into),
                rule: r.into(),
            })
            .collect())
    }

    /// Adds or removes a series rule (what it already set stays).
    pub fn set_series_rule(&self, rule: SeriesRuleInfo, on: bool) -> Result<(), String> {
        let r = core::SeriesRule {
            item_key: rule.item_key,
            title: rule.title,
            record: rule.record,
        };
        self.0.set_series_rule(&r, on).map_err(err)
    }

    /// The rules' programmes in the next `horizon` seconds still without their reminder or recording (a recording
    /// is found by its start `lead` seconds early); the app sets them.
    pub fn series_rule_due(&self, lead: i64, horizon: i64) -> Result<Vec<RuleDue>, String> {
        self.0
            .series_rule_due(lead, horizon)
            .map_err(err)?
            .into_iter()
            .map(|(r, p)| {
                Ok(RuleDue {
                    channel: self.0.item(&r.item_key).map_err(err)?.map(Into::into),
                    rule: r.into(),
                    programme: p.into(),
                })
            })
            .collect()
    }

    /// Maps a live item to a guide channel by hand (None: back to automatic matching).
    pub fn map_channel(&self, item_key: String, channel: Option<String>) -> Result<(), String> {
        self.0
            .map_channel(&item_key, channel.as_deref())
            .map_err(err)
    }
}
