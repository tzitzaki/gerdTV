//! The diagnostics log (owner decision): a small rotating text file in the app's support folder that the user can
//! save or share from Settings → About, so a problem on a device without a debugger (the Shield's frozen live TV)
//! can be read afterwards. Everything written passes [redact]: the profile's secrets become `{secretN}` and every URL
//! becomes `<url>`, so the file never holds a login or the provider's address.
//!
//! What lands here: the core's own warnings (a minimal `tracing` subscriber, [init]), the app's lines ([append]: mpv
//! warnings, watchdog actions, a once-a-minute playback line), database lock waits and holds over a second
//! ([crate::db::Db]), and the UI heartbeat's stalls ([beat]): a Rust thread notices when the Dart UI isolate stops
//! pinging, which nothing inside Dart can (a blocked isolate runs no timers).
//!
//! Debugging the log itself: nothing written means [init] never ran (the API's `diag_init`) or the folder isn't
//! writable; the first line of each run is "start".

use std::fmt::Write as _;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The file rotates to `diagnostics.log.1` above this, so both together stay near 1 MB.
const MAX_BYTES: u64 = 512 * 1024;
/// The UI counts as stalled after this long without a heartbeat (Dart pings once a second).
pub const STALL: Duration = Duration::from_secs(5);
/// Lock waits and holds at least this long are logged (a UI-thread call waiting this long is a visible hang).
pub const SLOW_LOCK: Duration = Duration::from_secs(1);

struct State {
    dir: Option<PathBuf>,
    secrets: Vec<String>,
    /// The last line written and how often it came again since: a warning mpv repeats every frame is written once,
    /// then counted, so it can't rotate everything else out of the file.
    last: String,
    repeats: u32,
}

static STATE: Mutex<State> = Mutex::new(State {
    dir: None,
    secrets: Vec::new(),
    last: String::new(),
    repeats: 0,
});

/// The UI heartbeat: when Dart last pinged (None: not watching, e.g. the app is in the background) and whether the
/// current stall was already logged.
static BEAT: Mutex<(Option<Instant>, bool)> = Mutex::new((None, false));

/// Who holds a database lock right now (read through [holder] and [set_holder]) (the call site) and since when; shown with a stall.
static DB_HOLDER: Mutex<Option<(&'static std::panic::Location<'static>, Instant)>> =
    Mutex::new(None);

/// Locks one of the log's mutexes even after a panic elsewhere poisoned it: the log must never turn one panic into
/// many (every database lock's drop writes here).
fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The database lock's holder now (see [crate::db::Db]).
pub(crate) fn holder() -> Option<(&'static std::panic::Location<'static>, Instant)> {
    *lock(&DB_HOLDER)
}

pub(crate) fn set_holder(h: Option<(&'static std::panic::Location<'static>, Instant)>) {
    *lock(&DB_HOLDER) = h;
}

/// Starts the log in `dir` (once per process; later calls only move it), installs the `tracing` subscriber and the
/// heartbeat watcher.
pub fn init(dir: &Path) {
    let first = {
        let mut s = lock(&STATE);
        let first = s.dir.is_none();
        s.dir = Some(dir.to_path_buf());
        first
    };
    if first {
        // Fails only if another subscriber is set (tests): then that one gets the events.
        let _ = tracing::subscriber::set_global_default(Warnings);
        std::thread::spawn(watch_heartbeat);
    }
    append(&format!(
        "start gerdTV core {} on {}",
        crate::version(),
        std::env::consts::OS
    ));
}

/// The open profile's secrets, redacted from every line from now on.
pub fn set_secrets(secrets: &[String]) {
    lock(&STATE).secrets = secrets.to_vec();
}

