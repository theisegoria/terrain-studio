#!/bin/bash
# Exercise the installed CLI with disposable documents and real history links.
set -euo pipefail
umask 077
cli="${1:?pass the built CLI}"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
ext=terrainproject
sample="$root/Examples/Sample.$ext"
input="$d/Input.$ext"
src="$d/Source.$ext"
edited="$d/Edited.$ext"
side="$d/Forest.json"
cp "$root/Examples/Forest.json" "$side"
cp "$sample" "$input"
cp "$sample" "$d/Other.$ext"
printf '\n' >> "$input"
cp "$input" "$d/original"
ln "$input" "$d/hard"
ln -s "$input" "$d/link"
ln -s "$d" "$d/folder"
refuse() {
    if "$cli" "$@" >"$d/error" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi
    cmp "$input" "$d/original"
}
for dest in "$input" "$d/hard" "$d/link" "$d/folder/Input.$ext"; do
    refuse demo --out "$dest"
    test "$input" -ef "$dest"
done

"$cli" history init "$input" --out "$src" >/dev/null
printf 'fixture' > "$d/asset.bin"
"$cli" history link "$src" --kind mesh --role source --file "$d/asset.bin" >/dev/null
cp "$src" "$d/snapshot"
edit=(scatter "$src" --rules "$side" --out)
mkdir "$d/other"
refuse "${edit[@]}" "$d/other/Copy.$ext"
test ! -e "$d/other/Copy.$ext"
refuse "${edit[@]}" "$side"
cmp "$side" "$root/Examples/Forest.json"
"$cli" "${edit[@]}" "$d/folder/Edited.$ext" >/dev/null
cp "$edited" "$d/written"
refuse "${edit[@]}" "$edited"
cmp "$edited" "$d/written"
"$cli" history verify "$edited" >"$d/check"
grep -q '"status" : "current"' "$d/check"
"$cli" history extract "$edited" --out "$d/current.$ext" >/dev/null
if cmp -s "$d/current.$ext" "$input"; then echo 'Edit had no effect' >&2; exit 1; fi
"$cli" history undo "$edited" >/dev/null
"$cli" history extract "$edited" --out "$d/undo.$ext" >/dev/null
cmp "$d/undo.$ext" "$input"
"$cli" history redo "$edited" >/dev/null
"$cli" history extract "$edited" --out "$d/redo.$ext" >/dev/null
cmp "$d/redo.$ext" "$d/current.$ext"
# A second identical edit must leave the last meaningful edit as the undo target.
"$cli" scatter "$edited" --rules "$side" --out "$d/Again.$ext" >/dev/null
"$cli" history undo "$d/Again.$ext" >/dev/null
"$cli" history extract "$d/Again.$ext" --out "$d/previous.$ext" >/dev/null
cmp "$d/previous.$ext" "$input"
cmp "$src" "$d/snapshot"
cmp "$input" "$d/original"
printf 'fixture' | cmp - "$d/asset.bin"
echo "Verified $ext output safety, linked asset and exact undo/redo."
