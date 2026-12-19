#!/usr/bin/env bash
set -Eeuo pipefail

# Build the versioned Koma kernel .deb and the koma-kernel metapackage.
#
# The versioned package keeps the complete Build ID in its name and Debian
# version, so multiple kernels can stay installed side by side for rollback:
#
#   koma-kernel-6.18.64-koma.2_6.18.64-koma.2-1_amd64.deb
#   koma-kernel_6.18.64-koma.2-1_all.deb
#
# Immutable payload lives only under /linux:
#   /linux/boot/kernel/<build-id>/...
#   /linux/resources/lib/modules/<build-id>/...
#
# The postinst publishes a symlink registry under /system/data/koma/builds/
# (no kernel payload is copied to /var) and calls the shared
# /linux/resources/bin/koma-grub-menu helper from koma-base.
#
# Usage:
#   scripts/build-kernel-deb.sh                 # newest complete build
#   scripts/build-kernel-deb.sh 6.18.64-koma.2  # explicit build ID
#
# Environment:
#   KOMA_DEB_OUT         output directory (default: build/output/debs)
#   KOMA_DEB_MAINTAINER  Maintainer field value
#   KOMA_SKIP_GRUB_UPDATE=1 is honored by the installed maintainer scripts.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
WORK_DIR="$ROOT/build/tmp"
MAINTAINER="${KOMA_DEB_MAINTAINER:-Koma OS Maintainers <koma@koma.local>}"
BUILD_ID_RE='^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$'

STAGING_DIRS=()
trap 'for dir in "${STAGING_DIRS[@]}"; do rm -rf "$dir"; done' EXIT

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
usage: scripts/build-kernel-deb.sh [build-id]

  Build the versioned kernel package and the koma-kernel metapackage from
  build/output/<build-id>. Without an argument, the newest complete build is
  used.

  env:
    KOMA_DEB_OUT         output directory (default: build/output/debs)
    KOMA_DEB_MAINTAINER  Maintainer field value
EOF
}

latest_complete_build() {
    local dir candidate asset
    for dir in "$ROOT"/build/output/*; do
        [[ -d "$dir" ]] || continue
        candidate="${dir##*/}"
        [[ "$candidate" =~ $BUILD_ID_RE ]] || continue
        for asset in vmlinuz manifest.json manifest.json.sig signing_key.x509 \
            initramfs.cpio.zst; do
            [[ -s "$dir/$asset" ]] || continue 2
        done
        if [[ ! -d "$dir/modules/$candidate" && ! -s "$dir/modules.tar.zst" ]]; then
            continue
        fi
        printf '%s\n' "$candidate"
    done | sort -V | tail -n 1
}

require_content() {
    local deb="$1"
    local path="$2"

    dpkg-deb --contents "$deb" | awk '{print $NF}' | grep -Fxq "./${path#/}" \
        || fail "package payload is missing $path: $deb"
}

reject_content() {
    local deb="$1"
    local path="$2"

    if dpkg-deb --contents "$deb" | awk '{print $NF}' | grep -Fxq "./${path#/}"; then
        fail "package payload must not contain $path: $deb"
    fi
}

write_kernel_control() {
    local package_root="$1"
    local build_id="$2"
    local control_version="$3"
    local installed_size

    installed_size="$(du -sk --exclude=DEBIAN "$package_root" | awk '{print $1}')"

    cat > "$package_root/DEBIAN/control" <<EOF
Package: koma-kernel-${build_id}
Version: ${control_version}
Architecture: amd64
Maintainer: ${MAINTAINER}
Installed-Size: ${installed_size}
Section: kernel
Priority: optional
Depends: koma-base
Description: Koma OS kernel ${build_id}
 Versioned Koma kernel build with signed modules and the shared GRUB menu
 integration.
EOF
}

