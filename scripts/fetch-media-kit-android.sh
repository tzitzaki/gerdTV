#!/usr/bin/env bash
# Downloads media_kit's prebuilt libmpv jars for Android before Gradle does, with retries.
# Why: media_kit_libs_android_video's build.gradle fetches them from GitHub release assets with one plain attempt per
# build (no retry), and one asset-server error (HTTP 618) failed a whole release. Gradle skips a jar that's already in
# the plugin's build folder with the right MD5, so after this script it downloads nothing.
# The URLs, MD5s and file names are read from the plugin's own build.gradle (the pinned version in pubspec.lock), so
# a media_kit update needs no change here; finding none fails loudly instead of silently falling back.
# Usage: scripts/fetch-media-kit-android.sh      (used by `just build-android` and release.yml)
# Debug: the jars land in app/build/media_kit_libs_android_video/<version>/ (Flutter's per-plugin build folder).
set -euo pipefail
cd "$(dirname "$0")/.."
(cd app && flutter pub get >/dev/null)
plugin=media_kit_libs_android_video
# The plugin's folder from the package config pub get wrote (file:// URI; usually in the pub cache).
root=$(sed -n "/\"name\": \"$plugin\"/,/rootUri/{s/.*\"rootUri\": \"file:\/\/\(.*\)\".*/\1/p}" app/.dart_tool/package_config.json)
gradle="$root/android/build.gradle"
[[ -f "$gradle" ]] || { echo "fetch-media-kit-android: no $gradle"; exit 1; }
# Lines like ["url": "https://…/default-arm64-v8a.jar", "md5": "…", "destination": file("$buildDir/v1.1.7/default-arm64-v8a.jar")]
entries=$(sed -n 's/.*"url": "\([^"]*\)", "md5": "\([0-9a-f]*\)", "destination": file("$buildDir\/\([^"]*\)").*/\1 \2 \3/p' "$gradle")
[[ -n "$entries" ]] || { echo "fetch-media-kit-android: no jars found in $gradle (its format changed?)"; exit 1; }
while read -r url md5 dest; do
  file="app/build/$plugin/$dest"
  if [[ -f "$file" ]] && [[ $(md5sum "$file" | cut -d' ' -f1) == "$md5" ]]; then continue; fi
  mkdir -p "$(dirname "$file")"
  # --retry-all-errors: GitHub's asset server answers odd codes (618) that curl would otherwise not retry.
  curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors -o "$file" "$url"
  [[ $(md5sum "$file" | cut -d' ' -f1) == "$md5" ]] || { echo "fetch-media-kit-android: MD5 mismatch for $url"; rm -f "$file"; exit 1; }
  echo "fetched $dest"
done <<< "$entries"
