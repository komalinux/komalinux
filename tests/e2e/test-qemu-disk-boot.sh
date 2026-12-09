#!/usr/bin/env bash
set -Eeuo pipefail

# Phase 3a end-to-end test: build a GPT disk image, boot it through OVMF and
# GRUB2, and verify that the default installed-build entry starts the kernel +
# initramfs until komad becomes PID 1.
#
# The test image is intentionally separate from the manual image so that the
# manual menu keeps its interactive timeout and no koma.selftest argument.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_ID="${1:-6.18.64-koma.12}"
SECONDARY_BUILD_ID="${2:-}"
OUTPUT_DIR="$ROOT/build/output/$BUILD_ID"
IMAGE="${KOMA_TEST_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-test.img}"
SERIAL_LOG="$OUTPUT_DIR/qemu-disk-serial.log"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-test.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-test.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-test-manifest.json"
TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-180}"
SELFTEST="qemu-disk-boot-$BUILD_ID"

usage() {
    echo "usage: $0 <build-id> [secondary-build-id]"
}

if [[ "${BUILD_ID}" == "--help" || "${BUILD_ID}" == "-h" ]]; then
    usage
    exit 0
fi

for command in sgdisk blkid mdir grub-script-check qemu-system-x86_64 timeout python3; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "[FAIL] required command is missing: $command"
        exit 1
    fi
done

if [[ ! -d "$ROOT/build/output/$BUILD_ID" ]]; then
    echo "[FAIL] build output directory is missing: build/output/$BUILD_ID"
    exit 1
fi

# shellcheck source=../../scripts/lib/ovmf.sh
source "$ROOT/scripts/lib/ovmf.sh"
koma_resolve_ovmf
if [[ -n "$KOMA_OVMF_CODE" ]]; then
    echo "[INFO] using OVMF code: $KOMA_OVMF_CODE"
    echo "[INFO] using OVMF vars: $KOMA_OVMF_VARS"
else
    echo "[INFO] using OVMF firmware: $KOMA_OVMF_BIOS"
fi

# Rebuild the initramfs so the disk image always embeds the current stage-1
# init (mount, switch_root and the definitive root) instead of a stale tree.
"$ROOT/scripts/build-initramfs.sh" "$BUILD_ID"
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    "$ROOT/scripts/build-initramfs.sh" "$SECONDARY_BUILD_ID"
fi

echo "[INFO] building Phase 3a disk image for $BUILD_ID (secondary: ${SECONDARY_BUILD_ID:-none})"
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
if [[ "$partition_count" != "2" ]]; then
    echo "[FAIL] expected exactly 2 GPT partitions, found $partition_count"
    exit 1
fi
if ! printf '%s\n' "$rows" | grep -q '^1:EF00:KOMA-ESP$'; then
    echo "[FAIL] vda1 is not EF00/KOMA-ESP"
    exit 1
fi
if ! printf '%s\n' "$rows" | grep -q '^2:8300:KOMA-ROOT$'; then
    echo "[FAIL] vda2 is not 8300/KOMA-ROOT"
    exit 1
fi

esp_start="$(partition_field 1 'First sector' | awk '{print $1}')"
root_start="$(partition_field 2 'First sector' | awk '{print $1}')"
esp_blkid="$(blkid -p -O "$((esp_start * 512))" -o export "$IMAGE")"
root_blkid="$(blkid -p -O "$((root_start * 512))" -o export "$IMAGE")"
grep -qx 'TYPE=vfat' <<<"$esp_blkid" || { echo "[FAIL] vda1 is not FAT"; exit 1; }
grep -qx 'LABEL=KOMA-ESP' <<<"$esp_blkid" || { echo "[FAIL] vda1 label is not KOMA-ESP"; exit 1; }
grep -qx 'TYPE=ext4' <<<"$root_blkid" || { echo "[FAIL] vda2 is not ext4"; exit 1; }
grep -qx 'LABEL=KOMA-ROOT' <<<"$root_blkid" || { echo "[FAIL] vda2 label is not KOMA-ROOT"; exit 1; }

