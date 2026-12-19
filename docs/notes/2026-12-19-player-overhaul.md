# Player overhaul (one session, one PR, one release)

Branch `feat/player-overhaul`. Started 18:36.

## Steps
1. Playback: film cache in the core, film buffer options, quick live start; sheets keep fullscreen.
2. Smoothness: separate read connection, no blocking calls during playback, fewer guide and row rebuilds.
3. Player redesign: one page for fullscreen, side panel, phone portrait page, TV bar with recent channels.
4. Player settings: subtitle position, font, outline; skip length; series speed; boost, clear speech; picture; control time.
5. Consistency fixes (TV search, Settings search, Multiview, gates, history, empty/error/loading states, semantics).
6. Extras: episode list, two subtitles, remove from history, touch lock, ends at, picker, seek previews, recap, together.
7. Docs, `just ready`, wrap-up, release.

## Owner's answers (18:35)
- Everything, as recommended, also the "later" extras; one PR and one release.
- Film cache on disk, 1 GB (TV 512 MB), deleted at stop. Live starts after ~2 s, 8 s only after a stutter.
- Subtitle look remembered everywhere, picture per channel or series.
- DEVICE_CHECKS.md: merge checks of one screen. HANDOVER: drop lazy VOD details, reorder only own groups, no Samsung TV Plus.

## Progress
- 18:36 step 1: film cache (core filmcache.rs), start after 2 s, film read-ahead and back buffer. Harness: track switches 50 ms, 0 new connections; straight from the server the same test fails. Done 18:44.
- 18:44 step 5 (consistency) and the guide/row part of step 2 handed out as patches; step 3 (player) in the worktree.
