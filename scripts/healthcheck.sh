#!/usr/bin/env bash
set -euo pipefail

HDC_BIN="${HDC_BIN:-/opt/reharmony/bin/hdc}"
PORT="${INTERNAL_HDC_PORT:-10001}"
TARGET="127.0.0.1:${PORT}"

"$HDC_BIN" tconn "$TARGET" >/dev/null 2>&1 || true
"$HDC_BIN" list targets -v 2>/dev/null | grep -q "${TARGET}[[:space:]].*Connected" || exit 1
timeout 15 "$HDC_BIN" -t "$TARGET" shell "echo ok" 2>/dev/null | grep -q "ok" || exit 1
exit 0
