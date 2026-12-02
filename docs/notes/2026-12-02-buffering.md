# Buffering bar and pauses in Stream health

Started 21:22. Owner wants: a stalling stream pauses to buffer (no choppy picture), with a progress bar at the bottom.

## Steps
1. 21:35 Reproduce in the libmpv harness (throttle 25 / 31 / 32.5 kB/s against a ~33 kB/s clip): mpv already pauses
   in whole pauses (cache-pause), 0 audio underruns. Decision: no own hold logic; keep mpv's pause, guard it in the
   harness test.
2. 21:38 Watchdog: a pause during playback reports Health trigger "buffer" with its length (Stream health).
3. Player: bottom progress bar + "Buffering x / y s" label for every buffering wait; media_kit's spinner off.
4. Docs, tests, ready, PR, merge, release.

## Open
- AVPlayer halting when floating / coming back: deferred by the owner, goes to HANDOVER open work.
