//! The TV guide (EPG): XMLTV import, channel matching, and the queries every screen uses (now/next in lists, the
//! guide grid's window, programme details, programme search).
//!
//! - Parser: streaming over a `BufRead` (quick-xml), gzip and xz detected by their magic bytes; a 300 MB guide never
//!   sits in memory. Times are XMLTV's `YYYYMMDDhhmmss ±hhmm`, stored as UTC seconds; the profile's EPG offset is
//!   added for providers that send local time as UTC. Malformed programmes are counted and skipped.
//! - Import: one transaction per source (the provider's built-in guide, then each extra XMLTV URL); a source replaces
//!   its own rows, and a channel that already has programmes from an earlier source keeps them. Only the window
//!   (`days_back` … `days_ahead`) is stored; older rows are pruned.
//! - Matching (rebuilt after every import and sync): the user's manual mapping (`epg_map`) wins, then the item's EPG id
//!   exactly, then case-insensitively, then the normalised channel name (cleaned of prefixes and quality tags,
//!   lower-case, letters and digits only) against every XMLTV display name.
//!
//! Debug hints: `select count(*) from item_epg` = matched channels; `select * from epg_sources` shows each source's
//! last import, counts and error; a channel shows "No guide" when it has no row in item_epg.

use crate::db::clean_name;
use crate::groups::PROVIDER_NAME;
use quick_xml::events::Event;
use rusqlite::{Connection, OptionalExtension, params};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read};

pub type Result<T> = rusqlite::Result<T>;

/// One XMLTV channel.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct XmlChannel {
    pub id: String,
    pub names: Vec<String>,
    pub icon: String,
}

/// One XMLTV programme.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct XmlProgramme {
    pub channel: String,
    pub start: i64,
    pub stop: i64,
    pub title: String,
    pub sub_title: String,
    pub desc: String,
    pub category: String,
    pub episode: String,
    pub icon: String,
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct ParseStats {
    pub channels: usize,
    pub programmes: usize,
    pub skipped: usize,
}

/// `20251121170000 +0100` (or without seconds / offset) → UTC seconds.
pub fn parse_time(s: &str) -> Option<i64> {
    let s = s.trim();
    let (dt, off) = s
        .split_once(' ')
        .map(|(a, b)| (a, b.trim()))
        .unwrap_or((s, ""));
    if dt.len() < 12 || !dt[..12].bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let n = |a: usize, b: usize| dt[a..b].parse::<i64>().ok();
    let (y, mo, d, h, mi) = (n(0, 4)?, n(4, 6)?, n(6, 8)?, n(8, 10)?, n(10, 12)?);
    let sec = if dt.len() >= 14 { n(12, 14)? } else { 0 };
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || sec > 60 {
        return None;
    }
    // days_from_civil (Howard Hinnant), no date crate needed.
    let (y2, m2) = if mo <= 2 {
        (y - 1, mo + 9)
    } else {
        (y, mo - 3)
    };
    let era = y2.div_euclid(400);
    let yoe = y2 - era * 400;
    let doy = (153 * m2 + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let local = days * 86_400 + h * 3600 + mi * 60 + sec;
    let offset = if off.len() == 5 && (off.starts_with('+') || off.starts_with('-')) {
        let sign = if off.starts_with('-') { -1 } else { 1 };
        let hh: i64 = off[1..3].parse().ok()?;
        let mm: i64 = off[3..5].parse().ok()?;
        sign * (hh * 3600 + mm * 60)
    } else {
        0
    };
    Some(local - offset)
}

/// Wraps a reader in a gzip or xz decoder when it starts with their magic bytes.
pub fn maybe_unpack<'a>(mut r: impl BufRead + 'a) -> std::io::Result<Box<dyn BufRead + 'a>> {
    let magic = r.fill_buf()?;
    if magic.starts_with(&[0x1f, 0x8b]) {
        return Ok(Box::new(BufReader::new(flate2::bufread::GzDecoder::new(r))));
    }
    if magic.starts_with(b"\xfd7zXZ\0") {
        // Rytec's files. The limit caps the dictionary a (broken or hostile) file can ask for; xz's own presets need
        // at most 64 MB.
        let xz = lzma_rust2::XzReader::new_mem_limit(r, true, 65 * 1024);
        return Ok(Box::new(BufReader::new(xz)));
    }
    Ok(Box::new(r))
}

/// Streams an XMLTV document, calling back per channel and per programme.
pub fn parse(
    input: impl BufRead,
    mut on_channel: impl FnMut(XmlChannel),
    mut on_programme: impl FnMut(XmlProgramme),
) -> std::result::Result<ParseStats, quick_xml::Error> {
    let mut reader = quick_xml::Reader::from_reader(input);
    // No trim_text: quick-xml splits text at entity references, and trimming each piece would turn
    // "Tagesschau &amp; Wetter" into "Tagesschau&Wetter". The finished field is trimmed instead.
    let mut buf = Vec::new();
    let mut stats = ParseStats::default();
    let mut channel: Option<XmlChannel> = None;
    let mut prog: Option<(XmlProgramme, bool)> = None; // (programme, start/stop valid)
    let mut field: Option<&'static str> = None; // the text element being read
    let mut text = String::new();
    let attr = |e: &quick_xml::events::BytesStart, name: &str| -> String {
        e.attributes()
            .flatten()
            .find(|a| a.key.as_ref() == name)
            .and_then(|a| {
                a.normalized_value(quick_xml::XmlVersion::Implicit1_0)
                    .ok()
                    .map(|v| v.into_owned())
            })
            .unwrap_or_default()
    };
    loop {
        match reader.read_event_into(&mut buf)? {
            Event::Start(e) | Event::Empty(e) if e.name().as_ref() == "channel" => {
                channel = Some(XmlChannel {
                    id: attr(&e, "id"),
                    ..Default::default()
                });
            }
            Event::Start(e) | Event::Empty(e) if e.name().as_ref() == "programme" => {
                let start = parse_time(&attr(&e, "start"));
                let stop = parse_time(&attr(&e, "stop"));
                let ok = start.is_some();
                let start = start.unwrap_or(0);
                prog = Some((
                    XmlProgramme {
                        channel: attr(&e, "channel"),
                        start,
                        // A missing stop: half an hour (the grid needs an end; most guides always send one).
                        stop: stop.filter(|&s| s > start).unwrap_or(start + 1800),
                        ..Default::default()
                    },
                    ok,
                ));
            }
            Event::Empty(e) | Event::Start(e) if e.name().as_ref() == "icon" => {
                let src = attr(&e, "src");
                if let Some((p, _)) = &mut prog {
                    p.icon = src;
                } else if let Some(c) = &mut channel {
                    c.icon = src;
                }
            }
            Event::Start(e) => {
                field = match e.name().as_ref() {
                    "display-name" if channel.is_some() => Some("name"),
                    "title" if prog.is_some() => Some("title"),
                    "sub-title" if prog.is_some() => Some("sub"),
                    "desc" if prog.is_some() => Some("desc"),
                    "category" if prog.is_some() => Some("cat"),
                    "episode-num" if prog.is_some() => Some("ep"),
                    _ => None,
                };
                text.clear();
            }
            Event::Text(t) if field.is_some() => text.push_str(&t.xml10_content()),
            Event::CData(t) if field.is_some() => text.push_str(&t.xml10_content()),
            Event::GeneralRef(r) if field.is_some() => {
                // quick-xml hands entity references over separately: &amp; &#228; …
                if let Ok(Some(c)) = r.resolve_char_ref() {
                    text.push(c);
                } else if let Some(s) = quick_xml::escape::resolve_predefined_entity(&r) {
                    text.push_str(s);
                }
            }
            Event::End(e) => match e.name().as_ref() {
                "channel" => {
                    if let Some(c) = channel.take().filter(|c| !c.id.is_empty()) {
                        stats.channels += 1;
                        on_channel(c);
                    }
                }
                "programme" => match prog.take() {
                    Some((p, true)) if !p.channel.is_empty() && !p.title.is_empty() => {
                        stats.programmes += 1;
                        on_programme(p);
                    }
                    Some(_) => stats.skipped += 1,
                    None => {}
                },
                _ => {
                    let t = std::mem::take(&mut text).trim().to_string();
                    match (field.take(), &mut channel, &mut prog) {
                        (Some("name"), Some(c), _) => c.names.push(t),
                        (Some("title"), _, Some((p, _))) if p.title.is_empty() => p.title = t,
                        (Some("sub"), _, Some((p, _))) => p.sub_title = t,
                        (Some("desc"), _, Some((p, _))) if p.desc.is_empty() => p.desc = t,
                        (Some("cat"), _, Some((p, _))) if p.category.is_empty() => p.category = t,
                        (Some("ep"), _, Some((p, _))) if p.episode.is_empty() => p.episode = t,
                        _ => {}
                    }
                }
            },
            Event::Eof => break,
            _ => {}
        }
        buf.clear();
    }
    Ok(stats)
}

/// Country codes providers and guide files put on channel names (the ones seen in both; "TV" or "FM" must stay out).
/// LAM, ARB: regions some providers use like a country.
const COUNTRIES: &[&str] = &[
    "AE", "AL", "AM", "AR", "ARB", "AT", "AU", "AZ", "BA", "BE", "BG", "BH", "BO", "BR", "CA",
    "CH", "CL", "CN", "CO", "CY", "CZ", "DE", "DK", "DZ", "EC", "EE", "EG", "ES", "FI", "FR", "GB",
    "GR", "HR", "HU", "IE", "IL", "IN", "IQ", "IR", "IS", "IT", "JO", "JP", "KW", "LAM", "LB",
    "LT", "LU", "LV", "LY", "MA", "ME", "MK", "MT", "MX", "MY", "NL", "NO", "NZ", "PE", "PL", "PT",
    "QA", "RO", "RS", "RU", "SA", "SE", "SI", "SK", "SY", "TN", "TR", "UA", "UK", "US", "UY", "VE",
    "XK", "YE", "ZA",
];

/// A known country code (any case), in one spelling per country.
fn code(s: &str) -> Option<String> {
    let c = s.trim().to_ascii_uppercase();
    COUNTRIES.contains(&c.as_str()).then(|| match c.as_str() {
        "GB" => "UK".into(),
        "BH" => "BA".into(), // a community file's code for Bosnia and Herzegovina
        _ => c,
    })
}

/// Splits a channel name into what is left without its country code, and the code: "AT - Name", "[DE] Name",
/// "DE: Name", "|DE| Name", "Name (RS)", "Name FHD DE". Codes are upper case, so "Nova it" keeps its last word.
fn split_country(name: &str) -> (&str, Option<String>) {
    let upper = |c: &str| {
        if c.chars().any(|ch| ch.is_lowercase()) {
            None
        } else {
            code(c)
        }
    };
    let s = name.trim().trim_start_matches(['|', '[']).trim();
    if let Some((head, rest)) = s
        .split_once(['|', ':', ']'])
        .or_else(|| s.split_once(" - "))
        && let Some(c) = upper(head)
        && !rest.trim().is_empty()
    {
        return (rest.trim(), Some(c));
    }
    if let Some((rest, tail)) = name.trim().rsplit_once(char::is_whitespace)
        && let Some(c) = upper(tail.trim_matches(['(', ')', '[', ']']))
    {
        return (rest.trim(), Some(c));
    }
    (name, None)
}

