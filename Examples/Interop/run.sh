#!/bin/bash
# Offline fixture. All tools and optional runtime headers are provided by the caller.
set -euo pipefail
export LC_ALL=C
usage() {
    cat <<'USAGE'
Usage: run.sh --terrain /path/to/terrain-studio --light /path/to/neural-light \
              --voxel /path/to/svo-bake --out /path/to/new-folder \
              [--light-runtime /path/to/Runtime] [--voxel-runtime /path/to/Runtime]
Output must not already exist. Requires macOS 27, Metal and the Xcode C++ compiler.
USAGE
}
fail() { printf 'Interop failed: %s\n' "$*" >&2; exit 1; }
example="$(cd "$(dirname "$0")" && pwd -P)"
terrain= light= voxel= out= light_runtime= voxel_runtime=
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --terrain|--light|--voxel|--out|--light-runtime|--voxel-runtime)
            [[ $# -ge 2 && "$2" == /* ]] || fail "$1 requires an absolute path"
            case "$1" in
                --terrain) terrain="$2" ;;
                --light) light="$2" ;;
                --voxel) voxel="$2" ;;
                --out) out="$2" ;;
                --light-runtime) light_runtime="$2" ;;
                --voxel-runtime) voxel_runtime="$2" ;;
            esac
            shift 2 ;;
        *) usage >&2; fail "Unexpected option $1" ;;
    esac
done
for tool in "$terrain" "$light" "$voxel"; do
    [[ -f "$tool" && -x "$tool" ]] || { usage >&2; fail "Supply three local executables"; }
done
[[ -n "$out" && ! -e "$out" && ! -L "$out" ]] || fail "Choose a new output directory"
flags=(-std=c++23 -Wall -Wextra -Werror -O2)
if [[ -n "$light_runtime" ]]; then
    [[ -r "$light_runtime/nlight_decoder.h" ]] || fail "Missing nlight_decoder.h"
    flags+=(-DCHECK_LIGHT -I "$light_runtime")
fi
if [[ -n "$voxel_runtime" ]]; then
    [[ -r "$voxel_runtime/svo.hpp" ]] || fail "Missing svo.hpp"
    flags+=(-DCHECK_VOXEL -I "$voxel_runtime")
fi
mkdir "$out"
cd "$out"
printf 'Writing the 65 × 65 fixture to %s\n' "$out"
xcrun clang++ "${flags[@]}" "$example/check.cpp" -o check
"$terrain" build --size 65 --seed 19 --out valley.terrain
mesh=valley.terrain/scene.gltf
field=valley.nlight
project=valley.nlightproject
tree=valley.svo
value() { plutil -extract "$2" raw -o - "$1"; }
manifest=valley.terrain/manifest.json
[[ "$(value "$manifest" width)" == 65 && "$(value "$manifest" height)" == 65 &&
   "$(value "$manifest" meshStep)" == 1 && "$(value "$manifest" byteOrder)" == little ]] ||
    fail "Unexpected terrain grid"
awk -v grid="$(value "$manifest" spacingMeters)" -v unit="$(value "$manifest" verticalMetersPerUnit)" \
    'BEGIN { exit !(grid == 1 && unit == 0.01) }' || fail "Expected 1 m grid spacing and 1 cm height units"
[[ "$(value "$mesh" accessors.0.count)" == 4225 && "$(value "$mesh" accessors.1.count)" == 24576 ]] ||
    fail "Unexpected terrain mesh layout"
value "$mesh" buffers.0.uri | sed 's@^data:application/octet-stream;base64,@@' | /usr/bin/base64 -D > mesh.bin

"$light" import "$mesh" --out "$project"
value "$project" input | /usr/bin/base64 -D | cmp - "$mesh"
"$light" scan "$project" | tee scan.txt
"$light" sample "$project" --out samples.f32
"$light" train "$project" --out "$field"
"$light" inspect "$field"
"$light" compare "$project" | tee lighting.txt

"$voxel" bake "$mesh" --cell-cm 25 --out "$tree"
"$voxel" inspect "$tree" --json | tee octree.json
"$voxel" compare "$mesh" --cell-cm 25 --width 128 --json | tee depth.json
"$voxel" render "$tree" --width 128 --out view.ppm
awk -v baked="$(value octree.json voxel_size_m)" -v reference="$(value depth.json cell_m)" \
    'BEGIN { exit !(baked == 0.25 && reference == 0.25) }' || fail "Both commands must use 25 cm cells"
[[ "$(value depth.json matched_hits)" -gt 0 && "$(value depth.json missed_triangle_hits)" == 0 ]] ||
    fail "Check the projected triangle coverage"

./check | tee checks.txt
read -r x y z nx ny nz < query.txt
"$light" decode "$field" "$x" "$y" "$z" "$nx" "$ny" "$nz" | tee decoded-rgb.txt
awk 'NF == 3 {
         for (i=1; i<=3; i++) if ($i !~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/) exit 1
         valid=($1+$2+$3 > 0)
     } END { exit !(NR == 1 && valid) }' decoded-rgb.txt ||
    fail "The brightest sampled point did not decode to positive RGB"
shasum -a 256 "$mesh" samples.f32 "$field" "$tree" view.ppm > SHA256SUMS
printf 'PASS · Reports, render, model and octree are in %s\n' "$out"
