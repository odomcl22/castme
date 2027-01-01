#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CASTME_MODULE_CACHE:-$PWD/build/Cache}"
app="$PWD/build/CastMe.app"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$app/Contents/MacOS"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  -j 1 -whole-module-optimization Dialogue.swift ../Shared/RecordingIntegrity.swift Stage.swift ../Shared/PrivateWorkspace.swift ../Shared/ExportDestination.swift Movie.swift Project.swift Editor.swift -o "$app/Contents/MacOS/CastMe"
plutil -lint Info.plist
cp Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
cp CastMe.icns "$app/Contents/Resources/"
echo "$app"
