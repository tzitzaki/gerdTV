//! Downloads of movies, episodes and catch-up programmes for watching offline: one [Download] fetches one film to a
//! file. Which ones, in what order and when is the library's list (library.rs) and the app's scheduler
//! (app/lib/services/downloads.dart).
//!
//! How: with a server that knows byte ranges (Xtream Codes panels do) a download is the film cache (filmcache.rs) with
//! a store that keeps everything: `<file>.part` fills in any order, `<file>.map` notes which pieces are there. So it
//! resumes after a pause, a crash or a lost network, and [Download::serve] plays it while it runs, both over the one
//! provider connection. When the last piece is there the part gets its name. A server without ranges (some archives)
//! is read from start to end in one go; it can't resume or play early, a break starts it over.
//!
//! Debugging: a download that stands still: `status()` says whether it waits for the line; the upstream URL carries
//! the login and is never logged. A `.part` without its `.map` starts over.

use crate::filmcache::{self as film, CHANGED, Film, Refused};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// How often a server without ranges is read from the start again.
const WHOLE_ATTEMPTS: u32 = 3;
/// No bytes for this long: the connection is dead.
const STALL: Duration = Duration::from_secs(15);

#[derive(Debug, Clone, PartialEq, Default)]
pub enum Ended {
    #[default]
    Running,
    Done,
    /// The provider's refusal (401, 403, 404).
    Refused(u16),
    /// The provider has another film there now: what is on disk is of no use.
    Changed,
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Status {
    pub bytes: u64,
    /// 0: the provider doesn't say.
    pub size: u64,
    /// The line is down; it tries again by itself.
    pub waiting: bool,
    pub ended: Ended,
}

/// A running download; stops when dropped, keeping what is there.
pub struct Download {
    /// None: a server without ranges.
    film: Option<Arc<Film>>,
    status: Arc<Mutex<Status>>,
    map: PathBuf,
    task: tokio::task::AbortHandle,
    /// The lock is held while it starts, so two calls get the same one.
    served: tokio::sync::Mutex<Option<(String, tokio::task::AbortHandle)>>,
    /// Stopped and noted ([Download::stop]): its files may be gone or another run's by the time it is dropped.
    stopped: AtomicBool,
}

fn beside(path: &Path, ending: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(ending);
    name.into()
}

/// The unfinished file and its note.
fn unfinished(path: &Path) -> (PathBuf, PathBuf) {
    (beside(path, ".part"), beside(path, ".map"))
}

/// What the app keeps with a download: its picture and the subtitles chosen online.
pub const PICTURE: &str = ".img";
pub const SUBTITLES: &str = ".srt";

/// Deletes a download's file, finished or not, and what is kept with it.
pub fn delete(path: &Path) {
    let (part, map) = unfinished(path);
    for p in [
        path,
        &part,
        &map,
        &beside(path, PICTURE),
        &beside(path, SUBTITLES),
    ] {
        let _ = std::fs::remove_file(p);
    }
}

fn noted(path: &Path) -> io::Result<Film> {
    let (part, map) = unfinished(path);
    Film::download(String::new(), film::client("gerdTV")?, &part, &map, None)
}

/// iOS suspends gerdTV in the background, where only the system's downloader goes on: the byte ranges it should
/// fetch, at most `most` bytes each, so an interruption costs one of them. Empty for a download that never started.
pub fn gaps(path: &Path, most: u64) -> Vec<(u64, u64)> {
    noted(path).map_or_else(|_| Vec::new(), |f| f.gaps(most))
}

/// Takes in a range the system's downloader fetched, and deletes its file either way (one that doesn't fit is
/// fetched again). Not while the download runs.
pub fn absorb(path: &Path, segment: &Path, from: u64) -> io::Result<()> {
    let taken = noted(path).and_then(|f| {
        f.absorb(segment, from)?;
        f.note(&unfinished(path).1)
    });
    let _ = std::fs::remove_file(segment);
    taken
}

impl Download {
    /// Fetches `url` to `path` (its folder exists), going on where an earlier run stopped. Fails when the provider
    /// can't be reached or refuses it at the first request.
    pub async fn start(url: String, user_agent: &str, path: PathBuf) -> io::Result<Download> {
        let client = film::client(user_agent)?;
        let (part, map) = unfinished(&path);
        let status = Arc::new(Mutex::new(Status::default()));
        let mut film = None;
        if part.exists() {
            film = Film::download(url.clone(), client.clone(), &part, &map, None).ok();
        }
        let mut answer = None;
        if film.is_none() {
            let resp = film::ask(&client, &url, 0, &AtomicU32::new(0))
                .await
                .map_err(|e| io::Error::other(refusal(e.0)))?;
            if film::is_playlist(&resp) {
                return Err(io::Error::other("a playlist can't be downloaded"));
            }
            if resp.status().as_u16() == 206 && film::size_of(&resp).is_some() {
                film = Some(Film::download(
                    url.clone(),
                    client.clone(),
                    &part,
                    &map,
                    Some(resp),
                )?);
            } else {
                answer = Some(resp);
            }
        }
        let film = film.map(Arc::new);
        if let Some(f) = &film {
            let mut s = status.lock().unwrap();
            (s.bytes, s.size) = f.progress();
        }
        let (f, st, m) = (film.clone(), status.clone(), map.clone());
        let task = tokio::spawn(async move {
            match f {
                Some(f) => pieces(&f, &st, &part, &m, &path).await,
                None => in_one_go(&client, &url, answer, &st, &part, &path).await,
            }
        })
        .abort_handle();
        Ok(Download {
            film,
            status,
            map,
            task,
            served: Default::default(),
            stopped: AtomicBool::new(false),
        })
    }

