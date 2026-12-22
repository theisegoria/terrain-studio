#!/bin/bash
# Every command that writes must refuse an output that is also its input, under any spelling of the path.
set -euo pipefail
cli="${1:?usage: test_output_safety.sh TERRAIN_STUDIO_CLI}"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
project="$work/Hill.terrainproject"; other="$work/Other.terrainproject"; rules="$root/Examples/Forest.json"
cp "$root/Examples/Sample.terrainproject" "$project"
cp "$project" "$other"
ln -s "$project" "$work/Link.terrainproject"
ln "$project" "$work/Hard.terrainproject"
ln -s "$work" "$work/folder"
before="$(shasum -a 256 < "$project")"
count=0
refuse() { # A trailing --out, --save-session or --bench takes each spelling of the input.
    local path message
    for path in "$project" "$work/Link.terrainproject" "$work/Hard.terrainproject" "$work/folder/./Hill.terrainproject"; do
        if message="$("$cli" "$@" "$path" 2>&1)"; then echo "Accepted its own input: $* $path" >&2; exit 1; fi
        [[ "$message" == *"is also an input of this command."* ]] || { echo "Refused for another reason: $* · $message" >&2; exit 1; }
        [[ "$(shasum -a 256 < "$project")" = "$before" ]] || { echo "Changed its input: $*" >&2; exit 1; }
        count=$((count+1))
    done
}
refuse export "$project" --out
refuse build "$project" --out
refuse hydro "$project" --out
refuse import-height "$project" --out
refuse import-scan "$project" --out
refuse gameplay "$project" --out
refuse water "$project" --out
refuse simulate "$project" --ticks 1 --out
refuse simulate "$project" --ticks 1 --save-session
refuse simulate "$other" --resume "$project" --ticks 2 --save-session
refuse compare-scan "$project" --project "$other" --bench
refuse volume "$project" --rules "$rules" --out
refuse volume "$other" --rules "$project" --out
refuse scatter "$project" --rules "$rules" --out
refuse scatter-refresh "$project" --out
refuse history init "$project" --out
refuse history extract "$project" --out
refuse history unpack "$project" --out
refuse bench report "$project" --out
# The same commands still work with a new destination, and still refuse one that exists.
"$cli" export "$project" --out "$work/New.terrain" >/dev/null
if "$cli" export "$project" --out "$work/New.terrain" >/dev/null 2>&1; then echo "Replaced an existing export." >&2; exit 1; fi
echo "Output safety: $count refusals, and the project is unchanged."
