#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../config/versions.env
source "$ROOT/config/versions.env"
# shellcheck source=lib/kernel-build-counter.sh
source "$ROOT/scripts/lib/kernel-build-counter.sh"
CACHE_DIR="${KOMA_BUILD_CACHE_DIR:-$ROOT/build/cache}"
OUTPUT_ROOT="${KOMA_BUILD_OUTPUT_DIR:-$ROOT/build/output}"
SOURCE_PARENT="${KOMA_BUILD_SOURCE_DIR:-$ROOT/build/kernel-source}"
CONFIG_FRAGMENT="$ROOT/src/kernel/base.config"

RAW_TARGET="${1:-$KERNEL_VERSION}"
EXPLICIT_COUNTER="${2:-}"

if [[ "$RAW_TARGET" == *"-koma."* ]]; then
    KERNEL_VERSION="${RAW_TARGET%%-koma.*}"
    if [[ -z "$EXPLICIT_COUNTER" ]]; then
        EXPLICIT_COUNTER="${RAW_TARGET##*-koma.}"
    fi
else
    KERNEL_VERSION="$RAW_TARGET"
fi

koma_kernel_counter_validate_version "$KERNEL_VERSION" || exit 1

if [[ -n "$EXPLICIT_COUNTER" ]]; then
    koma_kernel_counter_validate_counter "$EXPLICIT_COUNTER" || exit 1
    BUILD_COUNTER="$EXPLICIT_COUNTER"
else
    BUILD_COUNTER="$(koma_kernel_counter_next "$CACHE_DIR" "$OUTPUT_ROOT" "$KERNEL_VERSION")" || exit 1
fi

BUILD_ID="${KERNEL_VERSION}-koma.${BUILD_COUNTER}"
OUTPUT_DIR="$OUTPUT_ROOT/$BUILD_ID"
SOURCE_DIR="$SOURCE_PARENT/linux-$KERNEL_VERSION"

if [[ -e "$OUTPUT_DIR" ]]; then
    echo "[FAIL] build output already exists: $OUTPUT_DIR"
    exit 1
fi

mkdir -p "$CACHE_DIR" "$OUTPUT_ROOT" "$SOURCE_PARENT"

for command in curl python3 make gcc openssl zstd cpio tar depmod; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "[FAIL] required command is missing: $command"
        exit 1
    fi
done

MAJOR_VERSION="${KERNEL_VERSION%%.*}"
KERNEL_ARCHIVE="$CACHE_DIR/linux-$KERNEL_VERSION.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VERSION}.x/linux-$KERNEL_VERSION.tar.xz"

if [[ ! -s "$KERNEL_ARCHIVE" ]]; then
    echo "[INFO] downloading Linux $KERNEL_VERSION"
    curl -fL --retry 3 --continue-at - "$KERNEL_URL" -o "$KERNEL_ARCHIVE" ||
        { rm -f "$KERNEL_ARCHIVE"; echo "[FAIL] cannot download $KERNEL_URL"; exit 1; }
fi

if [[ ! -d "$SOURCE_DIR" ]]; then
    tar -xf "$KERNEL_ARCHIVE" -C "$SOURCE_PARENT"
    if [[ ! -d "$SOURCE_PARENT/linux-$KERNEL_VERSION" ]]; then
        echo "[FAIL] cached archive does not contain linux-$KERNEL_VERSION"
        exit 1
    fi
fi

KEY_DIR="$CACHE_DIR/keys"
mkdir -p "$KEY_DIR"
X509_KEY="$KEY_DIR/signing_key.pem"
X509_CERT="$KEY_DIR/signing_key.x509"
ED25519_KEY="$KEY_DIR/ed25519-private.pem"
ED25519_PUBLIC="$KEY_DIR/ed25519-public.pem"

