#!/usr/bin/env bash
# Test production archive readers with Orca's ZIP64 implementation.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$ROOT"
"${CC:-clang}" -c deps_src/miniz/miniz.c -o "$work/miniz.o"
"${CXX:-clang++}" -std=c++17 -Wall -Wextra -Werror -pedantic-errors -Isrc/ios \
    -isystem deps_src -isystem deps_src/miniz -c src/ios/sliced_3mf.cpp -o "$work/archive.o"
"${CXX:-clang++}" -std=c++17 -Wall -Wextra -Werror -pedantic-errors -Isrc/ios \
    -isystem deps_src -isystem deps_src/miniz ios/tests/sliced_3mf_smoke.cpp \
    "$work/archive.o" "$work/miniz.o" -o "$work/reader"
"$work/reader" "$work"

"${CXX:-clang++}" -std=c++17 -Wall -Wextra -Werror -pedantic-errors -Isrc/ios \
    -isystem deps_src -isystem deps_src/miniz ios/tests/model_zip_smoke.cpp \
    "$work/archive.o" "$work/miniz.o" -o "$work/model-reader"
"$work/model-reader" "$work"

"${CXX:-clang++}" -std=c++17 -Wall -Wextra -Werror -pedantic-errors -Isrc/ios \
    -isystem deps_src -isystem deps_src/miniz ios/tests/recent_3mf_smoke.cpp \
    "$work/archive.o" "$work/miniz.o" -o "$work/recent-reader"
"$work/recent-reader" "$work"
