//! The film cache: films and episodes play through a small server on 127.0.0.1 that keeps what was downloaded.
//!
//! Why: mpv answers a switch of the audio or subtitle track with a "refresh seek": it reopens the film at the current
//! position and reads everything it had buffered once more, and holds the picture until that has caught up (5 to 7 s
//! measured on a 20 Mbit/s line). No mpv option avoids it. From this cache the second read takes milliseconds, and
//! the provider sees nothing of it: no new connection, which an account limited to one would feel.
//!
//! How: the film is cut into [CHUNK]-sized pieces, kept in one file in the app's cache folder. A missing piece is read
//! from the one provider connection, which goes on where it stands or reopens elsewhere after a real jump.
//! A server without ranges can't be cached: [FilmCache::start] fails and the app plays the film directly.
//!
//! Reading ahead ([Film::read_ahead], owner decision): once mpv reads steadily, the same connection goes on past it
//! until the budget is full (a quarter of it stays behind mpv for skipping back), so a slow or broken line shows only
//! after minutes. mpv's own buffer (RAM) stays small. It can't slow playback down: what it fetches is what mpv reads
//! next, on the only connection there is; a jump of mpv's interrupts it. [FilmCache::set_ahead] stops it while a
//! recording needs the line. [FilmCache::ahead] tells the seek bar how far it got.
//!
//! The same machinery downloads films (downloads.rs): there the store holds the whole film ([Store::whole]) and
//! remembers its pieces across restarts, so a download resumes anywhere and can be watched while it runs.
//!
//! Debugging: `curl -r 0-99 http://127.0.0.1:<port>/<token>` reads through it (the URL is in the app's log as "film
//! cache on …"); [FilmCache::connections] counts what the provider saw. The provider's URL carries the login and is
//! never logged.

use std::collections::BTreeMap;
use std::io;
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::OwnedWriteHalf;
use tokio::net::{TcpListener, TcpStream};

/// One piece of the film. Small enough that mpv's first bytes after a jump don't wait for much.
const CHUNK: u64 = 32 * 1024;
/// A wanted piece this close ahead of the provider connection is reached by reading on; further away it reopens.
const READ_ON: u64 = 1024 * 1024;
/// No bytes for this long: the connection is dead.
const STALL: Duration = Duration::from_secs(10);
/// Attempts at one piece before mpv's connection is closed (its own reconnect and the watchdog take over then).
const ATTEMPTS: u32 = 3;
/// Pieces mpv has to read in a row (512 KB) before reading ahead starts: at a film's start it jumps to the index at the
/// end and back, and reading ahead there would only reopen connections.
const STEADY: u64 = 16;
/// A download notes its pieces on disk this often; a crash loses at most this much of the note, not of the film.
const NOTE_EVERY: Duration = Duration::from_secs(10);

/// The pieces on disk: which slot of the file holds which (sorted, to drop the ones furthest from mpv).
pub(crate) struct Store {
    file: std::fs::File,
    slots: BTreeMap<u64, u64>,
    max: u64,
    /// A download's: every piece at its own place and none dropped, so the file is the film once all are there.
    whole: bool,
    /// Why nothing more could be written (disk full): it ends a download, and stops the cache's reading ahead until a
    /// piece fits again.
    error: Option<io::Error>,
}

impl Store {
    fn read(&self, chunk: u64, len: usize) -> Option<Vec<u8>> {
        let slot = *self.slots.get(&chunk)?;
        let mut data = vec![0; len];
        self.file.read_exact_at(&mut data, slot * CHUNK).ok()?;
        Some(data)
    }

    /// The pieces kept behind mpv for skipping back.
    fn back(&self) -> u64 {
        self.max / 4
    }

    /// Keeps a piece while mpv reads at `reader`; a full disk only means it isn't kept (a download ends).
    fn write(&mut self, chunk: u64, data: &[u8], reader: u64) {
        if self.slots.contains_key(&chunk) {
            return;
        }
        let taken = self.slots.len() as u64;
        let slot = if self.whole {
            chunk
        } else if taken < self.max {
            taken
        } else {
            // The furthest behind mpv goes first, then the furthest ahead (left over from before a jump back).
            let first = *self.slots.keys().next().expect("a full store has pieces");
            let last = *self
                .slots
                .keys()
                .next_back()
                .expect("a full store has pieces");
            let behind = first + self.back() < reader;
            let ahead = last > reader + (self.max - self.back());
            let gone = if behind || (first < reader && !ahead) {
                first
            } else {
                last
            };
            self.slots.remove(&gone).expect("just seen")
        };
        match self.file.write_all_at(data, slot * CHUNK) {
            Ok(()) => {
                self.slots.insert(chunk, slot);
                if !self.whole {
                    self.error = None;
                }
            }
            Err(e) if self.whole => self.error = Some(e),
            Err(e) => {
                // The slot numbering counts on every slot below len() being taken: stop growing instead.
                tracing::warn!("film cache: can't write, keeping what is there: {e}");
                self.max = (self.slots.len() as u64).max(1);
                self.error = Some(e);
            }
        }
    }

