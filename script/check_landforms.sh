#!/bin/bash
# With optional additional CLIs, compare every bundle file with the first.
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# == 0 )); then set -- .build/release/terrain-studio; fi
work="$(mktemp -d "${TMPDIR:-/tmp}/landforms.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
index=0
for cli in "$@"; do
    dir="$work/$index"
    mkdir "$dir"
    for project in Examples/Sample.terrainproject Examples/Landforms/*.terrainproject; do
        name="$(basename "$project" .terrainproject)"
        "$cli" export "$project" --out "$dir/$name.terrain" >/dev/null
        "$cli" inspect "$project" > "$dir/$name.json"
        "$cli" gameplay "$project" --out "$dir/$name-maps" >/dev/null
    done
    options=(--landform canyon --seed 41 --size 129 --warp 0.45 --scale 0.8 --relief-m 124 --erosion 10)
    "$cli" generate "${options[@]}" --out "$dir/Custom.terrainproject" >/dev/null
    "$cli" export "$dir/Custom.terrainproject" --out "$dir/Replay.terrain" >/dev/null
    "$cli" build "${options[@]}" --out "$dir/Direct.terrain" >/dev/null
    diff -qr "$dir/Direct.terrain" "$dir/Replay.terrain"
    if [[ $index != 0 ]]; then diff -qr "$work/0" "$dir"; fi
    echo "Verified landforms, traversal maps and repeatable custom terrain with $cli"
    index=$((index+1))
done
