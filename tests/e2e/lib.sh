#!/usr/bin/env bash
# Shared helpers for the Koma OS E2E tests.
#
# Source this file from tests/e2e/*.sh after setting ROOT. It provides build
# discovery, command validation, OVMF/QEMU setup and serial-log assertions.

KOMA_TEST_ROOT="${KOMA_TEST_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
KOMA_TEST_FAILURES=()
KOMA_TEST_QEMU_STATUS=0
KOMA_TEST_OVMF_ARGS=()
KOMA_TEST_ACCEL_ARGS=(-accel tcg)
KOMA_TEST_CPU_ARGS=(-cpu max)

koma_test_info() {
    echo "[INFO] $*"
}

koma_test_fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

koma_require_commands() {
    local command
    for command in "$@"; do
        command -v "$command" >/dev/null 2>&1 \
            || koma_test_fail "required command is missing: $command"
    done
}

# Select the newest complete build when no explicit build ID is supplied.
koma_latest_complete_build() {
    local output_root="$KOMA_TEST_ROOT/build/output"
    local build_dir candidate
    for build_dir in "$output_root"/*; do
        [[ -d "$build_dir" ]] || continue
        candidate="${build_dir##*/}"
        [[ "$candidate" =~ ^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$ ]] || continue
        [[ -s "$build_dir/vmlinuz" ]] || continue
        [[ -s "$build_dir/manifest.json" ]] || continue
        [[ -s "$build_dir/modules.tar.zst" ]] || continue
        [[ -s "$build_dir/signing_key.x509" ]] || continue
        printf '%s\n' "$candidate"
    done | sort -V | tail -n 1
}

koma_select_build() {
    local requested="${1:-}"
    if [[ -z "$requested" ]]; then
        requested="$(koma_latest_complete_build)"
        [[ -n "$requested" ]] \
            || koma_test_fail "no complete build found in build/output"
        koma_test_info "selected latest complete build: $requested"
    fi
    [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$ ]] \
        || koma_test_fail "invalid build id: $requested"
    BUILD_ID="$requested"
    OUTPUT_DIR="$KOMA_TEST_ROOT/build/output/$BUILD_ID"
    [[ -d "$OUTPUT_DIR" ]] \
        || koma_test_fail "build output directory is missing: build/output/$BUILD_ID"
}

koma_prepare_initramfs() {
    local build_id
    for build_id in "$@"; do
        [[ -n "$build_id" ]] || continue
        if [[ "${KOMA_INITRAMFS_READY:-0}" == "1" && -s "$KOMA_TEST_ROOT/build/output/$build_id/initramfs.cpio.zst" ]]; then
            koma_test_info "reusing prepared initramfs for $build_id"
            continue
        fi
        koma_test_info "preparing initramfs for $build_id"
        "$KOMA_TEST_ROOT/scripts/build-initramfs.sh" "$build_id"
    done
}

koma_setup_ovmf() {
    local vars_copy="$1"
    # shellcheck source=../../scripts/lib/ovmf.sh
    source "$KOMA_TEST_ROOT/scripts/lib/ovmf.sh"
    koma_resolve_ovmf
    if [[ -n "$KOMA_OVMF_CODE" ]]; then
        koma_test_info "using OVMF code: $KOMA_OVMF_CODE"
        koma_test_info "using OVMF vars: $KOMA_OVMF_VARS"
    else
        koma_test_info "using OVMF firmware: $KOMA_OVMF_BIOS"
    fi
    koma_ovmf_qemu_args "$vars_copy"
    KOMA_TEST_OVMF_ARGS=("${KOMA_OVMF_ARGS[@]}")
}

koma_setup_qemu() {
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        KOMA_TEST_ACCEL_ARGS=(-enable-kvm)
        KOMA_TEST_CPU_ARGS=(-cpu host)
    fi
}

# Usage: koma_run_qemu <serial-log> <disk-image> [extra qemu args...]
koma_run_qemu() {
    local serial_log="$1"
    local disk_image="$2"
    shift 2
    rm -f "$serial_log"
    koma_test_info "starting QEMU: image=$disk_image serial=$serial_log"
    set +e
    timeout --signal=TERM --kill-after=10s "${TIMEOUT_SECONDS:-180}s" \
        qemu-system-x86_64 \
        "${KOMA_TEST_ACCEL_ARGS[@]}" \
        "${KOMA_TEST_CPU_ARGS[@]}" \
        "${KOMA_TEST_OVMF_ARGS[@]}" \
        -m 1024M \
        -smp 2 \
        -display none \
        -monitor none \
        -serial "file:$serial_log" \
        -no-reboot \
        -drive "file=$disk_image,if=virtio,format=raw" \
        -netdev "user,id=koma0" \
        -device "e1000,netdev=koma0" \
        -netdev "user,id=koma1" \
        -device "virtio-net-pci,netdev=koma1" \
        "$@" \
        </dev/null >/dev/null 2>&1
    KOMA_TEST_QEMU_STATUS=$?
    set -e
}

koma_check_serial() {
    local serial_log="$1"
    local marker="$2"
    if ! grep -aqF "$marker" "$serial_log"; then
        KOMA_TEST_FAILURES+=("$(basename "$serial_log"): missing serial marker: $marker")
    fi
}

koma_check_common_log() {
    local serial_log="$1"
    if grep -aqF "[FAIL]" "$serial_log"; then
        KOMA_TEST_FAILURES+=("$(basename "$serial_log"): serial log contains [FAIL]")
    fi
    if grep -aqE 'Kernel panic|Cannot open root device|VFS: Unable to mount root|overlayfs:' "$serial_log"; then
        KOMA_TEST_FAILURES+=("$(basename "$serial_log"): serial log contains a kernel/root/overlayfs failure")
    fi
    if [[ "$KOMA_TEST_QEMU_STATUS" -eq 124 || "$KOMA_TEST_QEMU_STATUS" -eq 137 ]]; then
        KOMA_TEST_FAILURES+=("$(basename "$serial_log"): QEMU timed out after ${TIMEOUT_SECONDS:-180}s")
    elif [[ "$KOMA_TEST_QEMU_STATUS" -ne 0 ]]; then
        KOMA_TEST_FAILURES+=("$(basename "$serial_log"): QEMU exited with status $KOMA_TEST_QEMU_STATUS")
    fi
}

koma_check_boot_header() {
    local serial_log="$1"
    local build_id="$2"
    koma_check_serial "$serial_log" "[KOMA] GRUB stub loaded"
    koma_check_serial "$serial_log" "[KOMA] loading mutable menu"
    koma_check_serial "$serial_log" "[KOMA] booting $build_id"
}

koma_dump_serial() {
    local serial_log="$1"
    echo "[INFO] serial transcript: $serial_log"
    grep -aE '\[KOMA\]|Run /init|komad|\[PASS\]|\[FAIL\]|Kernel panic|overlayfs:' \
        "$serial_log" | tail -120 || true
}

koma_finish() {
    if (( ${#KOMA_TEST_FAILURES[@]} == 0 )); then
        return 0
    fi
    local failure
    for failure in "${KOMA_TEST_FAILURES[@]}"; do
        echo "[FAIL] $failure"
    done
    local serial_log
    for serial_log in "$@"; do
        koma_dump_serial "$serial_log"
    done
    exit 1
}