    /// A download's note of its pieces: the film's size, then a bit per piece.
    fn note(&self, size: u64) -> Vec<u8> {
        let mut bits = vec![0u8; (size.div_ceil(CHUNK)).div_ceil(8) as usize];
        for c in self.slots.keys() {
            bits[(c / 8) as usize] |= 1 << (c % 8);
        }
        [&size.to_le_bytes()[..], &bits].concat()
    }

    /// Reads [Store::note]: the size and the pieces; None when there is none or it can't be right.
    fn noted(path: &Path) -> Option<(u64, BTreeMap<u64, u64>)> {
        let raw = std::fs::read(path).ok()?;
        let size = u64::from_le_bytes(raw.get(..8)?.try_into().ok()?);
        let chunks = size.div_ceil(CHUNK);
        if size == 0 || raw.len() as u64 != 8 + chunks.div_ceil(8) {
            return None;
        }
        let has = |c: &u64| raw[8 + (c / 8) as usize] & (1 << (c % 8)) != 0;
        Some((size, (0..chunks).filter(has).map(|c| (c, c)).collect()))
    }
}

/// The one provider connection: the open answer, the next byte it delivers, and read bytes not yet a whole piece.
struct Upstream {
    resp: reqwest::Response,
    at: u64,
    rest: Vec<u8>,
}

/// What the provider connection's lock guards: the connection, and where reading ahead stands (only looked for once
/// per piece, not from mpv's place each time: a 4 GB cache has 130,000 of them).
#[derive(Default)]
struct Line {
    up: Option<Upstream>,
    /// Every piece from `from` (mpv's place when it was looked at) up to `next` is on disk.
    from: u64,
    next: u64,
    /// A download: every piece below is there.
    gap: u64,
}

/// Where mpv reads: the piece it asked for last, and how many in a row led there.
#[derive(Default)]
struct Reader {
    at: u64,
    run: u64,
    /// mpv's open requests.
    open: u32,
    /// It jumped: where its place's pieces end is looked for anew (some may have been dropped since).
    jumped: bool,
}

pub(crate) struct Film {
    url: String,
    client: reqwest::Client,
    size: u64,
    kind: String,
    store: Mutex<Store>,
    /// Held while a piece is fetched, so there is never a second provider connection.
    upstream: tokio::sync::Mutex<Line>,
    connections: Arc<AtomicU32>,
    reader: Mutex<Reader>,
    /// mpv read on (or jumped): reading ahead looks again.
    moved: tokio::sync::Notify,
    /// mpv jumped: reading ahead lets go of the connection at once.
    jumped: tokio::sync::Notify,
    /// Reading ahead is off (a recording needs the line).
    held: AtomicBool,
    /// [Line::next] for [FilmCache::ahead], without waiting for the connection's lock.
    filled: AtomicU64,
}

/// Why the provider gave nothing: its HTTP status (mpv gets the same one, so the watchdog sees a refusal), or 502.
#[derive(Debug)]
pub(crate) struct Refused(pub(crate) u16);

/// A film whose size at the provider isn't the one the pieces on disk are from.
pub(crate) const CHANGED: u16 = 0;

/// Asks for the film from byte `from` on; any success will do.
pub(crate) async fn ask(
    client: &reqwest::Client,
    url: &str,
    from: u64,
    connections: &AtomicU32,
) -> Result<reqwest::Response, Refused> {
    connections.fetch_add(1, Ordering::Relaxed);
    let asked = client
        .get(url)
        .header("range", format!("bytes={from}-"))
        .send();
    match tokio::time::timeout(STALL, asked).await {
        Ok(Ok(r)) if r.status().is_success() => Ok(r),
        Ok(Ok(r)) => Err(Refused(r.status().as_u16())),
        _ => Err(Refused(502)),
    }
}

/// Opens the film at `from`. Only a 206 will do: it names the size and proves the server knows ranges.
async fn open(
    client: &reqwest::Client,
    url: &str,
    from: u64,
    connections: &AtomicU32,
) -> Result<reqwest::Response, Refused> {
    let r = ask(client, url, from, connections).await?;
    if r.status().as_u16() == 206 {
        Ok(r)
    } else {
        Err(Refused(502))
    }
}

