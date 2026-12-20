# gerdTV task runner. `just` lists the recipes. Gates and their order: CLAUDE.md ("Dev loop") and docs/SETUP.md.
# Heavy jobs (Android/Gradle builds, integration tests, benchmarks) take ~/.gerdTV-heavy.lock so only one runs at a time on a
# shared dev machine; CI runners have the lock to themselves. `-o`: only flock holds it, not the command's children
# (xvfb-run, the app, gdb, Gradle), so a killed or crashed run can't leave an orphan blocking every session for hours.
# Debug a lock that never frees: `fuser ~/.gerdTV-heavy.lock` names the holder.

set shell := ["bash", "-euo", "pipefail", "-c"]

heavy := "flock -o " + env_var('HOME') + "/.gerdTV-heavy.lock"

default:
    @just --list

# Print every toolchain version and flag what's missing (docs/SETUP.md).
doctor:
    #!/usr/bin/env bash
    set -uo pipefail
    missing=0
    check() { # name, command printing a version
      local out; if out="$(eval "$2" 2>/dev/null | head -1)" && [[ -n "$out" ]]; then printf '  ok   %-12s %s\n' "$1" "$out"
      else printf '  MISSING %-9s (%s)\n' "$1" "$2"; missing=1; fi
    }
    check rustc "rustc --version"
    check cargo "cargo --version"
    check flutter "flutter --version --suppress-analytics | head -1"
    check dart "dart --version 2>&1"
    check frb-codegen "flutter_rust_bridge_codegen --version"
    check cargo-ndk "cargo ndk --version"
    check java "java -version 2>&1"
    check android-sdk "ls -d \"${ANDROID_HOME:-$HOME/Android/Sdk}\"/platforms/* | xargs -n1 basename | tr '\n' ' '"
    check android-ndk "ls \"${ANDROID_HOME:-$HOME/Android/Sdk}\"/ndk | tr '\n' ' '"
    check libmpv "pkg-config --modversion mpv"
    check xvfb-run "command -v xvfb-run"
    check just "just --version"
    check gh "gh --version"
    check jq "jq --version"
    [[ "$(flutter --version --machine 2>/dev/null | jq -r .frameworkVersion)" == "$(cat app/FLUTTER_VERSION)" ]] \
      || { echo "  WARN  flutter is not the pinned $(cat app/FLUTTER_VERSION) (app/FLUTTER_VERSION)"; }
    exit $missing

# Regenerate the flutter_rust_bridge bindings after changing crates/gerdtv-api (output: app/lib/src/rust).
codegen:
    cd app && flutter_rust_bridge_codegen generate
    cargo fmt --all   # the generated Rust isn't rustfmt-clean, and `just ready` checks formatting

# Format Rust and Dart in place.
fmt:
    cargo fmt --all
    cd app && dart format lib test integration_test

# Rust + Flutter unit and widget tests.
test: test-rust test-flutter

# Both with their temporary files in memory (scripts/in-ram.sh).
test-rust:
    scripts/in-ram.sh cargo test --workspace --quiet

test-flutter: l10n
    cd app && ../scripts/in-ram.sh flutter test

# Render the logo mockups (app/lib/screens/app_logo.dart) into the launcher icon files and app/build/logos/preview.png.
logos:
    cd app && flutter test tool/render_logos_test.dart

# Generate the localisation code (app/lib/l10n/gen, not committed). `flutter test` and `analyze` don't do it on a
# fresh clone; builds do.
l10n:
    cd app && flutter gen-l10n

# The repository rule tests (doc paths, HANDOVER/DEVICE_CHECKS limits, workflow rules, ARB files, names).
test-docs:
    cargo test -p gerdtv-testkit --test repo_rules --quiet

# The libmpv harness: real libmpv driven by the watchdog against the fault server, one fault per test, serially.
test-harness:
    cargo test -q -p gerdtv-testkit --test libmpv_watchdog -- --ignored --nocapture --test-threads 1 --skip soak

# gerdTV's own libmpv into build/libmpv (scripts/build-libmpv.sh inside an Ubuntu 24.04 container, needs docker):
# about 15 min; the downloaded sources stay in build/libmpv/work. The Linux build bundles it when it is there
# (app/linux/CMakeLists.txt).
libmpv:
    {{heavy}} scripts/build-libmpv-container.sh build/libmpv

# The harness on the own build: the test binary links libmpv.so.2, and links of that name in front of the system's
# point it at libgerdmpv.so (the same mechanism the app uses, app/linux/runner/main.cc).
test-harness-gerdmpv: _gerdmpv-links
    LD_LIBRARY_PATH="$PWD/build/libmpv/as-system" just test-harness

