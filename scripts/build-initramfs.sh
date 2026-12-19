#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Koma stage-1 initramfs and the reusable userland tree.
#
# The resulting tree under build/output/<build-id>/mvp-initramfs/ is the single
# source of the system userland: build-disk-image.sh copies it into the ext4
# root and adds the firmware stash, while a direct -kernel boot uses the
# zstd-compressed cpio (CONFIG_RD_ZSTD=y). Only the compressed initramfs is kept
# as a build artifact; it is what the kernel package ships.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_ID="${1:-}"
OUTPUT_DIR="$ROOT/build/output/$BUILD_ID"
INITRAMFS_DIR="$OUTPUT_DIR/mvp-initramfs"
INITRAMFS_CPIO="$OUTPUT_DIR/initramfs.cpio.tmp"
INITRAMFS="$OUTPUT_DIR/initramfs.cpio.zst"
ZSTD_LEVEL="${KOMA_INITRAMFS_ZSTD_LEVEL:-19}"
ZSTD_THREADS="${KOMA_INITRAMFS_ZSTD_THREADS:-0}"

usage() {
    echo "usage: $0 <build-id>"
}

if [[ -z "$BUILD_ID" || "$BUILD_ID" == "--help" || "$BUILD_ID" == "-h" ]]; then
    usage
    [[ -n "$BUILD_ID" ]] && exit 0
    exit 2
fi

for command in cargo busybox cpio zstd; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "[FAIL] required command is missing: $command"
        exit 1
    fi
done

if ! rustup target list --installed | grep -qx "x86_64-unknown-linux-musl"; then
    echo "[FAIL] Rust target is missing: x86_64-unknown-linux-musl"
    exit 1
fi

if [[ ! -f "$OUTPUT_DIR/vmlinuz" || ! -f "$OUTPUT_DIR/modules.tar.zst" ]]; then
    echo "[FAIL] kernel build artifacts are missing: $OUTPUT_DIR"
    exit 1
fi

echo "[INFO] building static komad, komasys, koma and koma-selftest"
cd "$ROOT"
cargo build --release --target x86_64-unknown-linux-musl -p komad -p komasys -p koma -p koma-selftest

KOMAD="$ROOT/target/x86_64-unknown-linux-musl/release/komad"
KOMASYS="$ROOT/target/x86_64-unknown-linux-musl/release/komasys"
KOMA="$ROOT/target/x86_64-unknown-linux-musl/release/koma"
KOMA_SELFTEST="$ROOT/target/x86_64-unknown-linux-musl/release/koma-selftest"

for binary in "$KOMAD" "$KOMASYS" "$KOMA" "$KOMA_SELFTEST"; do
    if readelf -l "$binary" 2>/dev/null | grep -q "INTERP"; then
        echo "[FAIL] dynamically linked Rust binary: $binary"
        exit 1
    fi
done

rm -rf "$INITRAMFS_DIR"
mkdir -p \
    "$INITRAMFS_DIR/linux/boot" \
    "$INITRAMFS_DIR/linux/resources/bin" \
    "$INITRAMFS_DIR/linux/resources/lib/modules/$BUILD_ID" \
    "$INITRAMFS_DIR/linux/config/koma" \
    "$INITRAMFS_DIR/linux/config/udev" \
    "$INITRAMFS_DIR/system/config" \
    "$INITRAMFS_DIR/system/data/koma/builds" \
    "$INITRAMFS_DIR/system/data/logs" \
    "$INITRAMFS_DIR/system/data/lib" \
    "$INITRAMFS_DIR/system/spaces" \
    "$INITRAMFS_DIR/system/temp" \
    "$INITRAMFS_DIR/home/koma" \
    "$INITRAMFS_DIR/proc" \
    "$INITRAMFS_DIR/sys" \
    "$INITRAMFS_DIR/dev" \
    "$INITRAMFS_DIR/run"

