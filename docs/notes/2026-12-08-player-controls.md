# Player controls overhaul and one-hand use everywhere

Task start: 01:21. Branch `fix/player-controls`.

## Steps
1. One-hand switch: Reach decides by the device (landscape phones count), ButtonRow everywhere outside the player. Start 01:21, committed 01:26.
2. Player layout: centre transport, full-width seek bar, bottom row with time/LIVE and the utility cluster. Start 01:26, committed 01:35.
3. Extras: double-tap ±10 s on timeshift, playback speed, sleep timer. Committed 01:35.
4. Docs, tests, screenshots, PR, merge, release.

## Decisions
- Owner: streaming-app layout; Stop one tap bottom-right; the player's bottom row follows the left-handed switch by side.
- Owner: every button outside dialogs on the thumb's side, empty states included.
- Mine: the sleep timer survives zapping (as on a TV); Stop ends it. Speed resets to 1× on every new item.
- Mine: ButtonRow takes the full width (Align), else it only moved right inside stretching parents.
- Mine: a TV is never handheld (a 1080p TV at density 2 has a 540 short side).

- Mine: controls stay up while paused (vendored holdVisible); narrow desktop windows drop ±10 s and volume.

## Next
- Screen check green 01:53 (9 min 24 s); now `just ready`, then draft PR, wrap-up, merge, release.
