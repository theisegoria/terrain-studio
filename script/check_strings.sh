#!/bin/bash
# Fail when interface text or an error message has no Japanese in the catalog.
# The compiler lists every literal during the Debug build, so build that first:
#   ./script/build_and_run.sh --build && ./script/check_strings.sh
set -euo pipefail
cd "$(dirname "$0")/.."
catalog=App/Localizable.xcstrings
products="${1:-build}/Build/Intermediates.noindex"
work="$(mktemp -d "${TMPDIR:-/tmp}/strings.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
: > "$work/found"
while IFS= read -r -d '' file; do
    name="$(basename "$file" .stringsdata).swift"
    # A deleted source leaves its list behind in an incremental build.
    if [[ -z "$(find App Sources -name "$name" -print -quit)" ]]; then continue; fi
    jq -r --arg file "$name" '.tables.Localizable[]? | [(.key|@json),$file+":"+(.location.startingLine|tostring)] | @tsv' "$file" >> "$work/found"
done < <(find "$products" -path '*/Debug/*' -name '*.stringsdata' ! -name 'ExtractedAppShortcutsMetadata*' ! -path '*Tests.build*' -print0 2>/dev/null)
cut -f1 "$work/found" | sort -u > "$work/used"
count="$(wc -l < "$work/used" | tr -d ' ')"
[[ "$count" -gt 100 ]] || { echo "Found only $count strings. Run ./script/build_and_run.sh --build first." >&2; exit 1; }
jq -r '.strings | to_entries[] | select(.value.shouldTranslate == false or
    ((.value.localizations.ja.stringUnit.value // "") != "") or .value.localizations.ja.variations) | .key | @json' \
    "$catalog" | sort -u > "$work/ready"
comm -23 "$work/used" "$work/ready" > "$work/missing"
if [[ -s "$work/missing" ]]; then
    while IFS= read -r key; do
        printf '%s  %s\n' "$(awk -F '\t' -v key="$key" '$1 == key {print $2; exit}' "$work/found")" "$key"
    done < "$work/missing" >&2
    echo "$(wc -l < "$work/missing" | tr -d ' ') of $count strings have no Japanese in $catalog." >&2
    exit 1
fi
# The system reads permission text and document type names from their own catalog.
plutil -convert json -o "$work/info.json" App/Info.plist
jq -r '(to_entries[] | select(.key | endswith("UsageDescription")) | .key),
    (.. | objects | .CFBundleTypeName?, .UTTypeDescription? | strings) | @json' "$work/info.json" | sort -u > "$work/system"
jq -r '.strings | to_entries[] | select((.value.localizations.ja.stringUnit.value // "") != "") | .key | @json' \
    App/InfoPlist.xcstrings | sort -u > "$work/ready"
if [[ ! -s "$work/system" || -n "$(comm -23 "$work/system" "$work/ready")" ]]; then
    echo "Info.plist text has no Japanese in App/InfoPlist.xcstrings:" >&2
    comm -23 "$work/system" "$work/ready" >&2
    exit 1
fi
review="$(jq '[.strings[].localizations.ja.stringUnit.state? | select(. == "needs_review")] | length' "$catalog")"
echo "All $count strings in the build have Japanese. $review entries still need a reader's review."
