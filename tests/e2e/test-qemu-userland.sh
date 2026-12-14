#!/usr/bin/env bash
set -Eeuo pipefail

# Userland E2E test: boot the same GPT disk image twice and validate the
# image-time /etc baseline, non-root account, sudo-rs, supervised TTYs,
# per-service logs and the base disk/core utilities.
#
#   boot1: /etc -> /system/config; /dev/pts and /dev/shm mounted; koma
#          (UID/GID 1000) belongs to the hardware/admin groups; sudo-rs
#          authenticates koma and allows sudo -l; mkfs/fsck/mount/cfdisk work;
#          agetty on tty1..tty6 is supervised and restarted after a kill;
#          komad/systemd-udevd/kernel logs are separate and rotate by size; a
#          persistent marker and a modified hostname are written.
#   boot2: the hostname and the marker survive a reboot.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1

BUILD_ID="${1:-}"
SECONDARY_BUILD_ID="${2:-${KOMA_USERLAND_SECONDARY_BUILD_ID:-}}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_USERLAND_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-userland.img}"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-userland.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-userland.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-userland-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-180}"
SELFTEST="qemu-userland-$BUILD_ID"

koma_require_commands sgdisk blkid mdir grub-script-check qemu-system-x86_64 timeout python3
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    [[ -d "$ROOT/build/output/$SECONDARY_BUILD_ID" ]] \
        || koma_test_fail "secondary build output directory is missing: build/output/$SECONDARY_BUILD_ID"
    [[ "$SECONDARY_BUILD_ID" != "$BUILD_ID" ]] \
        || koma_test_fail "secondary build ID must differ from the default build ID"
fi

koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_userland.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID" "$SECONDARY_BUILD_ID"

echo "[INFO] building userland disk image (default=$BUILD_ID secondary=${SECONDARY_BUILD_ID:-none})"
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
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB entries have no automated userland selftest argument"

check_userland_log() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-userland-serial-$label.log"

    koma_check_boot_header "$serial_log" "$BUILD_ID"
    koma_check_serial "$serial_log" "[INFO] config: hostname persistente aplicado no kernel"
    koma_check_serial "$serial_log" "[INFO] config: /etc -> /system/config validated"
    koma_check_serial "$serial_log" "[INFO] mounts: /dev/pts (devpts) e /dev/shm (tmpfs) prontos"
    koma_check_serial "$serial_log" "[INFO] sudo-rs: autenticação de koma, sudo -l e execução privilegiada validadas"
    koma_check_serial "$serial_log" "[INFO] tty: supervisão ativa em"
    koma_check_serial "$serial_log" "[INFO] logs: komad, systemd-udevd, kernel"
    koma_check_serial "$serial_log" "[PASS] $SELFTEST $label"
    if [[ "$label" == "boot2" ]]; then
        koma_check_serial "$serial_log" "[PASS] $SELFTEST"
    fi
    koma_check_common_log "$serial_log"
}

for label in boot1 boot2; do
    serial_log="$OUTPUT_DIR/qemu-userland-serial-$label.log"
    koma_run_qemu "$serial_log" "$IMAGE"
    check_userland_log "$label"
done

koma_finish "$OUTPUT_DIR/qemu-userland-serial-boot1.log" "$OUTPUT_DIR/qemu-userland-serial-boot2.log"
echo "[PASS] test-qemu-userland $BUILD_ID"
echo "[INFO] serial transcripts: $OUTPUT_DIR/qemu-userland-serial-boot{1,2}.log"
