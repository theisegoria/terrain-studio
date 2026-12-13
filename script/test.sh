#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swift test -j 3
swift build -j 3
cli="$(swift build --show-bin-path)/terrain-studio"
example="$PWD/Examples/Sample.terrainproject"
work="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
"$cli" demo --out "$work/Sample.terrainproject"
cmp "$example" "$work/Sample.terrainproject"
"$cli" inspect "$example"
"$cli" preview "$example"
"$cli" export "$example" --out "$work/Baked.terrain"
test -s "$work/Baked.terrain" || test -d "$work/Baked.terrain"
./script/build_and_run.sh --build
app="$PWD/build/Build/Products/Debug/Terrain Studio.app"
open -n -g -a "$app" --env "STUDIO_SMOKE_RESULT=$work/render.txt" "$work/Sample.terrainproject"
for ((i=0;i<180;i++)); do
    if test -s "$work/render.txt" && test -s "$work/render.txt.pid"; then
        pid="$(cat "$work/render.txt.pid")"
        if ! kill -0 "$pid" 2>/dev/null; then
            cat "$work/render.txt"
            grep -q 'Sample: Metal frame completed' "$work/render.txt"
            echo 'Verified test application exit.'
            exit 0
        fi
    fi
    sleep 0.5
done
echo 'Sample rendering or application shutdown timed out.' >&2
exit 1
