# Fun and speed (one session, 13 features)

Task start 12:40. Branch `feat/fun-and-speed`.

## Owner decisions
- Sync writes the catalogue in steps like the guide import (briefly half-updated; a failed sync keeps its upserts).
- Phone and desktop get Home and open on it.
- Linux tray: closing hides into the tray only when a tray host exists, under the menu bar mode switch.
- Double-tap seek haptic: patched into the vendored media_kit_video (a direct tick, no callback needed).
- Desktop keys: I shows stream facts, +10 s moves from I to L.
- Phone as remote / play on another paired device: HANDOVER idea only.

## Steps
1. Sync stall test (12:41) done
2. Sync in steps (12:53) done; bench m3u_import_150k +3 %
3. Your week, core (13:20) done
4. Guide core: pictures, on now, surprise (13:25) done; on_now_600 0.6 ms
5. More like this (13:31) done
6. Home everywhere (13:08) done
7. On now rows (13:39) done
8. Surprise me (13:41) done
9. Programme pictures UI (13:43) done
10. Digit zap preview (13:12) done
11. Haptics and star pop (13:13) done; no zap haptic (zapping is keys only)
12. Your week UI (13:45) done
13. Stream facts (13:15) done
14. Right-sized pictures check (13:18) done
15. Mac menu bar channels (13:48) done; DEVICE_CHECKS is full (90): new checks fold into existing lines
16. Quick actions (13:50) done; Android APK builds (4 min); iOS Swift by CI
17. Linux tray (13:54) done; build-linux 1.5 min, licences ok; start without tray host checked by the integration run
18. Wrap-up (14:01)

## Open questions
- none
