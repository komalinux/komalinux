#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=e2e/lib.sh
source "$ROOT/tests/e2e/lib.sh"

usage() {
    cat <<'EOF'
usage: tests/run.sh <static|artifacts|prepare|e2e|all> [build-id]

  static      cargo fmt/check/clippy/test, bash -n and git diff --check
  artifacts   validate the kernel build artifacts
  prepare     rebuild the initramfs for a build
  e2e         run the QEMU suites sequentially
  all         static + artifacts + e2e

If build-id is omitted, the newest complete build under build/output is used.
EOF
}

run_static() {
    echo "[INFO] static checks"
    cargo fmt --all -- --check
    cargo check --workspace
    cargo clippy --workspace --all-targets -- -D warnings
    cargo test --workspace
    bash -n scripts/*.sh scripts/lib/*.sh tests/artifacts/*.sh tests/e2e/*.sh tests/manual/*.sh tests/run.sh
    git diff --check
    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck -S warning scripts/*.sh scripts/lib/*.sh tests/artifacts/*.sh \
            tests/e2e/*.sh tests/manual/*.sh tests/run.sh
    else
        echo "[INFO] shellcheck not installed; skipping"
    fi
}

run_artifacts() {
    "$ROOT/tests/artifacts/run.sh" "$ROOT/build/output/$BUILD_ID"
}

run_prepare() {
    koma_prepare_initramfs "$BUILD_ID"
}

run_e2e() {
    export KOMA_INITRAMFS_READY=1
    local suites=(
        test-qemu-space.sh
        test-qemu-disk-boot.sh
        test-qemu-state.sh
        test-qemu-udev.sh
        test-qemu-userland.sh
        test-qemu-network.sh
    )
    local suite
    for suite in "${suites[@]}"; do
        echo "[INFO] running $suite"
        "$ROOT/tests/e2e/$suite" "$BUILD_ID"
    done
}

MODE="${1:-all}"
BUILD_ID="${2:-}"
case "$MODE" in
    --help|-h)
        usage
        exit 0
        ;;
esac

if [[ "$MODE" == "static" ]]; then
    run_static
    exit 0
fi

if [[ "$MODE" != "artifacts" && "$MODE" != "prepare" && "$MODE" != "e2e" && "$MODE" != "all" ]]; then
    usage >&2
    exit 2
fi

koma_select_build "$BUILD_ID"

case "$MODE" in
    artifacts)
        run_artifacts
        ;;
    prepare)
        run_prepare
        ;;
    e2e)
        run_e2e
        ;;
    all)
        run_static
        run_artifacts
        run_prepare
        run_e2e
        ;;
esac

echo "[PASS] tests/run.sh $MODE $BUILD_ID"
