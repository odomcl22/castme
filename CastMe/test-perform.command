#!/bin/bash
# Performance checks. They need no model. CASTME_LIVE=1 also performs one
# invented scene with the real voice engine and makes its movie.
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CASTME_MODULE_CACHE:-$PWD/build/Cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" build
scratch=$(mktemp -d "$PWD/build/perform.XXXXXXXX")
trap 'rm -rf "${scratch:?}"' EXIT
app="$scratch/CastMe.app/Contents"
mkdir -p "$app/MacOS"
cp Info.plist "$app/Info.plist"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" -j 1 -whole-module-optimization \
    -D CASTME_TEST Dialogue.swift ../Shared/RecordingIntegrity.swift Stage.swift ../Shared/PrivateWorkspace.swift ../Shared/ExportDestination.swift Movie.swift Project.swift Editor.swift Tests/PerformTests.swift -o "$app/MacOS/CastMe"
parts=(rules engine session desk)
if [[ "${CASTME_LIVE:-}" == 1 ]]; then parts+=(live); fi
jobs=()
for part in "${parts[@]}"; do
    mkdir "$scratch/$part"
    (TMPDIR="$scratch/$part" perl -e 'alarm 280; exec {$ARGV[0]} @ARGV' "$app/MacOS/CastMe" "$part" "$scratch/$part" >"$scratch/$part.log" 2>&1) &
    jobs+=($!)
done
failed=0
for job in "${jobs[@]}"; do wait "$job" || failed=1; done
for part in "${parts[@]}"; do cat "$scratch/$part.log"; grep -q '^PASS\|^SKIP' "$scratch/$part.log" || { echo "FAIL $part"; failed=1; }; done
exit $failed