# Always generate a fresh, ephemeral X.509 key pair per build
rm -f "$X509_KEY" "$X509_CERT"
echo "[INFO] generating ephemeral X.509 module signing key for $BUILD_ID"
openssl req -new -nodes -x509 -newkey rsa:4096 \
    -keyout "$X509_KEY" \
    -out "$X509_CERT" \
    -outform PEM \
    -days 3650 \
    -subj "/CN=Koma OS $BUILD_ID" >/dev/null 2>&1

python3 - "$ED25519_KEY" "$ED25519_PUBLIC" <<'PY'
from pathlib import Path
import sys
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

private_path = Path(sys.argv[1])
public_path = Path(sys.argv[2])

if private_path.exists():
    private_key = serialization.load_pem_private_key(private_path.read_bytes(), password=None)
else:
    private_key = Ed25519PrivateKey.generate()
    private_path.write_bytes(private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    ))
    private_path.chmod(0o600)

public_path.write_bytes(private_key.public_key().public_bytes(
    encoding=serialization.Encoding.PEM,
    format=serialization.PublicFormat.SubjectPublicKeyInfo,
))
PY

mkdir -p "$OUTPUT_DIR/modules"

echo "[INFO] preparing Linux $KERNEL_VERSION"
make -C "$SOURCE_DIR" mrproper >/dev/null
make -C "$SOURCE_DIR" defconfig >/dev/null
pushd "$SOURCE_DIR" >/dev/null
"$SOURCE_DIR/scripts/kconfig/merge_config.sh" -m .config "$CONFIG_FRAGMENT" >/dev/null
popd >/dev/null
mkdir -p "$SOURCE_DIR/certs"
cp "$X509_KEY" "$SOURCE_DIR/certs/signing_key.pem"
cp "$X509_CERT" "$SOURCE_DIR/certs/koma-trust.x509"

CONFIG="$SOURCE_DIR/scripts/config"
export KCONFIG_CONFIG="$SOURCE_DIR/.config"
pushd "$SOURCE_DIR" >/dev/null
"$CONFIG" --set-str LOCALVERSION "-koma.$BUILD_COUNTER"
"$CONFIG" --disable LOCALVERSION_AUTO
"$CONFIG" --enable MODULES
"$CONFIG" --enable MODULE_UNLOAD
"$CONFIG" --enable MODULE_SIG
"$CONFIG" --enable MODULE_SIG_FORCE
"$CONFIG" --enable MODULE_SIG_SHA512
"$CONFIG" --disable MODULE_SIG_ALL
"$CONFIG" --set-str MODULE_SIG_KEY "certs/signing_key.pem"
"$CONFIG" --set-str SYSTEM_TRUSTED_KEYS "certs/koma-trust.x509"
"$CONFIG" --module DUMMY
"$CONFIG" --module ISO9660_FS
"$CONFIG" --module VIRTIO_NET
"$CONFIG" --enable VIRTIO_PCI
"$CONFIG" --enable VIRTIO_BLK
"$CONFIG" --module FAILOVER
"$CONFIG" --module NET_FAILOVER
"$CONFIG" --module E1000
"$CONFIG" --enable ATA
"$CONFIG" --enable ATA_SFF
"$CONFIG" --enable ATA_BMDMA
"$CONFIG" --module ATA_PIIX
"$CONFIG" --enable KEXEC
"$CONFIG" --enable KEXEC_FILE
"$CONFIG" --enable OVERLAY_FS
"$CONFIG" --disable WATCHDOG
"$CONFIG" --disable WATCHDOG_CORE
"$CONFIG" --disable DEBUG_STACK_USAGE
popd >/dev/null
make -C "$SOURCE_DIR" olddefconfig >/dev/null

