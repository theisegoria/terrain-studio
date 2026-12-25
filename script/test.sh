#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
# release.sh packages only a commit that passed here without local changes.
rm -f build/tests-passed
tested=""
if test -e .git && test -z "$(git status --porcelain)"; then tested="$(git rev-parse HEAD)"; fi
swift test -j 3
swift build -j 3
cli="$(swift build --show-bin-path)/terrain-studio"
version="$(awk -F '"' '/public static let version = /{print $2}' Sources/Kit/Studio.swift)"
test "$("$cli" --version)" = "terrain-studio $version"
example="$PWD/Examples/Sample.terrainproject"
work="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
"$cli" demo --out "$work/Sample.terrainproject"
cmp "$example" "$work/Sample.terrainproject"
"$cli" inspect "$example"
./script/test_history.sh "$cli"
bash ./script/test_project_outputs.sh "$cli"
./script/test_output_safety.sh "$cli"
"$cli" preview "$example"
"$cli" export "$example" --out "$work/Baked.terrain"
test -s "$work/Baked.terrain" || test -d "$work/Baked.terrain"
./script/build_and_run.sh --build
./script/check_strings.sh
app="$PWD/build/Build/Products/Debug/Terrain Studio.app"
# Compare the independent SwiftPM and Xcode products before launching the app.
"$cli" inspect "$example" > "$work/swiftpm.json"
"$app/Contents/MacOS/terrain-studio" inspect "$example" > "$work/xcode.json"
cmp "$work/swiftpm.json" "$work/xcode.json"
open -n -g -a "$app" --env "STUDIO_SMOKE_RESULT=$work/render.txt" "$work/Sample.terrainproject"
for ((i=0;i<180;i++)); do
    if test -s "$work/render.txt" && test -s "$work/render.txt.pid"; then
        pid="$(cat "$work/render.txt.pid")"
        if ! kill -0 "$pid" 2>/dev/null; then
            cat "$work/render.txt"
            grep -q 'Sample: Metal frame completed' "$work/render.txt"
            echo 'Verified test application exit.'
            if test -n "$tested" && test -z "$(git status --porcelain)" && test "$(git rev-parse HEAD)" = "$tested"; then
                echo "$tested" > build/tests-passed
            fi
            exit 0
        fi
    fi
    sleep 0.5
done
echo 'Sample rendering or application shutdown timed out.' >&2
exit 1