/// The country a channel name says it is from.
pub fn country(name: &str) -> Option<String> {
    split_country(name).1
}

/// The country of a community guide file, from its URL (the app's presets); None for any other.
pub fn source_country(url: &str) -> Option<String> {
    let file = url.rsplit('/').next()?.split('.').next()?;
    if let Some(f) = file.strip_prefix("epg_ripper_") {
        // beIN's file is its Middle East line-up.
        return if f.starts_with("BEIN") {
            Some("QA".into())
        } else {
            code(f.get(..2)?)
        };
    }
    if let Some(f) = file.strip_prefix("rytec") {
        return code(f.get(..2)?);
    }
    if url.contains("open-epg.com/files/") {
        // Names countries in full; a file per part ("germany3").
        let name = file.trim_end_matches(|c: char| c.is_ascii_digit());
        let cc = match name {
            "albania" => "AL",
            "austria" => "AT",
            "bosnia" => "BA",
            "croatia" => "HR",
            "germany" => "DE",
            "italy" => "IT",
            "macedonia" => "MK",
            "montenegro" => "ME",
            "serbia" => "RS",
            "slovenia" => "SI",
            "switzerland" => "CH",
            "turkey" => "TR",
            "unitedkingdom" => "UK",
            _ => return None,
        };
        return Some(cc.into());
    }
    let two_letters = ["free-epg.de/api/epg/", "i.mjh.nz/"];
    two_letters
        .iter()
        .any(|h| url.contains(h))
        .then(|| code(file))
        .flatten()
}

/// The matching key of a channel name: without its country code and quality tags, lower-case, accents folded, letters
/// and digits only. A plus is spelled out: "3+" isn't "3", and "+1" is another schedule.
pub fn norm(name: &str) -> String {
    let bein = bein_name(name);
    let name = bein.as_deref().unwrap_or(name);
    let plus = clean_name(split_country(name).0).replace('+', "plus");
    crate::db::fold(&plus)
        .chars()
        .filter(|c| c.is_alphanumeric())
        .collect()
}

/// beIN's community file names its channels after logo files: "beIN_SPORTS1_DIGITAL_Mono_EN" is beIN SPORTS 1,
/// "NEW_beIN-SPORTS-MAX-05_AR" MAX 5. None for every other name.
fn bein_name(name: &str) -> Option<String> {
    let low = name.to_ascii_lowercase();
    let base = low
        .strip_suffix("_en")
        .or_else(|| low.strip_suffix("_ar"))?;
    if !(base.contains("bein") && base.contains("sports")) {
        return None;
    }
    let base = base.split("_digital_mono").next()?.replace("bein.com", "");
    let words = base
        .split(['_', '-', ' '])
        .filter(|w| !["", "new", "logos", "digital"].contains(w))
        // "05" is 5.
        .map(|w| w.trim_start_matches('0'));
    Some(words.collect())
}

/// How well a guide channel's country fits an item's, best first; None: a different country, no match. Austria,
/// Switzerland and Germany share channels; a side that names no country fits any.
fn fit(item: Option<&str>, guide: Option<&str>) -> Option<u8> {
    const DACH: [&str; 3] = ["DE", "AT", "CH"];
    match (item, guide) {
        (Some(a), Some(b)) if a == b => Some(0),
        (Some(a), Some(b)) if DACH.contains(&a) && DACH.contains(&b) => Some(1),
        (Some(_), Some(_)) => None,
        (None, _) => Some(0), // any country: the sources' order decides
        (Some(_), None) => Some(2),
    }
}

/// SQL for a source's rank (`col` holds a source id): the provider's guide first, then extra sources in the order
/// they were added (owner decision: when sources overlap, the provider's data wins). A source without a row (tests)
/// ranks by its id after every listed one.
fn rank(col: &str) -> String {
    format!(
        "coalesce((SELECT (1 - builtin) * 1000000000 + id FROM epg_sources WHERE id = {col}), 2000000000 + {col})"
    )
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct ImportStats {
    pub channels: usize,
    pub programmes: usize,
    pub skipped: usize,
    /// Programmes left out: outside the window, for a channel an earlier source already covers, or for a channel no
    /// item can take.
    pub outside: usize,
}

/// What the profile's live items can take: their guide ids and manual mappings (lower case), and the countries per
/// name key. A channel [takes] refuses can never match ([match_open]).
struct Wanted {
    ids: std::collections::HashSet<String>,
    names: HashMap<String, Vec<Option<String>>>,
}

impl Wanted {
    fn load(conn: &Connection) -> Result<Wanted> {
        let mut st = conn.prepare(&format!(
            "SELECT epg_id, {PROVIDER_NAME} FROM items WHERE kind = 0"
        ))?;
        let mut w = Wanted {
            ids: Default::default(),
            names: HashMap::new(),
        };
        let mut rows = st.query([])?;
        while let Some(r) = rows.next()? {
            let (id, name): (String, String) = (r.get(0)?, r.get(1)?);
            w.ids.insert(id.to_lowercase());
            w.names.entry(norm(&name)).or_default().push(country(&name));
        }
        let mut st = conn.prepare("SELECT channel FROM epg_map")?;
        let mut rows = st.query([])?;
        while let Some(r) = rows.next()? {
            w.ids.insert(r.get::<_, String>(0)?.to_lowercase());
        }
        Ok(w)
    }

    fn takes(&self, c: &XmlChannel, file: Option<&str>) -> bool {
        if self.names.is_empty() || self.ids.contains(&c.id.to_lowercase()) {
            return true;
        }
        let from = channel_country(&c.id, c.names.first().map_or(&c.id, |n| n), file);
        c.names
            .iter()
            .filter_map(|n| self.names.get(&norm(n)))
            .flatten()
            .any(|own| fit(own.as_deref(), from.as_deref()).is_some())
    }
}

/// A guide channel's country: its name's, its id's ending ("Name.de"), or its file's.
fn channel_country(id: &str, name: &str, file: Option<&str>) -> Option<String> {
    country(name)
        .or_else(|| id.rsplit_once('.').and_then(|(_, c)| code(c)))
        .or_else(|| file.map(str::to_string))
}

/// How much a guide may unpack to (the biggest known one: 160 MB).
const MAX_UNPACKED: u64 = 1 << 30;

/// Reads at most `left` bytes, then fails: a tiny file can unpack to terabytes.
struct Limit<R> {
    inner: R,
    left: u64,
}

impl<R: Read> Read for Limit<R> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.left = self
            .left
            .checked_sub(n as u64)
            .ok_or_else(|| std::io::Error::other("the guide is too big"))?;
        Ok(n)
    }
}

/// A fingerprint of what decides which channels an import stores ([Wanted]): live items and manual mappings.
pub fn wanted_hash(conn: &Connection) -> Result<u64> {
    use std::hash::{DefaultHasher, Hash, Hasher};
    let mut h = DefaultHasher::new();
    let mut st = conn.prepare(
        "SELECT epg_id, name FROM items WHERE kind = 0 UNION ALL SELECT item_key, channel FROM epg_map ORDER BY 1, 2",
    )?;
    let mut rows = st.query([])?;
    while let Some(r) = rows.next()? {
        (r.get::<_, String>(0)?, r.get::<_, String>(1)?).hash(&mut h);
    }
    Ok(h.finish())
}

/// How many rows one write step of an import stores at least (one transaction, the database locked only for it; a
/// step ends at a channel's end, so it may hold a few more). Small enough that a UI call waiting for the lock waits
/// a fraction of a second on a TV box, large enough to keep the transaction overhead low.
pub const IMPORT_CHUNK: usize = 5_000;

/// Imports one source's XMLTV into the guide tables in one go: [ImportPlan::read], [ImportPlan::parse], then
/// [ParsedGuide::write_step] until done, all on this connection. The app's guide refresh runs the same steps but
/// holds the database lock only for the first read and for each write step (library.rs, refresh_guide), so the UI's
/// reads never wait for a whole import (owner decision: the guide may be half-updated meanwhile). Each step swaps
/// whole channels, so a channel always shows either its old or its new schedule, never none.
/// `now`: UTC seconds; the window is now − `days_back` … now + `days_ahead`; `offset_secs` corrects provider times.
pub fn import(
    conn: &mut Connection,
    source: i64,
    input: impl Read,
    now: i64,
    days_back: i64,
    days_ahead: i64,
    offset_secs: i64,
) -> std::io::Result<ImportStats> {
    let io = std::io::Error::other;
    let plan = ImportPlan::read(conn, source, now).map_err(io)?;
    let mut guide = plan.parse(input, days_back, days_ahead, offset_secs)?;
    pause_checkpoints(conn, true).map_err(io)?;
    let written = (|| {
        while !guide.write_step(conn)? {}
        Ok::<_, std::io::Error>(())
    })();
    pause_checkpoints(conn, false).map_err(io)?;
    conn.pragma_update(None, "wal_checkpoint", "PASSIVE")
        .map_err(io)?;
    written.map(|()| guide.stats)
}

/// Pauses (or resumes) SQLite's automatic WAL checkpoints on this connection for an import's write steps. Each step's
/// commit would otherwise copy the WAL into the database file and sync it; with ~55 steps for a 300 MB guide that
/// took 3–6× as long as one transaction (13–55 s instead of 5 s on the dev machine). After the steps one checkpoint
/// copies the whole WAL, as the single transaction's commit did. Resume is needed even after a failed step, or the WAL
/// grows until the next start. 1000 pages is SQLite's default, which db::open keeps.
pub fn pause_checkpoints(conn: &Connection, pause: bool) -> Result<()> {
    conn.pragma_update(None, "wal_autocheckpoint", if pause { 0 } else { 1000 })
}

/// What an import needs from the database before parsing (read under a short lock): which channels higher-ranked
/// sources already fill, which channels the profile's items can take, and the source's country.
pub struct ImportPlan {
    source: i64,
    now: i64,
    /// Channels a higher-ranked source already fills (a schedule that has ended doesn't count): this source must not
    /// add a second schedule for them. (A lower-ranked source's schedule for a channel this one fills is removed
    /// after the import, in the last write step.)
    taken: std::collections::HashSet<String>,
    /// Channels where a higher-ranked source only has ended programmes: they keep those, so this source adds just
    /// what is still to come.
    ended: std::collections::HashSet<String>,
    wanted: Wanted,
    file: Option<String>,
    /// free-epg numbers some countries' channels ("9121"): as they are, they could hit a provider's numeric guide id.
    numbered: Option<String>,
}

impl ImportPlan {
    pub fn read(conn: &Connection, source: i64, now: i64) -> Result<ImportPlan> {
        let covered = |after: i64| -> rusqlite::Result<std::collections::HashSet<String>> {
            let mut st = conn.prepare(&format!(
                "SELECT DISTINCT channel FROM programmes WHERE stop > ?2 AND {} < {}",
                rank("source"),
                rank("?1")
            ))?;
            st.query_map([source, after], |r| r.get(0))?.collect()
        };
        let url = conn
            .query_row("SELECT url FROM epg_sources WHERE id = ?1", [source], |r| {
                r.get::<_, String>(0)
            })
            .optional()?
            .unwrap_or_default();
        let file = source_country(&url);
        Ok(ImportPlan {
            source,
            now,
            taken: covered(now)?,
            ended: covered(0)?,
            // Programmes are stored only for channels an item can take (owner decision): with dozens of community
            // files most channels are nobody's. Without any live item (no sync yet) everything is kept.
            wanted: Wanted::load(conn)?,
            numbered: url.contains("free-epg.de/").then(|| file.clone()).flatten(),
            file,
        })
    }

