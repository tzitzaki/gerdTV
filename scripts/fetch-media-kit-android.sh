#!/usr/bin/env bash
# Downloads what an Android build fetches with a single attempt before Gradle does, with retries: the NDK and
# media_kit's prebuilt libmpv jars.
# Why the NDK: CI's runners lack Flutter's version, so every build downloads it (about 700 MB), and one damaged zip
# ("Error reading Zip content") failed a release. Gradle installs nothing when it is there, as on a dev machine.
# Why the jars: media_kit_libs_android_video's build.gradle fetches them from GitHub release assets with one plain attempt per
# build (no retry), and one asset-server error (HTTP 618) failed a whole release. Gradle skips a jar that's already in
# the plugin's build folder with the right MD5, so after this script it downloads nothing.
# The URLs, MD5s and file names are read from the plugin's own build.gradle (the pinned version in pubspec.lock), so
# a media_kit update needs no change here; finding none fails loudly instead of silently falling back.
# Usage: scripts/fetch-media-kit-android.sh      (used by `just build-android` and release.yml)
# Debug: the jars land in app/build/media_kit_libs_android_video/<version>/ (Flutter's per-plugin build folder).
set -euo pipefail
cd "$(dirname "$0")/.."
(cd app && flutter pub get >/dev/null)

# The version the app builds with (app/android/app/build.gradle.kts: flutter.ndkVersion), from the Flutter SDK itself.
flutter_root=$(dirname "$(dirname "$(readlink -f "$(command -v flutter)")")")
ndk=$(sed -n 's/.*val ndkVersion.*"\([0-9.]*\)".*/\1/p' "$flutter_root/packages/flutter_tools/gradle/src/main/kotlin/FlutterExtension.kt")
[[ -n "$ndk" ]] || { echo "fetch-media-kit-android: no ndkVersion in the Flutter SDK (its format changed?)"; exit 1; }
# source.properties is there once an NDK is unpacked completely.
for attempt in 1 2 3 4 5; do
  [[ -f "$ANDROID_HOME/ndk/$ndk/source.properties" ]] && break
  ((attempt == 1)) || sleep 10
  # Not `yes |`: its broken pipe would fail the line under pipefail. The licences are accepted on the runners.
  "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" "ndk;$ndk" </dev/null >/dev/null ||
    echo "fetch-media-kit-android: NDK $ndk, attempt $attempt failed"
done
[[ -f "$ANDROID_HOME/ndk/$ndk/source.properties" ]] || { echo "fetch-media-kit-android: no NDK $ndk"; exit 1; }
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
