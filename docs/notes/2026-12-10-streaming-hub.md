# Streaming hub: four open ideas plus the catalogue

Task start 14:37. Branch feat/streaming-hub. Plan: the four ideas (web My list, where to watch, collection marker,
spotlight hero), then A1–A7, B1–B4, C1–C6, D2–D4 (D1 dropped by the owner). One PR and one release at the end.

## Progress
- 14:37 Research (TMDB endpoints, Mediathek terms, mpv filters) done 14:41.
- 14:38 Idea 3 (collection marker) started; done 14:41.
- Ideas 1–4 done; A1 clean names, A2 tile badges, A3 rows on phone and desktop done (15:06).
- 15:08 A4 content countries + country headers done 15:11; A5 genres (provider groups of one clean name) done 15:14.
- 15:15 A6 series page done 15:19; A7 polish done 15:21; B1 trending + Discover done 15:27.
- B2 search everything done; B3 personal rows done 15:40; B4 Mediathek (MediathekViewWeb) done 15:46.
- C1 series rules, C2 Missed it?, C3 guide genres and Tonight, C4 player comfort, C5 skip intro, C6 multiview done.
- D2 phone typing done 16:15; D3 Android widget done 16:22 (APK built); D4 Your week page + Trakt import done 16:28.

## Decisions
- Collection row: the current film stays in the row, dimmed under "You're here", without tap or focus.
- B4 Mediathek: ARD's and ZDF's APIs are partner-only and their terms forbid third-party apps without written consent.
  Owner (14:42): build it like MediathekView (personal use); HANDOVER notes the risk. Built on MediathekViewWeb's
  query API (MediathekView's crawled list, one call for all broadcasters): simpler and steadier than ARD/ZDF tokens.
- D3: Android widget only; iOS needs a WidgetKit extension target and an App Group (re-signing): a [MAC] task.
- D4: the history page is Your week (Settings and a Home tile); Remove from history clears watch time, resume, recents.

## Open questions (for the owner, batched)
- None.

## Next step
- Wrap-up: just ready, screenshots, agy diff review, draft PR, HANDOVER + version, merge, tag, verify-release.
