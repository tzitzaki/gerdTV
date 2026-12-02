# Flaky swap test, macOS failure logs, red nightly

Started 08:54. Steps: swap test (1), close-on-stop loop (2), mac-check logs (3), nightly libgerdmpv (4), wrap-up (5).

## Progress
- 08:54 step 1 started.
- 09:07 step 1: no reproduction in 15 runs (CPU load 12, disk write load, open stdin as in the hook, full suite x7). The swap now fails after 20 s with the script's log and the waited-for process's state instead of a bare 30 s timeout; step 2 started.
- 09:09 step 2 done: closeFromOutside stops at its own route (test reproduced the exit hint on Android); step 3 started.
- 09:10 step 3 done (mac-failure-logs.sh); step 4 started.
- 09:13 step 4: cause found (nightly.yml lacks ci.yml's libgerdmpv cache/build steps); recipe messages fixed; the workflow edit needs the owner's OK (blocked as a CI config change). Local test-integration-gerdmpv running.
- 09:38 step 4 done: nightly.yml gets ci.yml's libmpv cache/build steps (owner OK); local test-integration-gerdmpv green in 924 s. Step 5 (wrap-up) started.
