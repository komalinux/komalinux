#!/usr/bin/env bash
set -Eeuo pipefail

# Space E2E test: boot a disk image and exercise the isolated koma space
# runtime (OverlayFS, mount/PID namespaces, nested-space guard and host-state
# isolation) through the koma.selftest hook.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1

BUILD_ID="${1:-}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_SPACE_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-space.img}"
SERIAL_LOG="$OUTPUT_DIR/qemu-space-serial.log"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-space.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-space.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-space-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-180}"
SELFTEST="qemu-space-$BUILD_ID"

koma_require_commands sgdisk blkid mdir grub-script-check qemu-system-x86_64 timeout python3
koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_space.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID"

[[ -x "$OUTPUT_DIR/mvp-initramfs/linux/resources/bin/koma" ]] \
    || koma_test_fail "koma binary is missing from the initramfs tree"
[[ -x "$OUTPUT_DIR/mvp-initramfs/linux/resources/bin/koma-selftest" ]] \
    || koma_test_fail "koma-selftest binary is missing from the initramfs tree"

echo "[INFO] building space disk image for $BUILD_ID"
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "$BUILD_ID"

grub-script-check "$STUB_ARTIFACT" || koma_test_fail "grub-script-check rejected the ESP stub"
grub-script-check "$MENU_ARTIFACT" || koma_test_fail "grub-script-check rejected the mutable menu"
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB entries have no automated space selftest argument"

koma_run_qemu "$SERIAL_LOG" "$IMAGE"

koma_check_boot_header "$SERIAL_LOG" "$BUILD_ID"
koma_check_serial "$SERIAL_LOG" "[INFO] running selftest $SELFTEST"
koma_check_serial "$SERIAL_LOG" "[PASS] $SELFTEST"
koma_check_common_log "$SERIAL_LOG"

koma_finish "$SERIAL_LOG"
echo "[PASS] test-qemu-space $BUILD_ID"
echo "[INFO] serial transcript: $SERIAL_LOG"