write_kernel_postinst() {
    local path="$1"
    local build_id="$2"

    cat > "$path" <<'EOF'
#!/bin/sh
set -e

BUILD_ID='@BUILD_ID@'
BOOT_DIR="/linux/boot/kernel/$BUILD_ID"
STATE_DIR="/system/data/koma/builds/$BUILD_ID"
ACTIVE_FILE="/system/data/koma/active-build"
PREVIOUS_FILE="/system/data/koma/previous-build"
RETENTION_HELPER="/linux/resources/bin/koma-kernel-retention"

link_state() {
    target="$1"
    link="$2"
    rm -f "$link"
    ln -s "$target" "$link"
}

case "$1" in
    configure)
        [ -d "$BOOT_DIR" ] || {
            echo "[FAIL] missing kernel payload: $BOOT_DIR" >&2
            exit 1
        }

        [ -s "$BOOT_DIR/initramfs.cpio.zst" ] || {
            echo "[FAIL] missing compressed initramfs: $BOOT_DIR/initramfs.cpio.zst" >&2
            exit 1
        }

        mkdir -p "$STATE_DIR" "$(dirname "$ACTIVE_FILE")"
        link_state "$BOOT_DIR/vmlinuz" "$STATE_DIR/vmlinuz"
        rm -f "$STATE_DIR/initramfs.cpio"
        link_state "$BOOT_DIR/initramfs.cpio.zst" "$STATE_DIR/initramfs.cpio.zst"
        link_state "$BOOT_DIR/manifest.json" "$STATE_DIR/manifest.json"
        link_state "$BOOT_DIR/manifest.json.sig" "$STATE_DIR/manifest.sig"
        link_state "$BOOT_DIR/signing_key.x509" "$STATE_DIR/signing_key.x509"

        # Replace a real directory from an older layout with the canonical
        # symlink to the immutable module catalog.
        rm -rf "$STATE_DIR/modules"
        ln -s "/linux/resources/lib/modules/$BUILD_ID" "$STATE_DIR/modules"

        old_active="$(sed -n '1p' "$ACTIVE_FILE" 2>/dev/null || true)"
        if [ -n "$old_active" ] && [ "$old_active" != "$BUILD_ID" ]; then
            printf '%s\n' "$old_active" > "$PREVIOUS_FILE"
        elif [ -f "$PREVIOUS_FILE" ] &&
            [ "$(sed -n '1p' "$PREVIOUS_FILE" 2>/dev/null || true)" = "$BUILD_ID" ]; then
            rm -f "$PREVIOUS_FILE"
        fi
        printf '%s\n' "$BUILD_ID" > "$ACTIVE_FILE"

        if [ -x "$RETENTION_HELPER" ]; then
            "$RETENTION_HELPER" || true
        fi

        if [ "${KOMA_SKIP_GRUB_UPDATE:-0}" != "1" ]; then
            [ -x /linux/resources/bin/koma-grub-menu ] || {
                echo "[FAIL] koma-grub-menu is missing; install koma-base" >&2
                exit 1
            }
            /linux/resources/bin/koma-grub-menu --default "$BUILD_ID"
        fi
        ;;
esac

exit 0
EOF

    sed "s|@BUILD_ID@|$build_id|g" "$path" > "$path.tmp"
    mv "$path.tmp" "$path"
}

write_kernel_postrm() {
    local path="$1"
    local build_id="$2"

    cat > "$path" <<'EOF'
#!/bin/sh
set -e

BUILD_ID='@BUILD_ID@'
STATE_DIR="/system/data/koma/builds/$BUILD_ID"
BUILDS_DIR="/system/data/koma/builds"
ACTIVE_FILE="/system/data/koma/active-build"
PREVIOUS_FILE="/system/data/koma/previous-build"
RETENTION_HELPER="/linux/resources/bin/koma-kernel-retention"

newest_installed_build() {
    for dir in "$BUILDS_DIR"/*; do
        [ -d "$dir" ] || continue
        candidate="${dir##*/}"
        printf '%s\n' "$candidate" |
            grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$' || continue
        printf '%s\n' "$candidate"
    done | sort -V | tail -n 1
}

case "$1" in
    remove|purge)
        rm -rf "$STATE_DIR"

        active="$(sed -n '1p' "$ACTIVE_FILE" 2>/dev/null || true)"
        previous="$(sed -n '1p' "$PREVIOUS_FILE" 2>/dev/null || true)"
        if [ "$active" = "$BUILD_ID" ]; then
            if [ -n "$previous" ] && [ "$previous" != "$BUILD_ID" ] &&
                [ -d "$BUILDS_DIR/$previous" ]; then
                printf '%s\n' "$previous" > "$ACTIVE_FILE"
            else
                newest="$(newest_installed_build)"
                if [ -n "$newest" ]; then
                    printf '%s\n' "$newest" > "$ACTIVE_FILE"
                else
                    rm -f "$ACTIVE_FILE"
                fi
            fi
            rm -f "$PREVIOUS_FILE"
        elif [ "$previous" = "$BUILD_ID" ]; then
            rm -f "$PREVIOUS_FILE"
        fi

        active="$(sed -n '1p' "$ACTIVE_FILE" 2>/dev/null || true)"
        if [ -n "$active" ] && [ ! -d "$BUILDS_DIR/$active" ]; then
            rm -f "$ACTIVE_FILE"
        fi
        previous="$(sed -n '1p' "$PREVIOUS_FILE" 2>/dev/null || true)"
        if [ -n "$previous" ] && {
            [ ! -d "$BUILDS_DIR/$previous" ] || [ "$previous" = "$active" ];
        }; then
            rm -f "$PREVIOUS_FILE"
        fi

        if [ -x "$RETENTION_HELPER" ]; then
            "$RETENTION_HELPER" || true
        fi

        if [ "${KOMA_SKIP_GRUB_UPDATE:-0}" != "1" ] &&
            [ -x /linux/resources/bin/koma-grub-menu ]; then
            /linux/resources/bin/koma-grub-menu || true
        fi
        ;;
