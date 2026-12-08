#!/usr/bin/env bash
# The dependency caches' key (linux, macos, android in .github/workflows/ci.yml; release.yml, nightly.yml): a hash of
# what decides the downloaded and built dependencies (Flutter's version, Cargo.lock, pubspec.lock, the Rust toolchain).
# gerdTV's own crates' version lines are left out of Cargo.lock: every wrap-up bumps them, which made a new 2-5 GB key
# set per release (saved in the pull request's scope and again on main), filled the repo's 10 GB and got GitHub to
# evict the small libmpv caches that take 6-26 min to rebuild. A workspace crate is a [[package]] without a source line.
# Run from the repo root. Prints the hash, and deps=<hash> into $GITHUB_OUTPUT when set.
# Debug: a key that changes when nothing but the version moved means the filter missed a line; compare the inputs
# with `scripts/ci-deps-key.sh` on two commits.
set -euo pipefail

# Cargo.lock without the version line of packages that have no source (the workspace's own).
own_versions_out() {
  awk '
    /^\[\[package\]\]$/ { flush(); block = $0 "\n"; next }
    block != "" { block = block $0 "\n"; next }
    { print }
    END { flush() }
    function flush() {
      if (block == "") return
      if (block !~ /\nsource = /) gsub(/\nversion = "[^"]*"\n/, "\n", block)
      printf "%s", block
      block = ""
    }
  ' Cargo.lock
}

key=$({ cat app/FLUTTER_VERSION; own_versions_out; cat app/pubspec.lock rust-toolchain.toml; } | git hash-object --stdin)
echo "$key"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "deps=$key" >> "$GITHUB_OUTPUT"; fi
