//! Bridge surface for the logo disk cache (logic: gerdtv_core::logos). One cache for the whole app, set up once with
//! the platform's cache folder.

use gerdtv_core::logos::LogoCache;
use std::path::PathBuf;
use std::sync::OnceLock;

static CACHE: OnceLock<LogoCache> = OnceLock::new();

/// Sets the cache folder (the app's cache directory + "logos") and its limit; later calls keep the first. What is over
/// the limit goes in the background.
#[flutter_rust_bridge::frb(sync)]
pub fn init_logo_cache(dir: String, limit_mb: u32) {
    let limit = u64::from(limit_mb) * 1024 * 1024;
    if CACHE.set(LogoCache::new(PathBuf::from(dir), limit)).is_ok() {
        std::thread::spawn(|| CACHE.get().map(LogoCache::prune));
    }
}

/// The logo's local file (downloaded on first use), or None when the URL fails or the cache isn't set up.
pub async fn logo_file(url: String) -> Option<String> {
    let path = CACHE.get()?.get(&url).await?;
    Some(path.to_string_lossy().into_owned())
}