esac

exit 0
EOF

    sed "s|@BUILD_ID@|$build_id|g" "$path" > "$path.tmp"
    mv "$path.tmp" "$path"
}

build_versioned_package() {
    local build_dir="$1"
    local build_id="$2"
    local control_version="${build_id}-1"
    local staging
    local package_root
    local boot_dir
    local modules_dir
    local temporary_deb
    local deb
    local path

    staging="$(mktemp -d "$WORK_DIR/kernel-deb.XXXXXX")"
    STAGING_DIRS+=("$staging")
    package_root="$staging/root"
    boot_dir="$package_root/linux/boot/kernel/$build_id"
    modules_dir="$package_root/linux/resources/lib/modules/$build_id"

    mkdir -p "$package_root/DEBIAN" "$boot_dir" "$modules_dir"
    install -m 0644 "$build_dir/vmlinuz" "$boot_dir/vmlinuz"
    install -m 0644 "$build_dir/initramfs.cpio.zst" "$boot_dir/initramfs.cpio.zst"
    install -m 0644 "$build_dir/signing_key.x509" "$boot_dir/signing_key.x509"
    install -m 0644 "$build_dir/manifest.json" "$boot_dir/manifest.json"
    install -m 0644 "$build_dir/manifest.json.sig" "$boot_dir/manifest.json.sig"

    if [[ -d "$build_dir/modules/$build_id" ]]; then
        cp -a "$build_dir/modules/$build_id/." "$modules_dir/"
    else
        tar --zstd -xf "$build_dir/modules.tar.zst" -C "$modules_dir"
    fi
    # modules_install records the build-tree paths; they are meaningless on
    # the target system and must not leak into the package.
    rm -rf "$modules_dir/build" "$modules_dir/source"
    [[ -s "$modules_dir/modules.dep" ]] \
        || fail "module catalog for $build_id has no modules.dep"

    write_kernel_control "$package_root" "$build_id" "$control_version"
    write_kernel_postinst "$package_root/DEBIAN/postinst" "$build_id"
    write_kernel_postrm "$package_root/DEBIAN/postrm" "$build_id"

    find "$package_root" -type d -exec chmod 0755 {} +
    find "$package_root" -type f -exec chmod 0644 {} +
    chmod 0755 "$package_root/DEBIAN/postinst" "$package_root/DEBIAN/postrm"

    temporary_deb="$staging/koma-kernel-${build_id}_${control_version}_amd64.deb"
    dpkg-deb --root-owner-group --build "$package_root" "$temporary_deb" >/dev/null

    [[ "$(dpkg-deb --field "$temporary_deb" Package)" == "koma-kernel-$build_id" ]] \
        || fail "unexpected Package field in $temporary_deb"
    [[ "$(dpkg-deb --field "$temporary_deb" Version)" == "$control_version" ]] \
        || fail "unexpected Version field in $temporary_deb"
    [[ "$(dpkg-deb --field "$temporary_deb" Architecture)" == "amd64" ]] \
        || fail "unexpected Architecture field in $temporary_deb"

    for path in \
        "/linux/boot/kernel/$build_id/vmlinuz" \
        "/linux/boot/kernel/$build_id/initramfs.cpio.zst" \
        "/linux/boot/kernel/$build_id/signing_key.x509" \
        "/linux/boot/kernel/$build_id/manifest.json" \
        "/linux/boot/kernel/$build_id/manifest.json.sig" \
        "/linux/resources/lib/modules/$build_id/modules.dep"; do
        require_content "$temporary_deb" "$path"
    done
    reject_content "$temporary_deb" "/linux/boot/kernel/$build_id/initramfs.cpio"

    deb="$OUT_DIR/koma-kernel-${build_id}_${control_version}_amd64.deb"
    mv "$temporary_deb" "$deb"
    echo "[PASS] deb $deb"
}