    /// Parses the file and keeps what this source will store, without touching the database (so without its lock).
    /// A file that doesn't parse, or has no programme at all, fails here: nothing was written, the previous guide stays.
    pub fn parse(
        self,
        input: impl Read,
        days_back: i64,
        days_ahead: i64,
        offset_secs: i64,
    ) -> std::io::Result<ParsedGuide> {
        let input = BufReader::new(Limit {
            inner: maybe_unpack(BufReader::new(input))?,
            left: MAX_UNPACKED,
        });
        let own_id = |id: String| match &self.numbered {
            Some(cc) if id.bytes().all(|b| b.is_ascii_digit()) => {
                format!("{}:{id}", cc.to_lowercase())
            }
            _ => id,
        };
        let (from, to) = (
            self.now - days_back * 86_400,
            self.now + days_ahead * 86_400,
        );
        // Both callbacks below record into these (RefCell: two closures can't both borrow them mutably).
        let channels = std::cell::RefCell::new(Vec::<XmlChannel>::new());
        // The channels no item can take. A programme whose channel the file hasn't listed yet is kept.
        let unwanted = std::cell::RefCell::new(std::collections::HashSet::<String>::new());
        let mut programmes = Vec::<XmlProgramme>::new();
        // Every channel with a programme in the file, stored or not: what [suggest] may offer.
        let mut seen = std::collections::HashSet::<String>::new();
        let mut outside = 0;
        let parsed = parse(
            input,
            |mut c| {
                c.id = own_id(c.id);
                if !self.wanted.takes(&c, self.file.as_deref()) {
                    unwanted.borrow_mut().insert(c.id.clone());
                }
                channels.borrow_mut().push(c);
            },
            |mut p| {
                p.channel = own_id(p.channel);
                if !seen.contains(&p.channel) {
                    seen.insert(p.channel.clone());
                }
                p.start += offset_secs;
                p.stop += offset_secs;
                if p.stop <= from
                    || p.start >= to
                    || self.taken.contains(&p.channel)
                    || unwanted.borrow().contains(&p.channel)
                    || (p.stop <= self.now && self.ended.contains(&p.channel))
                {
                    outside += 1;
                    return;
                }
                programmes.push(p);
            },
        )
        .map_err(std::io::Error::other)?; // the XML error type differs from io()'s rusqlite one
        // A file without a single programme is a broken one: the previous guide stays.
        if parsed.programmes == 0 {
            return Err(std::io::Error::other("the guide has no programmes"));
        }
        // A channel's programmes together (stable: their order stays), so one step swaps whole channels; the steps end
        // at the first channel boundary after IMPORT_CHUNK rows.
        programmes.sort_by(|a, b| a.channel.cmp(&b.channel));
        let mut ends = Vec::new();
        let mut from_row = 0;
        for i in 1..=programmes.len() {
            let boundary =
                i == programmes.len() || programmes[i].channel != programmes[i - 1].channel;
            if boundary && (i - from_row >= IMPORT_CHUNK || i == programmes.len()) {
                ends.push(i);
                from_row = i;
            }
        }
        Ok(ParsedGuide {
            source: self.source,
            now: self.now,
            channels: channels.into_inner(),
            programmes,
            seen: seen.into_iter().collect(),
            ends,
            old_max: 0,
            step: 0,
            stats: ImportStats {
                skipped: parsed.skipped,
                outside,
                ..Default::default()
            },
        })
    }
}

/// A parsed guide waiting to be written, one step (one transaction) at a time.
pub struct ParsedGuide {
    source: i64,
    now: i64,
    channels: Vec<XmlChannel>,
    programmes: Vec<XmlProgramme>,
    seen: Vec<String>,
    /// Where each programme step ends in `programmes` (sorted by channel; each step whole channels).
    ends: Vec<usize>,
    /// The source's highest programme id before the import: its rows up to it are the old schedule (new rows get
    /// higher ids), replaced channel by channel and the rest dropped in the last step.
    old_max: i64,
    /// Steps done: 0 replaces the source's channels and names, then one step per entry of `ends` swaps those
    /// channels' programmes, then the last step drops what's left of the old schedule, marks the filled channels and
    /// drops lower-ranked schedules they replace.
    step: usize,
    pub stats: ImportStats,
}