/// The whole film's size as a 206 names it; None without one.
pub(crate) fn size_of(r: &reqwest::Response) -> Option<u64> {
    let total = header(r, "content-range").rsplit('/').next()?;
    total.parse::<u64>().ok().filter(|n| *n > 0)
}

pub(crate) fn is_playlist(r: &reqwest::Response) -> bool {
    header(r, "content-type")
        .to_ascii_lowercase()
        .contains("mpegurl")
}

fn header<'a>(r: &'a reqwest::Response, name: &str) -> &'a str {
    r.headers()
        .get(name)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
}

/// Apple's player goes by the type alone (our address has no name), and panels call an MP4 anything.
fn film_kind(url: &str, told: String) -> String {
    let path = url
        .split(['?', '#'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    let ends = |e: &[&str]| e.iter().any(|e| path.ends_with(e));
    if ends(&[".mp4", ".m4v"]) {
        "video/mp4".into()
    } else if ends(&[".mov"]) {
        "video/quicktime".into()
    } else {
        told
    }
}

impl Film {
    fn new(url: String, client: reqwest::Client, size: u64, kind: String, store: Store) -> Film {
        Film {
            kind: film_kind(&url, kind),
            url,
            client,
            size,
            store: Mutex::new(store),
            upstream: Default::default(),
            connections: Default::default(),
            reader: Default::default(),
            moved: Default::default(),
            jumped: Default::default(),
            held: Default::default(),
            filled: Default::default(),
        }
    }

    fn chunks(&self) -> u64 {
        self.size.div_ceil(CHUNK)
    }

    fn len_of(&self, chunk: u64) -> usize {
        (self.size - chunk * CHUNK).min(CHUNK) as usize
    }

    async fn chunk(&self, chunk: u64) -> Result<Vec<u8>, Refused> {
        let kept = || self.store.lock().unwrap().read(chunk, self.len_of(chunk));
        if let Some(data) = kept() {
            return Ok(data);
        }
        let mut line = self.upstream.lock().await;
        // Another reader may have fetched it while this one waited.
        if let Some(data) = kept() {
            return Ok(data);
        }
        let mut attempt = 0;
        loop {
            match self.fetch(&mut line.up, chunk).await {
                Ok(data) => return Ok(data),
                Err(e) => {
                    line.up = None;
                    attempt += 1;
                    // A refusal (login, too many connections, gone) doesn't get better by asking again.
                    if attempt >= ATTEMPTS || (400..500).contains(&e.0) {
                        return Err(e);
                    }
                    tokio::time::sleep(Duration::from_secs(attempt as u64)).await;
                }
            }
        }
    }

    /// Reads on (or reopens) until `wanted` is there; every whole piece on the way is kept.
    async fn fetch(&self, up: &mut Option<Upstream>, wanted: u64) -> Result<Vec<u8>, Refused> {
        let start = wanted * CHUNK;
        let near = |u: &Upstream| u.at <= start && start - u.at <= READ_ON;
        if !up.as_ref().is_some_and(near) {
            *up = None; // closed before the next one opens: the account may allow a single connection
            let resp = open(&self.client, &self.url, start, &self.connections).await?;
            // Another film under the same address (the provider replaced it): its bytes don't fit the ones here.
            if size_of(&resp) != Some(self.size) {
                return Err(Refused(CHANGED));
            }
            *up = Some(Upstream {
                resp,
                at: start,
                rest: Vec::new(),
            });
        }
        let u = up.as_mut().expect("opened above");
        loop {
            let chunk = u.at / CHUNK;
            let len = self.len_of(chunk);
            while u.rest.len() < len {
                match tokio::time::timeout(STALL, u.resp.chunk()).await {
                    Ok(Ok(Some(bytes))) => u.rest.extend_from_slice(&bytes),
                    _ => return Err(Refused(502)), // ended early, broke off or stalled
                }
            }
            let tail = u.rest.split_off(len);
            let data = std::mem::replace(&mut u.rest, tail);
            u.at += len as u64;
            let reader = self.reader.lock().unwrap().at;
            self.store.lock().unwrap().write(chunk, &data, reader);
            if chunk == wanted {
                return Ok(data);
            }
        }
    }

    /// mpv asks for `chunk`: a new request (`jump`), or the next piece of one.
    fn reads(&self, chunk: u64, jump: bool) {
        {
            let mut r = self.reader.lock().unwrap();
            r.run = if jump { 0 } else { r.run + 1 };
            r.at = chunk;
            r.jumped |= jump;
        }
        if jump {
            self.filled.store(chunk, Ordering::Relaxed);
            self.jumped.notify_waiters();
        }
        self.moved.notify_one();
    }

    /// The next piece to fetch ahead of mpv, None while there is nothing to do: mpv hasn't settled yet, the budget is
    /// full, everything is there. A download goes on without mpv too, first behind its place, then what is missing.
    fn missing(&self, line: &mut Line) -> Option<u64> {
        let (at, run, open) = {
            let r = self.reader.lock().unwrap();
            (r.at, r.run, r.open)
        };
        let store = self.store.lock().unwrap();
        // On hold, or the cache's disk is full: asking for what can't be kept would only reopen the connection.
        if self.held.load(Ordering::Relaxed) || (!store.whole && store.error.is_some()) {
            return None;
        }
        // A film in the cache is only read ahead while mpv reads it; a download just waits for mpv's jumps to end.
        if (open > 0 || !store.whole) && (open == 0 || run < STEADY) {
            return None;
        }
        let end = if store.whole {
            self.chunks()
        } else {
            self.chunks().min(at + (store.max - store.back()))
        };
        let jumped = std::mem::take(&mut self.reader.lock().unwrap().jumped);
        if jumped || at < line.from || at > line.next {
            line.next = at;
        }
        line.from = at;
        while line.next < end && store.slots.contains_key(&line.next) {
            line.next += 1;
        }
        self.filled.store(line.next, Ordering::Relaxed);
        if line.next < end {
            return Some(line.next);
        }
        if store.whole {
            while line.gap < end && store.slots.contains_key(&line.gap) {
                line.gap += 1;
            }
            return Some(line.gap).filter(|g| *g < end);
        }
        None
    }

    /// Fetches ahead of mpv for as long as the film is open. A failure waits (1, 2, 4 … 30 s) and tries again; mpv's
    /// own reads don't wait for that. `failed` hears of each one and ends it by answering true.
    async fn read_ahead(&self, mut failed: impl FnMut(Option<u16>) -> bool) {
        let mut failures = 0u32;
        loop {
            let jumped = self.jumped.notified();
            let step = async {
                let mut line = self.upstream.lock().await;
                let chunk = self.missing(&mut line)?;
                let got = self.fetch(&mut line.up, chunk).await;
                if got.is_err() {
                    line.up = None;
                }
                Some(got.map(|_| ()))
            };
            let done = tokio::select! {
                done = step => done,
                () = jumped => continue,
            };
            match done {
                Some(Ok(())) => {
                    failures = 0;
                    if failed(None) {
                        return;
                    }
                }
                Some(Err(e)) => {
                    if failed(Some(e.0)) {
                        return;
                    }
                    tokio::time::sleep(Duration::from_secs((1 << failures.min(5)).min(30))).await;
                    failures += 1;
                }
                None => {
                    if failed(None) {
                        return;
                    }
                    self.moved.notified().await;
                }
            }
        }
    }

    /// Serves the film on `host` (127.0.0.1, or the network address for another device): its address with a random
    /// port and token, and the server's task.
    async fn serve(
        self: &Arc<Film>,
        bind: &str,
        host: &str,
    ) -> io::Result<(String, tokio::task::AbortHandle)> {
        let token = crate::hls::random_token()?;
        let listener = TcpListener::bind((bind, 0)).await?;
        let url = format!("http://{host}:{}/{token}", listener.local_addr()?.port());
        let film = self.clone();
        let task = tokio::spawn(async move {
            // The readers live in this set, so stopping the server also ends them and the provider connection.
            let mut readers = tokio::task::JoinSet::new();
            loop {
                // A connection that broke off before it was taken, or no file handle free: not the server's end.
                let Ok((stream, _)) = listener.accept().await else {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    continue;
                };
                readers.spawn(answer(stream, token.clone(), film.clone()));
                while readers.try_join_next().is_some() {}
            }
        })
        .abort_handle();
        Ok((url, task))
    }
}

/// A film being played through the cache. The server and the file go with [FilmCache::stop] or when dropped.
pub struct FilmCache {
    url: String,
    dir: PathBuf,
    film: Arc<Film>,
    tasks: [tokio::task::AbortHandle; 2],
}

impl FilmCache {
    /// Opens the film at the provider and serves it. Fails when the provider refuses it, knows no ranges or sends a
    /// playlist: the app then plays the address itself. `dir` is this film's own folder; `max_bytes` the disk budget.
    pub async fn start(
        upstream: String,
        user_agent: &str,
        dir: PathBuf,
        max_bytes: u64,
    ) -> io::Result<FilmCache> {
        let client = client(user_agent)?;
        let connections = AtomicU32::new(0);
        let resp = open(&client, &upstream, 0, &connections)
            .await
            .map_err(|e| io::Error::other(format!("the provider answered {}", e.0)))?;
        let size = size_of(&resp).ok_or_else(|| io::Error::other("the provider names no size"))?;
        if is_playlist(&resp) {
            return Err(io::Error::other("a playlist, not a film"));
        }
        let kind = header(&resp, "content-type").to_string();
        std::fs::create_dir_all(&dir)?;
        let store = Store {
            file: store_file(&dir.join("film"), true)?,
            slots: BTreeMap::new(),
            max: (max_bytes / CHUNK).max(1),
            whole: false,
            error: None,
        };
        let film = Film::new(upstream, client, size, kind, store);
        film.connections.store(1, Ordering::Relaxed);
        film.upstream.lock().await.up = Some(Upstream {
            resp,
            at: 0,
            rest: Vec::new(),
        });
        let film = Arc::new(film);
        let (url, server) = film.serve("127.0.0.1", "127.0.0.1").await?;
        tracing::info!("film cache on {url}");
        let f = film.clone();
        let ahead = tokio::spawn(async move { f.read_ahead(|_| false).await }).abort_handle();
        Ok(FilmCache {
            url,
            dir,
            film,
            tasks: [server, ahead],
        })
    }

    /// The address for mpv.
    pub fn url(&self) -> &str {
        &self.url
    }

    /// How often the provider was asked so far.
    pub fn connections(&self) -> u32 {
        self.film.connections.load(Ordering::Relaxed)
    }

    /// Reading ahead on or off.
    pub fn set_ahead(&self, on: bool) {
        self.film.set_ahead(on);
    }

    /// How much of the film (0–1) lies on disk right after what mpv read.
    pub fn ahead(&self) -> f64 {
        self.film.ahead()
    }

    pub fn stop(&self) {
        self.tasks.iter().for_each(|t| t.abort());
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Drop for FilmCache {
    fn drop(&mut self) {
        self.stop();
    }
}

pub(crate) fn client(user_agent: &str) -> io::Result<reqwest::Client> {
    crate::net::client_builder()
        .user_agent(user_agent)
        // A film is compressed already; gzip would also drop the ranges.
        .no_gzip()
        .build()
        .map_err(|e| io::Error::other(crate::net::error_text(e)))
}

fn store_file(path: &Path, empty: bool) -> io::Result<std::fs::File> {
    std::fs::File::options()
        .read(true)
        .write(true)
        .create(empty)
        .truncate(empty)
        .open(path)
}

impl Film {
    fn set_ahead(&self, on: bool) {
        self.held.store(!on, Ordering::Relaxed);
        self.moved.notify_one();
    }

    pub(crate) fn ahead(&self) -> f64 {
        let at = self.reader.lock().unwrap().at;
        let filled = self.filled.load(Ordering::Relaxed);
        filled.saturating_sub(at) as f64 / self.chunks() as f64
    }

    /// A download into `part`, its pieces noted in `map`: goes on from what an earlier run noted, else with `resp`,
    /// the provider's first answer (a 206).
    pub(crate) fn download(
        url: String,
        client: reqwest::Client,
        part: &Path,
        map: &Path,
        resp: Option<reqwest::Response>,
    ) -> io::Result<Film> {
        let (size, slots) = match &resp {
            None => Store::noted(map).ok_or_else(|| io::Error::other("nothing noted"))?,
            Some(r) => (
                size_of(r).ok_or_else(|| io::Error::other("the provider names no size"))?,
                BTreeMap::new(),
            ),
        };
        let file = store_file(part, resp.is_some())?;
        // A note without its film (or with a shorter one) would leave holes nobody fetches.
        let noted = slots.last_key_value().map_or(0, |(c, _)| c * CHUNK + 1);
        if file.metadata()?.len() < noted {
            return Err(io::Error::other("the note isn't this file's"));
        }
        let store = Store {
            file,
            slots,
            max: u64::MAX,
            whole: true,
            error: None,
        };
        let mut film = Film::new(url, client, size, "application/octet-stream".into(), store);
        film.upstream.get_mut().up = resp.map(|resp| Upstream {
            resp,
            at: 0,
            rest: Vec::new(),
        });
        Ok(film)
    }

    /// The bytes on disk and the film's size.
    pub(crate) fn progress(&self) -> (u64, u64) {
        let kept = self.store.lock().unwrap().slots.len() as u64;
        ((kept * CHUNK).min(self.size), self.size)
    }

    pub(crate) fn note(&self, map: &Path) -> io::Result<()> {
        // The film's bytes go to the disk before the note, so it never names a piece a power cut took; outside the
        // lock, as a slow disk takes its time and mpv reads meanwhile.
        let (note, file) = {
            let store = self.store.lock().unwrap();
            (store.note(self.size), store.file.try_clone()?)
        };
        file.sync_data()?;
        let new = map.with_extension("map-new");
        std::fs::write(&new, note)?;
        std::fs::rename(new, map)
    }

    /// Closes the provider connection (nobody reads any more).
    pub(crate) async fn hang_up(&self) {
        self.upstream.lock().await.up = None;
    }

    /// The byte ranges a download still lacks (`from` to before `to`), cut to `most` bytes each: for a downloader
    /// outside the core.
    pub(crate) fn gaps(&self, most: u64) -> Vec<(u64, u64)> {
        let store = self.store.lock().unwrap();
        let most = (most / CHUNK).max(1);
        let mut out: Vec<(u64, u64)> = Vec::new();
        for c in (0..self.chunks()).filter(|c| !store.slots.contains_key(c)) {
            match out.last_mut() {
                Some((from, to)) if *to == c && c - *from < most => *to += 1,
                _ => out.push((c, c + 1)),
            }
        }
        out.iter()
            .map(|(from, to)| (from * CHUNK, (to * CHUNK).min(self.size)))
            .collect()
    }

    /// Takes in one of [Film::gaps] another downloader fetched.
    pub(crate) fn absorb(&self, segment: &Path, from: u64) -> io::Result<()> {
        use std::io::Read;
        let mut file = std::fs::File::open(segment)?;
        let len = file.metadata()?.len();
        let whole = from + len == self.size || len.is_multiple_of(CHUNK);
        if len == 0 || !from.is_multiple_of(CHUNK) || from + len > self.size || !whole {
            return Err(io::Error::other("not a piece of this film"));
        }
        let mut store = self.store.lock().unwrap();
        for chunk in from / CHUNK..(from + len).div_ceil(CHUNK) {
            let mut data = vec![0; self.len_of(chunk)];
            file.read_exact(&mut data)?;
            store.write(chunk, &data, 0);
        }
        store.error.take().map_or(Ok(()), Err)
    }

    /// Fetches a download's missing pieces until all are there (Ok), the provider refuses it (its status, after three
    /// tries in a row; [CHANGED]) or the disk is full. `waiting` hears whether the line is down at the moment.
    pub(crate) async fn fetch_all(
        &self,
        map: &Path,
        waiting: impl Fn(bool),
    ) -> Result<(), Result<u16, io::Error>> {
        let mut end = None;
        let mut refusals = 0;
        let mut noted = std::time::Instant::now();
        self.read_ahead(|failure| {
            waiting(failure.is_some());
            if let Some(e) = self.store.lock().unwrap().error.take() {
                end = Some(Err(Err(e)));
            } else if self.progress().0 >= self.size {
                end = Some(Ok(()));
            } else if let Some(code) = failure {
                // Only refusals in a row: a dead line in between says nothing about the login.
                refusals = if matches!(code, 401 | 403 | 404) {
                    refusals + 1
                } else {
                    0
                };
                if code == CHANGED || refusals >= ATTEMPTS {
                    end = Some(Err(Ok(code)));
                }
            } else {
                refusals = 0;
            }
            if noted.elapsed() > NOTE_EVERY {
                noted = std::time::Instant::now();
                let _ = self.note(map); // the next one tries again
            }
            end.is_some()
        })
        .await;
        end.expect("reading ahead ends only with a reason")
    }

    /// Serves a film that is a file here, whole (a download for another device on the network).
    pub(crate) fn of_file(path: &Path) -> io::Result<Film> {
        let file = std::fs::File::open(path)?;
        let size = file.metadata()?.len();
        let store = Store {
            file,
            slots: (0..size.div_ceil(CHUNK)).map(|c| (c, c)).collect(),
            max: u64::MAX,
            whole: true,
            error: None,
        };
        Ok(Film::new(
            String::new(),
            client("gerdTV")?,
            size,
            "application/octet-stream".into(),
            store,
        ))
    }

    pub(crate) async fn serve_at(
        self: &Arc<Film>,
        lan: Option<&str>,
    ) -> io::Result<(String, tokio::task::AbortHandle)> {
        match lan {
            Some(ip) => self.serve("0.0.0.0", ip).await,
            None => self.serve("127.0.0.1", "127.0.0.1").await,
        }
    }
}

/// `Range: bytes=<from>-[<last>]`: the first byte and the one after the last. mpv only asks for open ends, iOS's
/// downloader (a copy from another device) for pieces. No header means the whole film.
fn range(head: &str, size: u64) -> (u64, u64) {
    let asked = head
        .lines()
        .filter_map(|l| l.split_once(':'))
        .find(|(k, _)| k.eq_ignore_ascii_case("range"))
        .and_then(|(_, v)| v.trim().strip_prefix("bytes=")?.split_once('-'));
    let (from, last) = asked.unwrap_or(("0", ""));
    (
        from.parse().unwrap_or(0),
        last.parse::<u64>()
            .map_or(size, |l| l.saturating_add(1).min(size)),
    )
}

/// Answers one request of mpv, until mpv closes it (a seek, a track switch).
async fn answer(mut stream: TcpStream, token: String, film: Arc<Film>) {
    let Some(head) = crate::hls::request_head(&mut stream).await else {
        return;
    };
    let (mut gone, out) = stream.into_split();
    // mpv sends nothing more, so a finished read means it hung up: let go of the provider connection at once, also
    // while the first piece is still on its way, or mpv's next request would wait behind one nobody reads.
    let mut byte = [0u8; 1];
    tokio::select! {
        () = send(out, &head, &token, &film) => {}
        _ = gone.read(&mut byte) => {}
    }
}

/// Counts a request of mpv's as open, however it ends (it is dropped when mpv hangs up).
struct Open<'a>(&'a Film);

impl Open<'_> {
    fn new(film: &Film) -> Open<'_> {
        film.reader.lock().unwrap().open += 1;
        Open(film)
    }
}

impl Drop for Open<'_> {
    fn drop(&mut self) {
        self.0.reader.lock().unwrap().open -= 1;
        // A download goes on by itself again.
        self.0.moved.notify_one();
    }
}