# The integration tests with the own build loaded by the whole app (the video plugin links libmpv.so.2 itself);
# first proof that the plugin really resolves it, so a silent fallback to the system's libmpv can't pass.
test-integration-gerdmpv: _gerdmpv-links
    cd app && flutter build linux --debug >/dev/null
    resolved="$(LD_LIBRARY_PATH="$PWD/build/libmpv/as-system" ldd app/build/linux/x64/debug/bundle/lib/libmedia_kit_video_plugin.so | grep libmpv)"; \
      grep -q "libmpv.so.2 => $PWD/build/libmpv/as-system/" <<<"$resolved" || { echo "the video plugin doesn't resolve libgerdmpv: $resolved"; exit 1; }
    LD_LIBRARY_PATH="$PWD/build/libmpv/as-system" just test-integration

# The links need the library itself (just libmpv; CI restores it from its cache before `just ci-linux`): without it
# they point nowhere and everything silently loads the system's libmpv.
_gerdmpv-links:
    @test -f build/libmpv/libgerdmpv.so || { echo "build/libmpv/libgerdmpv.so is missing: run just libmpv (CI: its libmpv cache step)"; exit 1; }
    mkdir -p build/libmpv/as-system
    ln -sfn ../libgerdmpv.so build/libmpv/as-system/libmpv.so.2
    ln -sfn ../libgerdmpv.so build/libmpv/as-system/libmpv.so

# The soak: GERDTV_SOAK_MINUTES (default 30) of playback with random faults; every fault must recover (nightly).
soak:
    cargo test -q -p gerdtv-testkit --release --test libmpv_watchdog soak -- --ignored --nocapture

# The suites the changes since <base> can affect (the pre-push hook runs this).
test-affected base="origin/main":
    scripts/test-affected.sh {{base}}