pushd "$SOURCE_DIR" >/dev/null
"$CONFIG" --enable MODULE_SIG
"$CONFIG" --enable MODULE_SIG_FORCE
"$CONFIG" --enable MODULE_SIG_SHA512
"$CONFIG" --disable MODULE_SIG_ALL
"$CONFIG" --set-str MODULE_SIG_KEY "certs/signing_key.pem"
"$CONFIG" --set-str SYSTEM_TRUSTED_KEYS "certs/koma-trust.x509"
"$CONFIG" --module DUMMY
"$CONFIG" --module ISO9660_FS
"$CONFIG" --module VIRTIO_NET
"$CONFIG" --enable VIRTIO_PCI
"$CONFIG" --enable VIRTIO_BLK
"$CONFIG" --module FAILOVER
"$CONFIG" --module NET_FAILOVER
"$CONFIG" --module E1000
"$CONFIG" --enable ATA
"$CONFIG" --enable ATA_SFF
"$CONFIG" --enable ATA_BMDMA
"$CONFIG" --module ATA_PIIX
"$CONFIG" --enable KEXEC
"$CONFIG" --enable KEXEC_FILE
"$CONFIG" --enable OVERLAY_FS
"$CONFIG" --disable WATCHDOG
"$CONFIG" --disable WATCHDOG_CORE
"$CONFIG" --disable DEBUG_STACK_USAGE
popd >/dev/null

for required in CONFIG_MODULES=y CONFIG_MODULE_UNLOAD=y CONFIG_MODULE_SIG=y CONFIG_MODULE_SIG_FORCE=y CONFIG_MODULE_SIG_SHA512=y CONFIG_KEXEC=y CONFIG_KEXEC_FILE=y CONFIG_OVERLAY_FS=y CONFIG_DUMMY=m CONFIG_ISO9660_FS=m CONFIG_VIRTIO_PCI=y CONFIG_VIRTIO_BLK=y CONFIG_EXT4_FS=y CONFIG_VFAT_FS=y CONFIG_VIRTIO_NET=m CONFIG_FAILOVER=m CONFIG_NET_FAILOVER=m CONFIG_E1000=m CONFIG_ATA=y CONFIG_ATA_PIIX=m CONFIG_INET=y CONFIG_CRYPTO_USER_API=y CONFIG_CRYPTO_USER_API_HASH=y CONFIG_CRYPTO_USER_API_SKCIPHER=y CONFIG_KEY_DH_OPERATIONS=y CONFIG_CRYPTO_ECB=y CONFIG_CRYPTO_MD5=y CONFIG_CRYPTO_CBC=y CONFIG_CRYPTO_SHA256=y CONFIG_CRYPTO_AES=y CONFIG_CRYPTO_DES=y CONFIG_CRYPTO_CMAC=y CONFIG_CRYPTO_HMAC=y CONFIG_CRYPTO_SHA512=y CONFIG_CRYPTO_SHA1=y; do
    symbol="${required%%=*}"
    value="${required##*=}"
    if [[ "$value" == "m" || "$value" == "y" ]]; then
        grep -q "^CONFIG_${symbol#CONFIG_}=${value}$" "$SOURCE_DIR/.config" ||
            { echo "[FAIL] missing effective kernel option $required"; exit 1; }
    fi
done

if grep -Eq '^CONFIG_WATCHDOG(_CORE)?=(y|m)$' "$SOURCE_DIR/.config"; then
    echo "[FAIL] Koma kernel build must not enable watchdog support"
    exit 1
fi
if grep -q '^CONFIG_DEBUG_STACK_USAGE=y$' "$SOURCE_DIR/.config"; then
    echo "[FAIL] Koma kernel build must not enable stack-usage printk diagnostics"
    exit 1
fi

echo "[INFO] compiling kernel and modules"
make -C "$SOURCE_DIR" -j"$(nproc)" bzImage
make -C "$SOURCE_DIR" -j"$(nproc)" modules

cp "$SOURCE_DIR/arch/x86/boot/bzImage" "$OUTPUT_DIR/vmlinuz"

