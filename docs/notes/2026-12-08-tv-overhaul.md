# Android TV overhaul (live freeze, remote focus, TV redesign)

Started 22:43. Plan: shell entry fix, diagnostics log, no sync DB calls while playing, one buffer/timeshift option set,
stuck-video rule, sheet focus, TV settings rows, three-pane Live TV, player OK = channel list, docs, wrap-up.

## Owner decisions (this session)
- Full TV redesign in this session; Home-first and the left menu stay.
- Live TV on TV: groups | channels | details with the running stream small in the corner.
- TV player on live: OK and Up open the channel list (zapping through it), Down shows the control bar
  (Pause, Live when behind, Audio and subtitles, Guide, More, Stop), Left/Right seek in timeshift.
- Settings on TV: one row per setting showing its value; OK opens its choices in the side panel; a category tile's
  OK/Right enters its first row, Left goes back.
- A rotating diagnostics log, shareable from Settings → About (replaces "no log file").
- DEVICE_CHECKS: superseded Shield lines merged into the new ones.
- Owner test on the current release: after the freeze the picture never comes back and the UI stays dead.

## Progress
- 22:43 step 1 (shell entry) started.
- 22:45 step 1 done (shell entry). 22:54 step 2 done (diagnostics log).
- 22:59 step 3 changed by findings: media_kit's getProperty/setProperty are synchronous on the UI isolate, and Flutter
  gives media_kit an ImageReader surface on API 29+ even under Skia; TV now uses SurfaceTexture. The guide refresh's
  last lock hold measured 0.48 s at full scale (a hitch on a TV box, not a hang): budget test only. The planned
  audio-pts rule (step 5) is dropped: mpv's time-pos follows the video, so the stall rule covers a stuck picture.
- 22:59 step 4 (one buffer/timeshift option set) started.