for link in \
    "usr:/linux/resources" \
    "boot:/linux/boot" \
    "etc:/system/config" \
    "bin:/linux/resources/bin" \
    "sbin:/linux/resources/sbin" \
    "lib:/linux/resources/lib" \
    "lib64:/linux/resources/lib64" \
    "var:/system/data" \
    "srv:/system/data" \
    "tmp:/system/temp"; do
    alias="${link%%:*}"
    target="${link#*:}"
    ln -sfn "$target" "$INITRAMFS_DIR/$alias"
done

# /var is persistent, while /run is a tmpfs mounted at boot. Keep the standard
# merged-/var compatibility alias so clients that still open
# /var/run/dbus/system_bus_socket (iwd/ELL) reach the actual system bus.
ln -sfn /run "$INITRAMFS_DIR/system/data/run"

# Module catalog for the active Build ID.
TARGET_MODULES_DIR="$INITRAMFS_DIR/linux/resources/lib/modules/$BUILD_ID"
if [[ -d "$OUTPUT_DIR/modules/$BUILD_ID" ]]; then
    cp -a "$OUTPUT_DIR/modules/$BUILD_ID/." "$TARGET_MODULES_DIR/"
else
    extraction="$OUTPUT_DIR/modules-extract"
    rm -rf "$extraction"
    mkdir -p "$extraction"
    tar --zstd -xf "$OUTPUT_DIR/modules.tar.zst" -C "$extraction"
    cp -a "$extraction/." "$TARGET_MODULES_DIR/"
    rm -rf "$extraction"
fi
[[ -s "$TARGET_MODULES_DIR/modules.dep" ]] \
    || { echo "[FAIL] module catalog has no modules.dep"; exit 1; }

# Pinned udev/kmod userland.
USERLAND_ARTIFACT_DIR="$("$ROOT/scripts/build-udev-kmod.sh" --print-artifacts)"
[[ -n "$USERLAND_ARTIFACT_DIR" && -d "$USERLAND_ARTIFACT_DIR/linux/resources" ]] \
    || { echo "[FAIL] udev/kmod artifact tree is missing"; exit 1; }
cp -a "$USERLAND_ARTIFACT_DIR/linux/resources/." "$INITRAMFS_DIR/linux/resources/"
cp -a "$USERLAND_ARTIFACT_DIR/linux/config/udev/." "$INITRAMFS_DIR/linux/config/udev/"
cp "$USERLAND_ARTIFACT_DIR/udev-kmod-manifest.json" "$OUTPUT_DIR/userland-manifest.json"
echo "[INFO] packaged pinned udev/kmod userland from $USERLAND_ARTIFACT_DIR"

# Pinned terminal userland (uutils, sudo-rs, PAM/shadow, util-linux, e2fsprogs).
USERLAND_BASE_DIR="$("$ROOT/scripts/build-userland-base.sh" --print-artifacts)"
[[ -n "$USERLAND_BASE_DIR" && -d "$USERLAND_BASE_DIR/linux/resources" ]] \
    || { echo "[FAIL] userland base artifact tree is missing"; exit 1; }
cp -a "$USERLAND_BASE_DIR/linux/resources/." "$INITRAMFS_DIR/linux/resources/"
cp "$USERLAND_BASE_DIR/userland-base-manifest.json" "$OUTPUT_DIR/userland-base-manifest.json"
# Debian ships the ELF interpreter under /usr/lib64. The legacy userland keeps
# one flat library directory, so expose it as linux/resources/lib64 to keep the
# canonical /lib64 -> /linux/resources/lib64 alias working in stage 1 too.
rm -rf "$INITRAMFS_DIR/linux/resources/lib64"
ln -s lib "$INITRAMFS_DIR/linux/resources/lib64"
echo "[INFO] packaged pinned userland base from $USERLAND_BASE_DIR"

# Firmware is large and is not needed by stage 1. Publish it next to the build
# artifacts so build-disk-image.sh can install it only in the definitive root.
FIRMWARE_STASH="$OUTPUT_DIR/userland-firmware"
rm -rf "$FIRMWARE_STASH"
mkdir -p "$FIRMWARE_STASH"
if [[ -d "$INITRAMFS_DIR/linux/resources/lib/firmware" ]]; then
    cp -a "$INITRAMFS_DIR/linux/resources/lib/firmware/." "$FIRMWARE_STASH/"
