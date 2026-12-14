#!/usr/bin/env bash
set -Eeuo pipefail

# Phase 2C APT E2E test: boot a disk image whose root filesystem was produced
# by mmdebstrap and apt/dpkg, then exercise the local repository, package
# install/remove/upgrade, dpkg --verify and the canonical symlink layout.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1

BUILD_ID="${1:-}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_APT_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-apt.img}"
SERIAL_LOG="$OUTPUT_DIR/qemu-apt-serial.log"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-apt.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-apt.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-apt-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-300}"
SELFTEST="qemu-apt-$BUILD_ID"

koma_require_commands sgdisk blkid grub-script-check qemu-system-x86_64 timeout python3
koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_apt.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID"

echo "[INFO] building Phase 2C apt disk image for $BUILD_ID"
KOMA_TEST_IMAGE=1 \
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
    || koma_test_fail "GRUB entries have no automated apt selftest argument"

python3 - "$MANIFEST_ARTIFACT" "$BUILD_ID" <<'PY' || koma_test_fail "invalid Phase 2C rootfs manifest"
import json
import sys

manifest_path, build_id = sys.argv[1:]
with open(manifest_path, encoding="utf-8") as handle:
    manifest = json.load(handle)

rootfs = manifest.get("rootfs")
assert rootfs, manifest
assert rootfs.get("test_image") is True, rootfs
assert build_id in rootfs.get("builds", []), rootfs
packages = rootfs.get("packages", {})
assert packages.get("koma-base"), rootfs
assert packages.get("koma"), rootfs
assert packages.get("komad"), rootfs
assert packages.get("komasys"), rootfs
assert packages.get("koma-tests"), rootfs
assert rootfs.get("apt_key_fingerprint"), rootfs
assert not packages.get("systemd"), rootfs
PY
echo "[INFO] host-side Phase 2C rootfs manifest is consistent"

koma_run_qemu "$SERIAL_LOG" "$IMAGE"

koma_check_boot_header "$SERIAL_LOG" "$BUILD_ID"
koma_check_serial "$SERIAL_LOG" "[INFO] running selftest $SELFTEST"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: canonical root symlinks preservados"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: merged-usr alinhado (bin, sbin, lib e lib64)"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: pacotes Koma instalados e systemd ausente"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: repositório local, chave e identidade validados"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: apt-get update local concluído"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: install/remove/install de koma-tests validado"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: apt-get upgrade local concluído"
koma_check_serial "$SERIAL_LOG" "[INFO] apt: dpkg --verify e symlinks preservados após as operações"
koma_check_serial "$SERIAL_LOG" "[PASS] $SELFTEST"
koma_check_common_log "$SERIAL_LOG"

koma_finish "$SERIAL_LOG"
echo "[PASS] test-qemu-apt $BUILD_ID"
echo "[INFO] serial transcript: $SERIAL_LOG"
