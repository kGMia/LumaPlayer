#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/apple/temporal-regression-test"

mkdir -p "$(dirname "$OUT")"
clang -O2 -Wall -Wextra -Werror \
    -I"$ROOT/native/mpv-filter" \
    "$ROOT/scripts/test-temporal.c" \
    -lm -o "$OUT"

exec "$OUT"
