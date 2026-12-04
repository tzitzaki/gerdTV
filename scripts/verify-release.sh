#!/usr/bin/env bash
# Download a published release and check it like the app will: every asset in latest.json present with its size and
# SHA-256, the manifest signed by the committed update key, and the first-install DMG there (not in latest.json, the
# updater uses the zip). One home for `just verify-release` and release.yml's last job (docs/RELEASING.md).
# Usage: scripts/verify-release.sh <tag>   (needs gh signed in or GH_TOKEN, and cargo)
# Debug: "release not found" right after a run means the publish job failed: no release exists for that tag.
set -euo pipefail
tag="$1"
dir="$(mktemp -d)"; trap 'rm -rf "$dir"' EXIT
gh release download "$tag" -R tzitzaki/gerdTV -D "$dir"
cargo run -q -p gerdtv-release -- check keys/update-public-key.hex "$dir"
[[ -s "$(ls "$dir"/gerdTV-macos-*.dmg 2>/dev/null | head -1)" ]] || { echo "verify-release: no macOS DMG"; exit 1; }
echo "macOS DMG present"
