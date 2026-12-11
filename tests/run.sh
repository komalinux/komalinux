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

run_release_naming_checks() {
    echo "[INFO] release naming checks"
    (
        set -Eeuo pipefail
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/koma-release-name.XXXXXX")"
        trap 'rm -rf "$tmp"' EXIT

        write_env() {
            printf 'KOMA_VERSION=%s\nKOMA_STAGE=%s\n' "$1" "$2" > "$tmp/release.env"
        }

        run_name() {
            KOMA_RELEASE_ENV="$tmp/release.env" KOMA_DATE=20260102 \
                "$ROOT/scripts/lib/release-name.sh"
        }

        expect_name() {
            local expected="$1" got
            got="$(run_name)"
            if [[ "$got" != "$expected" ]]; then
                echo "[FAIL] release name: expected '$expected', got '$got'" >&2
                exit 1
            fi
        }

        write_env 0.1 alpha
        expect_name koma-0.1-alpha-20260102

        write_env 0.2 rc2
        expect_name koma-0.2-rc2-20260102

        write_env 27 release
        expect_name koma-27

        # Same-day rebuilds must not overwrite the previous image.
        write_env 0.1 alpha
        mkdir -p "$tmp/out"
        first="$(KOMA_RELEASE_ENV="$tmp/release.env" KOMA_DATE=20260102 \
            "$ROOT/scripts/lib/release-name.sh" "$tmp/out" .img)"
        [[ "$first" == "$tmp/out/koma-0.1-alpha-20260102.img" ]] \
            || { echo "[FAIL] unexpected artifact path: $first" >&2; exit 1; }
        : > "$first"
        second="$(KOMA_RELEASE_ENV="$tmp/release.env" KOMA_DATE=20260102 \
            "$ROOT/scripts/lib/release-name.sh" "$tmp/out" .img)"
        [[ "$second" == "$tmp/out/koma-0.1-alpha-20260102-v2.img" ]] \
            || { echo "[FAIL] unexpected collision path: $second" >&2; exit 1; }

        write_env 0.1 nightly
        if KOMA_RELEASE_ENV="$tmp/release.env" KOMA_DATE=20260102 \
            "$ROOT/scripts/lib/release-name.sh" >/dev/null 2>&1; then
            echo "[FAIL] invalid stage was accepted" >&2
            exit 1
        fi

        if KOMA_RELEASE_ENV="$tmp/missing.env" KOMA_DATE=20260102 \
            "$ROOT/scripts/lib/release-name.sh" >/dev/null 2>&1; then
            echo "[FAIL] missing release env was accepted" >&2
            exit 1
        fi
    )
}

run_static() {
    echo "[INFO] static checks"
    run_release_naming_checks
    cargo fmt --all -- --check
    cargo check --workspace
    cargo clippy --workspace --all-targets -- -D warnings
    cargo test --workspace
    bash -n scripts/*.sh scripts/lib/*.sh scripts/hooks/*.sh scripts/hooks/pre-commit/*.sh \
        tests/artifacts/*.sh tests/e2e/*.sh tests/manual/*.sh tests/run.sh
    git diff --check
    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck -S warning scripts/*.sh scripts/lib/*.sh scripts/hooks/*.sh \
            scripts/hooks/pre-commit/*.sh tests/artifacts/*.sh \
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
