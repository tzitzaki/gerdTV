//! The film cache: films and episodes play through a small server on 127.0.0.1 that keeps what was downloaded.
//!
//! Why: mpv answers a switch of the audio or subtitle track with a "refresh seek": it reopens the film at the current
//! position and reads everything it had buffered once more, and holds the picture until that has caught up (5 to 7 s
//! measured on a 20 Mbit/s line). No mpv option avoids it. From this cache the second read takes milliseconds, and
//! the provider sees nothing of it: no new connection, which an account limited to one would feel.
//!
//! How: the film is cut into [CHUNK]-sized pieces, kept in one file in the app's cache folder and dropped oldest first
//! beyond the budget. Nothing is fetched ahead of mpv (it reads ahead itself, playback.rs): a missing piece is read
//! from the one provider connection, which goes on where it stands or reopens elsewhere after a real jump.
//! A server without ranges can't be cached: [FilmCache::start] fails and the app plays the film directly.
//!
//! Debugging: `curl -r 0-99 http://127.0.0.1:<port>/<token>` reads through it (the URL is in the app's log as "film
//! cache on …"); [FilmCache::connections] counts what the provider saw. The provider's URL carries the login and is
//! never logged.

use std::collections::{HashMap, VecDeque};
use std::io;
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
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

/// The pieces on disk: which slot of the file holds which, oldest first for dropping.
struct Store {
    file: std::fs::File,
    slots: HashMap<u64, u64>,
    age: VecDeque<u64>,
    max: usize,
}

impl Store {
    fn read(&self, chunk: u64, len: usize) -> Option<Vec<u8>> {
        let slot = *self.slots.get(&chunk)?;
        let mut data = vec![0; len];
        self.file.read_exact_at(&mut data, slot * CHUNK).ok()?;
        Some(data)
    }

    /// Keeps a piece; a full disk only means it isn't kept.
    fn write(&mut self, chunk: u64, data: &[u8]) {
        if self.slots.contains_key(&chunk) {
            return;
        }
        let slot = if self.slots.len() < self.max {
            self.slots.len() as u64
        } else {
            let oldest = self.age.pop_front().expect("a full store has pieces");
            self.slots.remove(&oldest).expect("age and slots agree")
        };
        match self.file.write_all_at(data, slot * CHUNK) {
            Ok(()) => {
                self.slots.insert(chunk, slot);
                self.age.push_back(chunk);
            }
            Err(e) => {
                // The slot numbering counts on every slot below len() being taken: stop growing instead.
                tracing::warn!("film cache: can't write, keeping what is there: {e}");
                self.max = self.slots.len().max(1);
            }
        }
    }
}

/// The one provider connection: the open answer, the next byte it delivers, and read bytes not yet a whole piece.
struct Upstream {
    resp: reqwest::Response,
    at: u64,
    rest: Vec<u8>,
}

struct Film {
    url: String,
    client: reqwest::Client,
    size: u64,
    kind: String,
    store: Mutex<Store>,
    /// Held while a piece is fetched, so there is never a second provider connection.
    upstream: tokio::sync::Mutex<Option<Upstream>>,
    connections: Arc<AtomicU32>,
}

/// Why the provider gave nothing: its HTTP status (mpv gets the same one, so the watchdog sees a refusal), or 502.
struct Refused(u16);

/// Opens the film at `from`. Only a 206 will do: it names the size and proves the server knows ranges.
async fn open(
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
        Ok(Ok(r)) if r.status().as_u16() == 206 => Ok(r),
        Ok(Ok(r)) if r.status().is_success() => Err(Refused(502)),
        Ok(Ok(r)) => Err(Refused(r.status().as_u16())),
        _ => Err(Refused(502)),
    }
}

fn header<'a>(r: &'a reqwest::Response, name: &str) -> &'a str {
    r.headers()
        .get(name)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
}

impl Film {
    fn len_of(&self, chunk: u64) -> usize {
        (self.size - chunk * CHUNK).min(CHUNK) as usize
    }