    pub fn status(&self) -> Status {
        let mut s = self.status.lock().unwrap().clone();
        if let Some(f) = &self.film {
            (s.bytes, s.size) = f.progress();
        }
        s
    }

    /// An address on this device that plays it while it downloads; None for a server without ranges.
    pub async fn serve(&self) -> io::Result<Option<String>> {
        let Some(film) = &self.film else {
            return Ok(None);
        };
        let mut served = self.served.lock().await;
        if self.stopped.load(Ordering::Relaxed) {
            return Ok(None);
        }
        if let Some((url, _)) = &*served {
            return Ok(Some(url.clone()));
        }
        let (url, task) = film.serve_at(None).await?;
        *served = Some((url.clone(), task));
        Ok(Some(url))
    }

    /// Something plays it, or did.
    pub async fn is_served(&self) -> bool {
        self.served.lock().await.is_some()
    }

    /// Ends it, keeping what is there: when this returns, the provider connection is closed (the account may allow
    /// only one) and nothing writes any more, whoever else still holds this.
    pub async fn stop(&self) -> Status {
        let (server, before) = {
            let mut served = self.served.lock().await; // so nothing serves it from here on
            let before = self.stopped.swap(true, Ordering::Relaxed);
            (served.take().map(|(_, t)| t), before)
        };
        for t in server.iter().chain([&self.task]) {
            t.abort();
            // An aborted task ends at its next step.
            while !t.is_finished() {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        }
        let status = self.status();
        if let Some(f) = &self.film {
            f.hang_up().await;
            if status.ended == Ended::Running && !before {
                let _ = f.note(&self.map); // what isn't noted is fetched again
            }
        }
        status
    }

    /// How much of the film (0–1) lies on disk right after what the player read.
    pub fn ahead(&self) -> f64 {
        self.film.as_ref().map_or(0.0, |f| f.ahead())
    }
}

impl Drop for Download {
    fn drop(&mut self) {
        self.task.abort();
        if let Some((_, t)) = self.served.get_mut().take() {
            t.abort();
        }
        // gerdTV closes, or the profile changed.
        let running = !*self.stopped.get_mut() && self.status().ended == Ended::Running;
        if let (Some(f), true) = (&self.film, running) {
            let _ = f.note(&self.map);
        }
    }
}

/// What a refusal means to the user; without an answer it is the line.
fn refusal(code: u16) -> String {
    match code {
        502 => "the provider can't be reached".into(),
        c => crate::hls::refusal_message(c),
    }
}

/// The download is complete: it gets its name, and says so in the same step (whoever stops it meanwhile would note a
/// finished film as unfinished).
fn finish(status: &Mutex<Status>, part: &Path, map: Option<&Path>, path: &Path) {
    let mut s = status.lock().unwrap();
    s.ended = match std::fs::rename(part, path) {
        Ok(()) => Ended::Done,
        Err(e) => Ended::Failed(e.to_string()),
    };
    if let (Some(map), Ended::Done) = (map, &s.ended) {
        let _ = std::fs::remove_file(map);
    }
}

async fn pieces(film: &Film, status: &Mutex<Status>, part: &Path, map: &Path, path: &Path) {
    let waiting = |w| status.lock().unwrap().waiting = w;
    let end = film.fetch_all(map, waiting).await;
    // Before it says so: the next one may start then, and this one may live on for its player.
    film.hang_up().await;
    let ended = match end {
        Ok(()) => return finish(status, part, Some(map), path),
        Err(Ok(CHANGED)) => Ended::Changed,
        Err(Ok(code)) => Ended::Refused(code),
        Err(Err(e)) => Ended::Failed(crate::recorder::write_failure(&e)),
    };
    status.lock().unwrap().ended = ended;
}

/// A server without ranges: from start to end; a break starts over.
async fn in_one_go(
    client: &reqwest::Client,
    url: &str,
    mut first: Option<reqwest::Response>,
    status: &Mutex<Status>,
    part: &Path,
    path: &Path,
) {
    let end = |ended| status.lock().unwrap().ended = ended;
    let mut attempt = 0;
    loop {
        let resp = match first.take() {
            Some(r) => Ok(r),
            None => film::ask(client, url, 0, &AtomicU32::new(0)).await,
        };
        let broke = match resp {
            Err(Refused(code @ (401 | 403 | 404))) => return end(Ended::Refused(code)),
            Err(_) => true,
            Ok(mut r) => {
                let size = r.content_length().unwrap_or(0);
                let mut file = match std::fs::File::create(part) {
                    Ok(f) => f,
                    Err(e) => return end(Ended::Failed(e.to_string())),
                };
                *status.lock().unwrap() = Status {
                    size,
                    ..Status::default()
                };
                loop {
                    match tokio::time::timeout(STALL, r.chunk()).await {
                        Ok(Ok(Some(bytes))) => {
                            if let Err(e) = file.write_all(&bytes) {
                                return end(Ended::Failed(crate::recorder::write_failure(&e)));
                            }
                            status.lock().unwrap().bytes += bytes.len() as u64;
                        }
                        // The end: reqwest itself reports one that comes before the announced length.
                        Ok(Ok(None)) => break status.lock().unwrap().bytes == 0,
                        _ => break true,
                    }
                }
            }
        };
        if !broke {
            return finish(status, part, None, path);
        }
        attempt += 1;
        if attempt >= WHOLE_ATTEMPTS {
            return end(Ended::Failed(
                "the connection broke off, and this one can't resume".into(),
            ));
        }
        status.lock().unwrap().waiting = true;
        tokio::time::sleep(Duration::from_secs(5 * attempt as u64)).await;
    }
}

/// A finished download offered to another device on the local network (its address goes over the sealed pairing
/// channel, app/lib/services/downloads.dart); ends when dropped.
pub struct Share {
    url: String,
    task: tokio::task::AbortHandle,
}

impl Share {
    pub async fn start(path: &Path) -> io::Result<Share> {
        let ip = crate::pairing::local_ip().ok_or_else(|| io::Error::other("no local network"))?;
        let (url, task) = Arc::new(Film::of_file(path)?).serve_at(Some(&ip)).await?;
        Ok(Share { url, task })
    }