mdir -i "$IMAGE@@$((esp_start * 512))" ::/EFI/BOOT/BOOTX64.EFI >/dev/null \
    || { echo "[FAIL] EFI/BOOT/BOOTX64.EFI is missing from the ESP"; exit 1; }
mdir -i "$IMAGE@@$((esp_start * 512))" ::/EFI/koma/grub.cfg >/dev/null \
    || { echo "[FAIL] EFI/koma/grub.cfg is missing from the ESP"; exit 1; }

grub-script-check "$STUB_ARTIFACT" \
    || { echo "[FAIL] grub-script-check rejected the ESP stub"; exit 1; }
grub-script-check "$MENU_ARTIFACT" \
    || { echo "[FAIL] grub-script-check rejected the mutable menu"; exit 1; }

grep -q "# Default build: $BUILD_ID" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB menu does not mark $BUILD_ID as default"; exit 1; }
grep -q "menuentry \"Koma OS $BUILD_ID\"" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB menu has no entry for $BUILD_ID"; exit 1; }
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB entries have no automated selftest argument"; exit 1; }
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    grep -q "menuentry \"Koma OS $SECONDARY_BUILD_ID\"" "$MENU_ARTIFACT" \
        || { echo "[FAIL] GRUB menu has no entry for $SECONDARY_BUILD_ID"; exit 1; }
fi

