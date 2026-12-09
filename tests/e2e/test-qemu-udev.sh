#!/usr/bin/env bash
set -Eeuo pipefail

# Phase 3c end-to-end test: boot a Phase 3a/3b disk image through OVMF/GRUB2
# with e1000, virtio-net-pci and an IDE/PIIX3 controller, then verify that
# systemd-udevd + kmod bind the three drivers automatically, that udevadm info
# and lsmod reflect the loaded modules, and that modprobe resolves only the
# active Build ID offline.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_ID="${1:-6.18.64-koma.13}"
OUTPUT_DIR="$ROOT/build/output/$BUILD_ID"
IMAGE="${KOMA_UDEV_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-udev.img}"
IDE_IMAGE="${KOMA_UDEV_IDE_IMAGE:-$OUTPUT_DIR/koma-udev-ide.img}"
SERIAL_LOG="$OUTPUT_DIR/qemu-udev-serial.log"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-udev.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-udev.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-udev-manifest.json"
TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-240}"
SELFTEST="qemu-udev-$BUILD_ID"

usage() {
    echo "usage: $0 <build-id>"
}

if [[ "${BUILD_ID}" == "--help" || "${BUILD_ID}" == "-h" ]]; then
    usage
    exit 0
fi

for command in sgdisk blkid grub-script-check qemu-system-x86_64 timeout python3 truncate; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "[FAIL] required command is missing: $command"
        exit 1
    fi
done

if [[ ! -d "$OUTPUT_DIR" ]]; then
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

"$ROOT/scripts/build-initramfs.sh" "$BUILD_ID"
USERLAND_MANIFEST="$OUTPUT_DIR/userland-manifest.json"

# Host-side validation: the pinned userland and the loadable module catalog
# must be present before QEMU is started.
python3 - "$USERLAND_MANIFEST" <<'PY' || { echo "[FAIL] invalid userland manifest"; exit 1; }
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
assert manifest["schema_version"] == 1, manifest
assert manifest["kmod"]["version"] == "34.4", manifest["kmod"]
assert manifest["systemd"]["version"] == "256.7", manifest["systemd"]
assert manifest["systemd"]["udev"]["rules_count"] > 0, manifest["systemd"]
PY

for binary in systemd-udevd udevadm kmod modprobe depmod insmod rmmod lsmod; do
    path="$OUTPUT_DIR/mvp-initramfs/linux/resources/bin/$binary"
    [[ -x "$path" ]] || { echo "[FAIL] userland binary is missing: $path"; exit 1; }
done
[[ -s "$OUTPUT_DIR/mvp-initramfs/linux/resources/lib/libkmod.so.2" ]] \
    || { echo "[FAIL] libkmod.so.2 is missing from the initramfs tree"; exit 1; }
compgen -G "$OUTPUT_DIR/mvp-initramfs/linux/config/udev/rules.d/*.rules" >/dev/null \
    || { echo "[FAIL] upstream udev rules are missing from the initramfs tree"; exit 1; }

for module in e1000 virtio_net ata_piix; do
    if ! find "$OUTPUT_DIR/modules/$BUILD_ID" -type f -name "$module.ko.zst" | grep -q .; then
        echo "[FAIL] loadable signed module is missing: $module.ko.zst"
        exit 1
    fi
done
echo "[INFO] host-side udev/kmod artifacts and loadable modules are present"

echo "[INFO] building Phase 3c disk image for $BUILD_ID"
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "$BUILD_ID"

python3 - "$MANIFEST_ARTIFACT" <<'PY' || { echo "[FAIL] disk manifest has no pinned userland metadata"; exit 1; }
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
userland = manifest.get("userland")
assert userland, manifest
assert userland["kmod"]["version"] == "34.4", userland
assert userland["systemd"]["version"] == "256.7", userland
PY

QEMU_ACCEL_ARGS=(-accel tcg)
QEMU_CPU_ARGS=(-cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    QEMU_ACCEL_ARGS=(-enable-kvm)
    QEMU_CPU_ARGS=(-cpu host)
fi

QEMU_OVMF_ARGS=()
koma_ovmf_qemu_args "$OUTPUT_DIR/OVMF_VARS_udev.fd"
QEMU_OVMF_ARGS=("${KOMA_OVMF_ARGS[@]}")

# A small IDE disk forces QEMU's PIIX3 controller to be present so ata_piix can
# be matched and bound by udev; the main root disk remains virtio.
truncate -s 16M "$IDE_IMAGE"

failures=()
QEMU_STATUS=0
rm -f "$SERIAL_LOG"
echo "[INFO] starting QEMU with OVMF, e1000, virtio-net-pci and ata_piix"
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
    -serial "file:$SERIAL_LOG" \
    -no-reboot \
    -drive "file=$IMAGE,if=virtio,format=raw" \
    -drive "file=$IDE_IMAGE,if=ide,format=raw" \
    -netdev "user,id=koma0" \
    -device "e1000,netdev=koma0" \
    -netdev "user,id=koma1" \
    -device "virtio-net-pci,netdev=koma1" \
    </dev/null >/dev/null 2>&1
QEMU_STATUS=$?
set -e

check_serial() {
    local marker="$1"
    if ! grep -aqF "$marker" "$SERIAL_LOG"; then
        failures+=("missing serial marker: $marker")
    fi
}

check_serial "[KOMA] GRUB stub loaded"
check_serial "[KOMA] booting $BUILD_ID"
check_serial "Linux version $BUILD_ID"
check_serial "BOOT_IMAGE=/system/data/koma/builds/$BUILD_ID/vmlinuz"
check_serial "Run /init as init process"
check_serial "[KOMA] switch_root to /linux/resources/bin/komad"
check_serial "[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido"
check_serial "[INFO] udev: systemd-udevd iniciado"
check_serial "[INFO] udev: udevadm trigger --action=add"
check_serial "[INFO] udev: udevadm settle"
check_serial "[INFO] udev: e1000 vinculado a"
check_serial "[INFO] udev: virtio_net vinculado a"
check_serial "[INFO] udev: ata_piix vinculado a"
check_serial "[INFO] udev: lsmod lista e1000, virtio_net e ata_piix"
check_serial "[INFO] udev: catálogo de módulos contém somente $BUILD_ID"
check_serial "[PASS] $SELFTEST"

if grep -aqF "[FAIL]" "$SERIAL_LOG"; then
    failures+=("serial log contains [FAIL]")
fi
if grep -aqE 'Kernel panic|Cannot open root device|VFS: Unable to mount root|overlayfs:|module verification failed|modprobe: FATAL' "$SERIAL_LOG"; then
    failures+=("serial log contains a kernel/module/overlayfs failure")
fi
if [[ "$QEMU_STATUS" -eq 124 || "$QEMU_STATUS" -eq 137 ]]; then
    failures+=("QEMU timed out after ${TIMEOUT_SECONDS}s")
elif [[ "$QEMU_STATUS" -ne 0 ]]; then
    failures+=("QEMU exited with status $QEMU_STATUS")
fi

if (( ${#failures[@]} > 0 )); then
    for failure in "${failures[@]}"; do
        echo "[FAIL] $failure"
    done
    echo "[INFO] serial transcript: $SERIAL_LOG"
    grep -aE '\[KOMA\]|Run /init|komad|udev|e1000|virtio|ata_piix|modprobe|Kernel panic|overlayfs:|\[FAIL\]' "$SERIAL_LOG" | tail -80 || true
    exit 1
fi

echo "[PASS] test-qemu-udev $BUILD_ID"
echo "[INFO] serial transcript: $SERIAL_LOG"
