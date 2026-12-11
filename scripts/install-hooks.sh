#!/bin/sh
# Install the repository pre-commit hook.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -e "$ROOT/.git" ]; then
    echo "[FAIL] repositorio git nao encontrado em $ROOT/.git" >&2
    exit 1
fi

if [ -d "$ROOT/.git" ]; then
    HOOKS_DIR="$ROOT/.git/hooks"
else
    # Worktree: .git is a file pointing at the real git directory.
    GIT_DIR="$(git -C "$ROOT" rev-parse --git-dir)"
    case "$GIT_DIR" in
        /*) ;;
        *) GIT_DIR="$ROOT/$GIT_DIR" ;;
    esac
    HOOKS_DIR="$GIT_DIR/hooks"
fi

mkdir -p "$HOOKS_DIR"
rm -f "$HOOKS_DIR/pre-commit"
ln -s ../../scripts/hooks/pre-commit.sh "$HOOKS_DIR/pre-commit"

echo "[PASS] pre-commit instalado: $HOOKS_DIR/pre-commit -> ../../scripts/hooks/pre-commit.sh"