# The core's performance budgets, A/B: origin/main's core and this tree's are measured back to back under the heavy
# lock, and more than 20 % slower than main fails (owner decision: a stored baseline drifted with the machine's load,
# e.g. +110 % on unchanged code); a bench that reads as regressed is measured once more against a main-vs-main
# control, and fails only when it is again more than 20 % slower and more than 20 points beyond that control. Main's side runs in a temporary detached worktree with its own criterion folder.
# With the core and Cargo.lock unchanged against main there is nothing to compare: the benchmarks run once (they
# still have to work; the nightly on main takes this path).
# Lenient: a benchmark that main doesn't have yet is measured, not compared.
bench:
    #!/usr/bin/env bash
    set -euo pipefail
    git fetch -q origin main || true
    # A shallow CI checkout may have no origin/main: then HEAD stands in (nothing to compare).
    base="$(git rev-parse -q --verify origin/main || git rev-parse HEAD)"
    if git diff --quiet "$base" -- crates/gerdtv-core Cargo.lock; then
      echo "bench: core unchanged against main; measuring without a comparison"
      out="$(CRITERION_HOME="$(mktemp -d)" {{heavy}} cargo bench -q -p gerdtv-core --bench budgets 2>&1)" ||
          { echo "$out"; exit 1; }
      grep -E 'time:' <<<"$out" || true
      exit 0
    fi
    main="$(mktemp -d)"
    export CRITERION_HOME="$main/criterion"
    # Main's side builds into its own lasting target folder (dependencies stay built between runs). Never share
    # this tree's: cargo names a workspace crate's output the same whatever folder its source is in, so one side
    # would silently reuse the other's binary (seen: a deliberate 3 ms slowdown measured as 18 % faster).
    main_target="$HOME/.cache/gerdtv-bench-main-target"
    trap 'rm -rf "$main"; git worktree prune' EXIT
    git worktree add -q --detach "$main/tree" "$base"
    out="$({{heavy}} bash -c "cd '$main/tree' && CARGO_TARGET_DIR='$main_target' cargo bench -q -p gerdtv-core --bench budgets -- --save-baseline main >/dev/null \
      && cd '$PWD' && cargo bench -q -p gerdtv-core --bench budgets -- --baseline-lenient main --noise-threshold 0.20" 2>&1)" ||
        { echo "$out"; exit 1; }
    grep -E 'time:|change:|regressed|improved' <<<"$out" || true
    # Each bench's name (before "time:" on its line, or alone on the line above for a long one; names may hold
    # spaces, e.g. search/search_sport mu) and its change's middle estimate in % ("−" is criterion's minus sign),
    # tab-separated; `regressed` lists the names criterion flagged.
    names='{ line = $0; sub(/^ +/, "", line); sub(/ +$/, "", line) }
      /time:/ { name = substr($0, 1, index($0, "time:") - 1); sub(/^ +/, "", name); sub(/ +$/, "", name)
                if (name == "") name = prev }'
    changes() { sed 's/−/-/g' | awk "$names"'
      /change:/ { split(substr($0, index($0, "[") + 1), c, " "); gsub(/[+%]/, "", c[2]); print name "\t" c[2] }
      /^[^ ]/ { prev = line }'; }
    regressed="$(awk "$names"' /Performance has regressed/ { print name } /^[^ ]/ { prev = line }' <<<"$out")"
    [ -z "$regressed" ] && exit 0
    # Under other sessions' load unchanged code read as regressed (+48 %, +134 %). The flagged benches are measured
    # once more, back to back: main, this tree against it, then main against itself, the control that shows how far
    # the machine's noise moves an unchanged core right now. It fails only when the second run is again more than
    # 20 % slower and more than 20 points beyond the control.
    echo "bench: regressed: $(paste -sd',' <<<"$regressed"); measuring them again with a main-vs-main control"
    # criterion's filter is a regex: the names' own characters (| in "de | reise") are escaped.
    filter="$(sed 's/[][\\.|$^*+?(){}]/\\&/g' <<<"$regressed" | paste -sd'|')"
    export BENCH_FILTER="^($filter)\$" BENCH_MAIN="$main/tree" BENCH_HERE="$PWD" BENCH_TARGET="$main_target"
    again="$({{heavy}} bash -c 'set -e; run() { cargo bench -q -p gerdtv-core --bench budgets -- "$BENCH_FILTER" "$@"; }
      (cd "$BENCH_MAIN" && CARGO_TARGET_DIR="$BENCH_TARGET" run --save-baseline main >/dev/null)
      (cd "$BENCH_HERE" && run --baseline-lenient main --noise-threshold 0.20)
      echo "=== control"
      (cd "$BENCH_MAIN" && CARGO_TARGET_DIR="$BENCH_TARGET" run --baseline main)' 2>&1)" ||
        { echo "$again"; exit 1; }
    declare -A control
    while IFS=$'\t' read -r name c; do control[$name]=$c; done < <(sed -n '/^=== control/,$p' <<<"$again" | changes)
    fail=0 seen=0
    while IFS=$'\t' read -r name b; do
      seen=$((seen + 1))
      c="${control[$name]:-0}"
      echo "bench: $name again: $b % against main; main against itself: $c %"
      if awk -v b="$b" -v c="$c" 'BEGIN { exit !(b > 20 && b - c > 20) }'; then fail=1; fi
    done < <(sed '/^=== control/,$d' <<<"$again" | changes)
    # Nothing measured again (a name this parsing missed): the first run's verdict stands.
    [ "$seen" -gt 0 ] || { echo "$again"; exit 1; }
    exit $fail

# The full-scale guide import budget (2,000 channels × 7 days in < 60 s); slow, also in the nightly.
test-epg-budget:
    cargo test -q -p gerdtv-core --release --test epg_budget -- --ignored --nocapture

# Opt-in checks against the real account in the GERDTV_* environment (counts and timings only; docs/SETUP.md).
test-live:
    cargo test -q -p gerdtv-core --release --test live -- --ignored --nocapture --test-threads 1
    cargo test -q -p gerdtv-host --release --test live -- --ignored --nocapture --test-threads 1

# The web player in headless Chrome against the mock panel (gerdtv-host's tests/web_smoke.rs; needs Chrome and Node).
# Screenshots: ~/gerdTV-screens/<branch>/web-*.png.
test-web:
    cargo test -q -p gerdtv-host --test web_smoke -- --ignored

# Integration tests on the Linux desktop build under Xvfb, with the testkit's fault server running alongside.
# Expanded reporter: every test's output (the JOURNEY steps) prints as it happens, so a hang shows where it stopped.
# A hang that blocks the app (no Dart timeout can fire) is ended after 10 min without output, with the app's native
# stacks in the log (scripts/with-hang-watch.sh).
test-integration:
    {{heavy}} scripts/with-fault-server.sh scripts/with-hang-watch.sh 600 bash -c 'cd app && xvfb-run -a flutter test integration_test -d linux --reporter expanded --dart-define=GERDTV_FAULT_SERVER="$GERDTV_FAULT_SERVER" --dart-define=GERDTV_MOCK_XC="$GERDTV_MOCK_XC" --dart-define=GERDTV_SCREENS_DIR="$HOME/gerdTV-screens/$(git branch --show-current)"'

# Fails on a private detail in the changes since <base> or in the given files (e.g. a PR body draft).
denylist base="origin/main" *files="":
    scripts/check-denylist.sh {{base}} {{files}}

# Everything that has to be green before a PR is marked ready. Prints the lines for the PR body.
# Usage: just ready [<pr-body-draft.md>]
ready body="":
    #!/usr/bin/env bash
    set -euo pipefail
    lines=()
    step() { # label, command
      local t0=$SECONDS; echo "== $1"; eval "$2"; lines+=("- $1: green ($((SECONDS - t0)) s)")
    }
    step "denylist" "scripts/check-denylist.sh origin/main {{body}}"
    step "cargo fmt --check" "cargo fmt --all --check"
    step "clippy -D warnings" "cargo clippy --workspace --all-targets --quiet -- -D warnings"
    step "flutter analyze" "just l10n && (cd app && flutter analyze)"
    step "just test" "just test"
    step "libmpv harness" "just test-harness"
    step "licences" "just licences"
    step "bench (budgets, ≤ 20 % regression)" "just bench"
    step "integration tests (Linux, Xvfb)" "just test-integration"
    step "Linux release build" "just build-linux"
    echo; echo "PR body lines:"; printf '%s\n' "${lines[@]}"

# What the `linux` CI job runs (.github/workflows/ci.yml): the areas scripts/ci-scope.sh picked (true|false each);
# all of them by default (the nightly). The Linux release build is left to release.yml: the integration tests' debug
# build already compiles the same code.
ci-linux rust="true" flutter="true" linux="true" rules="true":
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ {{rust}} == true ]]; then
      cargo fmt --all --check
      cargo clippy --workspace --all-targets --quiet -- -D warnings
      just test-rust   # the repo rules included
      just test-harness
      just test-harness-gerdmpv
    elif [[ {{rules}} == true ]]; then
      just test-docs
    fi
    if [[ {{flutter}} == true ]]; then
      just test-flutter
      (cd app && flutter analyze)
    fi
    if [[ {{rust}} == true || {{flutter}} == true ]]; then just licences; fi
    # Integration tests only on gerdTV's own libmpv (owner decision): the system libmpv's Lua scripts sometimes
    # deadlock media_kit's start in CI (main thread in mpv_hook_add / mpv_get_property while the script threads
    # start), and media_kit sets no load-scripts=no before mpv_initialize. The own build has no Lua.
    if [[ {{linux}} == true ]]; then just test-integration-gerdmpv; fi

