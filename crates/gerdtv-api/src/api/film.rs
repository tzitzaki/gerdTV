//! Bridge surface for the film cache (logic: gerdtv_core::filmcache): films and episodes play from it, so a switched
//! track or a short skip doesn't ask the provider again.

use gerdtv_core::filmcache as core;
use std::sync::Once;
use std::sync::atomic::{AtomicU64, Ordering};

/// A film served from this device; stops when Dart calls [FilmStream::stop] or drops it.
pub struct FilmStream(core::FilmCache);

/// Opens the film at `url` (it holds the login: never log it) and serves it from this device, with at most `max_bytes`
/// in `cache_dir`. Fails when the server can't (no ranges, a playlist, a refusal): play `url` itself then.
pub async fn start_film(
    url: String,
    user_agent: String,
    cache_dir: String,
    max_bytes: u64,
) -> Result<FilmStream, String> {
    static STARTS: AtomicU64 = AtomicU64::new(0);
    static SWEPT: Once = Once::new();
    let cache = std::path::PathBuf::from(cache_dir);
    let n = STARTS.fetch_add(1, Ordering::SeqCst);
    // What a crash or kill left behind; a second start waits for it, or its own folder would go too.
    SWEPT.call_once(|| core::sweep(&cache));
    core::FilmCache::start(url, &user_agent, core::film_dir(&cache, n), max_bytes)
        .await
        .map(FilmStream)
        .map_err(|e| e.to_string())
}

impl FilmStream {
    /// The address for mpv (127.0.0.1 with a random port and path token).
    #[flutter_rust_bridge::frb(sync)]
    pub fn url(&self) -> String {
        self.0.url().to_string()
    }

    /// Reading ahead of the player on or off (off while a recording needs the line).
    #[flutter_rust_bridge::frb(sync)]
    pub fn set_ahead(&self, on: bool) {
        self.0.set_ahead(on);
    }

    /// How much of the film (0–1) lies on disk right after what the player read (the seek bar's buffered part).
    #[flutter_rust_bridge::frb(sync)]
    pub fn ahead(&self) -> f64 {
        self.0.ahead()
    }

    /// Closes the provider connection and the server, and deletes what was kept.
    #[flutter_rust_bridge::frb(sync)]
    pub fn stop(&self) {
        self.0.stop();
    }
}

/// A finished download offered to another device on the local network; ends when Dart drops it.
pub struct SharedFilm(gerdtv_core::downloads::Share);

/// Serves the file at `path` on this device's network address (a random port and token).
pub async fn share_film(path: String) -> Result<SharedFilm, String> {
    gerdtv_core::downloads::Share::start(std::path::Path::new(&path))
        .await
        .map(SharedFilm)
        .map_err(|e| e.to_string())
}

impl SharedFilm {
    #[flutter_rust_bridge::frb(sync)]
    pub fn url(&self) -> String {
        self.0.url().to_string()
    }
}

/// A byte range of a download (`from` to before `to`).
pub struct FilmRange {
    pub from: i64,
    pub to: i64,
}

/// iOS: what the system's downloader should fetch while gerdTV is suspended (core downloads.rs `gaps`).
pub fn download_gaps(path: String, most: i64) -> Vec<FilmRange> {
    gerdtv_core::downloads::gaps(std::path::Path::new(&path), most as u64)
        .into_iter()
        .map(|(from, to)| FilmRange {
            from: from as i64,
            to: to as i64,
        })
        .collect()
}

/// iOS: takes in a range it fetched; the segment's file is deleted either way.
pub fn absorb_download(path: String, segment: String, from: i64) -> Result<(), String> {
    use std::path::Path;
    gerdtv_core::downloads::absorb(Path::new(&path), Path::new(&segment), from as u64)
        .map_err(|e| e.to_string())
}
