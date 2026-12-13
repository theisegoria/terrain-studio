#!/bin/bash
# The renderer uses its ordinary private upload and encoding functions.
# Build a test-only translation unit, keeping the application source intact.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ ! -L build && ! -L build/validation && ! -L build/volume-preview ]] || exit 1
df -Pk .
free="$(df -Pk . | awk 'NR==2 { print $4 }')"
if [[ "$free" -lt 41943040 ]]; then echo "Less than 40 GiB free." >&2; exit 1; fi
cache="$PWD/build/volume-preview"
mkdir -p "$cache" build/validation
used="$(du -sk build/validation | cut -f1)"
if (( used+1024 >= 31457280 )); then echo "Insufficient space for evidence." >&2; exit 1; fi
run="$(mktemp -d "$PWD/build/validation/caves.XXXXXXXX")"
echo "Evidence in $run"
finish() {
    local code=$?
    trap - EXIT
    printf 'Exit %s. No generated binaries or frame dumps in evidence. Before %s KiB, after %s KiB.\n' \
        "$code" "$used" "$(du -sk build/validation | cut -f1)" > "$run/cleanup.log"
    exit "$code"
}
trap finish EXIT
{
    echo "Estimated peak below 300 MiB in the reusable build folder. Evidence below 1 MiB."
    df -Pk .
    du -sk "$cache" build/validation
    xcrun swiftc --version
    shasum -a 256 App/Viewport.swift App/Scene.metal Examples/{Caves.json,ThreeCaves.json,Sample.terrainproject} \
        Tests/Runtime/VolumePreview.swift Runtime/* Sources/Kit/*.swift
} > "$run/inputs.log"
build() {
    xcrun --sdk macosx metal -o "$cache/default.metallib" App/Scene.metal
    xcrun --sdk macosx swiftc -O -whole-module-optimization -swift-version 6 -parse-as-library \
        -I Runtime -emit-library -static -module-name StudioKit -emit-module \
        -emit-module-path "$cache/StudioKit.swiftmodule" Sources/Kit/*.swift -o "$cache/libStudioKit.a"
    cat App/Viewport.swift Tests/Runtime/VolumePreview.swift > "$cache/TestRenderer.swift"
    xcrun --sdk macosx swiftc -O -swift-version 6 -parse-as-library -I Runtime -I "$cache" \
        -L "$cache" -lStudioKit -o "$cache/probe" "$cache/TestRenderer.swift"
}
build 2>&1 | tee "$run/build.log"
"$cache/probe" "${1:-ThreeCaves}" 2>&1 | tee "$run/frames.log"