fi
rm -rf "$INITRAMFS_DIR/linux/resources/lib/firmware"
mkdir -p "$INITRAMFS_DIR/linux/resources/lib/firmware"
if [[ ! -f "$FIRMWARE_STASH/rtl_nic/rtl8168h-2.fw" ]] || \
   ! compgen -G "$FIRMWARE_STASH/iwlwifi-*.ucode" >/dev/null; then
    echo "[FAIL] essential firmware was not packaged in $FIRMWARE_STASH"
    exit 1
fi

# Image-time /etc baseline. There is no runtime seed: the files are copied into
# the initramfs and therefore into the disk image exactly once during build.
cp -a "$ROOT/src/userland/etc/." "$INITRAMFS_DIR/system/config/"
ln -sfn /linux/config/udev "$INITRAMFS_DIR/system/config/udev"
ln -sfn /linux/resources/lib/ssl "$INITRAMFS_DIR/system/config/ssl"
mkdir -p \
    "$INITRAMFS_DIR/system/config/NetworkManager/system-connections" \
    "$INITRAMFS_DIR/system/config/iwd" \
    "$INITRAMFS_DIR/system/config/koma"
chmod 0440 "$INITRAMFS_DIR/system/config/sudoers"
chmod 0640 "$INITRAMFS_DIR/system/config/shadow" "$INITRAMFS_DIR/system/config/gshadow"
chmod 0644 "$INITRAMFS_DIR/system/config/passwd" "$INITRAMFS_DIR/system/config/group" \
    "$INITRAMFS_DIR/system/config/hostname" "$INITRAMFS_DIR/system/config/hosts" \
    "$INITRAMFS_DIR/system/config/shells" \
    "$INITRAMFS_DIR/system/config/nsswitch.conf" \
    "$INITRAMFS_DIR/system/config/koma/logs.toml" \
    "$INITRAMFS_DIR/system/config/pam.d/login" \
    "$INITRAMFS_DIR/system/config/pam.d/sudo" \
    "$INITRAMFS_DIR/system/config/pam.d/other"

# Compatibility copies used by the module-key validation fallback.
cp "$OUTPUT_DIR/signing_key.x509" "$INITRAMFS_DIR/linux/config/koma/signing_key.x509"

BIN_DIR="$INITRAMFS_DIR/linux/resources/bin"
cp "$KOMAD" "$BIN_DIR/komad"
cp "$KOMASYS" "$BIN_DIR/komasys"
cp "$KOMA" "$BIN_DIR/koma"
cp "$KOMA_SELFTEST" "$BIN_DIR/koma-selftest"
chmod 0755 "$BIN_DIR/komad" "$BIN_DIR/komasys" "$BIN_DIR/koma" "$BIN_DIR/koma-selftest"
ln -sfn komad "$BIN_DIR/init"

BUSYBOX_BIN="$(command -v busybox)"
cp "$BUSYBOX_BIN" "$BIN_DIR/busybox"
chmod 0755 "$BIN_DIR/busybox"

while IFS= read -r applet; do
    [[ -n "$applet" ]] || continue
    if [[ ! -e "$BIN_DIR/$applet" ]]; then
        ln -s busybox "$BIN_DIR/$applet"
    fi
done < <("$BIN_DIR/busybox" --list)

for applet in touch ls cat mkdir rm rmdir cp mv echo chmod chown grep sed awk find xargs env sleep ps kill sync date head tail; do
    if [[ ! -e "$BIN_DIR/$applet" ]]; then
        ln -sf busybox "$BIN_DIR/$applet"
    fi
done
ln -sfn busybox "$BIN_DIR/sh"

cat > "$INITRAMFS_DIR/init" <<'EOF'
#!/bin/busybox sh

export PATH=/linux/resources/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

BB=/bin/busybox

fail() {
    echo "[FAIL] initramfs: $*"
    exec "$BB" poweroff -f
}

