#!/usr/bin/env bash
# Convert a freshly built Debian rootfs into the canonical Koma layout.
#
# This runs after mmdebstrap has finished and unmounted its chroot. Doing the
# conversion here, instead of inside the mmdebstrap customize hook, keeps
# mmdebstrap's own apt cleanup from following the absolute compatibility
# symlinks (/etc, /var, /usr) on the host.
#
# Usage: scripts/lib/rootfs-canonicalize.sh <rootfs>

set -Eeuo pipefail

rootfs="${1:-}"
[[ -n "$rootfs" && -d "$rootfs" ]] || {
    echo "[FAIL] rootfs-canonicalize: missing rootfs argument" >&2
    exit 2
}

log() {
    echo "[INFO] rootfs: $*" >&2
}

fail() {
    echo "[FAIL] rootfs: $*" >&2
    exit 1
}

[[ -d "$rootfs/usr" && ! -L "$rootfs/usr" ]] \
    || fail "/usr is not a real directory before canonicalization"
[[ -d "$rootfs/etc" && ! -L "$rootfs/etc" ]] \
    || fail "/etc is not a real directory before canonicalization"
[[ -d "$rootfs/var" && ! -L "$rootfs/var" ]] \
    || fail "/var is not a real directory before canonicalization"

shopt -s nullglob

move_directory() {
    local source="$1"
    local destination="$2"

    [[ -d "$source" && ! -L "$source" ]] || return 0
    mkdir -p "$(dirname "$destination")"
    if [[ -e "$destination" ]]; then
        cp -a "$source/." "$destination/"
        rm -rf "$source"
    else
        mv "$source" "$destination"
    fi
}

replace_with_symlink() {
    local path="$1"
    local target="$2"

    if [[ -L "$path" ]]; then
        rm -f "$path"
    elif [[ -d "$path" ]]; then
        if [[ -n "$(find "$path" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
            mkdir -p "$target"
            cp -a "$path/." "$target/"
        fi
        rm -rf "$path"
    elif [[ -e "$path" ]]; then
        rm -f "$path"
    fi
    ln -s "$target" "$path"
}

mkdir -p \
    "$rootfs/linux/boot" \
    "$rootfs/linux/config" \
    "$rootfs/system" \
    "$rootfs/home" \
    "$rootfs/proc" \
    "$rootfs/sys" \
    "$rootfs/dev" \
    "$rootfs/run"

log "moving /usr, /etc and /var into the canonical tree"
move_directory "$rootfs/usr" "$rootfs/linux/resources"
move_directory "$rootfs/etc" "$rootfs/system/config"
move_directory "$rootfs/var" "$rootfs/system/data"

replace_with_symlink "$rootfs/usr" "/linux/resources"
replace_with_symlink "$rootfs/etc" "/system/config"
replace_with_symlink "$rootfs/var" "/system/data"
# Keep the legacy top-level aliases pointing at exactly the same canonical
# locations as their /usr counterparts. Debian's apt compares the inodes of
# /bin vs /usr/bin, /sbin vs /usr/sbin, /lib vs /usr/lib and /lib64 vs
# /usr/lib64; any mismatch produces the "Unmerged usr" warning on every apt
# operation. /usr is /linux/resources, so /sbin and /lib64 must resolve to
# /linux/resources/sbin and /linux/resources/lib64 (not to bin/lib).
replace_with_symlink "$rootfs/bin" "/linux/resources/bin"
replace_with_symlink "$rootfs/sbin" "/linux/resources/sbin"
replace_with_symlink "$rootfs/lib" "/linux/resources/lib"
replace_with_symlink "$rootfs/lib64" "/linux/resources/lib64"

# Debian stores the ELF interpreter under /usr/lib64 (a relative symlink into
# /usr/lib/x86_64-linux-gnu). Keep it reachable through /lib as well, since
# some prebuilt binaries still name /lib/ld-linux-x86-64.so.2 explicitly.
if [[ -e "$rootfs/linux/resources/lib64/ld-linux-x86-64.so.2" ]]; then
    ln -sfn ../lib64/ld-linux-x86-64.so.2 \
        "$rootfs/linux/resources/lib/ld-linux-x86-64.so.2"
fi

replace_with_symlink "$rootfs/boot" "/linux/boot"
replace_with_symlink "$rootfs/srv" "/system/data"
replace_with_symlink "$rootfs/tmp" "/system/temp"

mkdir -p \
    "$rootfs/linux/boot/efi" \
    "$rootfs/linux/config/koma" \
    "$rootfs/linux/config/udev" \
    "$rootfs/system/config" \
    "$rootfs/system/data/koma/builds" \
    "$rootfs/system/data/koma/boot" \
    "$rootfs/system/data/koma/lib" \
    "$rootfs/system/data/koma/logs" \
    "$rootfs/system/spaces" \
    "$rootfs/system/temp" \
    "$rootfs/run/koma" \
    "$rootfs/home"
chmod 1777 "$rootfs/system/temp"

ln -sfn /run "$rootfs/system/data/run"

# udev owns /etc/udev. The canonical layout keeps the upstream rules under
# /linux/config/udev and exposes them through /etc/udev.
if [[ -d "$rootfs/system/config/udev" && ! -L "$rootfs/system/config/udev" ]]; then
    rm -rf "$rootfs/linux/config/udev"
    mv "$rootfs/system/config/udev" "$rootfs/linux/config/udev"
fi
mkdir -p "$rootfs/linux/config/udev"
ln -sfn /linux/config/udev "$rootfs/system/config/udev"

# The CA bundle and OpenSSL configuration live in /linux/resources/lib/ssl;
# /etc/ssl is the compatibility symlink used by the runtime. Debian's
# /usr/lib/ssl contains the OpenSSL helper tree and symlinks into /etc/ssl, so
# merge the two trees instead of replacing the OpenSSL package payload.
ssl_source="$rootfs/system/config/ssl"
ssl_target="$rootfs/linux/resources/lib/ssl"
if [[ -d "$ssl_source" && ! -L "$ssl_source" ]]; then
    mkdir -p "$ssl_target"
    shopt -s dotglob
    for entry in "$ssl_source"/*; do
        name="${entry##*/}"
        rm -rf "${ssl_target:?}/$name"
        mv "$entry" "$ssl_target/$name"
    done
    shopt -u dotglob
    rmdir "$ssl_source" 2>/dev/null || true
fi
mkdir -p "$ssl_target"
ln -sfn /linux/resources/lib/ssl "$rootfs/system/config/ssl"

# komad and the E2E suite address binaries through /linux/resources/bin, while
# the packages install them under /usr/sbin (now /linux/resources/sbin). Keep
# both names working without moving the dpkg-owned files.
if [[ -d "$rootfs/linux/resources/sbin" ]]; then
    for entry in "$rootfs/linux/resources/sbin"/*; do
        name="${entry##*/}"
        destination="$rootfs/linux/resources/bin/$name"
        [[ -e "$destination" || -L "$destination" ]] && continue
        ln -s "/linux/resources/sbin/$name" "$destination"
    done
fi
ln -sfn /linux/resources/bin/agetty "$rootfs/linux/resources/bin/getty"
ln -sfn komad "$rootfs/linux/resources/bin/init"

if ! mountpoint -q "$rootfs/dev" 2>/dev/null; then
    find "$rootfs/dev" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
fi
if ! mountpoint -q "$rootfs/proc" 2>/dev/null; then
    find "$rootfs/proc" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
fi
if ! mountpoint -q "$rootfs/sys" 2>/dev/null; then
    find "$rootfs/sys" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
fi

log "canonicalization complete"
