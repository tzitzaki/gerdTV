# TV interface of its own

Task start 23:08. The owner: the Android TV interface is unusable with the D-pad (player controls, ⋮ menus and other touch or mouse controls are unreachable); a general overhaul with a TV interface of its own, "all you got", no restriction to current limits.

## Progress
- 23:08 mapped the current layout (TV shares the desktop shell; only the keyboard differs), sent the design (A side menu, B Home rows, C panels instead of bottom sheets and ⋮, D player controls, E 10-foot look, F settings) and ten questions.
- 23:23 owner: everything recommended, plus more.
- TvScope switch (GERDTV_TV) and the overscan margin; the screen check rejects text in it.
- Player: RemoteControls on OK (replaces DpadControls), Left/Right seek in movies, digits pick a channel.
- Sheets go through showSheet (a right-hand panel on TV); the menu key opens an item's options (LongOk).
- Shell: TvMenu, Home (greeting, backdrop, Jump in, favourite rows), Up/Down stay in a section (SectionTraversalPolicy).
- Pages keep the overscan margin (RouteTransitions; the player is fullScreenRoute); buttons get a focus ring on TV (tvTheme); a group opens on its first item.

## Decisions
- Search in the TV menu goes to TV's list with the field focused (no page of its own).
- Home rows use what the core already has; a "recently added" row needs a core query (idea for later).
- The Linux release build can't run in this cloud container (media_kit's mimalloc download is blocked): integration tests run in CI.

## Open questions
- "Lazy VOD details" (handover idea): the details already load when a page opens; what was meant?