"$BB" mount -t proc proc /proc || fail "cannot mount /proc"
"$BB" mount -t sysfs sysfs /sys || fail "cannot mount /sys"
"$BB" mount -t devtmpfs devtmpfs /dev || fail "cannot mount /dev"
"$BB" mount -t tmpfs tmpfs /run || fail "cannot mount /run"
"$BB" mkdir -p /run/koma

root_uuid=""
for argument in $("$BB" cat /proc/cmdline); do
    case "$argument" in
        root=UUID=*) root_uuid="${argument#root=UUID=}" ;;
    esac
done

ext4_uuid_of() {
    "$BB" hexdump -v -n 16 -s 1128 -e '16/1 "%02x"' "$1" 2>/dev/null
}

resolve_root_device() {
    local compact name dev found
    compact="$(printf '%s' "$1" | tr -d '-' | tr 'A-F' 'a-f')"
    while read -r _major _minor _blocks name _rest; do
        [ -n "$name" ] || continue
        dev="/dev/$name"
        [ -b "$dev" ] || continue
        found="$(ext4_uuid_of "$dev")"
        if [ "$found" = "$compact" ]; then
            printf '%s\n' "$dev"
            return 0
        fi
    done < /proc/partitions
    "$BB" findfs "UUID=$1" 2>/dev/null
}

resolve_esp_device() {
    local root_device="$1" esp_device base
    esp_device="$("$BB" findfs LABEL=KOMA-ESP 2>/dev/null)" || esp_device=""
    if [ -n "$esp_device" ]; then
        printf '%s\n' "$esp_device"
        return 0
    fi
    base="$(printf '%s' "$root_device" | sed 's/[0-9][0-9]*$//')"
    if [ -n "$base" ] && [ "$base" != "$root_device" ]; then
        printf '%s1\n' "$base"
        return 0
    fi
    return 1
}

if [ -n "$root_uuid" ]; then
    "$BB" mkdir -p /sysroot || fail "cannot create /sysroot"
    root_device="$(resolve_root_device "$root_uuid")" \
        || fail "cannot resolve KOMA-ROOT UUID $root_uuid"
    [ -n "$root_device" ] || fail "cannot resolve KOMA-ROOT UUID $root_uuid"
    "$BB" mount -t ext4 -o rw "$root_device" /sysroot \
        || fail "cannot mount KOMA-ROOT $root_device on /sysroot"
    echo "[KOMA] mounting KOMA-ROOT UUID=$root_uuid on /sysroot"

    esp_device="$(resolve_esp_device "$root_device")" \
        || fail "cannot resolve ESP label KOMA-ESP"
    "$BB" mkdir -p /sysroot/linux/boot/efi \
        || fail "cannot create /sysroot/linux/boot/efi"
    if ! "$BB" grep -q ' /sysroot/linux/boot/efi ' /proc/mounts 2>/dev/null; then
        "$BB" mount -t vfat -o ro "$esp_device" /sysroot/linux/boot/efi \
            || fail "cannot mount KOMA-ESP $esp_device read-only"
        echo "[KOMA] mounting KOMA-ESP $esp_device read-only on /linux/boot/efi"
    fi

    "$BB" mkdir -p /sysroot/system/temp || fail "cannot create /system/temp"
    "$BB" mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /sysroot/system/temp \
        || fail "cannot mount /system/temp as tmpfs"
    echo "[KOMA] mounting /system/temp as tmpfs (mode=1777,nosuid,nodev)"

    "$BB" mkdir -p /sysroot/proc /sysroot/sys /sysroot/dev /sysroot/run \
        || fail "cannot create runtime mount points in the definitive root"

    "$BB" mount -o move /proc /sysroot/proc || fail "cannot move /proc to /sysroot"
    "$BB" mount -o move /sys /sysroot/sys || fail "cannot move /sys to /sysroot"
    "$BB" mount -o move /dev /sysroot/dev || fail "cannot move /dev to /sysroot"
    "$BB" mount -o move /run /sysroot/run || fail "cannot move /run to /sysroot"

    [ -x /sysroot/linux/resources/bin/komad ] \
        || fail "komad is missing from the definitive root"

    echo "[KOMA] switch_root to /linux/resources/bin/komad"
    exec "$BB" switch_root /sysroot /linux/resources/bin/komad
