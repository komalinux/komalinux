#!/usr/bin/env bash
set -Eeuo pipefail

# Disk boot E2E test: build a GPT disk image, boot it through OVMF and GRUB2,
# and verify that the default installed build starts the kernel + initramfs
# until komad becomes PID 1.
#
# The test image is intentionally separate from the manual image so the manual
# menu keeps its interactive timeout and no koma.selftest argument.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1

BUILD_ID="${1:-}"
SECONDARY_BUILD_ID="${2:-}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_TEST_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-test.img}"
SERIAL_LOG="$OUTPUT_DIR/qemu-disk-serial.log"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-test.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-test.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-test-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-180}"
SELFTEST="qemu-disk-boot-$BUILD_ID"

koma_require_commands sgdisk blkid mdir grub-script-check qemu-system-x86_64 timeout python3
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    [[ -d "$ROOT/build/output/$SECONDARY_BUILD_ID" ]] \
        || koma_test_fail "secondary build output directory is missing: build/output/$SECONDARY_BUILD_ID"
fi

koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_disk_boot.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID" "$SECONDARY_BUILD_ID"

echo "[INFO] building disk image for $BUILD_ID (secondary: ${SECONDARY_BUILD_ID:-none})"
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

partition_rows() {
    LC_ALL=C sgdisk -p "$IMAGE" \
        | awk '/^[[:space:]]*[0-9]+[[:space:]]/ {print $1":"$6":"$7}'
}

partition_field() {
    local number="$1"
    local label="$2"
    LC_ALL=C sgdisk -i "$number" "$IMAGE" \
        | awk -F': *' -v key="$label" '$1 == key { print $2 }'
}

rows="$(partition_rows)"
partition_count="$(printf '%s\n' "$rows" | sed '/^$/d' | wc -l | tr -d '[:space:]')"
[[ "$partition_count" == "2" ]] || koma_test_fail "expected exactly 2 GPT partitions, found $partition_count"
printf '%s\n' "$rows" | grep -q '^1:EF00:KOMA-ESP$' || koma_test_fail "vda1 is not EF00/KOMA-ESP"
printf '%s\n' "$rows" | grep -q '^2:8300:KOMA-ROOT$' || koma_test_fail "vda2 is not 8300/KOMA-ROOT"

esp_start="$(partition_field 1 'First sector' | awk '{print $1}')"
root_start="$(partition_field 2 'First sector' | awk '{print $1}')"
esp_blkid="$(blkid -p -O "$((esp_start * 512))" -o export "$IMAGE")"
root_blkid="$(blkid -p -O "$((root_start * 512))" -o export "$IMAGE")"
grep -qx 'TYPE=vfat' <<<"$esp_blkid" || koma_test_fail "vda1 is not FAT"
grep -qx 'LABEL=KOMA-ESP' <<<"$esp_blkid" || koma_test_fail "vda1 label is not KOMA-ESP"
grep -qx 'TYPE=ext4' <<<"$root_blkid" || koma_test_fail "vda2 is not ext4"
grep -qx 'LABEL=KOMA-ROOT' <<<"$root_blkid" || koma_test_fail "vda2 label is not KOMA-ROOT"

mdir -i "$IMAGE@@$((esp_start * 512))" ::/EFI/BOOT/BOOTX64.EFI >/dev/null \
    || koma_test_fail "EFI/BOOT/BOOTX64.EFI is missing from the ESP"
mdir -i "$IMAGE@@$((esp_start * 512))" ::/EFI/koma/grub.cfg >/dev/null \
    || koma_test_fail "EFI/koma/grub.cfg is missing from the ESP"

grub-script-check "$STUB_ARTIFACT" || koma_test_fail "grub-script-check rejected the ESP stub"
grub-script-check "$MENU_ARTIFACT" || koma_test_fail "grub-script-check rejected the mutable menu"

grep -q "# Default build: $BUILD_ID" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB menu does not mark $BUILD_ID as default"
grep -q "menuentry \"Koma OS $BUILD_ID\"" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB menu has no entry for $BUILD_ID"
grep -q "initrd /system/data/koma/builds/$BUILD_ID/initramfs.cpio.zst$" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB menu does not load initramfs.cpio.zst for $BUILD_ID"
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB entries have no automated selftest argument"
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    grep -q "menuentry \"Koma OS $SECONDARY_BUILD_ID\"" "$MENU_ARTIFACT" \
        || koma_test_fail "GRUB menu has no entry for $SECONDARY_BUILD_ID"
    grep -q "initrd /system/data/koma/builds/$SECONDARY_BUILD_ID/initramfs.cpio.zst$" "$MENU_ARTIFACT" \
        || koma_test_fail "GRUB menu does not load initramfs.cpio.zst for $SECONDARY_BUILD_ID"
fi

