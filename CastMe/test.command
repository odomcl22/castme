#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CASTME_MODULE_CACHE:-$PWD/build/Cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" build
scratch=$(mktemp -d "$PWD/build/checks.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
swiftc -swift-version 5 -module-cache-path "$CLANG_MODULE_CACHE_PATH" -j 1 -whole-module-optimization \
    -D CASTME_TEST Dialogue.swift ../Shared/RecordingIntegrity.swift Stage.swift ../Shared/PrivateWorkspace.swift ../Shared/ExportDestination.swift ../Tests/MovieRecovery.swift Movie.swift Project.swift Editor.swift Tests/ProjectTests.swift Tests/Margins.swift Tests/Maximum.swift Tests/ExportTests.swift Tests/PrivateJobs.swift Tests/Episodes.swift Tests/LineTests.swift Tests/RecorderTests.swift Tests/EditHistory.swift Tests/CrashRecovery.swift Tests/SceneTest.swift -o "$scratch/test"
TMPDIR="$scratch" "$scratch/test" "$scratch"
