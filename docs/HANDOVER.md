# Handover

## State
- Version 0.261129.76: host sync works again (relay lock panic), nearby and Cast searches run in rounds, Save buttons, grouped community guides.
- Before: Apple's player refreshes after the floating window (.75), a pause outside the player ends playback (.74), the floating window's X stops (.73).
- media_kit_video is vendored in third_party/ (Apple: libmpv looked up at run time, MPV.swift); the Apple libs packages come from pub.dev.
- CI: a libmpv-apple job builds GerdMpv when its script changes; the android job plays a new libgerdmpv.so on an x86_64 emulator before caching it.

## Owner decisions
- Session 7's questions are answered; standing decisions (including no secret in the repo or the app) are in docs/DECISIONS.md.
- Open: Licences: full licence texts per Rust crate, one page grouped by kind, native flags from the build outputs: which of these do you want?
- Open: the TV layout's focus polish needs your feedback from the Shield (what feels wrong with the D-pad).
- Open: start mpv with load-scripts=no in the vendored media_kit (fixes the Linux CI hang for the standard engine)?
- Open: reorder channels inside the provider's groups too, or only inside your own groups as now?

## Owner one-off jobs
- Own client ids into Settings: a Simkl app (simkl.com/settings/developer, TV type), a Trakt app (trakt.tv API Apps, redirect urn:ietf:wg:oauth:2.0:oob).
- Enter your TMDB key and, if you want subtitles online, an OpenSubtitles key (opensubtitles.com → API consumers) in Settings → Services.
- Move the signing files from the private config folder into the password manager, then delete them there.
- Web player host: update it by hand once (relaying needs .71+), then enable the nightly timer (runbook, section 9); new apps pair via `gerdtv-host pair`.
- Install this release on the Mac (DMG), iPhone and Shield once, then docs/DEVICE_CHECKS.md (new: host sync, Cast found every time, guide chips).

## Open work
- [MAC] AirPlay: on AVPlayer's external playback, restart live with the local HLS on the network address (back to 127.0.0.1 after); needs a video receiver.
- [DEVICE] Android recordings while gerdTV is closed: try a start by the exact alarm alone (a headless engine) once the notification path is checked.
- Trakt: import its watch progress like Simkl's (only scrobbling, now with TMDB ids, is built for Trakt).
- M3U catch-up (catchup-source templates) when an M3U profile needs it.
- The own engine as default once it passed the owner's device checks on every platform (DECISIONS: Own libmpv).
- [DEVICE] iPhone/iPad/Mac: the AVPlayer and PiP checks in docs/DEVICE_CHECKS.md; a frozen window: send the "… background" log lines.
- The TV-layout focus polish; lazy VOD details; the menu bar's tray on Linux.

## Things to watch
- The Linux integration test app_test sometimes doesn't complete (seen once locally in #70, green on rerun; the nightly's integration job failed too).
- Host memory: web sessions and relay mailboxes (256 boxes, 96 MiB, 10 min; full = 503) end with a restart; a new link or pairing starts over.
- The host hands browsers the provider's tokenised redirect; if the provider binds it to the host's IP, the page retries the plain address.
- oxicast is pre-1.0 and pinned exactly: an update may change its API; Cast is checked by hand only (no fake receiver, owner decision).
- Cast's live fallback serves gerdTV's local HLS on this device's network address (random token, CORS) while it casts.
- Recordings and casting each take a provider connection; the account's limit decides what still plays (recordings win after a notice).
- Deinterlacing switches mpv to copy-back decoding while on: more power use; 1080i smoothness is a device check.
- TMDB: 18 of 20 real movies matched by the panel's TMDB id in the live check; the cache keeps answers 30 days.
- Trailers play in YouTube's embed in a web view; YouTube refuses embeds without a referrer (error 153), so gerdTV sends its own origin.
- Tracking matches by cleaned title and year unless TMDB's id is known; a name clean_title misses is sent as it is (tracking.rs).
- Player gestures use media_kit's own: no seek swipe on live channels (timeshift keeps its bar); the volume swipe sets mpv's volume, not the system's.
- Guide names are judged by country code; a provider without codes in its names falls back to the sources' order.
- With Apple's player chosen, a channel starts once its local HLS has three segments (~6 s): slower zapping than mpv's Fast zap.
- Background PiP switches mpv to software rendering and decoding: a short freeze on leaving and returning; 4K HEVC may stutter there.
- German public channels send no IDR frames (open GOP): with Apple's player, segments start on recovery-point I-frames.
- One media_kit Player per process: a second one misbehaved, and one per screen-check size hung CI's Linux job (#26).
- Android renders with Skia (Impeller off in the manifest, the Shield garbled under it): recheck when a Flutter update drops Skia on Android.
- flutter_secure_storage_linux crashes the app when deleting a key that was never written: delete only what exists (Session.removeProfile).

## Ideas not chosen
- Sleep timer, playback speed, search across accounts, multiview, downloads and skip intro (session 7's comparison).
- What's new after updating: the release notes once on the first start of a new version.
- Web player: an HTTPS relay for Firefox and .ts-only channels; a real offline PWA (needs HTTPS for the player page).
- Apple Developer ID (99 USD a year): Keychain tied to the team ID, notarized; possible later step (docs/RELEASING.md).
- The provider's short EPG per channel, an own iptv-org grabber, and seamless reconnect by a second player (costs a second connection).
- Compact, later: an Advanced fold for Setup's User-Agent and the relay field, state summaries in Settings card headers.
- A macOS Finder icon for the chosen logo (breaks the code signature); a Vulkan render path for mpv (our own patch, mpv#18343).
- Apple's player: show its AVPlayerLayer in the app as a native view, so PiP lifts that same layer (no output switch, no refresh needed).