impl ParsedGuide {
    /// Writes the next step in its own transaction; true once the import is complete. A failing step rolls back only
    /// itself: the guide stays half-updated until the next refresh imports the file again (its etag isn't stored).
    pub fn write_step(&mut self, conn: &mut Connection) -> std::io::Result<bool> {
        let io = std::io::Error::other;
        let source = self.source;
        let chunks = self.ends.len();
        let old = format!("source = {source} AND id <= {}", self.old_max);
        let tx = conn.transaction().map_err(io)?;
        let done = if self.step == 0 {
            self.old_max = tx
                .query_row(
                    "SELECT coalesce(max(id), 0) FROM programmes WHERE source = ?1",
                    [source],
                    |r| r.get(0),
                )
                .map_err(io)?;
            for sql in [
                "DELETE FROM epg_names WHERE channel IN (SELECT id FROM epg_channels WHERE source = ?1)",
                "DELETE FROM epg_channels WHERE source = ?1",
            ] {
                tx.execute(sql, [source]).map_err(io)?;
            }
            // A channel id another source has too belongs to the higher-ranked source (a shared display name names
            // both channels; rebuild_matches picks).
            let mut ch = tx
                .prepare(&format!(
                    "INSERT INTO epg_channels (id, name, icon, source) VALUES (?1, ?2, ?3, ?4)
                     ON CONFLICT (id) DO UPDATE SET name = ?2, icon = ?3, source = ?4
                     WHERE {} < {}",
                    rank("?4"),
                    rank("epg_channels.source")
                ))
                .map_err(io)?;
            let mut nm = tx
                .prepare("INSERT OR IGNORE INTO epg_names (norm, channel) VALUES (?1, ?2)")
                .map_err(io)?;
            for c in &self.channels {
                let name = c.names.first().unwrap_or(&c.id);
                if ch
                    .execute(params![c.id, name, c.icon, source])
                    .map_err(io)?
                    > 0
                {
                    self.stats.channels += 1;
                }
                // Also for an id a higher-ranked source has: this one may be the source with the schedule.
                for n in &c.names {
                    let k = norm(n);
                    if !k.is_empty() {
                        nm.execute(params![k, c.id]).map_err(io)?;
                    }
                }
            }
            false
        } else if self.step <= chunks {
            let mut pr = tx
                .prepare(
                    "INSERT INTO programmes (channel, start, stop, title, sub_title, descr, category, episode, icon, source)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                )
                .map_err(io)?;
            let mut fts = tx
                .prepare("INSERT INTO programmes_fts (rowid, title, sub_title, descr) VALUES (?1, ?2, ?3, ?4)")
                .map_err(io)?;
            let at = if self.step == 1 {
                0
            } else {
                self.ends[self.step - 2]
            };
            let end = self.ends[self.step - 1];
            let rows = &self.programmes[at..end];
            for p in rows {
                pr.execute(params![
                    p.channel,
                    p.start,
                    p.stop,
                    p.title,
                    p.sub_title,
                    p.desc,
                    p.category,
                    p.episode,
                    p.icon,
                    source
                ])
                .map_err(io)?;
                fts.execute(params![
                    tx.last_insert_rowid(),
                    p.title,
                    p.sub_title,
                    p.desc
                ])
                .map_err(io)?;
                self.stats.programmes += 1;
            }
            // These channels' old schedule goes in the same transaction as their new one came. After the inserts: a
            // row id freed before them would be given again (max + 1) and taken for an old row.
            let mut gone = None;
            for p in rows {
                if gone != Some(&p.channel) {
                    gone = Some(&p.channel);
                    delete_programmes(&tx, &format!("{old} AND channel = ?1"), &p.channel)
                        .map_err(io)?;
                }
            }
            false
        } else {
            // Channels the new file no longer has: their old schedule goes now.
            delete_programmes(&tx, &format!("{old} AND ?1 = ?1"), "").map_err(io)?;
            let mut st = tx
                .prepare("UPDATE epg_channels SET filled = 1 WHERE id = ?1")
                .map_err(io)?;
            for id in &self.seen {
                st.execute([id]).map_err(io)?;
            }
            drop(st);
            // Lower-ranked sources' schedules for the channels this one now fills go (they come back if this one
            // drops them).
            let lower = format!(
                "SELECT id FROM programmes WHERE {} > {} AND channel IN
                   (SELECT DISTINCT channel FROM programmes WHERE source = ?1 AND stop > {})",
                rank("source"),
                rank("?1"),
                self.now
            );
            tx.execute(
                &format!("DELETE FROM programmes_fts WHERE rowid IN ({lower})"),
                [source],
            )
            .map_err(io)?;
            tx.execute(
                &format!("DELETE FROM programmes WHERE id IN ({lower})"),
                [source],
            )
            .map_err(io)?;
            true
        };
        tx.commit().map_err(io)?;
        self.step += 1;
        Ok(done)
    }
}

/// Deletes the programmes `filter` (a WHERE clause with one parameter, `?1` = `param`) selects, and their search
/// rows. The search rows go one rowid at a time: FTS5 can't narrow `rowid IN (SELECT …)` and scans its whole index
/// for it, which made an import's per-channel deletes take minutes.
fn delete_programmes(conn: &Connection, filter: &str, param: &str) -> rusqlite::Result<()> {
    let ids: Vec<i64> = conn
        .prepare(&format!("SELECT id FROM programmes WHERE {filter}"))?
        .query_map([param], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut fts = conn.prepare_cached("DELETE FROM programmes_fts WHERE rowid = ?1")?;
    let mut row = conn.prepare_cached("DELETE FROM programmes WHERE id = ?1")?;
    for id in ids {
        fts.execute([id])?;
        row.execute([id])?;
    }
    Ok(())
}

/// Removes programmes that ended before the window (call after imports and once a day).
pub fn prune(conn: &Connection, now: i64, days_back: i64) -> Result<usize> {
    // Channels with catch-up keep MISSED_DAYS: their archive still plays those programmes ("Missed it?", [missed]).
    let gone = "stop < ?1 AND (stop < ?2 OR channel NOT IN
        (SELECT e.channel FROM item_epg e JOIN items i ON i.key = e.item_key WHERE i.archive_days > 0))";
    let at = [now - days_back * 86_400, now - MISSED_DAYS * 86_400];
    conn.execute(
        &format!(
            "DELETE FROM programmes_fts WHERE rowid IN (SELECT id FROM programmes WHERE {gone})"
        ),
        at,
    )?;
    conn.execute(&format!("DELETE FROM programmes WHERE {gone}"), at)
}

/// How many days back "Missed it?" looks, and so how long channels with catch-up keep their past programmes.
pub const MISSED_DAYS: i64 = 7;

/// "Missed it?" (Home): films that ended within the last [MISSED_DAYS] days on live channels whose archive still
/// reaches their start (hidden groups left out), the newest first, one per title (repeats and HD/SD twins show
/// once), at most `limit`. Debugging an empty row: no channel has catch-up (`items.archive_days`), or its guide has
/// no categories (genre_of).
pub fn missed(
    conn: &Connection,
    now: i64,
    limit: usize,
) -> Result<Vec<(Programme, crate::db::Hit)>> {
    // Three days of every archived channel are tens of thousands of programmes: only what decides is read of them (the
    // channel's range by start; none runs for two days), sorted here, and just the shown ones are read whole.
    let mut st = conn.prepare_cached(&format!(
        "SELECT p.id, i.rowid, p.stop, i.position, p.category
         FROM items i INDEXED BY items_archive CROSS JOIN item_epg e ON e.item_key = i.key
         CROSS JOIN programmes p ON p.channel = e.channel AND p.start > ?1 - ?2 - 172800 AND p.start < ?1
           AND p.stop <= ?1 AND p.stop > ?1 - ?2
         WHERE i.kind = 0 AND i.archive_days > 0 AND p.start >= ?1 - i.archive_days * 86400 {}",
        crate::db::visible_and(conn, "i")?
    ))?;
    let mut films = Vec::new();
    let mut genres = HashMap::new();
    let mut rows = st.query(params![now, MISSED_DAYS * 86_400])?;
    while let Some(r) = rows.next()? {
        if category_genre(r.get_ref(4)?.as_str()?, &mut genres) == Some(Genre::Film) {
            let (id, item, stop): (i64, i64, i64) = (r.get(0)?, r.get(1)?, r.get(2)?);
            films.push((std::cmp::Reverse(stop), r.get::<_, i64>(3)?, id, item));
        }
    }
    films.sort_unstable();
    let mut whole = conn.prepare_cached(&format!(
        "SELECT {COLS}, {} FROM programmes p, items i WHERE p.id = ?1 AND i.rowid = ?2",
        crate::db::HIT_COLS
    ))?;
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for (_, _, id, item) in films {
        let found = whole.query_row([id, item], |r| {
            Ok((row(r)?, crate::db::hit_at(r, COLS_LEN)?))
        });
        // An import or a sync may have removed one since.
        let Some((p, hit)) = found.optional()? else {
            continue;
        };
        if !seen.insert(p.title.to_lowercase()) {
            continue;
        }
        out.push((p, hit));
        if out.len() == limit {
            break;
        }
    }
    Ok(out)
}

/// Rebuilds which guide channel each live item shows, in this order: the manual mapping; the item's guide id, exactly
/// and ignoring case; its normalised name against every display name; and finally a "twin" (an item of the same
/// normalised name, e.g. "ZDF FHD" next to a matched "DE: ZDF HD"). Only guide channels that have programmes count
/// for the automatic steps, so a provider guide that lists a channel without programmes doesn't hide an extra source
/// that has them (where both have programmes, the import gave the channel and its names to the provider).
/// Returns the number of matched items. Debugging: `SELECT * FROM item_epg WHERE item_key = …` shows the result.
pub fn rebuild_matches(conn: &mut Connection, now: i64) -> Result<usize> {
    let tx = conn.transaction()?;
    tx.execute("DELETE FROM item_epg", [])?;
    tx.execute(
        "INSERT OR IGNORE INTO item_epg (item_key, channel) SELECT item_key, channel FROM epg_map",
        [],
    )?;
    // First the channels with something still to come; then, for what is left, any schedule (a guide that couldn't be
    // refreshed for days still serves catch-up).
    for after in [now, 0] {
        match_open(&tx, after)?;
    }
    let n = tx.query_row("SELECT count(*) FROM item_epg", [], |r| r.get::<_, i64>(0))? as usize;
    tx.commit()?;
    Ok(n)
}

/// One matching pass over the items without a match, against the guide channels with a programme ending after `after`.
fn match_open(tx: &rusqlite::Transaction, after: i64) -> Result<()> {
    let filled =
        format!("EXISTS (SELECT 1 FROM programmes p WHERE p.channel = c.id AND p.stop > {after})");
    for id in ["c.id = i.epg_id", "lower(c.id) = lower(i.epg_id)"] {
        tx.execute(
            &format!(
                "INSERT OR IGNORE INTO item_epg (item_key, channel)
                 SELECT i.key, c.id FROM items i JOIN epg_channels c ON {id}
                 WHERE i.kind = 0 AND i.epg_id != '' AND {filled}"
            ),
            [],
        )?;
    }
    // Names: done in Rust (norm() isn't SQL). Per name every channel that has it, in the sources' order, with its
    // country (its name's, its id's ending as in "Name.de", or its file's) and whether it is the provider's.
    let mut names: HashMap<String, Vec<(String, Option<String>, bool)>> = HashMap::new();
    {
        let mut st = tx.prepare(&format!(
            "SELECT n.norm, n.channel, c.name, coalesce(s.url, ''), coalesce(s.builtin, 0)
             FROM epg_names n JOIN epg_channels c ON c.id = n.channel LEFT JOIN epg_sources s ON s.id = c.source
             WHERE {filled} ORDER BY {}, n.channel LIKE '%_AR.bein', n.channel", // beIN's file has each channel twice: English before Arabic
            rank("c.source")
        ))?;
        let mut rows = st.query([])?;
        while let Some(r) = rows.next()? {
            let (k, ch, name): (String, String, String) = (r.get(0)?, r.get(1)?, r.get(2)?);
            let url: String = r.get(3)?;
            let from = channel_country(&ch, &name, source_country(&url).as_deref());
            names.entry(k).or_default().push((ch, from, r.get(4)?));
        }
    }
    let open = || -> Result<Vec<(String, String)>> {
        let mut st = tx.prepare(&format!(
            "SELECT key, {PROVIDER_NAME} FROM items WHERE kind = 0 AND key NOT IN (SELECT item_key FROM item_epg)",
        ))?;
        st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()
    };
    let mut ins =
        tx.prepare("INSERT OR IGNORE INTO item_epg (item_key, channel) VALUES (?1, ?2)")?;
    for (key, name) in open()? {
        let own = country(&name);
        // The best fit; among equals the first source (min_by_key keeps the first). The provider's own channel wins
        // unless it names another country (owner decision: the provider's guide first).
        let best =
            names
                .get(&norm(&name))
                .into_iter()
                .flatten()
                .filter_map(|(ch, from, builtin)| {
                    let f = fit(own.as_deref(), from.as_deref())?;
                    Some((if *builtin && f != 1 { 0 } else { f + 1 }, ch))
                });
        if let Some((_, ch)) = best.min_by_key(|(f, _)| *f) {
            ins.execute(params![key, ch])?;
        }
    }
    // Twins: a matched item of the same name (and no other country) lends its channel to the unmatched ones.
    let mut twins: HashMap<String, Vec<(String, Option<String>)>> = HashMap::new();
    {
        let mut st = tx.prepare(&format!(
            "SELECT {PROVIDER_NAME}, e.channel FROM item_epg e JOIN items ON items.key = e.item_key ORDER BY items.position",
        ))?;
        let mut rows = st.query([])?;
        while let Some(r) = rows.next()? {
            let name: String = r.get(0)?;
            let k = norm(&name);
            if !k.is_empty() {
                twins
                    .entry(k)
                    .or_default()
                    .push((r.get(1)?, country(&name)));
            }
        }
    }
    for (key, name) in open()? {
        let own = country(&name);
        let best = twins
            .get(&norm(&name))
            .into_iter()
            .flatten()
            .filter_map(|(ch, from)| Some((fit(own.as_deref(), from.as_deref())?, ch)));
        if let Some((_, ch)) = best.min_by_key(|(f, _)| *f) {
            ins.execute(params![key, ch])?;
        }
    }
    Ok(())
}

/// A programme as the screens show it.
#[derive(Debug, Clone, PartialEq)]
pub struct Programme {
    pub id: i64,
    pub channel: String,
    pub start: i64,
    pub stop: i64,
    pub title: String,
    pub sub_title: String,
    pub desc: String,
    pub category: String,
    pub episode: String,
    /// The guide's picture of the programme (XMLTV `<icon>`), or empty.
    pub icon: String,
}

/// The columns [row] reads, in its order; [COLS_LEN] of them.
pub(crate) const COLS: &str = "p.id, p.channel, p.start, p.stop, p.title, p.sub_title, p.descr, p.category, p.episode, p.icon";
pub(crate) const COLS_LEN: usize = 10;

pub(crate) fn row(r: &rusqlite::Row) -> rusqlite::Result<Programme> {
    Ok(Programme {
        id: r.get(0)?,
        channel: r.get(1)?,
        start: r.get(2)?,
        stop: r.get(3)?,
        title: r.get(4)?,
        sub_title: r.get(5)?,
        desc: r.get(6)?,
        category: r.get(7)?,
        episode: r.get(8)?,
        icon: r.get(9)?,
    })
}

/// One channel's programmes in a guide window, each with its genre (programme_genre).
pub type GuideRow = Vec<(Programme, Option<Genre>)>;

/// A programme's genre on its channel, the one rule of Home's on-now rows and the guide's stripe and filter: its
/// category's (genre_of), or, without a category, sport on a channel named like a sport channel unless it is a repeat
/// or studio show (guides without categories). `sport_channel` is asked only then: the name scan costs (bench
/// guide/on_now_600). `memo` keeps each category's answer: a guide has few distinct ones, and genre_of scans the
/// sport keywords.
pub fn programme_genre(
    p: &Programme,
    sport_channel: impl FnOnce() -> bool,
    memo: &mut std::collections::HashMap<String, Option<Genre>>,
) -> Option<Genre> {
    if p.category.is_empty() {
        (sport_channel() && !crate::sport::not_an_event(&format!("{} {}", p.title, p.sub_title)))
            .then_some(Genre::Sport)
    } else {
        category_genre(&p.category, memo)
    }
}

/// [genre_of] with each category's answer kept in `memo`.
fn category_genre(category: &str, memo: &mut HashMap<String, Option<Genre>>) -> Option<Genre> {
    if let Some(&g) = memo.get(category) {
        return g; // no copy of the category for a lookup: the guide window asks for every programme (bench window_50ch_3h)
    }
    let g = genre_of(category);
    memo.insert(category.to_string(), g);
    g
}

/// The kinds of programme the "on now" rows pick (Home: Films on now, Sport on now).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Genre {
    Film,
    Sport,
}

/// A programme's genre from its guide category (only the first `<category>` is stored), in German or English:
/// "Spielfilm", "Movie / Drama", "Sport", "Fußball", and a sport's own name ("Tennis", "Eishockey", "Formel 1": the
/// Sport page's keywords, sport::kind_of). Guides without categories (many community ones) give none.
pub fn genre_of(category: &str) -> Option<Genre> {
    let c = crate::db::fold(category);
    let has = |words: &[&str]| words.iter().any(|w| c.contains(w));
    if has(&["sport", "fussball", "fußball", "football", "soccer"])
        || crate::sport::kind_of(category) != crate::sport::SportKind::Other
    {
        Some(Genre::Sport)
    } else if has(&["film", "movie", "kino"]) && !has(&["doku", "document", "magazin", "serie"]) {
        Some(Genre::Film)
    } else {
        None
    }
}