    async fn chunk(&self, chunk: u64) -> Result<Vec<u8>, Refused> {
        let kept = || self.store.lock().unwrap().read(chunk, self.len_of(chunk));
        if let Some(data) = kept() {
            return Ok(data);
        }
        let mut up = self.upstream.lock().await;
        // Another reader may have fetched it while this one waited.
        if let Some(data) = kept() {
            return Ok(data);
        }
        let mut attempt = 0;
        loop {
            match self.fetch(&mut up, chunk).await {
                Ok(data) => return Ok(data),
                Err(e) => {
                    *up = None;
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
            self.store.lock().unwrap().write(chunk, &data);
            if chunk == wanted {
                return Ok(data);
            }
        }
    }
}

/// A film being played through the cache. The server and the file go with [FilmCache::stop] or when dropped.
pub struct FilmCache {
    url: String,
    dir: PathBuf,
    task: tokio::task::AbortHandle,
    connections: Arc<AtomicU32>,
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
        let client = crate::net::client_builder()
            .user_agent(user_agent)
            // A film is compressed already; gzip would also drop the ranges.
            .no_gzip()
            .build()
            .map_err(|e| io::Error::other(crate::net::error_text(e)))?;
        let connections = Arc::new(AtomicU32::new(0));
        let resp = open(&client, &upstream, 0, &connections)
            .await
            .map_err(|e| io::Error::other(format!("the provider answered {}", e.0)))?;
        let size = header(&resp, "content-range")
            .rsplit('/')
            .next()
            .and_then(|n| n.parse::<u64>().ok())
            .filter(|n| *n > 0)
            .ok_or_else(|| io::Error::other("the provider names no size"))?;
        let kind = header(&resp, "content-type").to_string();
        if kind.to_ascii_lowercase().contains("mpegurl") {
            return Err(io::Error::other("a playlist, not a film"));
        }
        std::fs::create_dir_all(&dir)?;
        let file = std::fs::File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(true)
            .open(dir.join("film"))?;
        let film = Arc::new(Film {
            url: upstream,
            client,
            size,
            kind,
            store: Mutex::new(Store {
                file,
                slots: HashMap::new(),
                age: VecDeque::new(),
                max: (max_bytes / CHUNK).max(1) as usize,
            }),
            upstream: tokio::sync::Mutex::new(Some(Upstream {
                resp,
                at: 0,
                rest: Vec::new(),
            })),
            connections: connections.clone(),
        });
        let token = crate::hls::random_token()?;
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let url = format!("http://{}/{token}", listener.local_addr()?);
        tracing::info!("film cache on {url}");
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
        Ok(FilmCache {
            url,
            dir,
            task,
            connections,
        })
    }

    /// The address for mpv.
    pub fn url(&self) -> &str {
        &self.url
    }

    /// How often the provider was asked so far.
    pub fn connections(&self) -> u32 {
        self.connections.load(Ordering::Relaxed)
    }

    pub fn stop(&self) {
        self.task.abort();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Drop for FilmCache {
    fn drop(&mut self) {
        self.stop();
    }
}

/// The start of `Range: bytes=<from>-`; mpv only asks for open ends. No header means from the beginning.
fn range_start(head: &str) -> u64 {
    head.lines()
        .filter_map(|l| l.split_once(':'))
        .find(|(k, _)| k.eq_ignore_ascii_case("range"))
        .and_then(|(_, v)| {
            v.trim()
                .strip_prefix("bytes=")?
                .split('-')
                .next()?
                .parse()
                .ok()
        })
        .unwrap_or(0)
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

/// The answer itself: from the asked byte to the film's end.
async fn send(mut stream: OwnedWriteHalf, head: &str, token: &str, film: &Film) {
    let from = range_start(head);
    let known = head
        .strip_prefix("GET /")
        .and_then(|l| l.split(' ').next())
        .is_some_and(|p| p == token);
    let status =
        |code: u16| format!("HTTP/1.1 {code} -\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
    if !known || from >= film.size {
        let code = if known { 416 } else { 404 };
        let _ = stream.write_all(status(code).as_bytes()).await;
        return;
    }
    // The first piece before the headers: a refusal then reaches mpv as its HTTP status.
    let mut chunk = from / CHUNK;
    let mut data = match film.chunk(chunk).await {
        Ok(mut d) => d.split_off((from % CHUNK) as usize),
        Err(e) => {
            let _ = stream.write_all(status(e.0).as_bytes()).await;
            return;
        }
    };
    let head = format!(
        "HTTP/1.1 206 Partial Content\r\ncontent-type: {}\r\naccept-ranges: bytes\r\ncontent-length: {}\r\n\
         content-range: bytes {from}-{}/{}\r\nconnection: close\r\n\r\n",
        film.kind,
        film.size - from,
        film.size - 1,
        film.size
    );
    if stream.write_all(head.as_bytes()).await.is_err() {
        return;
    }
    loop {
        if stream.write_all(&data).await.is_err() {
            return;
        }
        chunk += 1;
        if chunk * CHUNK >= film.size {
            return;
        }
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
