#!/usr/bin/env bash
# What gerdTV left behind on macOS when the integration tests failed (`just mac-check`, which CI's macos job runs).
# The journey stopped twice right after leaving the player (#79, #81) without a word in the test log: the app had
# ended or stopped responding, and only macOS knew why. This prints the newest gerdTV crash report (if it crashed)
# and the last minutes of its system log (NSLog lines, e.g. GerdtvAvPlayer, media_kit, and the system's own).
# Usage: scripts/mac-failure-logs.sh  (prints only; never fails, the caller keeps the tests' result)
# Debug: the crash report's "Crashed Thread" and its first frames name where it died.
set -u
echo "== gerdTV crash reports (newest first)"
reports="$(ls -t "$HOME"/Library/Logs/DiagnosticReports/gerdTV*.ips 2>/dev/null | head -1)"
if [[ -n "$reports" ]]; then
  echo "$reports"
  head -n 80 "$reports"
else
  echo "(none: gerdTV didn't crash)"
fi
echo "== gerdTV's system log, last 10 minutes (last 200 lines)"
if command -v log >/dev/null; then
  log show --last 10m --style compact --predicate 'process == "gerdTV"' 2>&1 | tail -n 200
else
  echo "(no log command: not macOS)"
fi
exit 0