/// What runs at `at` on the profile's live channels (hidden groups left out), favourites first, then in provider
/// order; one channel per guide channel (an HD and an SD twin show one), at most `limit`; with `genre` only that
/// kind. Home's "on now" rows (now, or tonight's 20:15). Sport is the category's genre, or, for a programme without a
/// category, a channel named like a sport channel showing no repeat or studio show (the Sport page's rule,
/// crate::sport). Debugging an empty row: the channels' guide has no categories (genre_of) and no channel name looks
/// like a sport channel (sport::sport_channel), or nothing matched a guide (item_epg).
pub fn on_at(
    conn: &Connection,
    at: i64,
    genre: Option<Genre>,
    limit: usize,
) -> Result<Vec<(Programme, crate::db::Hit)>> {
    // The channels in order first, then each one's programme until the row is full: joined in one statement, SQLite
    // read and sorted the whole texts of everything on air for 20 tiles.
    let mut channels = conn.prepare_cached(&format!(
        "SELECT i.rowid, e.channel FROM item_epg e CROSS JOIN items i ON i.key = e.item_key
         WHERE i.kind = 0 {}
         ORDER BY (i.key IN (SELECT key FROM favourites)) DESC, i.position",
        crate::db::visible_and(conn, "i")?
    ))?;
    // The channel index finds the running programme by its start (no programme is longer than 6 h here).
    let mut running = conn.prepare_cached(
        "SELECT id, category FROM programmes WHERE channel = ?1 AND start <= ?2 AND start > ?2 - 21600 AND stop > ?2",
    )?;
    let mut whole = conn.prepare_cached(&format!(
        "SELECT {COLS}, {} FROM programmes p, items i WHERE p.id = ?1 AND i.rowid = ?2",
        crate::db::HIT_COLS
    ))?;
    let mut seen = std::collections::HashSet::new();
    let mut genres = Default::default();
    let mut out = Vec::new();
    let mut rows = channels.query([])?;
    while out.len() < limit
        && let Some(r) = rows.next()?
    {
        let (item, channel): (i64, String) = (r.get(0)?, r.get(1)?);
        if seen.contains(&channel) {
            continue;
        }
        // Without a category the item's own name has a say (programme_genre), so the channel's next item is asked too.
        let mut by_name = false;
        let mut found = None;
        let mut on = running.query(params![channel, at])?;
        while let Some(p) = on.next()? {
            let category = p.get_ref(1)?.as_str()?;
            by_name |= category.is_empty();
            if let Some(g) = genre
                && !category.is_empty()
                && category_genre(category, &mut genres) != Some(g)
            {
                continue; // most of what runs ends here, its texts unread
            }
            let (p, hit) = whole.query_row([p.get(0)?, item], |r| {
                Ok((row(r)?, crate::db::hit_at(r, COLS_LEN)?))
            })?;
            let sport = || crate::sport::sport_channel(&hit.name);
            if genre.is_none_or(|g| programme_genre(&p, sport, &mut genres) == Some(g)) {
                found = Some((p, hit));
                break;
            }
        }
        if found.is_some() || !by_name {
            seen.insert(channel);
        }
        out.extend(found);
    }
    Ok(out)
}

/// Now and next for each item key (None where the item has no guide or nothing is on).
pub fn now_next(
    conn: &Connection,
    keys: &[String],
    now: i64,
) -> Result<Vec<(Option<Programme>, Option<Programme>)>> {
    // The index is by start: without the lower bound every past programme of the channel is looked at first. No
    // programme runs for two days.
    let mut st = conn.prepare_cached(&format!(
        "SELECT {COLS} FROM item_epg e JOIN programmes p ON p.channel = e.channel
         WHERE e.item_key = ?1 AND p.start > ?2 - 172800 AND p.stop > ?2 ORDER BY p.start LIMIT 2"
    ))?;
    keys.iter()
        .map(|k| {
            let two: Vec<Programme> = st
                .query_map(params![k, now], row)?
                .collect::<rusqlite::Result<_>>()?;
            let mut it = two.into_iter();
            Ok(match it.next() {
                Some(a) if a.start <= now => (Some(a), it.next()),
                Some(a) => (None, Some(a)),
                None => (None, None),
            })
        })
        .collect()
}

/// The guide grid's data: per item key, the programmes overlapping [from, to).
pub fn window(conn: &Connection, keys: &[String], from: i64, to: i64) -> Result<Vec<GuideRow>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT {COLS} FROM item_epg e JOIN programmes p ON p.channel = e.channel
         WHERE e.item_key = ?1 AND p.start > ?2 - 172800 AND p.start < ?3 AND p.stop > ?2 ORDER BY p.start"
    ))?;
    let mut name = conn.prepare_cached("SELECT name FROM items WHERE key = ?1")?;
    let mut genres = Default::default();
    keys.iter()
        .map(|k| {
            // The channel's name is looked at once, and only if a programme has no category (programme_genre).
            let mut sport: Option<bool> = None;
            let rows: Vec<Programme> = st
                .query_map(params![k, from, to], row)?
                .collect::<Result<_>>()?;
            rows.into_iter()
                .map(|p| {
                    let g = programme_genre(
                        &p,
                        || {
                            *sport.get_or_insert_with(|| {
                                name.query_row([k], |r| r.get::<_, String>(0))
                                    .is_ok_and(|n| crate::sport::sport_channel(&n))
                            })
                        },
                        &mut genres,
                    );
                    Ok((p, g))
                })
                .collect()
        })
        .collect()
}

/// A channel's programmes titled `title` (ignoring case) that start between `from` and `to` (series rules).
pub fn titled(
    conn: &Connection,
    key: &str,
    title: &str,
    from: i64,
    to: i64,
) -> Result<Vec<Programme>> {
    let mut st = conn.prepare_cached(&format!(
        "SELECT {COLS} FROM item_epg e JOIN programmes p ON p.channel = e.channel
         WHERE e.item_key = ?1 AND p.title = ?2 COLLATE NOCASE AND p.start > ?3 AND p.start < ?4 ORDER BY p.start"
    ))?;
    st.query_map(params![key, title, from, to], row)?.collect()
}

pub fn programme(conn: &Connection, id: i64) -> Result<Option<Programme>> {
    conn.query_row(
        &format!("SELECT {COLS} FROM programmes p WHERE p.id = ?1"),
        [id],
        row,
    )
    .optional()
}

/// Which programmes a search lists: the running ones, the ones still to come, or the ended ones. Each is its own
/// group with its own limit, so a missed show isn't pushed out by everything still to come (owner decision).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum When {
    Live,
    Upcoming,
    Earlier,
}

/// Programme search for the global search: (programme, the live item that shows it, ready to play). A programme
/// matches by its title, sub-title or description, or by the name of its channel ("tnt 4" lists what runs on
/// TNT Sports 4). Order: title hits, then channel hits, then description-only hits; within each soonest first (Earlier:
/// most recent first). `category` keeps only channels of that group (the search of one group).
/// Debugging: a channel's programmes missing here usually means it has no guide match (item_epg).
pub fn search(
    conn: &Connection,
    input: &str,
    now: i64,
    limit: usize,
    when: When,
    category: Option<&str>,
) -> Result<Vec<(Programme, crate::db::Hit)>> {
    let Some(q) = crate::db::fts_query(input) else {
        return Ok(vec![]);
    };
    // The same words limited to title and sub-title, for the first tier.
    let titled = format!("{{title sub_title}} : ({q})");
    let (window, order) = match when {
        When::Live => ("p.start <= ?2 AND p.stop > ?2", "ASC"),
        When::Upcoming => ("p.start > ?2", "ASC"),
        When::Earlier => ("p.stop <= ?2", "DESC"),
    };
    // Guide channels whose item name matches (items_fts shares its rowid with items).
    let channels = "SELECT e.channel FROM item_epg e JOIN items c ON c.key = e.item_key
                    WHERE c.rowid IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?1)";
    // The title hits come first, and mostly fill the list alone: found by the word index, without going through every
    // programme whose description or channel matches (a common word is in a hundred thousand of them).
    let item = "JOIN items i ON i.key = (SELECT e.item_key FROM item_epg e JOIN items g ON g.key = e.item_key
                                  WHERE e.channel = p.channel AND (?3 IS NULL OR g.category = ?3) LIMIT 1)";
    let visible = crate::db::visible_and(conn, "i")?;
    let mut st = conn.prepare_cached(&format!(
        "WITH found AS MATERIALIZED (
             SELECT p.id, i.rowid item, p.start FROM programmes_fts f CROSS JOIN programmes p ON p.id = f.rowid {item}
             WHERE programmes_fts MATCH ?4 AND {window} {visible} ORDER BY p.start {order} LIMIT ?1)
         SELECT {COLS}, {} FROM found f CROSS JOIN programmes p ON p.id = f.id CROSS JOIN items i ON i.rowid = f.item
         ORDER BY f.start {order}",
        crate::db::HIT_COLS,
    ))?;
    let titles = st
        .query_map(params![limit as i64, now, category, titled], |r| {
            Ok((row(r)?, crate::db::hit_at(r, COLS_LEN)?))
        })?
        .collect::<Result<Vec<_>>>()?;
    if titles.len() == limit {
        return Ok(titles);
    }
    let mut st = conn.prepare_cached(&format!(
        "SELECT {COLS}, {}, CASE WHEN p.id IN (SELECT rowid FROM programmes_fts WHERE programmes_fts MATCH ?4) THEN 0
                     WHEN p.channel IN ({channels}) THEN 1 ELSE 2 END AS tier
         FROM programmes p
         JOIN items i ON i.key = (SELECT e.item_key FROM item_epg e JOIN items g ON g.key = e.item_key
                                  WHERE e.channel = p.channel AND (?5 IS NULL OR g.category = ?5) LIMIT 1)
         WHERE (p.id IN (SELECT rowid FROM programmes_fts WHERE programmes_fts MATCH ?1) OR p.channel IN ({channels}))
           AND {window} {}
         ORDER BY tier, p.start {order} LIMIT ?3",
        crate::db::HIT_COLS,
        crate::db::visible_and(conn, "i")?,
    ))?;
    st.query_map(params![q, now, limit as i64, titled, category], |r| {
        Ok((row(r)?, crate::db::hit_at(r, COLS_LEN)?))
    })?
    .collect()
}

/// Live items without a guide match (the mapping screen), in provider order.
pub fn unmatched(
    conn: &Connection,
    limit: usize,
    offset: usize,
    query: &str,
) -> Result<Vec<(String, String)>> {
    // An empty query lists all; otherwise names containing it (LIKE: ASCII case-insensitive, like find_channels).
    let mut st = conn.prepare_cached(
        "SELECT key, name FROM items WHERE kind = 0 AND key NOT IN (SELECT item_key FROM item_epg)
         AND (?3 = '' OR name LIKE '%' || ?3 || '%')
         ORDER BY position LIMIT ?1 OFFSET ?2",
    )?;
    st.query_map(params![limit as i64, offset as i64, query], |r| {
        Ok((r.get(0)?, r.get(1)?))
    })?
    .collect()
}

