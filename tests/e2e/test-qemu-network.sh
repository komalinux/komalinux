#!/usr/bin/env bash
set -Eeuo pipefail

# Network E2E test: boot the same GPT disk image twice and validate the unified
# network stack (D-Bus -> iwd -> NetworkManager), persistent profiles, DHCP on
# the emulated wired NIC, absence of concurrent network daemons, the CA bundle
# and the essential firmware tree.
#
#   boot1: dbus/iwd/NetworkManager are direct children of komad; iwd is
#          restarted after a kill; nmcli creates koma-ethernet with DHCP and
#          writes it under /system/config/NetworkManager/system-connections/;
#          NetworkManager writes DNS to /etc/resolv.conf; the profile hash and
#          a marker are persisted.
#   boot2: the profile file survives byte-for-byte, is active, and the wired
#          interface still receives an IPv4 address.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"
export KOMA_TEST_IMAGE=1

BUILD_ID="${1:-}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_NETWORK_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-network.img}"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-network.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-network.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-network-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-300}"
SELFTEST="qemu-network-$BUILD_ID"

koma_require_commands sgdisk blkid mdir grub-script-check qemu-system-x86_64 timeout python3
koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_network.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID"

USERLAND_BASE_MANIFEST="$OUTPUT_DIR/userland-base-manifest.json"
python3 - "$USERLAND_BASE_MANIFEST" <<'PY' || koma_test_fail "invalid userland base manifest"
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)

network = manifest.get("network", {})
assert network.get("dbus", {}).get("version"), manifest
assert network.get("dbus", {}).get("launch_helper"), manifest
assert network.get("dbus", {}).get("launch_helper_sha256"), manifest
assert network.get("network_manager", {}).get("version"), manifest
assert network.get("iwd", {}).get("version"), manifest
assert "dbus-daemon" in network.get("binaries", {}), network
assert "NetworkManager" in network.get("binaries", {}), network
assert "nmcli" in network.get("binaries", {}), network
assert "iwd" in network.get("binaries", {}), network

ca = manifest.get("ca_certificates", {})
assert ca.get("certificate_count", 0) >= 100, ca
assert ca.get("bundle_sha256"), ca

firmware = manifest.get("linux_firmware", {})
assert firmware.get("file_count", 0) > 100, firmware
assert "rtl_nic/rtl8168h-2.fw" in firmware.get("essential", []), firmware
PY

for binary in dbus-daemon dbus-send NetworkManager nmcli iwctl; do
    path="$OUTPUT_DIR/mvp-initramfs/linux/resources/bin/$binary"
    [[ -x "$path" ]] || koma_test_fail "network binary is missing: $path"
done
[[ -x "$OUTPUT_DIR/mvp-initramfs/linux/resources/libexec/iwd" ]] \
    || koma_test_fail "iwd is missing from the initramfs tree"
[[ -x "$OUTPUT_DIR/mvp-initramfs/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper" ]] \
    || koma_test_fail "D-Bus launch helper is missing from the initramfs tree"
[[ -s "$OUTPUT_DIR/mvp-initramfs/linux/resources/lib/ssl/certs/ca-certificates.crt" ]] \
    || koma_test_fail "CA bundle is missing from the initramfs tree"
[[ -d "$OUTPUT_DIR/userland-firmware/rtl_nic" ]] \
    || koma_test_fail "firmware stash is missing from the build output"
echo "[INFO] host-side network, CA and firmware artifacts are present"

echo "[INFO] building network disk image for $BUILD_ID"
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "$BUILD_ID"

grub-script-check "$STUB_ARTIFACT" || koma_test_fail "grub-script-check rejected the ESP stub"
grub-script-check "$MENU_ARTIFACT" || koma_test_fail "grub-script-check rejected the mutable menu"
grep -q "# Default build: $BUILD_ID" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB menu does not mark $BUILD_ID as default"
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB entries have no automated network selftest argument"

python3 - "$MANIFEST_ARTIFACT" <<'PY' || koma_test_fail "disk manifest lacks base metadata"
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
base = manifest.get("userland_base", {})
assert base.get("network", {}).get("stack_version"), base
assert base.get("ca_certificates", {}).get("certificate_count", 0) >= 100, base
assert base.get("linux_firmware", {}).get("file_count", 0) > 100, base
PY

check_network_log() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-network-serial-$label.log"

    koma_check_boot_header "$serial_log" "$BUILD_ID"
    koma_check_serial "$serial_log" "[INFO] network: dbus ativo (pid"
    koma_check_serial "$serial_log" "[INFO] network: iwd ativo (pid"
    koma_check_serial "$serial_log" "[INFO] network: NetworkManager ativo (pid"
    koma_check_serial "$serial_log" "[INFO] network: iwd pronto no D-Bus"
    koma_check_serial "$serial_log" "[INFO] network: dbus-daemon-launch-helper setuid root com grupo messagebus"
    koma_check_serial "$serial_log" "[INFO] network: nenhum daemon de rede concorrente ativo"
    koma_check_serial "$serial_log" "[INFO] ca-certificates: bundle válido com"
    koma_check_serial "$serial_log" "[INFO] firmware:"
    if [[ "$label" == "boot1" ]]; then
        koma_check_serial "$serial_log" "[INFO] network: iwd reiniciado pelo komad"
        koma_check_serial "$serial_log" "[INFO] network: org.freedesktop.nm_dispatcher ativado pelo D-Bus"
    fi
    koma_check_serial "$serial_log" "[INFO] network: perfil koma-ethernet"
    koma_check_serial "$serial_log" "[PASS] $SELFTEST $label"
    if [[ "$label" == "boot2" ]]; then
        koma_check_serial "$serial_log" "[PASS] $SELFTEST"
    fi
    koma_check_common_log "$serial_log"
}

for label in boot1 boot2; do
    serial_log="$OUTPUT_DIR/qemu-network-serial-$label.log"
    koma_run_qemu "$serial_log" "$IMAGE"
    check_network_log "$label"
done

koma_finish "$OUTPUT_DIR/qemu-network-serial-boot1.log" "$OUTPUT_DIR/qemu-network-serial-boot2.log"
echo "[PASS] test-qemu-network $BUILD_ID"
echo "[INFO] serial transcripts: $OUTPUT_DIR/qemu-network-serial-boot{1,2}.log"
