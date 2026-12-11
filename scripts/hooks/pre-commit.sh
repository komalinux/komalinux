#!/bin/sh
# Dispatcher for modular pre-commit hooks.
#
# Every executable *.sh file in scripts/hooks/pre-commit/ runs in alphabetical
# order. The first failure aborts the commit.
set -eu

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK_DIR="$ROOT/scripts/hooks/pre-commit"

LC_ALL=C
export LC_ALL

for hook in "$HOOK_DIR"/*.sh; do
    [ -f "$hook" ] || continue

    echo "[pre-commit] $(basename "$hook")"
    if ! "$hook"; then
        echo "[FAIL] pre-commit hook falhou: $(basename "$hook")" >&2
        exit 1
    fi
done

exit 0