/// Guide channels whose name contains the query (to pick one when mapping by hand).
pub fn find_channels(
    conn: &Connection,
    query: &str,
    limit: usize,
) -> Result<Vec<(String, String)>> {
    let mut st = conn.prepare_cached(
        "SELECT id, name FROM epg_channels WHERE name LIKE '%' || ?1 || '%' OR id LIKE '%' || ?1 || '%'
         ORDER BY name LIMIT ?2",
    )?;
    st.query_map(params![query, limit as i64], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect()
}

/// A name's words for [suggest]: cleaned like [norm], split at anything that isn't a letter or digit.
fn words(name: &str) -> Vec<String> {
    let name = clean_name(split_country(name).0).replace('+', " plus ");
    crate::db::fold(&name)
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

/// How alike two names are, 0…1: the share of words they have in common (a typo counts, a wrong number doesn't:
/// "Sport 1" is no hint for "Sport 2").
fn likeness(a: &[String], b: &[String]) -> f64 {
    let numbers = |w: &[String]| {
        let mut n: Vec<String> = w
            .iter()
            .map(|w| w.chars().filter(char::is_ascii_digit).collect())
            .filter(|n: &String| !n.is_empty())
            .collect();
        n.sort();
        n
    };
    if a.is_empty() || b.is_empty() || numbers(a) != numbers(b) {
        return 0.0;
    }
    if a.concat() == b.concat() {
        return 1.0; // "W Polska" and "wPolska"
    }
    let mut left: Vec<&String> = b.iter().collect();
    let mut common = 0;
    for w in a {
        if let Some(i) = left.iter().position(|o| crate::db::is_typo(w, o)) {
            left.remove(i);
            common += 1;
        }
    }
    2.0 * common as f64 / (a.len() + b.len()) as f64
}

/// Guide channels with programmes that an unmatched item may be, best first; another country's come after the same
/// one's. The user confirms one with a tap: nothing is mapped by itself (owner decision).
pub fn suggest(conn: &Connection, item_key: &str, limit: usize) -> Result<Vec<(String, String)>> {
    let Some(name) = conn
        .query_row(
            &format!("SELECT {PROVIDER_NAME} FROM items WHERE key = ?1"),
            [item_key],
            |r| r.get::<_, String>(0),
        )
        .optional()?
    else {
        return Ok(vec![]);
    };
    let (own, mine) = (country(&name), words(&name));
    let mut st = conn.prepare(
        "SELECT c.id, c.name, coalesce(s.url, '') FROM epg_channels c LEFT JOIN epg_sources s ON s.id = c.source
         WHERE c.filled = 1",
    )?;
    let mut rows = st.query([])?;
    let mut found: Vec<(f64, String, String)> = vec![];
    while let Some(r) = rows.next()? {
        let (id, guide, url): (String, String, String) = (r.get(0)?, r.get(1)?, r.get(2)?);
        let like = likeness(&mine, &words(&guide));
        if like < 0.6 {
            continue; // fewer than about two of three words: noise
        }
        let from = channel_country(&id, &guide, source_country(&url).as_deref());
        let other = if fit(own.as_deref(), from.as_deref()).is_some() {
            0.0
        } else {
            1.0
        };
        found.push((like - other, id, guide));
    }
    found.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.2.cmp(&b.2)));
    Ok(found
        .into_iter()
        .take(limit)
        .map(|(_, id, n)| (id, n))
        .collect())
}

/// The items mapped by hand, with the guide channel's name (its id when the guide no longer has it), by name.
pub fn mapped(conn: &Connection) -> Result<Vec<(String, String, String)>> {
    let mut st = conn.prepare_cached(
        "SELECT m.item_key, i.name, coalesce(c.name, m.channel) FROM epg_map m JOIN items i ON i.key = m.item_key
         LEFT JOIN epg_channels c ON c.id = m.channel ORDER BY i.name",
    )?;
    st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
        .collect()
}

/// Maps an item to a guide channel by hand (None removes the mapping), then rebuilds the matches.
pub fn map_channel(
    conn: &mut Connection,
    item_key: &str,
    channel: Option<&str>,
    now: i64,
) -> Result<()> {
    match channel {
        Some(c) => {
            conn.execute(
                "INSERT INTO epg_map (item_key, channel, updated_at) VALUES (?1, ?2, ?3)
                 ON CONFLICT (item_key) DO UPDATE SET channel = ?2, updated_at = ?3",
                params![item_key, c, now],
            )?;
            crate::db::unmark_removed(conn, "epg_map", item_key, "")?;
        }
        // Recorded as removed, so the next sync takes the mapping away on the other devices too.
        None => crate::db::remove_user_row(
            conn,
            "DELETE FROM epg_map WHERE item_key = ?1",
            "epg_map",
            item_key,
            None,
        )?,
    };
    rebuild_matches(conn, now)?;
    Ok(())
}

/// (year, month, day) for days since 1970-01-01 (civil_from_days, Howard Hinnant; no date crate). Shared by the
/// timeshift URL (xtream.rs) and the diagnostics log's timestamps.
pub fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(m <= 2), m, d)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn times_parse_to_utc() {
        let table = [
            ("20251121170000 +0100", Some(1_763_740_800)),
            ("20251121160000 +0000", Some(1_763_740_800)),
            ("20251121160000", Some(1_763_740_800)),
            ("202511211600 +0000", Some(1_763_740_800)),
            ("20251121103000 -0530", Some(1_763_740_800)),
            ("20240229235959 +0000", Some(1_709_251_199)),
            ("2025112116", None),
            ("20251321160000 +0000", None),
            ("garbage", None),
        ];
        for (s, want) in table {
            assert_eq!(parse_time(s), want, "{s}");
        }
    }

    const DOC: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<tv>
  <channel id="ard.de"><display-name>Das Erste HD</display-name><display-name>ARD</display-name><icon src="http://l.example.invalid/ard.png"/></channel>
  <channel id="Arte.FR"><display-name>arte</display-name></channel>
  <channel id=""><display-name>no id</display-name></channel>
  <programme start="20251121170000 +0100" stop="20251121180000 +0100" channel="ard.de">
    <title lang="de">Tagesschau &amp; Wetter</title><sub-title>Folge 1</sub-title>
    <desc>Nachrichten aus M&#252;nchen</desc><category>News</category><episode-num system="onscreen">S01E02</episode-num>
    <icon src="http://l.example.invalid/ts.png"/>
  </programme>
  <programme start="20251121180000 +0100" channel="ard.de"><title><![CDATA[Sport <live>]]></title></programme>
  <programme start="bad" stop="20251121180000 +0100" channel="ard.de"><title>Broken</title></programme>
  <programme start="20251121170000 +0100" stop="20251121180000 +0100" channel="ard.de"></programme>
