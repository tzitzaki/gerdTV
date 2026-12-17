#!/usr/bin/env python3
# The full licence texts of every Rust crate bundled in the gerdTV core, for the in-app Licences screen
# (app/lib/licences.dart). Called by scripts/licences.sh, which writes the output to app/assets/licences/rust-texts.txt
# (--write) or fails while that file is stale.
#
# Input on stdin: `cargo metadata --format-version 1`; argv: the crate list file (app/assets/licences/rust.txt, one
# "name version licence" line per shipped crate). The texts are the crates' own files (LICENSE*, LICENCE*, COPYING*,
# UNLICENSE, NOTICE*) from Cargo's registry, so each keeps its authors' copyright lines. Identical texts are stored
# once (194 crates, ~140 texts, ~350 KB).
#
# Output format (parsed by app/lib/licences.dart), crate lines first, then the texts:
#   @@ crate <name> <version> <repository or -> <text ids, space separated, none when the crate ships no file>
#   @@ text <id> <file name>
#   <the text's lines>
# Debugging: a crate without ids ships no licence file (the screen then shows its SPDX id and repository).
import hashlib
import json
import os
import sys

PREFIXES = ("LICENSE", "LICENCE", "COPYING", "UNLICENSE", "NOTICE")

meta = json.load(sys.stdin)
wanted = []
with open(sys.argv[1]) as f:
    for line in f:
        parts = line.split()
        if parts:
            wanted.append((parts[0], parts[1]))
packages = {(p["name"], p["version"]): p for p in meta["packages"]}

texts = {}  # sha1 of the stripped text -> (id, file name, text)
crates = []
for name, version in wanted:
    p = packages[(name, version)]
    folder = os.path.dirname(p["manifest_path"])
    ids = []
    for file in sorted(os.listdir(folder)):
        path = os.path.join(folder, file)
        if not file.upper().startswith(PREFIXES) or not os.path.isfile(path):
            continue
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read().replace("\r\n", "\n").strip("\n")
        # A line starting with "@@ " would end the text early; none of the bundled crates has one.
        assert not any(l.startswith("@@ ") for l in text.split("\n")), path
        key = hashlib.sha1(text.encode()).hexdigest()
        if key not in texts:
            texts[key] = (len(texts) + 1, file, text)
        if str(texts[key][0]) not in ids:  # a symlinked or copied file: the text once
            ids.append(str(texts[key][0]))
    repo = (p.get("repository") or "-").split()[0]
    crates.append(f"@@ crate {name} {version} {repo} {' '.join(ids)}".rstrip())

out = crates + [
    f"@@ text {i} {file}\n{text}" for i, file, text in sorted(texts.values())
]
sys.stdout.write("\n".join(out) + "\n")