build-linux:
    cd app && {{heavy}} flutter build linux --release

# Debug APK only; release APKs come from release.yml. Gradle gets 2 GB and no daemon on a shared machine. With
# gerdTV's own libmpv built (`just libmpv-android`) it goes into the APK and Settings → Player engine offers it.
build-android:
    #!/usr/bin/env bash
    set -euo pipefail
    define="$(scripts/bundle-libmpv-android.sh arm64-v8a)"
    scripts/fetch-media-kit-android.sh # the NDK and media_kit's libmpv jars with retries, so Gradle's one-shot downloads are skipped
    cd app && GRADLE_OPTS="-Dorg.gradle.daemon=false -Dorg.gradle.jvmargs=-Xmx2g" {{heavy}} flutter build apk --debug --target-platform android-arm64 $define

# gerdTV's own libmpv for Android (arm64-v8a, x86_64) into build/libmpv-android (needs docker and the NDK).
libmpv-android:
    {{heavy}} scripts/build-libmpv-android-container.sh build/libmpv-android

# Download a release and check every asset's SHA-256 and the signed manifest (docs/RELEASING.md).
verify-release tag:
    scripts/verify-release.sh {{tag}}

# Check that every bundled dependency's licence is GPL-3.0 compatible (scripts/licences.sh).
licences:
    scripts/licences.sh

# [MAC] sessions only: build and run the integration tests on a Mac.
mac-check:
    cd app && flutter build macos --debug
    # On failure: gerdTV's crash report and system log (scripts/mac-failure-logs.sh), then the failure itself.
    scripts/with-fault-server.sh bash -c 'cd app && flutter test integration_test -d macos --reporter expanded --dart-define=GERDTV_SOFTWARE_VIDEO=true --dart-define=GERDTV_FAULT_SERVER="$GERDTV_FAULT_SERVER" --dart-define=GERDTV_MOCK_XC="$GERDTV_MOCK_XC"' \
      || { scripts/mac-failure-logs.sh; exit 1; }
