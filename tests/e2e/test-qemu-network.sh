#!/usr/bin/env bash
set -Eeuo pipefail

# Phase 4b end-to-end test: boot the same GPT disk image twice and validate the
# unified network stack (D-Bus -> iwd -> NetworkManager), persistent profiles,
# DHCP on the emulated wired NIC, absence of concurrent network daemons, the CA
# bundle and the essential firmware tree.
#
#   boot1: dbus/iwd/NetworkManager are direct children of komad; iwd is
#          restarted after a kill; nmcli creates koma-ethernet with DHCP and
#          writes it under /system/config/NetworkManager/system-connections/;
#          NetworkManager writes DNS to /etc/resolv.conf; the profile hash and
#          a marker are persisted.
#   boot2: the profile file survives byte-for-byte, is active, and the wired
#          interface still receives an IPv4 address.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_ID="${1:-6.18.64-koma.14}"
OUTPUT_DIR="$ROOT/build/output/$BUILD_ID"
IMAGE="${KOMA_NETWORK_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-network.img}"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-network.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-network.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-network-manifest.json"
TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-300}"
SELFTEST="qemu-network-$BUILD_ID"

usage() {
    echo "usage: $0 <build-id>"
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

USERLAND_BASE_MANIFEST="$OUTPUT_DIR/userland-base-manifest.json"
python3 - "$USERLAND_BASE_MANIFEST" <<'PY' || { echo "[FAIL] invalid Phase 4b userland manifest"; exit 1; }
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
    [[ -x "$path" ]] || { echo "[FAIL] Phase 4b binary is missing: $path"; exit 1; }
done
[[ -x "$OUTPUT_DIR/mvp-initramfs/linux/resources/libexec/iwd" ]] \
    || { echo "[FAIL] iwd is missing from the initramfs tree"; exit 1; }
[[ -x "$OUTPUT_DIR/mvp-initramfs/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper" ]] \
    || { echo "[FAIL] D-Bus launch helper is missing from the initramfs tree"; exit 1; }
[[ -s "$OUTPUT_DIR/mvp-initramfs/linux/resources/lib/ssl/certs/ca-certificates.crt" ]] \
    || { echo "[FAIL] CA bundle is missing from the initramfs tree"; exit 1; }
[[ -d "$OUTPUT_DIR/userland-firmware/rtl_nic" ]] \
    || { echo "[FAIL] firmware stash is missing from the build output"; exit 1; }
echo "[INFO] host-side Phase 4b network, CA and firmware artifacts are present"

echo "[INFO] building Phase 4b disk image for $BUILD_ID"
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "$BUILD_ID"

grub-script-check "$STUB_ARTIFACT" \
    || { echo "[FAIL] grub-script-check rejected the ESP stub"; exit 1; }
grub-script-check "$MENU_ARTIFACT" \
    || { echo "[FAIL] grub-script-check rejected the mutable menu"; exit 1; }
grep -q "# Default build: $BUILD_ID" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB menu does not mark $BUILD_ID as default"; exit 1; }
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || { echo "[FAIL] GRUB entries have no automated network selftest argument"; exit 1; }

python3 - "$MANIFEST_ARTIFACT" <<'PY' || { echo "[FAIL] disk manifest lacks Phase 4b base metadata"; exit 1; }
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
base = manifest.get("userland_base", {})
assert base.get("network", {}).get("stack_version"), base
assert base.get("ca_certificates", {}).get("certificate_count", 0) >= 100, base
assert base.get("linux_firmware", {}).get("file_count", 0) > 100, base
PY

QEMU_ACCEL_ARGS=(-accel tcg)
QEMU_CPU_ARGS=(-cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    QEMU_ACCEL_ARGS=(-enable-kvm)
    QEMU_CPU_ARGS=(-cpu host)
fi

QEMU_OVMF_ARGS=()
koma_ovmf_qemu_args "$OUTPUT_DIR/OVMF_VARS_network.fd"
QEMU_OVMF_ARGS=("${KOMA_OVMF_ARGS[@]}")

failures=()
QEMU_STATUS=0

run_network_boot() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-network-serial-$label.log"
    rm -f "$serial_log"
    echo "[INFO] starting QEMU for network $label with $BUILD_ID"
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

check_network_log() {
    local label="$1"
    local serial_log="$OUTPUT_DIR/qemu-network-serial-$label.log"

    check_serial "$serial_log" "[KOMA] GRUB stub loaded"
    check_serial "$serial_log" "[KOMA] loading mutable menu"
    check_serial "$serial_log" "[KOMA] booting $BUILD_ID"
    check_serial "$serial_log" "[INFO] network: dbus ativo (pid"
    check_serial "$serial_log" "[INFO] network: iwd ativo (pid"
    check_serial "$serial_log" "[INFO] network: NetworkManager ativo (pid"
    check_serial "$serial_log" "[INFO] network: iwd pronto no D-Bus"
    check_serial "$serial_log" "[INFO] network: dbus-daemon-launch-helper setuid root com grupo messagebus"
    check_serial "$serial_log" "[INFO] network: nenhum daemon de rede concorrente ativo"
    check_serial "$serial_log" "[INFO] ca-certificates: bundle válido com"
    check_serial "$serial_log" "[INFO] firmware:"
    if [[ "$label" == "boot1" ]]; then
        check_serial "$serial_log" "[INFO] network: iwd reiniciado pelo komad"
        check_serial "$serial_log" "[INFO] network: org.freedesktop.nm_dispatcher ativado pelo D-Bus"
    fi
    check_serial "$serial_log" "[INFO] network: perfil koma-ethernet"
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
    run_network_boot "$label"
    check_network_log "$label"
done

if (( ${#failures[@]} > 0 )); then
    for failure in "${failures[@]}"; do
        echo "[FAIL] $failure"
    done
    for label in boot1 boot2; do
        serial_log="$OUTPUT_DIR/qemu-network-serial-$label.log"
        echo "[INFO] serial transcript ($label): $serial_log"
        grep -aE '\[KOMA\]|komad|network:|ca-certificates|firmware:|nmcli|iwd|NetworkManager|dbus|\[FAIL\]|\[PASS\]' \
            "$serial_log" | tail -120 || true
    done
    exit 1
fi

echo "[PASS] test-qemu-network $BUILD_ID"
echo "[INFO] serial transcripts: $OUTPUT_DIR/qemu-network-serial-boot{1,2}.log"
