#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CASTME_MODULE_CACHE:-$PWD/build/Cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" build
scratch=$(mktemp -d "$PWD/build/window.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" -j 1 -whole-module-optimization \
    -D CASTME_TEST Dialogue.swift ../Shared/RecordingIntegrity.swift Stage.swift ../Shared/PrivateWorkspace.swift ../Shared/ExportDestination.swift Movie.swift Project.swift Editor.swift Tests/WindowTests.swift -o "$scratch/test"
runs="${CASTME_WINDOW_RUNS:-1}"
if [[ ! "$runs" =~ ^[1-5]$ ]]; then echo 'Choose 1 to 5 window runs.' >&2; exit 2; fi
for ((iteration=1; iteration<=runs; iteration++)); do
    TMPDIR="$scratch" "$scratch/test"
done
