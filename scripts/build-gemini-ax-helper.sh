#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC_DIR="$ROOT_DIR/native/gemini-ax"
OUT_DIR="$ROOT_DIR/desktop/bin"
OUT_BIN="$OUT_DIR/gemini-ax-helper"
MODULE_CACHE="$ROOT_DIR/.build/gemini-ax-module-cache"

mkdir -p "$OUT_DIR" "$MODULE_CACHE"

sources=(
  "$SRC_DIR/main.swift"
  "$SRC_DIR/GeminiAX.swift"
  "$SRC_DIR/GeminiMenu.swift"
  "$SRC_DIR/JevReview.swift"
  "$SRC_DIR/ApprovalRules.swift"
  "$SRC_DIR/LocalScriptRunner.swift"
)

xcrun swiftc -O -module-cache-path "$MODULE_CACHE" "${sources[@]}" -o "$OUT_BIN"
xattr -cr "$OUT_BIN" 2>/dev/null || true
codesign --force --sign - "$OUT_BIN" >/dev/null 2>&1 || true

"$OUT_BIN" --check
echo "Built and verified $OUT_BIN"
