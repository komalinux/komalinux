#!/usr/bin/env bash
set -Eeuo pipefail

# State E2E test: boot the same GPT disk image twice and verify that the active
# build, the installed-build list and the GRUB menu stay consistent.
#
#   boot1: komasys status/builds report the active build; the GRUB menu lists
#          every installed build; /linux, /system and /home are writable.
#   boot2: the same state is preserved after a reboot.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1

BUILD_ID="${1:-}"
SECONDARY_BUILD_ID="${2:-${KOMA_STATE_SECONDARY_BUILD_ID:-}}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_STATE_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-state.img}"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-state.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-state.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-state-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-180}"
SELFTEST="qemu-state-$BUILD_ID"

koma_require_commands sgdisk blkid mdir grub-script-check qemu-system-x86_64 timeout python3
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    [[ -d "$ROOT/build/output/$SECONDARY_BUILD_ID" ]] \
        || koma_test_fail "secondary build output directory is missing: build/output/$SECONDARY_BUILD_ID"
    [[ "$SECONDARY_BUILD_ID" != "$BUILD_ID" ]] \
        || koma_test_fail "secondary build ID must differ from the default build ID"
fi

koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_state.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID" "$SECONDARY_BUILD_ID"

echo "[INFO] building state disk image (default=$BUILD_ID secondary=${SECONDARY_BUILD_ID:-none})"
builder_args=("$BUILD_ID")
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    builder_args+=("$SECONDARY_BUILD_ID")
fi
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "${builder_args[@]}"

grub-script-check "$STUB_ARTIFACT" || koma_test_fail "grub-script-check rejected the ESP stub"
grub-script-check "$MENU_ARTIFACT" || koma_test_fail "grub-script-check rejected the mutable menu"
grep -q "# Default build: $BUILD_ID" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB menu does not mark $BUILD_ID as default"
grep -q "menuentry \"Koma OS $BUILD_ID\"" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB menu has no entry for $BUILD_ID"
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    grep -q "menuentry \"Koma OS $SECONDARY_BUILD_ID\"" "$MENU_ARTIFACT" \
        || koma_test_fail "GRUB menu has no entry for $SECONDARY_BUILD_ID"
    grep -q "# Installed builds:.*$SECONDARY_BUILD_ID" "$MENU_ARTIFACT" \
        || koma_test_fail "GRUB menu does not list $SECONDARY_BUILD_ID as installed"
fi

check_state_log() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-state-serial-$label.log"

    koma_check_boot_header "$serial_log" "$BUILD_ID"
    koma_check_serial "$serial_log" "[INFO] state selftest phase: $label"
    koma_check_serial "$serial_log" "[PASS] $SELFTEST $label"
    if [[ "$label" == "boot2" ]]; then
        koma_check_serial "$serial_log" "[PASS] $SELFTEST"
    fi
    koma_check_common_log "$serial_log"
}

for label in boot1 boot2; do
    serial_log="$OUTPUT_DIR/qemu-state-serial-$label.log"
    koma_run_qemu "$serial_log" "$IMAGE"
    check_state_log "$label"
done

koma_finish "$OUTPUT_DIR/qemu-state-serial-boot1.log" "$OUTPUT_DIR/qemu-state-serial-boot2.log"
echo "[PASS] test-qemu-state $BUILD_ID"
echo "[INFO] serial transcripts: $OUTPUT_DIR/qemu-state-serial-boot{1,2}.log"