build_metapackage() {
    local build_id="$1"
    local control_version="${build_id}-1"
    local staging
    local package_root
    local temporary_deb
    local deb

    staging="$(mktemp -d "$WORK_DIR/kernel-meta.XXXXXX")"
    STAGING_DIRS+=("$staging")
    package_root="$staging/root"
    mkdir -p "$package_root/DEBIAN"

    cat > "$package_root/DEBIAN/control" <<EOF
Package: koma-kernel
Version: ${control_version}
Architecture: all
Maintainer: ${MAINTAINER}
Installed-Size: 0
Section: kernel
Priority: optional
Depends: koma-kernel-${build_id} (= ${control_version})
Description: Koma OS current kernel metapackage
 Tracks the current versioned Koma kernel package. Older kernel packages stay
 installed and remain selectable in the GRUB menu.
EOF

    temporary_deb="$staging/koma-kernel_${control_version}_all.deb"
    dpkg-deb --root-owner-group --build "$package_root" "$temporary_deb" >/dev/null

    [[ "$(dpkg-deb --field "$temporary_deb" Package)" == "koma-kernel" ]] \
        || fail "unexpected Package field in $temporary_deb"
    [[ "$(dpkg-deb --field "$temporary_deb" Version)" == "$control_version" ]] \
        || fail "unexpected Version field in $temporary_deb"
    [[ "$(dpkg-deb --field "$temporary_deb" Architecture)" == "all" ]] \
        || fail "unexpected Architecture field in $temporary_deb"

    deb="$OUT_DIR/koma-kernel_${control_version}_all.deb"
    mv "$temporary_deb" "$deb"
    echo "[PASS] deb $deb"
}

BUILD_ID="${1:-}"
if [[ "$BUILD_ID" == "--help" || "$BUILD_ID" == "-h" ]]; then
    usage
    exit 0
fi
if [[ "$BUILD_ID" == -* ]]; then
    usage >&2
    fail "unknown argument: $BUILD_ID"
fi
if (( $# > 1 )); then
    usage >&2
    fail "too many arguments"
fi

for command in dpkg-deb install du awk sed find grep sort tail mktemp python3 tar zstd cp; do
    command -v "$command" >/dev/null 2>&1 \
        || fail "required command is missing: $command"
done

if [[ -z "$BUILD_ID" ]]; then
    BUILD_ID="$(latest_complete_build)"
    [[ -n "$BUILD_ID" ]] \
        || fail "no complete build found under build/output; run make build first"
    echo "[INFO] selected latest complete build: $BUILD_ID"
fi

[[ "$BUILD_ID" =~ $BUILD_ID_RE ]] || fail "invalid build ID: $BUILD_ID"
BUILD_DIR="$ROOT/build/output/$BUILD_ID"
[[ -d "$BUILD_DIR" ]] || fail "build output directory is missing: build/output/$BUILD_ID"

for asset in vmlinuz initramfs.cpio.zst signing_key.x509 \
    manifest.json manifest.json.sig; do
    [[ -s "$BUILD_DIR/$asset" ]] \
        || fail "required kernel artifact is missing: build/output/$BUILD_ID/$asset"
done
[[ -d "$BUILD_DIR/modules/$BUILD_ID" || -s "$BUILD_DIR/modules.tar.zst" ]] \
    || fail "kernel modules are missing: build/output/$BUILD_ID"

python3 - "$BUILD_DIR" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

output = Path(sys.argv[1])
manifest = json.loads((output / "manifest.json").read_text(encoding="utf-8"))

for field, name in (
    ("vmlinuz_sha256", "vmlinuz"),
    ("initramfs_sha256", "initramfs.cpio.zst"),
    ("module_signing_cert_sha256", "signing_key.x509"),
):
    expected = manifest.get(field)
    if not expected:
        continue
    actual = hashlib.sha256((output / name).read_bytes()).hexdigest()
    if actual != expected:
        print(
            f"[FAIL] manifest hash mismatch for {name}: "
            f"artifact={actual} manifest={expected}",
            file=sys.stderr,
        )
        sys.exit(1)
PY

mkdir -p "$OUT_DIR" "$WORK_DIR"

build_versioned_package "$BUILD_DIR" "$BUILD_ID"
build_metapackage "$BUILD_ID"
