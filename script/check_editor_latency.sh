#!/bin/bash
# Exercise the native document and the background preview path headlessly.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release -j 4 --product terrain-studio
products="$(swift build -c release --show-bin-path)"
work="$(mktemp -d "${TMPDIR:-/tmp}/terrain-editor.XXXXXXXX")"
trap 'rm -f -- "$work/editor-test"; rmdir -- "$work"' EXIT
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -O -j 4 \
    -I "$products" -I Runtime "$products/StudioKit.o" "$products/CompanionFormat.o" -lc++ -lz \
    App/GameLinkButton.swift App/StudioDocument.swift App/WaterSheet.swift Tests/Runtime/EditorResponsiveness.swift \
    -o "$work/editor-test"
"$work/editor-test" "$@"