fi

# In-memory boot (direct -kernel); no persistent root is mounted.
"$BB" mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /system/temp \
    || fail "cannot mount /system/temp as tmpfs"
"$BB" mkdir -p /run/koma /system/data/koma/builds /system/spaces
"/linux/resources/bin/modprobe" e1000 >/dev/null 2>&1 || true

echo "[INFO] starting komad with PID 1"
exec /linux/resources/bin/komad
EOF
chmod 0755 "$INITRAMFS_DIR/init"

for binary in koma-selftest systemd-udevd udevadm modprobe depmod lsmod; do
    [[ -x "$INITRAMFS_DIR/linux/resources/bin/$binary" ]] \
        || { echo "[FAIL] udev/kmod binary is missing: $binary"; exit 1; }
done
for binary in coreutils sudo mount umount cfdisk agetty login passwd mke2fs e2fsck mkfs.fat fsck.fat \
    dbus-daemon NetworkManager nmcli iwctl; do
    [[ -x "$INITRAMFS_DIR/linux/resources/bin/$binary" ]] \
        || { echo "[FAIL] userland binary is missing: $binary"; exit 1; }
done
[[ -x "$INITRAMFS_DIR/linux/resources/libexec/iwd" ]] \
    || { echo "[FAIL] iwd is missing"; exit 1; }
[[ -x "$INITRAMFS_DIR/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper" ]] \
    || { echo "[FAIL] D-Bus launch helper is missing"; exit 1; }
[[ -s "$INITRAMFS_DIR/linux/resources/lib/ssl/certs/ca-certificates.crt" ]] \
    || { echo "[FAIL] CA bundle is missing"; exit 1; }
for config in passwd group shadow gshadow hostname sudoers shells nsswitch.conf koma/logs.toml \
    pam.d/login pam.d/sudo pam.d/other; do
    [[ -e "$INITRAMFS_DIR/system/config/$config" ]] \
        || { echo "[FAIL] image-time config is missing: $config"; exit 1; }
done
compgen -G "$INITRAMFS_DIR/linux/config/udev/rules.d/*.rules" >/dev/null \
    || { echo "[FAIL] upstream udev rules are missing"; exit 1; }

rm -f "$INITRAMFS_CPIO" "$OUTPUT_DIR/mvp-initramfs.cpio"
(
    cd "$INITRAMFS_DIR"
    find . -print0 | sort -z | cpio --null -o --format=newc > "$INITRAMFS_CPIO"
)
zstd -q -f "-${ZSTD_LEVEL}" "-T${ZSTD_THREADS}" "$INITRAMFS_CPIO" -o "$INITRAMFS"
rm -f "$INITRAMFS_CPIO"
echo "[INFO] compressed initramfs: $INITRAMFS (zstd level ${ZSTD_LEVEL})"

# Re-sign the manifest with the real initramfs hash. The kernel build signs a
# placeholder initramfs; the final artifact must match the manifest again.
if [[ -f "$OUTPUT_DIR/manifest.json" && -f "$OUTPUT_DIR/manifest.json.sig" ]]; then
    python3 - "$OUTPUT_DIR" "$INITRAMFS" "$ROOT/build/cache/keys/ed25519-private.pem" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

output = Path(sys.argv[1])
initramfs = Path(sys.argv[2])
private_key_path = Path(sys.argv[3])
manifest_path = output / "manifest.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

if manifest.get("schema_version") == 2:
    manifest["initramfs_sha256"] = hashlib.sha256(initramfs.read_bytes()).hexdigest()
    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode()
    private_key = serialization.load_pem_private_key(private_key_path.read_bytes(), password=None)
    if not isinstance(private_key, Ed25519PrivateKey):
        raise TypeError("Ed25519 private key required")
    manifest_path.write_bytes(manifest_bytes)
    (output / "manifest.json.sig").write_bytes(private_key.sign(manifest_bytes))
PY
fi

printf '%s\n' "$INITRAMFS"
echo "[PASS] mvp-initramfs $BUILD_ID"
