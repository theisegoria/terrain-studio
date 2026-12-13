#!/bin/bash
# Exercise the complete cave path on a copy of the sample with an isolated
# Studio Link channel. Pass a matching Voxel CLI to compare all three bakes.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
[[ ! -L build && ! -L build/validation ]] || exit 1
df -Pk .
free="$(df -Pk . | awk 'NR==2 {print $4}')"
if (( free < 41943040 )); then echo "Less than 40 GiB free." >&2; exit 1; fi
mkdir -p build/validation
used="$(du -sk build/validation | cut -f1)"
if (( used+524288 >= 31457280 )); then echo "Insufficient space for validation." >&2; exit 1; fi
evidence="$(mktemp -d "$PWD/build/validation/cave-link.XXXXXXXX")"
echo "Evidence in $evidence"
root="$evidence/outputs"
mkdir "$root"
cleanup() {
    local status=$? before after
    trap - EXIT
    before="$(du -sk "$evidence" | cut -f1)"
    if [[ -d "$root" && ! -L "$root" && ! -L "$evidence" && ! -L build/validation && ! -L build ]]; then
        # All child processes above run synchronously. Never follow a link or
        # touch a directory that might still be in use.
        if lsof +D "$root" > "$evidence/open.log" 2>&1 || [[ -s "$evidence/open.log" ]]; then
            echo "Outputs still in use or status uncertain. Kept $root." >> "$evidence/cleanup.log"
        elif [[ -z "$(find "$root" -type l -print -quit)" ]]; then
            # The unique outputs directory contains only this run's generated
            # receiver, replay copies, private ticket payloads and bakes.
            find "$root" -depth -type f -delete
            find "$root" -depth -type d -empty -delete
            echo "Removed generated receiver and temporary replay outputs." >> "$evidence/cleanup.log"
        fi
    fi
    after="$(du -sk "$evidence" | cut -f1)"
    printf 'Exit %s. Temporary storage before %s KiB, after %s KiB.\n' "$status" "$before" "$after" >> "$evidence/cleanup.log"
    exit "$status"
}
trap cleanup EXIT
{ df -Pk .; echo "Existing validation $used KiB. Peak new estimate below 512 MiB."; } > "$evidence/preflight.log"
if [[ $# -ge 1 ]]; then cli="$1"; else
    swift build -c release -j 3 --product terrain-studio
    cli="$(swift build -c release --show-bin-path)/terrain-studio"
fi
export STUDIO_LINK_ROOT="$root"
example=Examples/Sample.terrainproject
case "${TERRAIN_CAVES_FIXTURE:-Caves}" in
    Caves) rules=Examples/Caves.json ;;
    ThreeCaves) rules=Examples/ThreeCaves.json ;;
    *) echo "Use Caves or ThreeCaves." >&2; exit 1 ;;
esac
echo "Checking $rules"
output="$root/Carved.terrain"
"$cli" history init "$example" --out "$root/First.terrainproject" >/dev/null
"$cli" volume "$root/First.terrainproject" --rules "$rules" --out "$root/Edited.terrainproject"
"$cli" history verify "$root/Edited.terrainproject" | grep '"cursor" : 1'
"$cli" export "$root/Edited.terrainproject" --out "$output"
"$cli" volume-check "$output"
"$cli" history undo "$root/Edited.terrainproject" >/dev/null
"$cli" history extract "$root/Edited.terrainproject" --out "$root/Plain.terrainproject" >/dev/null
cmp "$root/Plain.terrainproject" "$example"
"$cli" history redo "$root/Edited.terrainproject" >/dev/null
"$cli" volume "$example" --rules "$rules" --out "$root/Direct.terrain"
diff -qr "$output" "$root/Direct.terrain"
"$cli" link send "$output" --channel preview --id caves > "$evidence/ticket.json"
[[ "$(plutil -extract authority raw "$evidence/ticket.json")" == simulation ]]
cc -std=c99 -O2 -pedantic -Wall -Wextra -Werror -IRuntime Examples/receiver.c -o "$root/receiver"
"$root/receiver" "$root/preview" > "$evidence/report.txt"
for member in scene.gltf volume/bricks.json volume/sdf.i16 volume/material.u8; do
    grep -F "  $member " "$evidence/report.txt"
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
