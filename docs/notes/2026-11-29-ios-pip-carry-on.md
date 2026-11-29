# iOS floating window: no frozen picture, play/stop carry on everywhere

Started 04:32. Renderer decided from "PiP armed or active" (freeze), the window's X stops playback,
returning to the app reopens the player, the player closes when playback ends from outside.

## Steps
1. Freeze: TextureHW.pipArmed (04:32, done)
2. X stops (pipClosed) and return reopens the player (04:34, done)
3. Docs (04:40, done)
4. just ready, PR, merge, wrap-up release (04:41)

## Decisions
- Hold-to-hide isn't possible in iOS's window (no custom gestures); swiping it to the screen edge hides it with sound on.
- The player closes whenever playback ends from outside (X, macOS menu bar, recording, cast), not only for the X.
- Session-level wiring has no unit test (stopPlayback creates mpv); bridge and engine tests plus the journey own it.
