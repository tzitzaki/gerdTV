# TV remote navigation, Settings cards, guide import lock

Started 13:27. Plan: shell focus (1), Back ladder (2), Left/Right out of fields (3), TV keyboard on OK (4),
Settings cards for Devices and About (4b), guide import outside the lock in chunks (5), docs and wrap-up (6).

## Progress
- 13:27 step 1 started.

## Decisions
- Back: content → menu → "press Back again to exit" within 2 s, Android only (owner).
- Guide import: parse outside the lock, write in chunks; the guide may be half-updated meanwhile (owner).
- Devices and About become cards inline; the Devices and Web player pages go (owner).

## Open questions
- None.
- 13:31 step 1 done (menu focus); step 2 started.
- 13:33 step 2 done (Back ladder); step 3 started.
- 13:34 step 3 done (Left/Right at the edge); step 4 started.
- 13:36 step 4 done (TV keyboard on OK); step 4b (Settings cards) started.
- 13:43 step 4b done (Settings cards); step 5 (guide import lock) started.
- 13:55 step 5 done (guide import in steps; budget test 13-32 s vs main 5-22 s on this busy machine, ~2x total, background only); step 6 (docs, integration check, wrap-up) started.
- 13:57 docs committed; just ready running.
