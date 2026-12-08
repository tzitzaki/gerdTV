#!/usr/bin/env bash
# Runs a command with the testkit's mock Xtream Codes panel (crates/gerdtv-testkit/src/mock_xc.rs) alongside, its URL
# in GERDTV_MOCK_XC and the URL of the fault server its streams come from (src/fault.rs) in GERDTV_FAULT_SERVER; it
# stops when the command ends. Used by `just test-integration` and `just mac-check`.
# One fault server for both: with a second, standalone one, the tests' faults never reached the panel's streams.
# Usage: scripts/with-fault-server.sh <command> [args...]
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build -q -p gerdtv-testkit --example mock_xc
xclog="$(mktemp)"
./target/debug/examples/mock_xc > "$xclog" &
xcpid=$!
trap 'kill $xcpid 2>/dev/null || true; rm -f "$xclog"' EXIT
# Both lines printed (the panel, then its stream server).
for _ in $(seq 100); do [[ $(wc -l < "$xclog") -ge 2 ]] && break; sleep 0.1; done
GERDTV_MOCK_XC="$(sed -n 1p "$xclog")"
GERDTV_FAULT_SERVER="$(sed -n 2p "$xclog")"
[[ -n "$GERDTV_FAULT_SERVER" && -n "$GERDTV_MOCK_XC" ]] || { echo "with-fault-server: the mock panel did not start"; exit 1; }
export GERDTV_FAULT_SERVER GERDTV_MOCK_XC
"$@"
