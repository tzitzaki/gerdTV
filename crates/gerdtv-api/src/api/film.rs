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

    /// Closes the provider connection and the server, and deletes what was kept.
    #[flutter_rust_bridge::frb(sync)]
    pub fn stop(&self) {
        self.0.stop();
    }
}
