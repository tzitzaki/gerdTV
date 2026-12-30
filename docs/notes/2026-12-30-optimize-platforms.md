# Faster and smaller on every platform

Started 10:36. One PR, one release (feat/optimize-platforms).

## Owner decisions
- Android TV: mpv draws on its own SurfaceView under a transparent Flutter view; on by default on TV, a Settings switch goes back.
- Apple: only media_kit's engine; the own engine's Apple build leaves the repo. Linux keeps both.
- Apple's player (AVPlayer) plays MP4 movies and episodes on iPhone, iPad and Mac, mpv as fallback, a Settings switch goes back; live on the Mac stays in mpv.
- The question on visible trade-offs had no answer: blur, TV effects and readable crash details stay as they are.

## Steps
1. Core: reader cache, indexes, shared HTTP clients, fewer queries → verify: `just test-rust`, `just bench` A/B.
2. Size: Rust profile, strip, R8, Apple's own engine out, unused files → verify: sizes before and after, APK builds.
3. Flutter: covered pages, clocks, watched posters, picture memory → verify: widget tests.
4. Start of a stream: settings sent together, waits side by side → verify: adapter tests, harness.
5. Native frame paths: Apple, Linux, Android locks and calls → verify: CI's macOS and Android jobs, integration tests.
6. MP4 movies in AVPlayer → verify: widget tests, CI build; device check.
7. TV: direct video surface → verify: Android build; device check.
8. Docs, `just ready`, PR, merge, release, verify.

## Progress
