#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="${CASTME_MODULE_CACHE:-$PWD/build/Cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" build/CastMe.iconset
swiftc -swift-version 5 -module-cache-path "$CLANG_MODULE_CACHE_PATH" -j 1 -whole-module-optimization \
  Dialogue.swift ../Shared/RecordingIntegrity.swift Stage.swift Tools/Badge.swift -o build/badge
build/badge
iconutil -c icns -o CastMe.icns build/CastMe.iconset
