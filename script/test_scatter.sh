#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
out="$(mktemp -d "$PWD/build/scatter.XXXXXXXX")"
if [[ -n "${1:-}" ]]; then
    cli="$1"
else
    swift build -j 3
    cli="$(swift build --show-bin-path)/terrain-studio"
fi
"$cli" scatter Examples/Sample.terrainproject --rules Examples/Forest.json --out "$out/cover.terrainproject"
"$cli" export "$out/cover.terrainproject" --out "$out/replayed.terrain"
"$cli" scatter Examples/Sample.terrainproject --rules Examples/Forest.json --out "$out/direct.terrain"
diff -rq "$out/direct.terrain" "$out/replayed.terrain"
"$cli" scatter-check "$out/replayed.terrain"
"$cli" scatter-refresh "$out/cover.terrainproject" Examples/Glade.terrainproject --runs 3 > "$out/refresh.json"
test "$(plutil -extract regenerated.0 raw "$out/refresh.json")" = 0
test "$(plutil -extract instances raw "$out/refresh.json")" = 1227
test "$(plutil -extract equalBytesPerRun raw "$out/refresh.json")" -gt 0
echo "Protected glade matched a full solve in all three placement runs."
xcrun clang++ -std=c++20 -Wall -Wextra -Werror -O2 Tests/Runtime/scatter.cpp -o "$out/check"
"$out/check" "$out/direct.terrain"