echo "[INFO] installing, signing, and packing the complete configured module catalog"
MODULES_ROOT="$OUTPUT_DIR/modules-root"
MODULES_DIR="$OUTPUT_DIR/modules/$BUILD_ID"
make -C "$SOURCE_DIR" modules_install \
    INSTALL_MOD_PATH="$MODULES_ROOT" \
    INSTALL_MOD_STRIP=1
INSTALLED_MODULES="$MODULES_ROOT/lib/modules/$BUILD_ID"
if [[ ! -d "$INSTALLED_MODULES" ]]; then
    echo "[FAIL] modules_install did not create $INSTALLED_MODULES"
    exit 1
fi

while IFS= read -r -d '' ko_path; do
    "$SOURCE_DIR/scripts/sign-file" sha512 "$X509_KEY" "$X509_CERT" "$ko_path"
    zstd -q -f -T0 "$ko_path" -o "$ko_path.zst"
    rm "$ko_path"
done < <(find "$INSTALLED_MODULES" -type f -name '*.ko' -print0)

depmod -b "$MODULES_ROOT" "$BUILD_ID"
mkdir -p "$MODULES_DIR"
cp -a "$INSTALLED_MODULES/." "$MODULES_DIR/"
tar -C "$MODULES_DIR" -cf - . |
    zstd -q -T0 -o "$OUTPUT_DIR/modules.tar.zst"
rm -rf "$MODULES_ROOT"

# Discard ephemeral private signing key now that modules are signed
rm -f "$X509_KEY" "$SOURCE_DIR/certs/signing_key.pem"

mkdir -p "$OUTPUT_DIR/initramfs-test/root"
printf 'Koma kernel-builder test initramfs\n' > "$OUTPUT_DIR/initramfs-test/root/README"
(
    cd "$OUTPUT_DIR/initramfs-test"
    find root -print0 | sort -z | cpio --null -o --format=newc 2>/dev/null |
        zstd -q -T0 -o "$OUTPUT_DIR/initramfs.cpio.zst"
)
rm -rf "$OUTPUT_DIR/initramfs-test"

cp "$X509_CERT" "$OUTPUT_DIR/signing_key.x509"
rm -f "$X509_CERT"
cp "$ED25519_PUBLIC" "$OUTPUT_DIR/ed25519-public.pem"

python3 - \
    "$OUTPUT_DIR" \
    "$BUILD_ID" \
    "$ED25519_KEY" <<'PY'
import hashlib
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

output = Path(sys.argv[1])
build_id = sys.argv[2]
ed25519_key = Path(sys.argv[3])


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


module_count = sum(1 for _ in (output / "modules" / build_id).rglob("*.ko.zst"))
if module_count == 0:
    raise SystemExit("configured kernel module catalog is empty")

manifest = {
    "schema_version": 2,
    "build_id": build_id,
    "arch": "x86_64",
    "created_at": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
    "vmlinuz_sha256": sha256(output / "vmlinuz"),
    "initramfs_sha256": sha256(output / "initramfs.cpio.zst"),
    "module_signing_cert_sha256": sha256(output / "signing_key.x509"),
    "module_signing_cert_file": "signing_key.x509",
    "modules_archive": {
        "file": "modules.tar.zst",
        "sha256": sha256(output / "modules.tar.zst"),
        "total_modules": module_count,
    },
}

manifest_bytes = (
    json.dumps(manifest, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
).encode("utf-8")
manifest_path = output / "manifest.json"
manifest_path.write_bytes(manifest_bytes)

private_key = serialization.load_pem_private_key(ed25519_key.read_bytes(), password=None)
if not isinstance(private_key, Ed25519PrivateKey):
    raise TypeError("Ed25519 private key required")

signature = private_key.sign(manifest_bytes)
(output / "manifest.json.sig").write_bytes(signature)

print(f"[PASS] kernel-builder {build_id}")
PY

koma_kernel_counter_commit "$CACHE_DIR" "$KERNEL_VERSION" "$BUILD_COUNTER"

echo "[PASS] kernel-builder $BUILD_ID"
