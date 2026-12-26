#!/usr/bin/env bash
# TEMPORARY, removed before the merge (.github/workflows/native-glass-shots.yml).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p shots
target="$1"
sw_vers; xcodebuild -version
case "$target" in
  mac) device=macos ;;
  *)
    want=$([[ $target == ipad ]] && echo "iPad" || echo "iPhone")
    rustup target add aarch64-apple-ios-sim x86_64-apple-ios
    device="$(xcrun simctl list devices available -j | python3 -c "
import json,sys
d=json.load(sys.stdin)['devices']
r=[(k,x) for k,v in d.items() if 'iOS' in k for x in v if x['name'].startswith('$want')]
r.sort(key=lambda p:[int(n) for n in p[0].rsplit('iOS-',1)[1].split('-')])
print(r[-1][1]['udid']); print(r[-1], file=sys.stderr)")"
    xcrun simctl boot "$device"; xcrun simctl bootstatus "$device" -b
    xcrun simctl io "$device" screenshot /tmp/warm.png || true
    # Real touches: idb.
    (brew tap facebook/fb && brew install idb-companion && python3 -m venv /tmp/idb && /tmp/idb/bin/pip install -q fb-idb) || true
    /tmp/idb/bin/idb connect "$device" || true
    ;;
esac
log=shots/log.txt; : > "$log"
(
  tail -n0 -F "$log" 2>/dev/null | while read -r line; do
    if [[ "$line" == *"IDB "* ]]; then
      read -ra a <<<"${line##*IDB }"
      echo "idb: ${a[*]}: $(/tmp/idb/bin/idb ui "${a[@]}" --udid "$device" 2>&1 | tail -2)" >&2
    elif [[ "$line" == *"SHOT "* ]]; then
      name="${line##*SHOT }"; name="${name%%[^a-z-]*}"
      if [[ $target == mac ]]; then screencapture -x "shots/$name.png" || true
      else xcrun simctl io "$device" screenshot "shots/$name.png" || true; fi
    fi
  done
) &
export target device log
scripts/with-fault-server.sh bash -c 'cd app && flutter test integration_test/native_glass_scratch_test.dart -d "$device" --reporter expanded --dart-define=GERDTV_SOFTWARE_VIDEO=true --dart-define=GERDTV_FAULT_SERVER="$GERDTV_FAULT_SERVER" --dart-define=GERDTV_MOCK_XC="$GERDTV_MOCK_XC" 2>&1 | tee -a ../$log'
