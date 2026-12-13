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
xcrun clang++ -std=c++20 -Wall -Wextra -Werror -O2 Tests/Runtime/scatter.cpp -o "$out/check"
"$out/check" "$out/direct.terrain"
