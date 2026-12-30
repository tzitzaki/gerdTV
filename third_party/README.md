# Vendored packages

media_kit's video plugin, which gerdTV patches (owner decision: vendored, not a fork on GitHub). It is the pub.dev
release named in its pubspec.yaml, copied unchanged in one commit (the example folder left out), then patched in
commits of their own, so `git log -p third_party/` shows every change. Its licence (MIT) stays in its folder.

- `media_kit_video` 2.0.1: on macOS and iOS the plugin calls libmpv through `MPV.swift`, which looks the functions up
  at run time in media_kit's `Mpv.framework/Mpv` instead of linking Mpv.framework directly.
- `media_kit_video` 2.0.1: `queryDecoders` no longer re-runs `NativeLibrary.ensureInitialized()` without an argument
  (it overwrote an already-chosen library path with the default name).
- `media_kit_video` 2.0.1, mobile controls: their theme notifies when it changed (upstream had the test inverted), and
  with both vertical swipes off they take no vertical drag, so the app's pull down (the mini player) gets it.
- `media_kit_video` 2.0.1, frame path (iOS and macOS, `TextureHW`, `VideoOutput`): mpv's update callback goes straight
  to the worker; a frame is drawn only when mpv has a new one (`mpv_render_context_update`) or the buffers were resized;
  Flutter hears about drawn frames asynchronously; the picture is rendered at most at the screen's pixel size; on iOS
  nothing is drawn while the app is in the background (no GL there).
- `media_kit_video` 2.0.1: `VideoController(create: …)` takes the video output of a player that isn't mpv (gerdTV's
  AVPlayer engine, `app/lib/player/av_player.dart`), and `PlatformVideoController.surface` gives a native view in place
  of the texture, which `Video` lays out at the size the texture would be scaled to (`_surface`), never scaled itself.
- `media_kit_video` 2.0.1, iOS Picture-in-Picture of mpv's picture: `TextureHW.pipSink` receives every drawn frame
  (the app feeds its PiP layer); in the background with PiP showing or armed (`TextureHW.pipActive`, `pipArmed`: iOS may report
  the start after the background notice) mpv renders in software at
  PiP size (`useSoftware`, the track re-selected on the new renderer); `Worker.sync`; `MPV.get/setPropertyString`. After a
  switch nothing is drawn until mpv has a picture (`hasPicture`, `MPV.renderContextGetInfo`): the last one stays.
  While mpv renders in software it also decodes in software (`hwdec`).

- `media_kit_video` 2.0.1: a double tap that seeks gives a light haptic tick (`HapticFeedback.selectionClick`).
- `media_kit_video` 2.0.1, mobile controls: the centre bar stays while buffering (gerdTV shows no spinner, and play/pause
  must stay reachable), and `onDoubleTapSeek` takes the double tap's seek (timeshift's back buffer has no duration).
- `media_kit_video` 2.0.1, both controls: `holdVisible` shows the controls and keeps them up while true (gerdTV: while
  the user paused, so behind live and Live stay in view).
- `media_kit_video` 2.0.1, fullscreen: with an `AppFullscreen` above the `Video`, its buttons, double click and
  functions (`toggleFullscreen` and the like) call the app's own fullscreen instead of pushing a second page with a second
  `Video`, which hid everything gerdTV draws over the picture (menus, panels, banners).
- `media_kit_video` 2.0.1, desktop controls: no gradients of their own (the app's bars bring their scrims; media_kit's dimmed
  the whole picture on top).
- `media_kit_video` 2.0.1: a `Video` that stays while its controls go (`NoVideoControls`) drops them; upstream kept the
  old ones.
- `media_kit_video` 2.0.1: `SubtitleView` takes a changed `padding` (the subtitles' position is a setting).
- `media_kit_video` 2.0.1, Android: a picture on a surface of its own (`VideoOutput.directView`, set by the app on a TV; the
  channel call `VideoOutputManager.SetBounds`), shown through a hole in Flutter (`lib/src/video/video_hole.dart`, given as
  `surface`); and the first surface no longer makes a stream that hasn't started seek to 0.
- `media_kit_video` 2.0.1, both controls: the position labels redraw once a second, not at every position mpv reports.
- `media_kit_video` 2.0.1, Linux: the picture's size is asked for once per frame, and a software picture wider than 1080p
  keeps its height (an integer division made it 0).
- `media_kit_video` 2.0.1, macOS: no depth and stencil buffer beside the picture (mpv uses none); iOS: the software picture's
  alpha is filled by vImage.

Updating it: copy the new release over the folder in one commit, then re-apply the patches (see git log).
