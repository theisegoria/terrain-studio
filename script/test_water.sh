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
