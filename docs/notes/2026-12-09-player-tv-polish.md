# Player and TV polish (task note, deleted in the PR that finishes it)

Started 08:15.

## Steps
1. Branch and note: 08:15.
2. Player tick rebuilds only the behind label.
3. Player settings read once at open.
4. Start path: measure, then parallel keychain reads.
5. Group column 220 px, TV panel 600 px.
6. Buffer card gap.
7. FocusRing on TV settings rows.
8. Wrap-up and release.

## Decisions
- Owner: groups 220 px; start path measured, then parallel reads; FocusRing on settings rows added.

## Progress
- 2 done 08:17 (EverySecond, test extended in live_edge_test).
- 3 done 08:18 (no widget test can build the player: refactor kept green by the suite and the integration journeys).
- 4 done 08:20 (timing line in the diagnostics log; measured in the screen-check run at just ready).
- 5 coded 08:21 (inset was TvScope.overscan via ListTile's SafeArea; verify in the screen check).
- 6 coded 08:21 (hint as plain text).
- 7 coded 08:24 (FocusFrame: one painter for all of Settings' rows; a ring per entry would frame lists).
- review 09:04: 4 of 5 agy findings confirmed (FocusFrame), fixed; tracking.load one not real (readService never throws).
