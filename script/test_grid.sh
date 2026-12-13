#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
out="$(mktemp -d "$PWD/build/grid.XXXXXXXX")"
for mode in debug release sanitised; do
    case "$mode" in
        debug) options=(-O0) ;;
        release) options=(-O2) ;;
        sanitised) options=(-O1 -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
    esac
    xcrun clang++ -std=c++20 -Wall -Wextra -Werror "${options[@]}" Tests/Runtime/grid.cpp -o "$out/$mode"
    printf '%s\n' "$mode"
    "$out/$mode"
done
xcrun clang -std=c99 -pedantic -Wall -Wextra -Werror -O2 Examples/Grid/locate.c -o "$out/locate"
"$out/locate"
