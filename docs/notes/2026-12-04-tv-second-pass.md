# Android TV, second pass

Task start 10:07. The owner tested 1.261204.90 on the Shield: TV and Guide should merge as elsewhere, TV opens on the group picker, the mini player can't be left, no background playback on TV, the menu should push the content, a real guide overlay in the player, every settings page reachable (Appearance's slider trapped the remote), easier player controls, prettier overall (TiviMate, Netflix).

## Progress
- 10:02 question round sent (menu, background playback, player keys, guide overlay, rows, settings, ideas, process).
- Sliders take only Left/Right (DpadSlider): Appearance, the buffer picker and the timeshift bar.
- 10:19 Guide inside TV (entered on its group picker), the menu pushes, Now playing in the menu and on Home; no stop on leaving the player, stop when the app hides.
- 10:21 Back twice in the player switches to the channel before (BackTwice, 0.6 s); live channels only, as the last-channel key.
- 10:25 Settings audit as a check: on TV the screen check walks every screen with the arrows alone (dpadReach); CI uploads the TV screenshots.
- 10:33 Player keys and guide overlay: OK on a live channel opens GuideScreen over a small picture (start, played, picture); held OK, menu and Info the controls; the full Guide shows the focused programme's details on TV.
- 10:39 Movies and Series as rows on TV (title_rows.dart, Home's spot pieces shared); entering a section skips the search bar.
- 10:41 Channel lists on TV show the focused channel's programme and Next beside them (GuideDetails reused); groups stay the first page (owner: TV lands on Favourites, not opened).
- 10:56 Recently added row (core recently_added, by the provider's date across groups) and Start with the last channel (Settings → Playback, off by default).
- Next: look polish with the local preview renders, then CI, wrap-up.

## Decisions
- Owner: A1 push, A2 Guide in TV, A3 keep Home, C5/C6 player keys and mini-guide, D7/D8 rows and channel list, E9 settings audit, F10 last channel (off), F11 Back twice = previous stream, F12 Recently added, F13 CI screenshots, G14 one PR.
- Owner: playback stops only on Stop or when the app closes or hides; browsing keeps it playing, the menu's Now playing returns to it.

## Open questions
- None.
