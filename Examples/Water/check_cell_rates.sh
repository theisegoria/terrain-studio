#!/bin/bash
# Run from the source checkout or the extracted release, with the CLI path as the optional argument.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
cli=${1:-"$root/Command Line/terrain-studio"}
if [[ $# == 0 && ! -x "$cli" ]]; then cli="$root/.build/debug/terrain-studio"; fi
if [[ ! -x "$cli" ]]; then echo "Pass the path to the terrain-studio executable." >&2; exit 2; fi
base=${TMPDIR:-/tmp}
work="$(mktemp -d "${base%/}/cell-rates.XXXXXXXX")"
cleanup() {
    if [[ "$work" == */cell-rates.???????? && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
project="$root/Examples/Sample.terrainproject"
setup=(--rain-mm 1 --spring 110,128,35 --inflow 0,128,6 --evaporate 110,128,3 --rain-at 110,128,0 --dig 4,110,128,15)
"$cli" simulate "$project" --ticks 12 "${setup[@]}" --save-session "$work/Half.terrainsession" > "$work/half.json"
"$cli" simulate "$project" --ticks 24 "${setup[@]}" --out "$work/Whole.terrain" \
    --save-session "$work/Whole.terrainsession" > "$work/whole.json"
"$cli" simulate "$project" --ticks 24 --resume "$work/Half.terrainsession" --out "$work/Resumed.terrain" \
    --save-session "$work/Resumed.terrainsession" > "$work/resumed.json"
cmp "$work/whole.json" "$work/resumed.json"
cmp "$work/Whole.terrainsession" "$work/Resumed.terrainsession"
diff -rq "$work/Whole.terrain" "$work/Resumed.terrain"
"$cli" water-check "$work/Resumed.terrain"
for mode in debug release sanitized; do
    case "$mode" in
        debug) options=(-O0) ;;
        release) options=(-O2) ;;
        sanitized) options=(-O1 -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
    esac
    clang -std=c99 -Wall -Wextra -Werror "${options[@]}" "$root/Examples/Water/cell_rates.c" -o "$work/check"
    printf '%s ' "$mode"
    "$work/check" "$work/Half.terrainsession" "$work/Whole.terrainsession"
done
if "$work/check" "$work/Whole.terrainsession" "$work/Half.terrainsession" >/dev/null 2>&1; then
    echo "Accepted reversed checkpoints." >&2
    exit 1
fi