check_boot_log() {
    local label="$1"
    local expected_build="$2"
    local serial_log="$3"
    local expected_phase="${4:-$1}"

    koma_check_boot_header "$serial_log" "$expected_build"
    koma_check_serial "$serial_log" "Linux version $expected_build"
    koma_check_serial "$serial_log" "BOOT_IMAGE=/system/data/koma/builds/$expected_build/vmlinuz"
    koma_check_serial "$serial_log" "Run /init as init process"
    koma_check_serial "$serial_log" "[KOMA] mounting KOMA-ROOT UUID="
    koma_check_serial "$serial_log" "[KOMA] mounting KOMA-ESP"
    koma_check_serial "$serial_log" "[KOMA] mounting /system/temp as tmpfs"
    koma_check_serial "$serial_log" "[KOMA] switch_root to /linux/resources/bin/komad"
    koma_check_serial "$serial_log" "[INFO] komad listening on /run/koma/komad.sock"
    koma_check_serial "$serial_log" "[INFO] module signing key for $expected_build validated from /system/data/koma/builds/$expected_build/signing_key.x509"
    koma_check_serial "$serial_log" "[INFO] module catalog: /linux/resources/lib/modules/$expected_build/modules.dep"
    koma_check_serial "$serial_log" "[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido"
    koma_check_serial "$serial_log" "[INFO] findmnt: /linux ext4 rw"
    koma_check_serial "$serial_log" "[INFO] findmnt: /system/temp tmpfs rw"
    koma_check_serial "$serial_log" "[INFO] findmnt /linux: FSTYPE=ext4 OPTIONS=rw"
    koma_check_serial "$serial_log" "[INFO] findmnt /linux/boot/efi: FSTYPE=vfat OPTIONS=ro"
    koma_check_serial "$serial_log" "[INFO] findmnt /system: FSTYPE=ext4 OPTIONS=rw"
    koma_check_serial "$serial_log" "[INFO] findmnt /system/temp: FSTYPE=tmpfs OPTIONS=rw"
    koma_check_serial "$serial_log" "[INFO] findmnt /home: FSTYPE=ext4 OPTIONS=rw"

    if [[ "$expected_phase" == "boot1" ]]; then
        koma_check_serial "$serial_log" "[PASS] $SELFTEST boot1"
    else
        koma_check_serial "$serial_log" "[PASS] $SELFTEST boot2"
        koma_check_serial "$serial_log" "[PASS] $SELFTEST"
    fi
    koma_check_common_log "$serial_log"
}

SERIAL_LOG_BOOT1="$SERIAL_LOG"
SERIAL_LOG_BOOT2="$OUTPUT_DIR/qemu-disk-serial-boot2.log"

koma_run_qemu "$SERIAL_LOG_BOOT1" "$IMAGE"
check_boot_log "boot1" "$BUILD_ID" "$SERIAL_LOG_BOOT1"

BOOT2_BUILD="$BUILD_ID"
BOOT2_PHASE="boot2"
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    # Build a second image from the same primary /linux userland but with the
    # secondary build as the GRUB default. This proves that the shared /linux
    # tree and the per-build module catalog work for the secondary entry.
    SECONDARY_IMAGE="$OUTPUT_DIR/koma-disk-test-secondary.img"
    SECONDARY_MANIFEST="$OUTPUT_DIR/koma-disk-test-secondary-manifest.json"
    SECONDARY_STUB="$OUTPUT_DIR/koma-grub-stub-test-secondary.cfg"
    SECONDARY_MENU="$OUTPUT_DIR/koma-grub-menu-test-secondary.cfg"
    KOMA_DISK_IMAGE="$SECONDARY_IMAGE" \
    KOMA_DISK_MANIFEST="$SECONDARY_MANIFEST" \
    KOMA_GRUB_STUB_OUT="$SECONDARY_STUB" \
    KOMA_GRUB_MENU_OUT="$SECONDARY_MENU" \
    KOMA_GRUB_TIMEOUT=0 \
    KOMA_GRUB_DEFAULT_BUILD="$SECONDARY_BUILD_ID" \
    KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
        "$ROOT/scripts/build-disk-image.sh" "${builder_args[@]}"
    grep -q "# Default build: $SECONDARY_BUILD_ID" "$SECONDARY_MENU" \
        || koma_test_fail "secondary GRUB menu does not default to $SECONDARY_BUILD_ID"
    IMAGE="$SECONDARY_IMAGE"
    BOOT2_BUILD="$SECONDARY_BUILD_ID"
    BOOT2_PHASE="boot1"
fi
koma_run_qemu "$SERIAL_LOG_BOOT2" "$IMAGE"
check_boot_log "boot2" "$BOOT2_BUILD" "$SERIAL_LOG_BOOT2" "$BOOT2_PHASE"

koma_finish "$SERIAL_LOG_BOOT1" "$SERIAL_LOG_BOOT2"
echo "[PASS] test-qemu-disk-boot $BUILD_ID (boot1) / ${BOOT2_BUILD} (boot2)"
echo "[INFO] serial transcript (boot 1): $SERIAL_LOG_BOOT1"
echo "[INFO] serial transcript (boot 2): $SERIAL_LOG_BOOT2"
