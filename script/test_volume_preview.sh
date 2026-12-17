#!/bin/bash
# The renderer uses its ordinary private upload and encoding functions.
# Build a test-only translation unit, keeping the application source intact.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ ! -L build && ! -L build/validation ]] || exit 1
df -Pk .
free="$(df -Pk . | awk 'NR==2 { print $4 }')"
if [[ "$free" -lt 41943040 ]]; then echo "Less than 40 GiB free." >&2; exit 1; fi
mkdir -p build/validation
used="$(du -sk build/validation | cut -f1)"
if (( used+1024 >= 31457280 )); then echo "Insufficient space for evidence." >&2; exit 1; fi
run="$(mktemp -d "$PWD/build/validation/caves.XXXXXXXX")"
echo "Evidence in $run"
work="$(mktemp -d "${TMPDIR:-/tmp}/terrain-volume.XXXXXXXX")"
finish() {
    local code=$?
    trap - EXIT
    printf 'Removing temporary probe, Metal library and renderer copy (%s KiB).\n' \
        "$(du -sk "$work" | cut -f1)" > "$run/cleanup.log"
    rm -f -- "$work/TestRenderer.swift" "$work/default.metallib" "$work/probe"
    rmdir -- "$work"
    printf 'Exit %s. No generated binaries or frame dumps in evidence. Before %s KiB, after %s KiB.\n' \
        "$code" "$used" "$(du -sk build/validation | cut -f1)" >> "$run/cleanup.log"
    exit "$code"
}
trap finish EXIT
{
    echo "Estimated peak below 2 GiB for a cold SwiftPM build. Evidence below 1 MiB."
    df -Pk .
    du -sk "$work" build/validation
    xcrun swiftc --version
    shasum -a 256 Package.swift App/Viewport.swift App/Scene.metal Examples/{Caves.json,ThreeCaves.json,Sample.terrainproject} \
        Tests/Runtime/VolumePreview.swift Runtime/* Sources/Kit/*.swift Sources/CompanionFormat/*.swift
} > "$run/inputs.log"
build_volume_probe() {
    swift build -c release -j 3 --product terrain-studio
    local products
    products="$(swift build -c release --show-bin-path)"
    xcrun --sdk macosx metal -o "$work/default.metallib" App/Scene.metal
    cat App/Viewport.swift Tests/Runtime/VolumePreview.swift > "$work/TestRenderer.swift"
    xcrun --sdk macosx swiftc -O -j 3 -target arm64-apple-macosx27.0 -swift-version 6 -parse-as-library \
        -I Runtime -I "$products" "$products/StudioKit.o" "$products/CompanionFormat.o" -lc++ -lz \
        -o "$work/probe" "$work/TestRenderer.swift"
}
build_volume_probe 2>&1 | tee "$run/build.log"
"$work/probe" "${1:-ThreeCaves}" 2>&1 | tee "$run/frames.log"
