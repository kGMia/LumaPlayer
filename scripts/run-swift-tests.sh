#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/apple/swift-planner-tests"
MODCACHE="$ROOT/.cache/swift-modules"
mkdir -p "$(dirname "$OUT")" "$MODCACHE"

xcrun swiftc -swift-version 6 -O \
    -module-cache-path "$MODCACHE" \
    -parse-as-library \
    "$ROOT/PlayerSystem/RIFEPerformancePolicy.swift" \
    "$ROOT/native/Player/Modern/PlayerEnhancementPlanner.swift" \
    "$ROOT/scripts/test-planner-and-export.swift" \
    -o "$OUT"

exec "$OUT"
