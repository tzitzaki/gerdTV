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
- Step 2 left open: a removed extra guide URL still comes back with a sync (its `updated_at` is its last fetch, so a removal can't be ordered against it); a channel's buffer reset to the profile's isn't exported.

Owner decisions: same provider = one account; removals travel; everything syncs except the recordings folder and device identity; 6-digit web code with lock; shared native picture.
