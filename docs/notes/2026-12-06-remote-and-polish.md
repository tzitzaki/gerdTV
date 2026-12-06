# Remote and polish (one session)

Task start 19:08. Branch `feat/remote-and-polish`.

## Owner decisions
- Phone as remote: remote buttons, Play on…, live now-playing and a D-pad mode; a remote button in the top bar (only
  while another paired app answers); LAN first with the host's relay as fallback; volume = the target's system volume.
- Also: the Mac menu bar refreshes at the next programme change; desktop poster rows drag with the mouse; `just ready`'s
  bench re-measures a regressed bench once against a main-vs-main control.

## Decided by me
- Remote commands ride the pairing channel: a Hello with `remote` (remembered peers only) is answered with the target's
  status instead of a sync; the core carries the command and status as opaque JSON, the app gives them meaning.
- Play on… stops playback here first (the provider account allows one stream).
- System volume: Android AudioManager, macOS AppleScript `set volume` via osascript (no native code, no permission), Linux wpctl then pactl (no new library); iOS has no public API,
  so an iPhone or iPad as the target changes gerdTV's player volume.

## Steps
1. Core: remote frames in pairing.rs, bridge API, tests (19:11)
2. App target: commands into the session, status out, system volume per platform (19:14)
3. App remote: top-bar button, remote sheet, Play on… (19:25)
4. Mac menu bar refresh at the next programme change (19:30)
5. Mouse drag on desktop poster rows (19:32)
6. just ready bench control (19:32)
7. Wrap-up (19:35)

## Open questions
- none
- D-pad keys are walked through the focus tree by hand (FocusManager's own entry point takes only a deprecated
  native key message).
