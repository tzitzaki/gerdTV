# One account everywhere, automatic sync through the host, floating-window freeze

Started 21:16 (branch fix/one-account-sync; plan approved 21:16; one PR and one release at the end).

Steps (each its own commit):
1. First-run sync opens the received provider.
2. One account per provider; removals travel (tombstones, migration with backup); self-heal duplicates.
3. Automatic sync at home and away (host answers its doorbell, 2-min pull, app settings travel, visible status).
4. Devices & sync made clear (host card with steps, paired hidden from nearby, rows informational).
5. Web login code: 6 digits, lock after 5 wrong tries.
6. Apple's player: one shared native picture (platform view) for the app and the floating window.
7. Wrap-up: docs, just ready, PR, merge, release.

Progress:
- Step 1 started 21:16, committed 21:27; review fixes started 21:31, committed 21:38 (a profile that can't open is a failed sync on every path, secure-storage read and write failures).
- Step 1 test note for the PR body: the core's equal-times test guards the incoming_login rule; the bridge's drop of the field has no Rust test (gerdtv-api has no tests yet; the Dart test builds AppliedProfileInfo by hand).
- Step 2 started 21:39, committed 22:05 in three commits (user-data removals; one account and profile removals; services newer-wins).
- Step 2 decisions: removals live in one `removed` table beside the user tables (no `deleted` column, so no read needs a filter); the user-data format stays version 1 (an older app skips the removals and keeps syncing); the smaller id survives a fold (ids carry no age, every side picks the same); a tie between a row and its removal goes to the removal.
- Step 2 review fixes started 22:13, committed 22:25 (timed unlink against untimed tokens; the newest copy's login on a fold at start; service times move with a fold and go with a profile; a folded or removed profile never stays open or listed; the removal tie pinned; a file lock on profiles.json across processes; no files of a folded profile left; rollback and not-open services documented).
- Step 2 PR body: under the removals change, a tie (added and removed at the same second) goes to the removal on both sides, tested in removals_travel_newer_wins.
- Step 3 started 22:27, committed 22:40 in three commits (the host's doorbell; app settings travel; the 2-minute pull with each device's last sync or error).
- Step 3 decisions: the host's listener moved into the library (`gerdtv_host::listen`) so the relay test runs what `serve` runs; `pair` doesn't answer the doorbell (it pairs on its own network only); the core stores the synced app settings in app.json itself (like the profiles), so the host passes them on with no code of its own; one `settings_updated_at` stamp set by `set_app_setting` when a synced key changes; list modes already travel as profile settings; app.json writes now hold a file lock like profiles.json (one helper for both); the pull runs while the app is resumed or inactive (a visible desktop window), not hidden.
- Step 3 PR body: the relay test failed on the old code by timing out (20 s) at the host's doorbell; the Dart pull test failed to compile on the old code (no pull, no status); the per-device status shows in each paired row's subtitle until step 4's host card.
- Step 3 review fixes started 22:45, committed 22:56 (each synced app setting wins on its own time, so a Skip or a profile switch no longer wipes the host's look; the merge under app.json's lock; the icon switches only at the front; a Rust test ties the synced names to their Dart owners; the host doc line re-wrapped).
- Step 3 review PR body: the per-setting test failed on the old code (the host's theme was gone after a fresh device's Skip); the icon test failed on the old code (switched in the background); the Dart pull test did not compile on the old code (no pull API), a missing behaviour rather than a failing one.
- Step 4 started 22:57, committed 23:06 (the host's card with benefits, steps and the copyable pair command, then the host's row; paired devices out of the nearby list; rows informational, Sync now and Forget in the ⋮).
- Step 4 decisions: the host's Sync now sits in its row's ⋮ like every row (one row widget for host and apps), not as a separate button; the host shows only in its card, no longer under Paired devices; the steps repeat per device because `serve` accepts only paired devices (pairing needs `gerdtv-host pair` with the service stopped); the welcome screen keeps the host address field under its nearby list (a first run away from home); the widget tests use a tall window since the card pushes the rest below the fold.
- Step 4 PR body: the nearby-list and ⋮ assertions and the new host-card test failed on the old code (the paired TV still listed, no host card).
- Step 5 started 23:13, committed 23:17 (6-digit web login code, shown 123 456; 5 wrong codes in a row drop every open code, logged).
- Step 5 decisions: the count is global, not per address (many addresses could otherwise share the million codes); used, unknown and too-old codes all count as wrong; the link stays `/l/123456` and the app groups the digits for display; the front page's field asks for a number pad; the count is per code made (a new code resets it, tries while none is open don't count), so stale noise can't drop a fresh code, but a stranger can still drop open codes with 5 tries per code (the owner's "lock after 5 tries" could also be read as per address); unlike the plan, the app's Web player screen doesn't make a new code after a lock, because it can't see one without polling the host, and the front's answer to a dropped code already says to make a new one in the app.
- Step 5 PR body: extended web.rs (the 6-digit code typed with a space logs in) and a new test there for the lock; both failed on the old code (an 8-character code, no lock); the review fix extended the lock test (a new code after 4 wrong tries survives a typo), which failed before new codes reset the count; extended devices_test's web player test (the code shows as 123 456), failed on the old code.
- Wrap-up DEVICE_CHECKS: [DEVICE] iPhone gets a new logo from a sync: the icon switches (with iOS's alert) only once gerdTV is at the front.
- Step 2 left open: a removed extra guide URL still comes back with a sync (its `updated_at` is its last fetch, so a removal can't be ordered against it); a channel's buffer reset to the profile's isn't exported.

Owner decisions: same provider = one account; removals travel; everything syncs except the recordings folder and device identity; 6-digit web code with lock; shared native picture.