    pub fn url(&self) -> &str {
        &self.url
    }
}

impl Drop for Share {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gerdtv_testkit::fault::{Fault, FaultServer};

    async fn wait(d: &Download, until: impl Fn(&Status) -> bool) -> Status {
        for _ in 0..500 {
            let s = d.status();
            if until(&s) {
                return s;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("still {:?}", d.status());
    }

    /// A download is the provider's file, also when the line breaks and when it is stopped and started again: then it
    /// goes on with what is missing. While it runs it plays from its own address.
    #[tokio::test]
    async fn resumes_and_plays_while_it_runs() {
        let srv = FaultServer::start().await;
        let url = srv.url("/vod/film.mkv");
        let (_, _, whole) = gerdtv_testkit::http::get(&url).await;
        let dir = std::env::temp_dir().join(format!("gerdtv-dl-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("Film.mkv");

        // The line dies a good part in: it waits, keeping what came.
        srv.once(Fault::Drop {
            after_bytes: 1_000_000,
        });
        let d = Download::start(url.clone(), "gerdTV", path.clone())
            .await
            .unwrap();
        srv.set(Fault::Status { code: 503 });
        let s = wait(&d, |s| s.waiting).await;
        assert!(s.bytes > 0 && s.bytes < s.size, "{s:?}");
        d.stop().await;
        assert!(!path.exists() && beside(&path, ".map").exists());
        // Deleted while something still holds it: nothing comes back. A note without its film names nothing.
        let map = std::fs::read(beside(&path, ".map")).unwrap();
        let part = std::fs::read(beside(&path, ".part")).unwrap();
        delete(&path);
        drop(d);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        std::fs::write(beside(&path, ".map"), map).unwrap();
        assert!(super::gaps(&path, 100_000).is_empty());
        assert!(!beside(&path, ".part").exists());
        std::fs::write(beside(&path, ".part"), part).unwrap();

        // What the system's downloader fetched meanwhile (iOS) counts; a range that doesn't fit is thrown away.
        let gaps = super::gaps(&path, 100_000);
        assert!(gaps.iter().all(|(a, b)| b - a <= 100_000));
        assert_eq!(gaps.last().unwrap().1, s.size);
        let (from, to) = gaps[0];
        let segment = dir.join("segment");
        for (at, fits) in [(from + 1, false), (from, true)] {
            std::fs::write(&segment, &whole[from as usize..to as usize]).unwrap();
            assert_eq!(absorb(&path, &segment, at).is_ok(), fits);
            assert!(!segment.exists());
        }
        assert_eq!(super::gaps(&path, 100_000)[..], gaps[1..]);

        srv.set(Fault::None);
        let d = Download::start(url.clone(), "gerdTV", path.clone())
            .await
            .unwrap();
        assert!(d.status().bytes >= s.bytes, "kept what was there");
        let served = d.serve().await.unwrap().unwrap();
        assert!(gerdtv_testkit::http::get(&served).await.2 == whole);
        wait(&d, |s| s.ended == Ended::Done).await;
        assert!(std::fs::read(&path).unwrap() == whole);
        assert!(!beside(&path, ".part").exists() && !beside(&path, ".map").exists());

        // Offered to another device: the same bytes (over the machine's own network address).
        if crate::pairing::local_ip().is_some() {
            let share = Share::start(&path).await.unwrap();
            assert!(gerdtv_testkit::http::get(share.url()).await.2 == whole);
        }
        delete(&path);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A refusal is told, at the start and on the way.
    #[tokio::test]
    async fn tells_a_refusal() {
        let srv = FaultServer::start().await;
        let path = std::env::temp_dir().join(format!("gerdtv-dl-no-{}", std::process::id()));
        let url = srv.url("/vod/film.mkv");
        srv.set(Fault::Status { code: 403 });
        assert!(Download::start(url, "gerdTV", path.clone()).await.is_err());
        delete(&path);
    }
}
