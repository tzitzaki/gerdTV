# One account everywhere, automatic sync through the host, floating-window freeze

Started 21:16 (branch fix/one-account-sync; plan approved 21:16; one PR and one release at the end).

Steps (each its own commit):
1. First-run sync opens the received provider.
2. One account per provider; removals travel (tombstones, migration with backup); self-heal duplicates.
3. Automatic sync at home and away (host answers its doorbell, 2-min pull, app settings travel, visible status).
4. Devices & sync made clear (host card with steps, paired hidden from nearby, rows informational).
5. Web login code: 6 digits, lock after 5 wrong tries.
6. Apple's player: one shared native picture (platform view) for the app and the floating window.
7. Wrap-up: docs, just ready, PR, merge, release.

Owner decisions: same provider = one account; removals travel; everything syncs except the recordings folder and device identity; 6-digit web code with lock; shared native picture.
