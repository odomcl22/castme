#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CASTME_MODULE_CACHE:-$PWD/build/Cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" build
scratch=$(mktemp -d "$PWD/build/quit.XXXXXXXX")
trap 'rm -rf "${scratch:?}"' EXIT
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" -j 1 -whole-module-optimization \
    -D CASTME_TEST Dialogue.swift ../Shared/RecordingIntegrity.swift Stage.swift ../Shared/PrivateWorkspace.swift ../Shared/ExportDestination.swift Movie.swift Project.swift Editor.swift Tests/HostTest.swift -o "$scratch/test"
# Each mode quits its own process. They share no files or state.
jobs=()
for mode in clean edited story rendering closing; do
    mkdir "$scratch/$mode"
    (CASTME_HOST=$mode TMPDIR="$scratch/$mode" perl -e 'alarm 40; exec {$ARGV[0]} @ARGV' "$scratch/test" >"$scratch/$mode.log" 2>&1) &
    jobs+=($!)
done
# A killed app and its next two launches share one recovery folder.
mkdir "$scratch/recovery"
(for mode in crashed later restored; do
    CASTME_HOST=$mode TMPDIR="$scratch/recovery" perl -e 'alarm 40; exec {$ARGV[0]} @ARGV' "$scratch/test" >"$scratch/$mode.log" 2>&1 || code=$?
    if [[ $mode == crashed && ${code:-0} -ne 137 ]] || [[ $mode != crashed && ${code:-0} -ne 0 ]]; then echo "exit ${code:-0}" >>"$scratch/$mode.log"; exit 1; fi
    code=0
done) 2>/dev/null &
jobs+=($!)
failed=0
for job in "${jobs[@]}"; do wait "$job" || failed=1; done
for mode in clean edited story rendering closing crashed later restored; do
    grep '^PASS\|^FAIL' "$scratch/$mode.log" || true
    grep -q '^PASS' "$scratch/$mode.log" || { echo "FAIL $mode"; tail -5 "$scratch/$mode.log"; failed=1; }
done
exit $failed
