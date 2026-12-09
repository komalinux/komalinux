#!/usr/bin/env bash
set -Eeuo pipefail

# End-to-end userland test: boot the same GPT disk image twice and validate the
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
BUILD_ID="${1:-6.18.64-koma.13}"
SECONDARY_BUILD_ID="${2:-${KOMA_USERLAND_SECONDARY_BUILD_ID:-}}"
OUTPUT_DIR="$ROOT/build/output/$BUILD_ID"
IMAGE="${KOMA_USERLAND_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-userland.img}"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-userland.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-userland.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-userland-manifest.json"
TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-180}"
SELFTEST="qemu-userland-$BUILD_ID"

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

if [[ ! -d "$OUTPUT_DIR" ]]; then
    echo "[FAIL] build output directory is missing: build/output/$BUILD_ID"
    exit 1
fi
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    if [[ ! -d "$ROOT/build/output/$SECONDARY_BUILD_ID" ]]; then
        echo "[FAIL] secondary build output directory is missing: build/output/$SECONDARY_BUILD_ID"
        exit 1
    fi
    if [[ "$SECONDARY_BUILD_ID" == "$BUILD_ID" ]]; then
        echo "[FAIL] secondary build ID must differ from the default build ID"
        exit 1
    fi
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

"$ROOT/scripts/build-initramfs.sh" "$BUILD_ID"
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    "$ROOT/scripts/build-initramfs.sh" "$SECONDARY_BUILD_ID"
fi

echo "[INFO] building Phase 4a disk image (default=$BUILD_ID secondary=${SECONDARY_BUILD_ID:-none})"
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

grub-script-check "$STUB_ARTIFACT" \
    || { echo "[FAIL] grub-script-check rejected the ESP stub"; exit 1; }
grub-script-check "$MENU_ARTIFACT" \
    || { echo "[FAIL] grub-script-check rejected the mutable menu"; exit 1; }
grep -q "# Default build: $BUILD_ID" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB menu does not mark $BUILD_ID as default"; exit 1; }
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB entries have no automated userland selftest argument"; exit 1; }

QEMU_ACCEL_ARGS=(-accel tcg)
QEMU_CPU_ARGS=(-cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    QEMU_ACCEL_ARGS=(-enable-kvm)
    QEMU_CPU_ARGS=(-cpu host)
fi

QEMU_OVMF_ARGS=()
koma_ovmf_qemu_args "$OUTPUT_DIR/OVMF_VARS_userland.fd"
QEMU_OVMF_ARGS=("${KOMA_OVMF_ARGS[@]}")

failures=()
QEMU_STATUS=0

run_userland_boot() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-userland-serial-$label.log"
    rm -f "$serial_log"
    echo "[INFO] starting QEMU for userland $label with $BUILD_ID"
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

check_userland_log() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-userland-serial-$label.log"

    check_serial "$serial_log" "[KOMA] GRUB stub loaded"
    check_serial "$serial_log" "[KOMA] loading mutable menu"
    check_serial "$serial_log" "[KOMA] booting $BUILD_ID"
    check_serial "$serial_log" "[INFO] config: /etc -> /system/config validated"
    check_serial "$serial_log" "[INFO] mounts: /dev/pts (devpts) e /dev/shm (tmpfs) prontos"
    check_serial "$serial_log" "[INFO] sudo-rs: autenticação de koma, sudo -l e execução privilegiada validadas"
    check_serial "$serial_log" "[INFO] tty: supervisão ativa em"
    check_serial "$serial_log" "[INFO] logs: komad, systemd-udevd, kernel"
    check_serial "$serial_log" "[PASS] $SELFTEST $label"
    if [[ "$label" == "boot2" ]]; then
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

for label in boot1 boot2; do
    run_userland_boot "$label"
    check_userland_log "$label"
done

if (( ${#failures[@]} > 0 )); then
    for failure in "${failures[@]}"; do
        echo "[FAIL] $failure"
    done
    for label in boot1 boot2; do
        serial_log="$OUTPUT_DIR/qemu-userland-serial-$label.log"
        echo "[INFO] serial transcript ($label): $serial_log"
        grep -aE '\[KOMA\]|Run /init|komad|config:|userland|sudo-rs|installed builds|mounts:|tty:|logs:|\[FAIL\]|\[PASS\]' \
            "$serial_log" | tail -100 || true
    done
    exit 1
fi

echo "[PASS] test-qemu-userland $BUILD_ID"
echo "[INFO] serial transcripts: $OUTPUT_DIR/qemu-userland-serial-boot{1,2}.log"
