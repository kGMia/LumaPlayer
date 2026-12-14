#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/apple/swift-planner-tests"
mkdir -p "$(dirname "$OUT")"

swiftc -swift-version 6 -O \
    -parse-as-library \
    "$ROOT/PlayerSystem/RIFEPerformancePolicy.swift" \
    "$ROOT/native/Player/Modern/PlayerEnhancementPlanner.swift" \
    "$ROOT/scripts/test-planner-and-export.swift" \
    -o "$OUT"

exec "$OUT"
