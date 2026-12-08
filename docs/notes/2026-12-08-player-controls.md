# Player controls overhaul and one-hand use everywhere

Task start: 01:21. Branch `fix/player-controls`.

## Steps
1. One-hand switch: Reach decides by the device (landscape phones count), ButtonRow everywhere outside the player. Start 01:21.
2. Player layout: centre transport, full-width seek bar, bottom row with time/LIVE and the utility cluster.
3. Extras: double-tap ±10 s on timeshift, playback speed, sleep timer.
4. Docs, tests, screenshots, PR, merge, release.

## Decisions
- Owner: streaming-app layout; Stop one tap bottom-right; the player's bottom row follows the left-handed switch by side.
- Owner: every button outside dialogs on the thumb's side, empty states included.
