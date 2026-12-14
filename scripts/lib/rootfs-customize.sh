#!/usr/bin/env bash
# mmdebstrap --customize-hook for the Koma Phase 2C rootfs (installation step).
#
# mmdebstrap invokes this script with the rootfs directory as $1, after the
# Debian base has been installed and while the chroot mounts are still active.
# The script installs koma-base and the Koma packages from the local signed APT
# repository and provisions the temporary koma test account.
#
# The canonical /linux, /system and /home layout is applied *after* mmdebstrap
# returns, by scripts/lib/rootfs-canonicalize.sh. Moving /etc and /var before
# mmdebstrap's cleanup would make absolute compatibility symlinks resolve
# against the host instead of the staged rootfs.
#
# It runs as root (or as root inside an unprivileged user namespace).

set -Eeuo pipefail

rootfs="${1:-}"
[[ -n "$rootfs" && -d "$rootfs" ]] || {
    echo "[FAIL] rootfs-install: missing rootfs argument" >&2
    exit 2
}

log() {
    echo "[INFO] rootfs: $*" >&2
}

fail() {
    echo "[FAIL] rootfs: $*" >&2
    exit 1
}

require_env() {
    local name
    for name in "$@"; do
        [[ -n "${!name:-}" ]] || fail "missing environment variable: $name"
    done
}

require_env \
    KOMA_ROOTFS_BUILD_IDS \
    KOMA_ROOTFS_PRIMARY_BUILD \
    KOMA_ROOTFS_TEST \
    KOMA_ROOTFS_REPO \
    KOMA_ROOTFS_KEY

[[ -d "$KOMA_ROOTFS_REPO" ]] || fail "repository is missing: $KOMA_ROOTFS_REPO"
[[ -s "$KOMA_ROOTFS_KEY" ]] || fail "public key is missing: $KOMA_ROOTFS_KEY"

log "installing the local APT repository in /system/data/koma/repo"
mkdir -p \
    "$rootfs/system/data/koma/repo" \
    "$rootfs/system/data/koma/builds" \
    "$rootfs/system/data/koma/boot" \
    "$rootfs/system/data/koma/lib" \
    "$rootfs/system/data/koma/logs" \
    "$rootfs/linux/config/koma"
rm -rf "$rootfs/system/data/koma/repo"
cp -a "$KOMA_ROOTFS_REPO" "$rootfs/system/data/koma/repo"

mkdir -p "$rootfs/etc/apt/keyrings" "$rootfs/etc/apt/sources.list.d"
install -m 0644 "$KOMA_ROOTFS_KEY" "$rootfs/etc/apt/keyrings/koma.gpg"

cat > "$rootfs/etc/apt/sources.list.d/koma-local.sources" <<'EOF'
Types: deb
URIs: file:///system/data/koma/repo
Suites: koma
Components: main
Signed-By: /etc/apt/keyrings/koma.gpg
EOF

# Build the in-chroot installation script. /tmp is still a real directory at
# this point; the canonical /tmp -> /system/temp symlink is created later.
install_script="$rootfs/tmp/koma-rootfs-install.sh"
{
    cat <<'EOF'
#!/bin/sh
set -e

export DEBIAN_FRONTEND=noninteractive
export KOMA_SKIP_GRUB_UPDATE=1
export PATH=/linux/resources/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

base_deb="$(ls /system/data/koma/repo/pool/main/koma-base_*.deb 2>/dev/null | sort -V | tail -n 1)"
[ -n "$base_deb" ] || { echo "[FAIL] koma-base .deb is missing from the local repository"; exit 1; }

echo "[INFO] rootfs: installing koma-base"
dpkg -i "$base_deb"

# koma-base installed the canonical, enabled koma.sources. The temporary
# bootstrap source must not survive into the image.
rm -f /etc/apt/sources.list.d/koma-local.sources
# mmdebstrap leaves a one-line /etc/apt/sources.list that duplicates the
# deb822 debian.sources installed by koma-base.
rm -f /etc/apt/sources.list

apt-get update
EOF

    printf 'apt-get install -y --no-install-recommends koma komad komasys'
    for build_id in $KOMA_ROOTFS_BUILD_IDS; do
        printf ' koma-kernel-%s' "$build_id"
    done
    printf ' koma-kernel'
    if [[ "$KOMA_ROOTFS_TEST" == "1" ]]; then
        printf ' koma-tests'
    fi
    printf '\n'

    cat <<'EOF'

# Development account used by the QEMU E2E suites. bash is the default
# interactive shell so history and completion work on the serial console and
# on tty1..tty6 (login executes the passwd shell). The sudo group mirrors the
# Debian convention and is authorized by /etc/sudoers.d/koma together with the
# historical wheel group.
getent group wheel >/dev/null 2>&1 || groupadd -r wheel
getent group netdev >/dev/null 2>&1 || groupadd -r netdev
getent group sudo >/dev/null 2>&1 || groupadd -r sudo
getent group koma >/dev/null 2>&1 || groupadd -g 1000 koma
if ! getent passwd koma >/dev/null 2>&1; then
    useradd -u 1000 -g 1000 -G adm,audio,video,input,netdev,wheel,sudo \
        -m -d /home/koma -s /bin/bash koma
fi
usermod -s /bin/bash koma
usermod -aG adm,audio,video,input,netdev,wheel,sudo koma
usermod -p "$(openssl passwd -6 koma)" koma
chmod 0750 /home/koma
chown 1000:1000 /home/koma

# The mmdebstrap base inherits the container hostname (for example the Docker
# container ID). Always pin the image identity and provide a local hosts entry
# so sudo does not emit "unable to resolve host".
printf 'koma\n' > /etc/hostname
cat > /etc/hosts <<'HOSTS'
127.0.0.1 localhost
127.0.1.1 koma
HOSTS

dpkg --configure -a
EOF

    printf '%s\n' "$KOMA_ROOTFS_PRIMARY_BUILD" \
        > "$rootfs/system/data/koma/active-build"
} > "$install_script"
chmod 0755 "$install_script"

log "installing Koma packages from the local repository"
chroot "$rootfs" /bin/sh /tmp/koma-rootfs-install.sh
rm -f "$install_script"

install -m 0644 \
    "$rootfs/linux/boot/kernel/$KOMA_ROOTFS_PRIMARY_BUILD/signing_key.x509" \
    "$rootfs/linux/config/koma/signing_key.x509"

[[ -x "$rootfs/linux/resources/bin/komad" ]] \
    || fail "komad is missing after the Koma package installation"
[[ -x "$rootfs/linux/resources/bin/koma-selftest" || "$KOMA_ROOTFS_TEST" != "1" ]] \
    || fail "koma-tests was requested but koma-selftest is missing"

log "recording the installed package set"
chroot "$rootfs" dpkg-query -W -f='${Package} ${Version}\n' \
    > "$rootfs/koma-rootfs-packages.txt"

log "rootfs installation complete"
