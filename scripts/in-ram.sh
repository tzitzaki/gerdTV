#!/usr/bin/env bash
# Runs a command with its temporary files in memory and deletes them afterwards (`just test-rust`, `test-flutter`).
# Why: `flutter test` writes several GB of compiled tests and the Rust tests many small databases. On a dev machine's
# disk that blocked every process for 30 s at a time, so unrelated tests hit their time limit; in memory the Flutter
# suite took 87 s instead of 380 s. The tests' own folders, which many leave behind, go with it.
# Without /dev/shm (macOS) or with under 2 GB free there, the command runs as it is.
# Usage: scripts/in-ram.sh <command> [args...]
# Debug: `cat /proc/pressure/io` shows a starved disk; leftovers of a killed run: /dev/shm/gerdtv-tests.*
set -euo pipefail
# df only where the folder exists: its failure would end the script here (pipefail).
free=0
[[ ! -w /dev/shm ]] || free="$(df -Pk /dev/shm | awk 'NR == 2 { print $4 }')"
if ((free >= 2000000)); then
  TMPDIR="$(mktemp -d /dev/shm/gerdtv-tests.XXXXXX)"
  export TMPDIR
  trap 'rm -rf "$TMPDIR"' EXIT
fi
"$@"