</tv>"#;

    #[test]
    fn parses_channels_programmes_and_quirks() {
        let (mut chs, mut progs) = (vec![], vec![]);
        let stats = parse(DOC.as_bytes(), |c| chs.push(c), |p| progs.push(p)).unwrap();
        assert_eq!(
            stats,
            ParseStats {
                channels: 2,
                programmes: 2,
                skipped: 2
            }
        );
        assert_eq!(chs[0].names, ["Das Erste HD", "ARD"]);
        assert_eq!(chs[0].icon, "http://l.example.invalid/ard.png");
        let p = &progs[0];
        assert_eq!(
            (p.title.as_str(), p.desc.as_str()),
            ("Tagesschau & Wetter", "Nachrichten aus München")
        );
        assert_eq!(
            (
                p.sub_title.as_str(),
                p.category.as_str(),
                p.episode.as_str()
            ),
            ("Folge 1", "News", "S01E02")
        );
        assert_eq!((p.start, p.stop), (1_763_740_800, 1_763_744_400));
        assert_eq!(progs[1].title, "Sport <live>");
        assert_eq!(
            progs[1].stop - progs[1].start,
            1800,
            "a missing stop means half an hour"
        );
    }

    #[test]
    fn unpacking_stops_at_the_limit() {
        let read = |left| {
            Limit {
                inner: &[0u8; 100][..],
                left,
            }
            .read_to_end(&mut vec![])
        };
        assert_eq!(read(100).unwrap(), 100);
        assert!(read(99).is_err());
    }

    #[test]
    fn gzip_and_xz_are_detected() {
        use std::io::Write;
        let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        gz.write_all(DOC.as_bytes()).unwrap();
        let bytes = gz.finish().unwrap();
        let mut n = 0;
        parse(maybe_unpack(bytes.as_slice()).unwrap(), |_| {}, |_| n += 1).unwrap();
        assert_eq!(n, 2);
        let mut xz =
            lzma_rust2::XzWriter::new(Vec::new(), lzma_rust2::XzOptions::default()).unwrap();
        xz.write_all(DOC.as_bytes()).unwrap();
        let bytes = xz.finish().unwrap();
        let mut n = 0;
        parse(maybe_unpack(bytes.as_slice()).unwrap(), |_| {}, |_| n += 1).unwrap();
        assert_eq!(n, 2);
        // A download that broke off is an error, not a short guide.
        let cut = &bytes[..bytes.len() / 2];
        assert!(parse(maybe_unpack(cut).unwrap(), |_| {}, |_| {}).is_err());
    }

    fn db_with_items() -> Connection {
        let mut c = crate::db::open(Path::new(":memory:")).unwrap();
        let pl = "#EXTM3U\n\
            #EXTINF:-1 tvg-id=\"ard.de\",DE | Das Erste FHD\nhttp://h/live/u/p/1.ts\n\
            #EXTINF:-1 tvg-id=\"arte.fr\",Arte\nhttp://h/live/u/p/2.ts\n\
            #EXTINF:-1,DE: ARD HD\nhttp://h/live/u/p/3.ts\n\
            #EXTINF:-1,Unknown Channel\nhttp://h/live/u/p/4.ts\n";
        crate::db::import_m3u(&mut c, pl.as_bytes(), &[]).unwrap();
        c
    }

    #[test]
    fn import_match_and_query() {
        let mut c = db_with_items();
        let now = 1_763_742_000; // 17:20 local: Tagesschau runs
        let stats = import(&mut c, 1, DOC.as_bytes(), now, 2, 7, 0).unwrap();
        assert_eq!((stats.channels, stats.programmes), (2, 2));
        // Matching: exact id, normalised display name ("ARD" ← "DE: ARD HD"); not "Unknown", and not Arte: its guide
        // channel has no programmes (an extra source may fill it).
        assert_eq!(rebuild_matches(&mut c, now).unwrap(), 2);
        let keys: Vec<String> = ["live:1", "live:2", "live:3", "live:4"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let nn = now_next(&c, &keys, now).unwrap();
        assert_eq!(
            nn[0].0.as_ref().map(|p| p.title.as_str()),
            Some("Tagesschau & Wetter")
        );
        assert_eq!(
            nn[0].1.as_ref().map(|p| p.title.as_str()),
            Some("Sport <live>")
        );
        assert_eq!(
            nn[0].0.as_ref().map(|p| p.icon.as_str()),
            Some("http://l.example.invalid/ts.png")
        );
        assert_eq!(nn[2].0.as_ref().map(|p| p.channel.as_str()), Some("ard.de"));
        assert_eq!(
            (nn[1].0.is_none(), nn[3].0.is_none()),
            (true, true),
            "arte has no programmes, unknown no match"
        );
        let w = window(&c, &keys[..1], now + 3600, now + 7200).unwrap();
        assert_eq!(w[0].len(), 1);
        assert_eq!(
            programme(&c, w[0][0].0.id).unwrap().unwrap().title,
            "Sport <live>"
        );
        // Programme search, umlaut-insensitive, with the item that shows it; running now = Live, not Upcoming.
        let titles = |q: &str, at: i64, when: When, group: Option<&str>| -> Vec<String> {
            search(&c, q, at, 10, when, group)
                .unwrap()
                .into_iter()
                .map(|(p, _)| p.title)
                .collect()
        };
        let hits = search(&c, "munchen", now, 10, When::Live, None).unwrap();
        assert_eq!(
            (hits.len(), hits[0].0.title.as_str()),
            (1, "Tagesschau & Wetter")
        );
        assert!(hits[0].1.key == "live:1" || hits[0].1.key == "live:3");
        assert_eq!(hits[0].0.icon, "http://l.example.invalid/ts.png");
        assert!(titles("munchen", now, When::Upcoming, None).is_empty());
        // Three hours later it has ended: only in the Earlier group.
        let later = now + 3 * 3600;
        assert!(titles("munchen", later, When::Live, None).is_empty());
        assert_eq!(titles("munchen", later, When::Earlier, None).len(), 1);
        // The channel's name finds its programmes ("ARD HD" is a matched item of ard.de).
        assert_eq!(
            titles("ard hd", now, When::Live, None),
            ["Tagesschau & Wetter"]
        );
        assert_eq!(
            titles("ard hd", now, When::Upcoming, None),
            ["Sport <live>"]
        );
        // Tiers: a title hit comes before a description-only hit that starts earlier.
        c.execute(
            "INSERT INTO programmes (channel, start, stop, title, sub_title, descr, category, episode, icon, source)
             VALUES ('ard.de', ?1, ?2, 'Wetter', '', 'Mit Sport', '', '', '', 1)",
            params![now + 600, now + 1200],
        )
        .unwrap();
        c.execute(
            "INSERT INTO programmes_fts (rowid, title, sub_title, descr)
             VALUES (last_insert_rowid(), 'Wetter', '', 'Mit Sport')",
            [],
        )
        .unwrap();
        assert_eq!(
            titles("sport", now, When::Upcoming, None),
            ["Sport <live>", "Wetter"]
        );
        // One group's search keeps only its channels (the playlist has no groups: every item is in "").
        assert_eq!(titles("sport", now, When::Upcoming, Some("")).len(), 2);
        assert!(titles("sport", now, When::Upcoming, Some("Kids")).is_empty());
        // Manual mapping wins and survives a rebuild; unmatched lists the rest.
        assert_eq!(
            unmatched(&c, 10, 0, "").unwrap(),
            [
                ("live:2".to_string(), "Arte".to_string()),
                ("live:4".to_string(), "Unknown Channel".to_string())
            ]
        );
        // The screen's search: part of the name, any case, over every page.
        assert_eq!(
            unmatched(&c, 10, 0, "known").unwrap(),
            [("live:4".to_string(), "Unknown Channel".to_string())]
        );
        assert!(unmatched(&c, 10, 0, "zdf").unwrap().is_empty());
        assert_eq!(find_channels(&c, "Erste", 5).unwrap()[0].0, "ard.de");
        map_channel(&mut c, "live:4", Some("ard.de"), now).unwrap();
        map_channel(&mut c, "live:2", Some("Arte.FR"), now).unwrap();
        assert!(
            unmatched(&c, 10, 0, "").unwrap().is_empty(),
            "a manual mapping counts, programmes or not"
        );
        assert!(now_next(&c, &keys[3..], now).unwrap()[0].0.is_some());
        // Undone: back to the automatic match (none here).
        assert_eq!(mapped(&c).unwrap().len(), 2);
        map_channel(&mut c, "live:4", None, now).unwrap();
        assert_eq!(unmatched(&c, 10, 0, "").unwrap()[0].0, "live:4");
        assert_eq!(mapped(&c).unwrap().len(), 1);
        // On now: one tile per guide channel (live:1 and live:3 share ard.de), the favourite twin first; a genre
        // only where the category says it; hidden groups left out.
        let on = |genre| -> Vec<(String, String)> {
            on_at(&c, now, genre, 10)
                .unwrap()
                .into_iter()
                .map(|(p, h)| (p.title, h.key))
                .collect()
        };
        crate::db::set_listed(&c, crate::db::UserList::Favourites, "live:3", true).unwrap();
        assert_eq!(
            on(None),
            [("Tagesschau & Wetter".to_string(), "live:3".to_string())]
        );
        assert!(on(Some(Genre::Sport)).is_empty(), "News is no genre");
        c.execute(
            "UPDATE programmes SET category = 'Fußball' WHERE title LIKE 'Tagesschau%'",
            [],
        )
        .unwrap();
        assert_eq!(on(Some(Genre::Sport)).len(), 1);
        // Without a category, a channel named like a sport channel counts as sport (guides without categories).
        c.execute_batch(
            "UPDATE programmes SET category = '' WHERE title LIKE 'Tagesschau%';
             UPDATE items SET name = 'Sport Kanal 1' WHERE key = 'live:3';",
        )
        .unwrap();
        assert_eq!(on(Some(Genre::Sport)).len(), 1);
        // The guide's stripe and filter follow the same rule (programme_genre).
        let w = window(&c, &["live:3".to_string()], now, now + 1).unwrap();
        assert_eq!(w[0][0].1, Some(Genre::Sport));
        // A category, where there is one, decides even on a sport channel.
        c.execute(
            "UPDATE programmes SET category = 'Nachrichten' WHERE title LIKE 'Tagesschau%'",
            [],
        )
        .unwrap();
        assert!(on(Some(Genre::Sport)).is_empty());
        let w = window(&c, &["live:3".to_string()], now, now + 1).unwrap();
        assert_eq!(w[0][0].1, None);
        crate::db::set_group_hidden(&c, crate::db::Kind::Live, "", true).unwrap();
        assert!(on(None).is_empty());
    }

    #[test]
    fn genres_come_from_german_and_english_categories() {
        for (category, genre) in [
            ("Spielfilm", Some(Genre::Film)),
            ("Movie / Drama", Some(Genre::Film)),
            ("Kinofilm", Some(Genre::Film)),
            ("Dokumentarfilm", None),
            ("Filmmagazin", None),
            ("Sport", Some(Genre::Sport)),
            ("Fußball", Some(Genre::Sport)),
            ("Football", Some(Genre::Sport)),
            ("Tennis", Some(Genre::Sport)),
            ("Eishockey", Some(Genre::Sport)),
            ("Formel 1", Some(Genre::Sport)),
            ("Kinderfilm", Some(Genre::Film)),
            ("News", None),
            ("", None),
        ] {
            assert_eq!(genre_of(category), genre, "{category}");
        }
    }

    #[test]
    fn reimport_replaces_and_window_and_offset_apply() {
        let mut c = db_with_items();
        let now = 1_763_742_000;
        import(&mut c, 1, DOC.as_bytes(), now, 2, 7, 0).unwrap();
        let again = import(&mut c, 1, DOC.as_bytes(), now, 2, 7, 0).unwrap();
        let n: i64 = c
            .query_row("SELECT count(*) FROM programmes", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            (again.programmes, n),
            (2, 2),
            "a source replaces its own rows"
        );
        // A second source can't add a second schedule for a channel the first already fills.
        let other = import(&mut c, 2, DOC.as_bytes(), now, 2, 7, 0).unwrap();
        assert_eq!((other.programmes, other.outside), (0, 2));
        // Far in the future: outside the window. The offset moves times (+1 h).
        let later = import(&mut c, 1, DOC.as_bytes(), now - 30 * 86_400, 2, 7, 0).unwrap();
        assert_eq!(later.programmes, 0);
        import(&mut c, 1, DOC.as_bytes(), now, 2, 7, 3600).unwrap();
        let start: i64 = c
            .query_row("SELECT min(start) FROM programmes", [], |r| r.get(0))
            .unwrap();
        assert_eq!(start, 1_763_740_800 + 3600);
        // A broken file (no programme at all) fails before anything is written: the previous guide stays.
        let broken = r#"<tv><channel id="ard.de"><display-name>ARD</display-name></channel></tv>"#;
        assert!(import(&mut c, 1, broken.as_bytes(), now, 2, 7, 0).is_err());
        let kept: i64 = c
            .query_row("SELECT count(*) FROM programmes", [], |r| r.get(0))
            .unwrap();
        assert_eq!(kept, 2, "the previous guide stays");
        // A guide bigger than one chunk is written in several steps, each its own transaction (the app frees the
        // database lock between them: library.rs, import_guide). Each step swaps whole channels, so ARD shows its old
        // or its new schedule between the steps, never none (a search or the grid during a refresh lost them).
        let progs = |channel: &str| -> String {
            (0..IMPORT_CHUNK + 1)
                .map(|i| {
                    let at = |m: usize| {
                        format!("202511{:02}{:02}{:02}00 +0000", 21 + m / 1440, m % 1440 / 60, m % 60)
                    };
                    format!(
                        r#"<programme start="{}" stop="{}" channel="{channel}"><title>P{i}</title></programme>"#,
                        at(i),
                        at(i + 1)
                    )
                })
                .collect()
        };
        let big = format!(
            r#"<tv><channel id="ard.de"><display-name>ARD</display-name></channel><channel id="arte.fr"><display-name>arte</display-name></channel>{}{}</tv>"#,
            progs("arte.fr"),
            progs("ard.de")
        );
        let ard = |c: &Connection| -> i64 {
            c.query_row(
                "SELECT count(*) FROM programmes WHERE channel = 'ard.de'",
                [],
                |r| r.get(0),
            )
            .unwrap()
        };
        let mut guide = ImportPlan::read(&c, 1, now)
            .unwrap()
            .parse(big.as_bytes(), 2, 7, 0)
            .unwrap();
        let mut steps = 1;
        while !guide.write_step(&mut c).unwrap() {
            steps += 1;
            assert!(ard(&c) > 0, "step {steps}: ARD has a schedule");
        }
        assert_eq!(
            steps, 4,
            "channels, one step per channel here, the last step"
        );
        assert_eq!(
            ard(&c) as usize,
            IMPORT_CHUNK + 1,
            "the old schedule is gone"
        );
        assert_eq!(guide.stats.programmes, 2 * (IMPORT_CHUNK + 1));
        let n: i64 = c
            .query_row("SELECT count(*) FROM programmes_fts", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n as usize, 2 * (IMPORT_CHUNK + 1));
        assert_eq!(
            prune(&c, now + 10 * 86_400, 2).unwrap(),
            2 * (IMPORT_CHUNK + 1)
        );
    }

    #[test]
    fn overlapping_sources_give_the_provider_its_channels_and_twins_borrow_a_match() {
        // Source 1 is the provider's guide, 2 an extra file (both listed, so they rank provider first).
        let mut c = crate::db::open(Path::new(":memory:")).unwrap();
        c.execute_batch(
            "INSERT INTO epg_sources (id, url, builtin, updated_at) VALUES (1, 'builtin', 1, 0), (2, 'x', 0, 0)",
        )
        .unwrap();
        let pl = "#EXTM3U\n\
            #EXTINF:-1 tvg-id=\"zdf\",DE: ZDF HD\nhttp://h/live/u/p/1.ts\n\
            #EXTINF:-1,ZDF FHD\nhttp://h/live/u/p/2.ts\n\
            #EXTINF:-1 tvg-id=\"kika\",KiKA\nhttp://h/live/u/p/3.ts\n\
            #EXTINF:-1,|DE| 3sat\nhttp://h/live/u/p/4.ts\n";
        crate::db::import_m3u(&mut c, pl.as_bytes(), &[]).unwrap();
        let now = 1_763_742_000;
        let prog = |ch: &str, title: &str| {
            format!(
                r#"<programme start="20251121170000 +0100" stop="20251121180000 +0100" channel="{ch}"><title>{title}</title></programme>"#
            )
        };
        // The provider lists ZDF with a schedule, KiKA and 3sat without one; the extra file has all three.
        let provider = format!(
            r#"<tv><channel id="zdf"><display-name>ZDF</display-name></channel>
               <channel id="kika"><display-name>KiKA</display-name></channel>
               <channel id="3sat.p"><display-name>3sat</display-name></channel>{}</tv>"#,
            prog("zdf", "Provider news")
        );
        let extra = format!(
            r#"<tv><channel id="zdf"><display-name>ZDF</display-name></channel>
               <channel id="kika"><display-name>KiKA</display-name></channel>
               <channel id="3sat.x"><display-name>3sat</display-name></channel>{}{}{}</tv>"#,
            prog("zdf", "Extra news"),
            prog("kika", "Extra cartoons"),
            prog("3sat.x", "Extra culture")
        );
        // Twice in refresh order (provider first), as two refreshes would: the second must not flip anything.
        for _ in 0..2 {
            import(&mut c, 1, provider.as_bytes(), now, 2, 7, 0).unwrap();
            import(&mut c, 2, extra.as_bytes(), now, 2, 7, 0).unwrap();
            rebuild_matches(&mut c, now).unwrap();
            let keys: Vec<String> = (1..=4).map(|i| format!("live:{i}")).collect();
            let titles: Vec<Option<String>> = now_next(&c, &keys, now)
                .unwrap()
                .into_iter()
                .map(|(n, _)| n.map(|p| p.title))
                .collect();
            assert_eq!(
                titles,
                [
                    Some("Provider news".into()),  // both have it: the provider's schedule
                    Some("Provider news".into()), // a twin of "DE: ZDF HD" (no guide id, name "ZDF")
                    Some("Extra cartoons".into()), // the provider lists KiKA without programmes
                    Some("Extra culture".into()), // "|DE| 3sat": the provider's 3sat is empty, the extra's isn't
                ]
            );
            let n: i64 = c
                .query_row(
                    "SELECT count(*) FROM programmes WHERE channel = 'zdf'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(n, 1, "one schedule per channel");
        }
    }

    #[test]
    fn a_shared_name_needs_the_right_country_and_a_running_schedule() {
        let mut c = crate::db::open(Path::new(":memory:")).unwrap();
        c.execute_batch(
            "INSERT INTO epg_sources (id, url, builtin, updated_at) VALUES (1, 'builtin', 1, 0),
             (2, 'https://h.invalid/epg_ripper_DE1.xml.gz', 0, 0), (3, 'https://h.invalid/epg_ripper_UK1.xml.gz', 0, 0),
             (4, 'https://free-epg.de/api/epg/gb.xml.gz', 0, 0)",
        )
        .unwrap();
        let pl = "#EXTM3U\n\
            #EXTINF:-1,Comedy HD UK\nhttp://h/live/u/p/1.ts\n\
            #EXTINF:-1,Comedy DE\nhttp://h/live/u/p/2.ts\n\
            #EXTINF:-1,Comedy AT\nhttp://h/live/u/p/3.ts\n\
            #EXTINF:-1,Comedy RU\nhttp://h/live/u/p/4.ts\n\
            #EXTINF:-1 tvg-id=\"old\",Krimi DE\nhttp://h/live/u/p/5.ts\n\
            #EXTINF:-1 tvg-id=\"42\",Numbered\nhttp://h/live/u/p/6.ts\n\
            #EXTINF:-1,Drama UK\nhttp://h/live/u/p/7.ts\n";
        crate::db::import_m3u(&mut c, pl.as_bytes(), &[]).unwrap();
        let now = 1_763_742_000;
        let doc = |id: &str, name: &str, hours: &str, title: &str| {
            format!(
                r#"<channel id="{id}"><display-name>{name}</display-name></channel>
                   <programme start="20251121{hours}0000 +0100" stop="20251121180000 +0100" channel="{id}"><title>{title}</title></programme>"#
            )
        };
        // The provider's schedule for "old" ended at noon; the German file has the channel under the same id.
        let ended = r#"<tv><channel id="old"><display-name>Alt</display-name></channel>
            <programme start="20251121110000 +0100" stop="20251121120000 +0100" channel="old"><title>Ended</title></programme></tv>"#;
        let de = format!(
            "<tv>{}{}</tv>",
            doc("c.de", "Comedy", "17", "German"),
            doc("old", "Krimi", "17", "Krimi now")
        );
        let uk = format!(
            "<tv>{}{}</tv>",
            doc("c.uk", "Comedy", "17", "British"),
            doc("n.uk", "Nobody", "17", "No item")
        );
        let free = format!(
            "<tv>{}{}</tv>",
            doc("42", "Other", "17", "Wrong"),
            doc("43", "Drama", "17", "British drama")
        );
        for _ in 0..2 {
            import(&mut c, 1, ended.as_bytes(), now, 2, 7, 0).unwrap();
            import(&mut c, 2, de.as_bytes(), now, 2, 7, 0).unwrap();
            import(&mut c, 3, uk.as_bytes(), now, 2, 7, 0).unwrap();
            import(&mut c, 4, free.as_bytes(), now, 2, 7, 0).unwrap();
            rebuild_matches(&mut c, now).unwrap();
            let keys: Vec<String> = (1..=7).map(|i| format!("live:{i}")).collect();
            let titles: Vec<Option<String>> = now_next(&c, &keys, now)
                .unwrap()
                .into_iter()
                .map(|(n, _)| n.map(|p| p.title))
                .collect();
            let some = |s: &str| Some(s.to_string());
            assert_eq!(
                titles,
                [
                    some("British"), // although the German file ranks first
                    some("German"),
                    some("German"), // Germany, Austria and Switzerland share channels
                    None,           // no Russian guide: better none than a wrong one
                    some("Krimi now"),
                    None, // another project's channel number 42
                    some("British drama"),
                ]
            );
            // Programmes of channels no item can take aren't stored.
            let stored: i64 = c
                .query_row(
                    "SELECT count(*) FROM programmes WHERE title IN ('No item', 'Wrong')",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(stored, 0);
        }
    }

    #[test]
    fn suggestions_are_alike_and_prefer_the_country() {
        let mut c = crate::db::open(Path::new(":memory:")).unwrap();
        let pl = "#EXTM3U\n\
            #EXTINF:-1,Kino Nord Deutschland HD DE\nhttp://h/live/u/p/1.ts\n\
            #EXTINF:-1,w Polna PL\nhttp://h/live/u/p/2.ts\n\
            #EXTINF:-1,Sport Arena 2 DE\nhttp://h/live/u/p/3.ts\n\
            #EXTINF:-1,Ganz Anders DE\nhttp://h/live/u/p/4.ts\n";
        crate::db::import_m3u(&mut c, pl.as_bytes(), &[]).unwrap();
        let mut xml = String::from("<tv>");
        for (id, name) in [
            ("a.uk", "Kino Nord Deutschland Extra"),
            ("b.de", "Kino Nord Deutschlnd Extra"), // a typo still counts
            ("d.pl", "wPolna"),
            ("e.de", "Sport Arena 1"),
            ("f.de", "Kino"),
        ] {
            xml += &format!(
                r#"<channel id="{id}"><display-name>{name}</display-name></channel>
                   <programme start="20251121170000 +0100" stop="20251121180000 +0100" channel="{id}"><title>x</title></programme>"#
            );
        }
        // No programmes: never offered.
        xml += r#"<channel id="g.de"><display-name>Ganz Anders Neu</display-name></channel></tv>"#;
        import(&mut c, 1, xml.as_bytes(), 1_763_742_000, 2, 7, 0).unwrap();
        let ids = |key: &str| -> Vec<String> {
            suggest(&c, key, 3)
                .unwrap()
                .into_iter()
                .map(|(id, _)| id)
                .collect()
        };
        assert_eq!(
            ids("live:1"),
            ["b.de", "a.uk"],
            "the other country comes last"
        );
        assert_eq!(ids("live:2"), ["d.pl"]);
        assert!(
            ids("live:3").is_empty(),
            "another number is another channel"
        );
        assert!(ids("live:4").is_empty());
    }

    #[test]
    fn names_normalise_for_matching() {
        for (raw, want) in [
            ("DE | Das Erste HD", "daserste"),
            ("[DE] ZDF FHD", "zdf"),
            ("Sky Cinema (HEVC)", "skycinema"),
            ("BBC-One", "bbcone"),
            // A country code at the end, or before a dash (several community files).
            ("Kanal 5 FHD DE", "kanal5"),
            ("AT - Kanal 5", "kanal5"),
            // Only known codes, and never the whole name.
            ("Kanal TV", "kanaltv"),
            ("DE", "de"),
            // Accents fold; a plus is a different channel, not decoration.
            ("Planète Süd", "planetesud"),
            ("3+", "3plus"),
            ("Kanal +1", "kanalplus1"),
            // beIN's file.
            ("beIN_SPORTS1_DIGITAL_Mono_EN", "beinsports1"),
            ("NEW_beIN-SPORTS-MAX-05_AR", "beinsportsmax5"),
            ("logos-_beINSPORTS8_EN", "beinsports8"),
            ("beIN_SPORTS_XTRA_04_bein.com_AR", "beinsportsxtra4"),
            ("beIN SPORTS 1 HD QA", "beinsports1"),
        ] {
            assert_eq!(norm(raw), want, "{raw}");
        }
        for (raw, want) in [
            ("Kanal 5 HD DE", Some("DE")),
            ("AT - Kanal 5", Some("AT")),
            ("|DE| Kanal", Some("DE")),
            ("GB: Kanal", Some("UK")),
            ("Kanal (RS)", Some("RS")),
            ("Kanal 5", None),
        ] {
            assert_eq!(country(raw).as_deref(), want, "{raw}");
        }
        for (url, want) in [
            ("https://h.invalid/epg_ripper_AT1.xml.gz", Some("AT")),
            ("https://h.invalid/epg_ripper_BEIN1.xml.gz", Some("QA")),
            ("https://free-epg.de/api/epg/gb.xml.gz", Some("UK")),
            ("http://www.xmltvepg.nl/rytecDE_Basic.xz", Some("DE")),
            ("https://i.mjh.nz/PlutoTV/it.xml.gz", Some("IT")),
            (
                "https://www.open-epg.com/files/unitedkingdom2.xml.gz",
                Some("UK"),
            ),
            ("https://h.invalid/guide.xml", None),
        ] {
            assert_eq!(source_country(url).as_deref(), want, "{url}");
        }
    }
}
