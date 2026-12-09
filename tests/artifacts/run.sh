#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="${1:-}"

if [[ -n "$BUILD_DIR" ]]; then
    python3 "$ROOT/tests/artifacts/test_kernel_builder.py" "$BUILD_DIR"
else
    python3 "$ROOT/tests/artifacts/test_kernel_builder.py"
fi
