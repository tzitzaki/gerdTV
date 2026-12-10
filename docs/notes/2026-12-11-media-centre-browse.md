# Media-centre browsing for Movies and Series

Started 00:37. Owner answers (00:36): library page per group, service tiles + rows on the start page, Series and
Movies, hero on every form factor, an A–Z rail, service logos from TMDB, finished series stay but show it.

## Steps
1. 00:37 Core: genre column, faceted group ids, genre/decade/letter queries, finished series marks. Done 00:45.
2. 00:41 Core: service logos (TMDB's watch/providers/tv list). Done 00:45.
3. 00:45 App: library page per group, All titles with the A–Z rail. Done 00:57.
4. 00:45 App: start page (Libraries, rows newest first, hero everywhere), finished mark. Done 00:57.
5. 00:57 Docs and l10n (DEVICE_CHECKS is full at 90 lines: the device check goes to HANDOVER). Done 00:59.
6. Tests: widget tests, screen walk, just ready, PR, wrap-up and release.

## Decisions
- A genre or decade travels as a group id (`facet:genre:<Genre>:<group>`), so ItemsScreen, paging and sort take it.
- Finished series are a watched mark on the series key (outlives the episodes a sync drops, travels with marks).
- All titles opens the existing ItemsScreen; the A–Z rail restarts its list at the letter's offset.
