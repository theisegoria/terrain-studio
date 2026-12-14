#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
out="$(mktemp -d "$PWD/build/water.XXXXXXXX")"
for mode in debug release sanitised; do
    case "$mode" in
        debug) options=(-O0) ;;
        release) options=(-O2) ;;
        sanitised) options=(-O1 -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
    esac
    xcrun clang++ -std=c++20 -Wall -Wextra -Werror "${options[@]}" Tests/Runtime/water.cpp -o "$out/$mode"
    printf '%s\n' "$mode"
    "$out/$mode"
done
for example in crater resume level_pools; do
    xcrun clang -std=c99 -pedantic -Wall -Wextra -Werror -O1 -fsanitize=address,undefined -fno-sanitize-recover=all \
        "Examples/Water/$example.c" -o "$out/$example"
    "$out/$example"
done
"$out/level_pools" --settle-water
