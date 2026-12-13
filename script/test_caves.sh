#!/bin/bash
# Exercise the complete cave path on a copy of the sample with an isolated
# Studio Link channel. Pass a matching Voxel CLI to compare all three bakes.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
if [[ $# -ge 1 ]]; then cli="$1"; else
    swift build -c release -j 3 --product terrain-studio
    cli="$(swift build -c release --show-bin-path)/terrain-studio"
fi
mkdir -p build
root="$(mktemp -d "$PWD/build/caves.XXXXXXXX")"
cleanup() {
    if [[ "$root" == "$PWD"/build/caves.???????? && -d "$root" && ! -L "$root" ]]; then rm -rf -- "$root"; fi
}
trap cleanup EXIT
export STUDIO_LINK_ROOT="$root"
example=Examples/Sample.terrainproject
output="$root/Carved.terrain"
"$cli" history init "$example" --out "$root/First.terrainproject" >/dev/null
"$cli" volume "$root/First.terrainproject" --rules Examples/Caves.json --out "$root/Edited.terrainproject"
"$cli" history verify "$root/Edited.terrainproject" | grep '"cursor" : 1'
"$cli" export "$root/Edited.terrainproject" --out "$output"
"$cli" volume-check "$output"
"$cli" history undo "$root/Edited.terrainproject" >/dev/null
"$cli" history extract "$root/Edited.terrainproject" --out "$root/Plain.terrainproject" >/dev/null
cmp "$root/Plain.terrainproject" "$example"
"$cli" history redo "$root/Edited.terrainproject" >/dev/null
"$cli" volume "$example" --rules Examples/Caves.json --out "$root/Direct.terrain"
diff -qr "$output" "$root/Direct.terrain"
"$cli" link send "$output" --channel preview --id caves > "$root/ticket.json"
[[ "$(plutil -extract authority raw "$root/ticket.json")" == simulation ]]
cc -std=c99 -O2 -pedantic -Wall -Wextra -Werror -IRuntime Examples/receiver.c -o "$root/receiver"
"$root/receiver" "$root/preview" > "$root/report.txt"
for member in scene.gltf volume/bricks.json volume/sdf.i16 volume/material.u8; do
    grep -F "  $member " "$root/report.txt"
done
echo "Terrain mesh, history, sparse bricks and C99 inspection passed."
if [[ $# -ge 2 ]]; then
    voxel="$2"
    "$voxel" bake "$output" --out "$root/Bundle.svo"
    "$voxel" bake "$output/scene.gltf" --cell-cm 100 --out "$root/Mesh.svo"
    "$voxel" recipe "$output" --out "$root/Viewer.svoproject"
    "$voxel" bake "$root/Viewer.svoproject" --out "$root/Project.svo"
    cmp "$root/Bundle.svo" "$root/Mesh.svo"
    cmp "$root/Bundle.svo" "$root/Project.svo"
    shasum -a 256 "$root/Bundle.svo"
    echo "Terrain bundle, glTF and viewer bakes are identical."
fi
