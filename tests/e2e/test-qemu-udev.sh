#!/usr/bin/env bash
set -Eeuo pipefail

# Udev/kmod E2E test: boot a disk image through OVMF/GRUB2 with e1000,
# virtio-net-pci and an IDE/PIIX3 controller, then verify that systemd-udevd +
# kmod bind the three drivers automatically, that udevadm info and lsmod reflect
# the loaded modules, and that modprobe resolves only the active Build ID
# offline.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1
# shellcheck source=../../config/versions.env
source "$ROOT/config/versions.env"
export KMOD_VERSION SYSTEMD_VERSION

BUILD_ID="${1:-}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_UDEV_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-udev.img}"
IDE_IMAGE="${KOMA_UDEV_IDE_IMAGE:-$OUTPUT_DIR/koma-udev-ide.img}"
SERIAL_LOG="$OUTPUT_DIR/qemu-udev-serial.log"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-udev.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-udev.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-udev-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-240}"
SELFTEST="qemu-udev-$BUILD_ID"

koma_require_commands sgdisk blkid grub-script-check qemu-system-x86_64 timeout python3 truncate
koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_udev.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID"
USERLAND_MANIFEST="$OUTPUT_DIR/userland-manifest.json"

# Host-side validation: the pinned userland and the loadable module catalog
# must be present before QEMU is started.
python3 - "$USERLAND_MANIFEST" <<'PY' || koma_test_fail "invalid userland manifest"
import json
import os
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
assert manifest["schema_version"] == 1, manifest
assert manifest["kmod"]["version"] == os.environ["KMOD_VERSION"], manifest["kmod"]
assert manifest["systemd"]["version"] == os.environ["SYSTEMD_VERSION"], manifest["systemd"]
assert manifest["systemd"]["udev"]["rules_count"] > 0, manifest["systemd"]
PY

for binary in systemd-udevd udevadm kmod modprobe depmod insmod rmmod lsmod; do
    path="$OUTPUT_DIR/mvp-initramfs/linux/resources/bin/$binary"
    [[ -x "$path" ]] || koma_test_fail "userland binary is missing: $path"
done
[[ -s "$OUTPUT_DIR/mvp-initramfs/linux/resources/lib/libkmod.so.2" ]] \
    || koma_test_fail "libkmod.so.2 is missing from the initramfs tree"
compgen -G "$OUTPUT_DIR/mvp-initramfs/linux/config/udev/rules.d/*.rules" >/dev/null \
    || koma_test_fail "upstream udev rules are missing from the initramfs tree"

for module in e1000 virtio_net ata_piix; do
    if ! find "$OUTPUT_DIR/modules/$BUILD_ID" -type f -name "$module.ko.zst" | grep -q .; then
        koma_test_fail "loadable signed module is missing: $module.ko.zst"
    fi
done
echo "[INFO] host-side udev/kmod artifacts and loadable modules are present"

echo "[INFO] building udev disk image for $BUILD_ID"
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "$BUILD_ID"

python3 - "$MANIFEST_ARTIFACT" <<'PY' || koma_test_fail "disk manifest has no pinned userland metadata"
import json
import os
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
userland = manifest.get("userland")
assert userland, manifest
assert userland["kmod"]["version"] == os.environ["KMOD_VERSION"], userland
assert userland["systemd"]["version"] == os.environ["SYSTEMD_VERSION"], userland
PY

# A small IDE disk forces QEMU's PIIX3 controller to be present so ata_piix can
# be matched and bound by udev; the main root disk remains virtio.
truncate -s 16M "$IDE_IMAGE"

koma_run_qemu "$SERIAL_LOG" "$IMAGE" -drive "file=$IDE_IMAGE,if=ide,format=raw"

koma_check_boot_header "$SERIAL_LOG" "$BUILD_ID"
koma_check_serial "$SERIAL_LOG" "Linux version $BUILD_ID"
koma_check_serial "$SERIAL_LOG" "BOOT_IMAGE=/system/data/koma/builds/$BUILD_ID/vmlinuz"
koma_check_serial "$SERIAL_LOG" "Run /init as init process"
koma_check_serial "$SERIAL_LOG" "[KOMA] switch_root to /linux/resources/bin/komad"
koma_check_serial "$SERIAL_LOG" "[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: systemd-udevd iniciado"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: udevadm trigger --action=add"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: udevadm settle"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: e1000 vinculado a"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: virtio_net vinculado a"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: ata_piix vinculado a"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: lsmod lista e1000, virtio_net e ata_piix"
koma_check_serial "$SERIAL_LOG" "[INFO] udev: catálogo de módulos contém somente $BUILD_ID"
koma_check_serial "$SERIAL_LOG" "[PASS] $SELFTEST"
koma_check_common_log "$SERIAL_LOG"

koma_finish "$SERIAL_LOG"
echo "[PASS] test-qemu-udev $BUILD_ID"
echo "[INFO] serial transcript: $SERIAL_LOG"
