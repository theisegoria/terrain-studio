#!/bin/bash
# Headless renderer, native mouse and keyboard, document and undo checks. Optional PNG
# output goes in a new directory specified by TERRAIN_BRUSH_RESULTS.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
swift build -c release -j 3 --product terrain-studio
products="$(swift build -c release --show-bin-path)"
work="$(mktemp -d "${TMPDIR:-/tmp}/terrain-brush.XXXXXXXX")"
finish() {
    local result=$?
    trap - EXIT
    echo "Removing temporary renderer and Metal library ($(du -sk "$work" | cut -f1) KiB)"
    rm -f -- "$work/Check.swift" "$work/default.metallib" "$work/probe"
    rmdir -- "$work"
    exit "$result"
}
trap finish EXIT
if [[ -n "${TERRAIN_BRUSH_RESULTS:-}" ]]; then mkdir "$TERRAIN_BRUSH_RESULTS"; fi
xcrun --sdk macosx metal -o "$work/default.metallib" App/Scene.metal
cat App/Viewport.swift Tests/Runtime/SurfaceBrush.swift > "$work/Check.swift"
xcrun --sdk macosx swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -O -j 3 \
    -I "$products" -I Runtime -L "$products" -lStudioKit -lCompanionFormat -lc++ -lz \
    App/GameLinkButton.swift App/StudioDocument.swift App/SurfacePad.swift "$work/Check.swift" -o "$work/probe"
"$work/probe"
