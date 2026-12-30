# Handover

## State
- Version 1.261230.127: phones and tablets shrink the player into a mini player; Apple's player is iPhone's and iPad's default for live; a smaller APK.
- Shield freeze (picture stops after a minute, remote dead): TV video via SurfaceTexture, one buffer option set; a diagnostics log records stalls.
- media_kit_video is vendored in third_party/ (README), its fullscreen now one page (AppFullscreen); CI builds GerdMpv when its script changes.

## Owner decisions
- No open questions; standing decisions (including no secret in the repo or the app) are in docs/DECISIONS.md.

## Owner one-off jobs
- Own client ids into Settings: a Simkl app (simkl.com/settings/developer, TV type), a Trakt app (trakt.tv API Apps, redirect urn:ietf:wg:oauth:2.0:oob).
- Enter your TMDB key and, if you want subtitles online, an OpenSubtitles key (opensubtitles.com → API consumers) in Settings → Services.
- For European football on the Sport page, enter a free football-data.org token in Settings → Services (Bundesliga and DEL need none).
- Update the host to this release (by hand or nightly): one account, sync away from home and the 6-digit code need it; then pair each device once.
- Install this release on the Shield, Mac and iPhone; Shield: 30 min of live TV; frozen: send About → Diagnostics log; then DEVICE_CHECKS.md.

## Open work
- [MAC] AirPlay: on AVPlayer's external playback, restart live with the local HLS on the network address (back to 127.0.0.1 after); needs a video receiver.
- [DEVICE] Android recordings while gerdTV is closed: try a start by the exact alarm alone (a headless engine) once the notification path is checked.
- [MAC] iOS home-screen widget like Android's (HomeWidget.kt): a WidgetKit extension and an App Group; check the re-signing service keeps the group.
- The own engine as default on Linux and Apple once it passed the owner's device checks there (DECISIONS: Own libmpv); Android has media_kit's only.
- [DEVICE] Shield: a movie's seek bar (hold Left/Right), a group's library page, Libraries tiles' focus, A–Z rail, Finished/Stopped marks, Premiumize, tags.
- [DEVICE] iPhone first: the mini player and Home with a live channel; if Apple's player halts, send the "GerdtvAvPlayer:" log lines.
- [DEVICE] Tab bar on iPhone and iPad first (never seen on a device or simulator), then glass, Mediathek, follows, downloads, Sport: DEVICE_CHECKS.md.

## Things to watch
- Movie versions share a tile by cleaned title and year (db.rs work_of): two films of one name and year would share one; their page shows both.
- On a Flutter bump: once stable has flutter PR 192522 (resize crash; 3.50.4 hasn't), remove FLTEnableImpeller from macos/Runner/Info.plist and its rule.
- Host memory: web sessions and relay mailboxes (256 unread boxes, 96 MiB, 10 min; full = 503) end with a restart; a new link or pairing starts over.
- The host hands browsers the provider's tokenised redirect; if the provider binds it to the host's IP, the page retries the plain address.
- oxicast is pre-1.0, pinned exactly; Cast is checked by hand (no fake receiver); its live fallback serves local HLS on the network address (token, CORS).
- Recordings and casting each take a provider connection; the account's limit decides what still plays (recordings win after a notice).
- Deinterlacing switches mpv to copy-back decoding while on: more power use; 1080i smoothness is a device check.
- TMDB: 18 of 20 movies matched by the panel's id; answers, people and collections cached 30 days; trailers embed with gerdTV's origin (else error 153).
- Tracking matches by cleaned title and year unless TMDB's id is known (tracking.rs); skip times need that id and the provider's episode numbers (segments.rs).
- Servers without byte ranges: films play without the cache, downloads can't resume (film.rs, downloads.rs); live starts after 1 s, a stutter raises the wait.
- Watch together takes two provider connections and both devices on this release; it ends after three unanswered messages (together.dart).
- Player gestures: seek and double tap are media_kit's (no seek swipe on live channels; timeshift keeps its bar), the pull down is ours (player_route.dart).
- Guide import and catalogue sync: ~5,000-row steps outside the lock; lists may show a half-updated catalogue for seconds, a failed sync keeps its rows.
- CI: main's libmpv-apple job saves the macOS cache when a dependency changes. CocoaPods plugins (also gerdtv_glass) must move to Swift packages one day.
- Remote: Play on… needs the same account open on both; iPads/iPhones as target move gerdTV's volume; a host before 1.261207 fills up in ~6 min of relayed use.
- Guide names are judged by country code; a provider without codes in its names falls back to the sources' order.
- Apple's player: a channel starts after three short local HLS segments (~3 s); German public channels' segments start on recovery points (open GOP).
- iOS PiP of movies switches mpv to software rendering and decoding: a short freeze on leaving and returning; 4K HEVC may stutter there.
- Android renders with Skia (Impeller garbled the Shield), TV video via a SurfaceTexture; Linux's Impeller cuts long colour fades: recheck on Flutter updates.
- Apple's player's native view (GerdtvAvPlayerPlugin.swift) is only built by CI; a freeze on device: send the console lines starting with GerdtvAvPlayer.
- flutter_secure_storage_linux crashes the app when deleting a key that was never written: delete only what exists (Session.removeProfile).
- Mediathek reads ARD's, ZDF's, arte's and MediathekViewWeb's unofficial APIs for personal use; empty rows: run the ignored live_catalogue test (catalogue.rs).
- Sport: fixtures exist for football only (OpenLigaDB, football-data.org); other sports and unnamed matches come from the guide's titles alone.

## Ideas not chosen
- Search across accounts, viewers and kids mode (dropped); a 32-bit Android build for older TV boxes; M3U catch-up.
- A choice of drive for downloads on Android TV.
- Samsung TV Plus (only through a third-party redirector); reordering channels inside the provider's groups.
- Web player: an HTTPS relay for Firefox and .ts-only channels; a real offline PWA (needs HTTPS for the player page).
- Apple Developer ID (99 USD a year): Keychain tied to the team ID, notarized; possible later step (docs/RELEASING.md).
- The provider's short EPG per channel, an own iptv-org grabber, and seamless reconnect by a second player (costs a second connection).
- Compact, later: an Advanced fold for Setup's User-Agent and the relay field, state summaries in Settings card headers.
- A macOS Finder icon for the chosen logo (breaks the code signature); a Vulkan render path for mpv (our own patch, mpv#18343).