/// The answer itself: the asked bytes.
async fn send(mut stream: OwnedWriteHalf, head: &str, token: &str, film: &Film) {
    let (from, end) = range(head, film.size);
    let known = head
        .strip_prefix("GET /")
        .and_then(|l| l.split(' ').next())
        .is_some_and(|p| p == token);
    let status =
        |code: u16| format!("HTTP/1.1 {code} -\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
    if !known || from >= end {
        let code = if known { 416 } else { 404 };
        let _ = stream.write_all(status(code).as_bytes()).await;
        return;
    }
    // The first piece before the headers: a refusal then reaches mpv as its HTTP status.
    let mut chunk = from / CHUNK;
    let _open = Open::new(film);
    film.reads(chunk, true);
    let mut data = match film.chunk(chunk).await {
        Ok(mut d) => d.split_off((from % CHUNK) as usize),
        Err(e) => {
            let code = if e.0 == CHANGED { 502 } else { e.0 };
            let _ = stream.write_all(status(code).as_bytes()).await;
            return;
        }
    };
    let head = format!(
        "HTTP/1.1 206 Partial Content\r\ncontent-type: {}\r\naccept-ranges: bytes\r\ncontent-length: {}\r\n\
         content-range: bytes {from}-{}/{}\r\nconnection: close\r\n\r\n",
        film.kind,
        end - from,
        end - 1,
        film.size
    );
    if stream.write_all(head.as_bytes()).await.is_err() {
        return;
    }
    let mut left = end - from;
    loop {
        data.truncate(left.min(CHUNK) as usize);
        left -= data.len() as u64;
        if stream.write_all(&data).await.is_err() {
            return;
        }
        chunk += 1;
        if left == 0 {
            return;
        }
        film.reads(chunk, false);
        match film.chunk(chunk).await {
            Ok(d) => data = d,
            Err(_) => return, // mpv reconnects here and gets the status then
        }
    }
}

/// A film's folder under the app's cache folder (one per start; a crash leaves it for [sweep]).
pub fn film_dir(cache_dir: &Path, n: u64) -> PathBuf {
    cache_dir.join("film").join(n.to_string())
}

/// Deletes what a crash or kill left behind (called before the first start).
pub fn sweep(cache_dir: &Path) {
    let _ = std::fs::remove_dir_all(cache_dir.join("film"));
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::fault::{Fault, FaultServer};

    async fn start(srv: &FaultServer, name: &str, max_bytes: u64) -> io::Result<FilmCache> {
        let dir = std::env::temp_dir().join(format!("gerdtv-film-{name}-{}", std::process::id()));
        FilmCache::start(srv.url("/vod/film.mkv"), "gerdTV", dir, max_bytes).await
    }

    /// mpv asks for open ends, iOS's downloader for a piece.
    #[test]
    fn ranges() {
        for (head, want) in [
            ("GET / HTTP/1.1", (0, 1000)),
            ("GET / HTTP/1.1\r\nRange: bytes=5-", (5, 1000)),
            ("GET / HTTP/1.1\r\nrange: bytes=5-9", (5, 10)),
            ("GET / HTTP/1.1\r\nrange: bytes=5-5000", (5, 1000)),
        ] {
            assert_eq!(range(head, 1000), want, "{head}");
        }
    }

    /// The bytes are the provider's, also when its connection breaks on the way and when the budget holds only a few
    /// pieces (dropped ones are fetched again); within the budget a second read asks the provider nothing.
    #[tokio::test]
    async fn serves_the_film_byte_for_byte() {
        let srv = FaultServer::start().await;
        let (_, _, whole) = gerdtv_testkit::http::get(&srv.url("/vod/film.mkv")).await;
        srv.once(Fault::Drop {
            after_bytes: 300_000,
        });
        let film = start(&srv, "whole", 100_000_000).await.unwrap();
        for _ in 0..2 {
            assert!(gerdtv_testkit::http::get(film.url()).await.2 == whole);
            assert_eq!(
                film.connections(),
                2,
                "the first one and one after the break"
            );
        }
        let small = start(&srv, "small", 5 * CHUNK).await.unwrap();
        for _ in 0..2 {
            assert!(gerdtv_testkit::http::get(small.url()).await.2 == whole);
        }
        let on_disk = std::fs::metadata(small.dir.join("film")).unwrap().len();
        assert!(on_disk <= 5 * CHUNK, "{on_disk} bytes on disk");
    }

    /// Apple's player plays by the type, and panels call an MP4 anything.
    #[test]
    fn the_name_says_mp4() {
        for (url, want) in [
            ("http://h/movie/1.mp4", "video/mp4"),
            ("http://h/movie/1.M4V?token=a.mkv", "video/mp4"),
            ("http://h/movie/1.mov", "video/quicktime"),
            ("http://h/movie/1.mkv?name=a.mp4", "video/x-matroska"),
        ] {
            assert_eq!(film_kind(url, "video/x-matroska".into()), want, "{url}");
        }
    }

    /// Once mpv reads steadily the film is fetched ahead of it over the same connection, up to the budget and not while
    /// it is held; the part ahead is told, and reading it later asks the provider nothing.
    #[tokio::test]
    async fn reads_ahead_on_the_same_connection() {
        let srv = FaultServer::start().await;
        let (_, _, whole) = gerdtv_testkit::http::get(&srv.url("/vod/film.mkv")).await;
        let chunks = whole.len() as u64 / CHUNK;
        assert!(chunks > STEADY + 8, "the test film is long enough");
        for held in [false, true] {
            let cache = start(&srv, &format!("ahead-{held}"), 100_000_000)
                .await
                .unwrap();
            cache.set_ahead(!held);
            // Reads just past the steady mark and then stands still, as a paused mpv does (not over a socket: its
            // buffers would take the whole test film).
            let film = &cache.film;
            let _open = Open::new(film);
            for c in 0..=STEADY {
                film.reads(c, c == 0);
                film.chunk(c).await.unwrap();
            }
            let ahead = (chunks - STEADY) as f64 / film.chunks() as f64;
            for _ in 0..50 {
                if cache.ahead() >= ahead {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert_eq!(cache.ahead() >= ahead, !held);
            assert_eq!(film.progress().0 == film.size, !held);
            assert_eq!(cache.connections(), 1);
        }
    }

    /// The budget keeps what mpv reads next: the pieces far behind it go first, after a jump back the ones far ahead.
    #[test]
    fn drops_what_mpv_needs_last() {
        let path = std::env::temp_dir().join(format!("gerdtv-store-{}", std::process::id()));
        let mut s = Store {
            file: store_file(&path, true).unwrap(),
            slots: BTreeMap::new(),
            max: 8,
            whole: false,
            error: None,
        };
        let kept = |s: &Store| s.slots.keys().copied().collect::<Vec<_>>();
        (0..10).for_each(|c| s.write(c, b"x", 6));
        assert_eq!(kept(&s), (2..10).collect::<Vec<_>>());
        s.write(0, b"x", 0);
        assert_eq!(kept(&s), [0, 2, 3, 4, 5, 6, 7, 8], "9 was furthest ahead");
        std::fs::remove_file(path).unwrap();
    }

    /// A refusal fails the start (the app plays the address itself and shows why); one later on reaches mpv as its
    /// own HTTP status, which the watchdog knows.
    #[tokio::test]
    async fn passes_refusals_on() {
        let srv = FaultServer::start().await;
        srv.once(Fault::Status { code: 403 });
        assert!(start(&srv, "refused", 1).await.is_err());
        let film = start(&srv, "later", 2 * CHUNK).await.unwrap();
        gerdtv_testkit::http::get(film.url()).await;
        srv.set(Fault::Status { code: 403 });
        assert_eq!(gerdtv_testkit::http::get(film.url()).await.0, 403);
    }
}