QEMU_ACCEL_ARGS=(-accel tcg)
QEMU_CPU_ARGS=(-cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    QEMU_ACCEL_ARGS=(-enable-kvm)
    QEMU_CPU_ARGS=(-cpu host)
fi

QEMU_OVMF_ARGS=()
koma_ovmf_qemu_args "$OUTPUT_DIR/OVMF_VARS_test.fd"
QEMU_OVMF_ARGS=("${KOMA_OVMF_ARGS[@]}")

failures=()
QEMU_STATUS=0

run_disk_boot() {
    local label="$1"
    local serial_log="$2"
    local expected_build="$3"
    rm -f "$serial_log"
    echo "[INFO] starting QEMU with OVMF for $expected_build ($label)"
    set +e
    timeout --signal=TERM --kill-after=10s "${TIMEOUT_SECONDS}s" \
        qemu-system-x86_64 \
        "${QEMU_ACCEL_ARGS[@]}" \
        "${QEMU_CPU_ARGS[@]}" \
        "${QEMU_OVMF_ARGS[@]}" \
        -m 1024M \
        -smp 2 \
        -display none \
        -monitor none \
        -serial "file:$serial_log" \
        -no-reboot \
        -drive "file=$IMAGE,if=virtio,format=raw" \
        -netdev "user,id=koma0" \
        -device "e1000,netdev=koma0" \
        -netdev "user,id=koma1" \
        -device "virtio-net-pci,netdev=koma1" \
        </dev/null >/dev/null 2>&1
    QEMU_STATUS=$?
    set -e
}

check_serial() {
    local serial_log="$1"
    local marker="$2"
    if ! grep -aqF "$marker" "$serial_log"; then
        failures+=("$(basename "$serial_log"): missing serial marker: $marker")
    fi
}

check_boot_log() {
    local label="$1"
    local expected_build="$2"
    local serial_log="$3"
    local expected_phase="${4:-$1}"

    check_serial "$serial_log" "[KOMA] GRUB stub loaded"
    check_serial "$serial_log" "[KOMA] loading mutable menu"
    check_serial "$serial_log" "[KOMA] booting $expected_build"
    check_serial "$serial_log" "Linux version $expected_build"
    check_serial "$serial_log" "BOOT_IMAGE=/system/data/koma/builds/$expected_build/vmlinuz"
    check_serial "$serial_log" "Run /init as init process"
    check_serial "$serial_log" "[KOMA] mounting KOMA-ROOT UUID="
    check_serial "$serial_log" "[KOMA] mounting KOMA-ESP"
    check_serial "$serial_log" "[KOMA] mounting /system/temp as tmpfs"
    check_serial "$serial_log" "[KOMA] switch_root to /linux/resources/bin/komad"
    check_serial "$serial_log" "[INFO] komad listening on /run/koma/komad.sock"
    check_serial "$serial_log" "[INFO] module signing key for $expected_build validated from /system/data/koma/builds/$expected_build/signing_key.x509"
    check_serial "$serial_log" "[INFO] module catalog: /linux/resources/lib/modules/$expected_build/modules.dep"
    check_serial "$serial_log" "[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido"
    check_serial "$serial_log" "[INFO] findmnt: /linux ext4 rw"
    check_serial "$serial_log" "[INFO] findmnt: /system/temp tmpfs rw"
    check_serial "$serial_log" "[INFO] findmnt /linux: FSTYPE=ext4 OPTIONS=rw"
    check_serial "$serial_log" "[INFO] findmnt /linux/boot/efi: FSTYPE=vfat OPTIONS=ro"
    check_serial "$serial_log" "[INFO] findmnt /system: FSTYPE=ext4 OPTIONS=rw"
    check_serial "$serial_log" "[INFO] findmnt /system/temp: FSTYPE=tmpfs OPTIONS=rw"
    check_serial "$serial_log" "[INFO] findmnt /home: FSTYPE=ext4 OPTIONS=rw"

    if [[ "$expected_phase" == "boot1" ]]; then
        check_serial "$serial_log" "[PASS] $SELFTEST boot1"
    else
        check_serial "$serial_log" "[PASS] $SELFTEST boot2"
        check_serial "$serial_log" "[PASS] $SELFTEST"
    fi

    if grep -aqF "[FAIL]" "$serial_log"; then
        failures+=("$(basename "$serial_log"): serial log contains [FAIL]")
    fi
    if grep -aqE 'Kernel panic|Cannot open root device|VFS: Unable to mount root|overlayfs:' "$serial_log"; then
        failures+=("$(basename "$serial_log"): serial log contains a kernel/root/overlayfs failure")
    fi
    if [[ "$QEMU_STATUS" -eq 124 || "$QEMU_STATUS" -eq 137 ]]; then
        failures+=("$(basename "$serial_log"): QEMU timed out after ${TIMEOUT_SECONDS}s")
    elif [[ "$QEMU_STATUS" -ne 0 ]]; then
        failures+=("$(basename "$serial_log"): QEMU exited with status $QEMU_STATUS")
    fi
}

SERIAL_LOG_BOOT1="$SERIAL_LOG"
SERIAL_LOG_BOOT2="$OUTPUT_DIR/qemu-disk-serial-boot2.log"

run_disk_boot "boot1" "$SERIAL_LOG_BOOT1" "$BUILD_ID"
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
        || { echo "[FAIL] secondary GRUB menu does not default to $SECONDARY_BUILD_ID"; exit 1; }
    IMAGE="$SECONDARY_IMAGE"
    BOOT2_BUILD="$SECONDARY_BUILD_ID"
    BOOT2_PHASE="boot1"
fi
run_disk_boot "boot2" "$SERIAL_LOG_BOOT2" "$BOOT2_BUILD"
check_boot_log "boot2" "$BOOT2_BUILD" "$SERIAL_LOG_BOOT2" "$BOOT2_PHASE"

if (( ${#failures[@]} > 0 )); then
    for failure in "${failures[@]}"; do
        echo "[FAIL] $failure"
    done
    for serial_log in "$SERIAL_LOG_BOOT1" "$SERIAL_LOG_BOOT2"; do
        echo "[INFO] serial transcript: $serial_log"
        grep -aE '\[KOMA\]|Run /init|komad|module catalog|module signing key|Kernel panic|Cannot open root|overlayfs:|\[FAIL\]' "$serial_log" | tail -40 || true
    done
    exit 1
fi

echo "[PASS] test-qemu-disk-boot $BUILD_ID (boot1) / ${BOOT2_BUILD} (boot2)"
echo "[INFO] serial transcript (boot 1): $SERIAL_LOG_BOOT1"
echo "[INFO] serial transcript (boot 2): $SERIAL_LOG_BOOT2"
