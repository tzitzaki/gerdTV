//! The diagnostics log (gerdtv_core::diag): start, lines from the app, the UI heartbeat, and the text to save.

/// Starts the log in the app's support folder (once, at start-up).
pub fn diag_init(dir: String) {
    gerdtv_core::diag::init(std::path::Path::new(&dir));
}

/// One line from the app (mpv warnings, watchdog actions, the playback line); redacted before it is written.
pub fn diag_append(line: String) {
    gerdtv_core::diag::append(&line);
}

/// The UI heartbeat, once a second while the app is in front (`false`: going to the background, stop watching).
/// Synchronous on purpose: an async call queues on the bridge's worker pool, which a long task could hold up and
/// fake a stall; this only stamps a time under a lock nobody holds for long.
#[flutter_rust_bridge::frb(sync)]
pub fn diag_beat(active: bool) {
    gerdtv_core::diag::beat(active);
}

/// Both log files, oldest first (Settings → About → Diagnostics log).
pub fn diag_text() -> String {
    gerdtv_core::diag::read_all()
}

/// The device's free memory in KiB (Linux and Android; None elsewhere), for the playback line.
pub fn diag_mem_available_kib() -> Option<u64> {
    gerdtv_core::diag::mem_available_kib()
}