/// Appends one line (timestamped, redacted; a repeat of the previous line is only counted). Never fails: a log that
/// can't be written is skipped.
pub fn append(line: &str) {
    let mut s = lock(&STATE);
    let Some(dir) = s.dir.clone() else { return };
    let refs: Vec<&str> = s.secrets.iter().map(String::as_str).collect();
    let line = redact(line, &refs);
    if line == s.last {
        s.repeats += 1;
        return;
    }
    let now = stamp(SystemTime::now());
    let mut text = String::new();
    if s.repeats > 0 {
        let _ = writeln!(
            text,
            "{now} (the line before came {} more times)",
            s.repeats
        );
    }
    let _ = writeln!(text, "{now} {line}");
    s.last = line;
    s.repeats = 0;
    let path = dir.join("diagnostics.log");
    if std::fs::metadata(&path).is_ok_and(|m| m.len() > MAX_BYTES) {
        let _ = std::fs::rename(&path, dir.join("diagnostics.log.1"));
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
    {
        let _ = f.write_all(text.as_bytes());
    }
}

/// Both files, oldest first: what Settings → About saves or shares.
pub fn read_all() -> String {
    let Some(dir) = lock(&STATE).dir.clone() else {
        return String::new();
    };
    ["diagnostics.log.1", "diagnostics.log"]
        .iter()
        .filter_map(|n| std::fs::read_to_string(dir.join(n)).ok())
        .collect()
}

/// Secrets become `{secretN}` (as in stored URLs), then every `scheme://…` up to whitespace becomes `<url>` (the
/// provider's address and tokenised links).
pub fn redact(text: &str, secrets: &[&str]) -> String {
    let templated = crate::db::template_secrets(text, secrets);
    let mut out = String::with_capacity(templated.len());
    let mut rest = templated.as_str();
    while let Some(i) = rest.find("://") {
        // The scheme: the letters right before "://" (after the last other character, which may be several bytes).
        let start = rest[..i]
            .char_indices()
            .rfind(|&(_, c)| !(c.is_ascii_alphanumeric() || c == '+' || c == '-' || c == '.'))
            .map_or(0, |(p, c)| p + c.len_utf8());
        out.push_str(&rest[..start]);
        out.push_str("<url>");
        let end = rest[i..]
            .find(|c: char| c.is_whitespace() || c == '"' || c == '\'')
            .map_or(rest.len(), |p| i + p);
        rest = &rest[end..];
    }
    out.push_str(rest);
    out
}

/// The UI heartbeat: `active` true each second while the app is in front, false when it goes to the background
/// (timers may pause there; no stall is reported then).
pub fn beat(active: bool) {
    let mut b = lock(&BEAT);
    if let (Some(last), true) = (b.0, b.1) {
        // The stall was logged: say when the UI came back, which tells a hang from a deadlock.
        let gone = last.elapsed();
        drop(b);
        append(&format!("UI back after {} s", gone.as_secs()));
        b = lock(&BEAT);
    }
    *b = (active.then(Instant::now), false);
}

/// The line for a stall, if it is one: no heartbeat for [STALL], with the database lock's holder if any.
fn stall_line(
    last: Instant,
    now: Instant,
    holder: Option<(&std::panic::Location<'_>, Instant)>,
) -> Option<String> {
    let gone = now.saturating_duration_since(last);
    if gone < STALL {
        return None;
    }
    let mut line = format!("UI stalled: no heartbeat for {} s", gone.as_secs());
    match holder {
        Some((at, since)) => {
            let _ = write!(
                line,
                "; database lock held by {at} for {} s",
                now.saturating_duration_since(since).as_secs()
            );
        }
        None => line.push_str("; database lock free"),
    }
    Some(line)
}

/// The watcher thread: once a second, logs a stall once (and the UI's return in [beat]).
fn watch_heartbeat() {
    loop {
        std::thread::sleep(Duration::from_secs(1));
        let line = {
            let mut b = lock(&BEAT);
            let (Some(last), false) = (b.0, b.1) else {
                continue;
            };
            let holder = *lock(&DB_HOLDER);
            let line = stall_line(last, Instant::now(), holder);
            if line.is_some() {
                b.1 = true;
            }
            line
        };
        if let Some(l) = line {
            append(&l);
        }
    }
}

/// Free memory of the whole device in KiB (`MemAvailable` of /proc/meminfo; Linux and Android only).
pub fn mem_available_kib() -> Option<u64> {
    let text = std::fs::read_to_string("/proc/meminfo").ok()?;
    text.lines()
        .find_map(|l| l.strip_prefix("MemAvailable:"))?
        .trim()
        .trim_end_matches("kB")
        .trim()
        .parse()
        .ok()
}

/// UTC time of day with milliseconds plus the date (the log is read beside other UTC logs; no time-zone crate).
fn stamp(t: SystemTime) -> String {
    let ms = t.duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
    let (days, day_ms) = (ms / 86_400_000, ms % 86_400_000);
    let (y, m, d) = crate::epg::civil_from_days(days as i64);
    format!(
        "{y:04}-{m:02}-{d:02} {:02}:{:02}:{:02}.{:03}Z",
        day_ms / 3_600_000,
        day_ms / 60_000 % 60,
        day_ms / 1000 % 60,
        day_ms % 1000
    )
}

/// The core's `tracing` warnings and errors into the log (the app had no subscriber, so they went nowhere).
struct Warnings;

impl tracing::Subscriber for Warnings {
    fn enabled(&self, m: &tracing::Metadata<'_>) -> bool {
        *m.level() <= tracing::Level::WARN
    }
    fn new_span(&self, _: &tracing::span::Attributes<'_>) -> tracing::span::Id {
        tracing::span::Id::from_u64(1)
    }
    fn record(&self, _: &tracing::span::Id, _: &tracing::span::Record<'_>) {}
    fn record_follows_from(&self, _: &tracing::span::Id, _: &tracing::span::Id) {}
    fn event(&self, e: &tracing::Event<'_>) {
        struct Text(String);
        impl tracing::field::Visit for Text {
            fn record_debug(&mut self, f: &tracing::field::Field, v: &dyn std::fmt::Debug) {
                if f.name() == "message" {
                    let _ = write!(self.0, "{v:?} ");
                } else {
                    let _ = write!(self.0, "{}={v:?} ", f.name());
                }
            }
        }
        let mut t = Text(String::new());
        e.record(&mut t);
        append(&format!(
            "{} {}: {}",
            e.metadata().level(),
            e.metadata().target(),
            t.0.trim_end()
        ));
    }
    fn enter(&self, _: &tracing::span::Id) {}
    fn exit(&self, _: &tracing::span::Id) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redaction() {
        let secrets = ["alice", "s3cret"];
        for (input, want) in [
            // A provider URL: gone whole, credentials included.
            (
                "http: HTTP error 403 for http://panel.example.invalid:8080/live/alice/s3cret/1.ts",
                "http: HTTP error 403 for <url>",
            ),
            // Credentials outside a URL, and an M3U query.
            ("login alice failed", "login {secret0} failed"),
            (
                "open \"https://x.example.invalid/get.php?username=a&password=b\" now",
                "open \"<url>\" now",
            ),
            // Several URLs, and text without one stays as it is.
            ("a rtmp://h/x b udp://1.2.3.4:5 c", "a <url> b <url> c"),
            ("decoder: no frames", "decoder: no frames"),
            // A character of several bytes right before the scheme (German quotes): it panicked, slicing inside it.
            ("„http://h.example.invalid/x“ fehlt", "„<url> fehlt"),
            ("→https://h.example.invalid/x", "→<url>"),
        ] {
            assert_eq!(redact(input, &secrets), want, "{input}");
        }
    }

    #[test]
    fn rotation_and_reading() {
        let dir = std::env::temp_dir().join(format!("gerdtv-diag-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        init(&dir);
        set_secrets(&["topsecret".into()]);
        let line = "x".repeat(1000);
        for i in 0..600 {
            append(&format!("{line} topsecret {i}"));
        }
        let cur = std::fs::metadata(dir.join("diagnostics.log"))
            .unwrap()
            .len();
        let old = std::fs::metadata(dir.join("diagnostics.log.1"))
            .unwrap()
            .len();
        assert!(cur <= MAX_BYTES + 2000 && old <= MAX_BYTES + 2000);
        let all = read_all();
        assert!(all.contains("{secret0}") && !all.contains("topsecret"));
        // A tracing warning from the core lands in the file too.
        tracing::warn!("pluto failed");
        assert!(read_all().contains("WARN gerdtv_core::diag::tests: pluto failed"));
        // A repeated line is written once, then counted when another one comes.
        for _ in 0..3 {
            append("mpv: Invalid video timestamp");
        }
        append("done");
        let all = read_all();
        assert_eq!(all.matches("Invalid video timestamp").count(), 1);
        assert!(all.contains("(the line before came 2 more times)"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn stalls() {
        let t0 = Instant::now();
        let at = std::panic::Location::caller();
        assert_eq!(stall_line(t0, t0 + Duration::from_secs(4), None), None);
        assert_eq!(
            stall_line(t0, t0 + Duration::from_secs(7), None).unwrap(),
            "UI stalled: no heartbeat for 7 s; database lock free"
        );
        let held = stall_line(
            t0,
            t0 + Duration::from_secs(9),
            Some((at, t0 + Duration::from_secs(2))),
        )
        .unwrap();
        assert!(
            held.contains("database lock held by") && held.ends_with("for 7 s"),
            "{held}"
        );
    }

    #[test]
    fn timestamps() {
        assert_eq!(
            stamp(UNIX_EPOCH + Duration::from_millis(1_765_200_000_123)),
            "2025-12-08 13:20:00.123Z"
        );
    }
}
