# Flaky swap test, macOS failure logs, red nightly

Started 08:54. Steps: swap test (1), close-on-stop loop (2), mac-check logs (3), nightly libgerdmpv (4), wrap-up (5).

## Progress
- 08:54 step 1 started.
- 09:07 step 1: no reproduction in 15 runs (CPU load 12, disk write load, open stdin as in the hook, full suite x7). The swap now fails after 20 s with the script's log and the waited-for process's state instead of a bare 30 s timeout; step 2 started.
- 09:09 step 2 done: closeFromOutside stops at its own route (test reproduced the exit hint on Android); step 3 started.
- 09:10 step 3 done (mac-failure-logs.sh); step 4 started.
