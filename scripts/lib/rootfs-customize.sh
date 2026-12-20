#!/usr/bin/env bash
# mmdebstrap --customize-hook for the Koma rootfs (installation step).
#
# mmdebstrap invokes this script with the rootfs directory as $1, after the
# Debian base has been installed and while the chroot mounts are still active.
# The script installs koma-base and the Koma packages from a temporary local
# bootstrap APT repository signed with a temporary local/test bootstrap key
# (KOMA_REPO_PROFILE=local|release) and provisions the temporary koma test
# account. The final koma-base package supplies the archive keyring for the
# selected profile (the official public key in the release profile).
#
# In the release profile the temporary repository, bootstrap source and
# bootstrap keyring are removed before the image is closed; only the HTTPS
# koma.sources and the official public key at
# /linux/resources/share/keyrings/koma-archive-keyring.gpg remain.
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
    KOMA_ROOTFS_PROFILE \
    KOMA_ROOTFS_REPO_URL \
    KOMA_ROOTFS_REPO \
    KOMA_ROOTFS_BOOTSTRAP_KEY

case "$KOMA_ROOTFS_PROFILE" in
    local)
        ;;
    release)
        [[ "$KOMA_ROOTFS_REPO_URL" =~ ^https://[^/[:space:]]+/ ]] \
            || fail "release profile requires an HTTPS repository URL"
        ;;
    *)
        fail "invalid KOMA_ROOTFS_PROFILE: $KOMA_ROOTFS_PROFILE"
        ;;
esac

[[ -d "$KOMA_ROOTFS_REPO" ]] || fail "repository is missing: $KOMA_ROOTFS_REPO"
[[ -s "$KOMA_ROOTFS_BOOTSTRAP_KEY" ]] \
    || fail "bootstrap public key is missing: $KOMA_ROOTFS_BOOTSTRAP_KEY"

log "installing the temporary local bootstrap APT repository in /system/data/koma/repo"
mkdir -p \
    "$rootfs/system/data/koma/repo" \
    "$rootfs/system/data/koma/builds" \
    "$rootfs/system/data/koma/boot" \
    "$rootfs/system/data/koma/lib" \
    "$rootfs/system/data/koma/logs" \
    "$rootfs/linux/config/koma" \
    "$rootfs/linux/resources/share/keyrings" \
    "$rootfs/run"
rm -rf "$rootfs/system/data/koma/repo"
cp -a "$KOMA_ROOTFS_REPO" "$rootfs/system/data/koma/repo"

# Keep the bootstrap key separate from the final archive keyring installed by
# koma-base. In the release profile the bootstrap repo is signed with a local
# test key, while koma-base supplies the official public key for HTTPS Pages.
install -m 0644 "$KOMA_ROOTFS_BOOTSTRAP_KEY" \
    "$rootfs/run/koma-bootstrap-keyring.gpg"

mkdir -p "$rootfs/etc/apt/sources.list.d"
cat > "$rootfs/etc/apt/sources.list.d/koma-bootstrap.sources" <<'EOF'
Types: deb
URIs: file:///system/data/koma/repo
Suites: koma
Components: main
Signed-By: /run/koma-bootstrap-keyring.gpg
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

# Before canonicalization /usr is still a real directory, so expose the
# package key at the canonical Signed-By path while apt runs in the chroot.
mkdir -p /usr/share/keyrings
ln -sfn /linux/resources/share/keyrings/koma-archive-keyring.gpg \
    /usr/share/keyrings/koma-archive-keyring.gpg
EOF

    if [[ "$KOMA_ROOTFS_PROFILE" == "release" ]]; then
        # koma-base installs the final HTTPS koma.sources. Keep it disabled
        # during the local bootstrap and restore it before closing the image.
        cat <<'EOF'
if [ -f /etc/apt/sources.list.d/koma.sources ]; then
    mv /etc/apt/sources.list.d/koma.sources /run/koma.sources.final
fi
EOF
    else
        # In the local profile koma.sources already points to the same local
        # repository; drop the temporary bootstrap source to avoid duplicates.
        cat <<'EOF'
rm -f /etc/apt/sources.list.d/koma-bootstrap.sources
EOF
    fi

    cat <<'EOF'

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

    cat <<'EOF'

# Deterministic primary build state: apt installs multiple kernel packages in
# dependency order, so the postinst rotation cannot define the image default.
EOF
    printf "printf '%%s\\\\n' '%s' > /system/data/koma/active-build\n" \
        "$KOMA_ROOTFS_PRIMARY_BUILD"
    cat <<'EOF'
previous_build="$(
    for state_dir in /system/data/koma/builds/*; do
        [ -d "$state_dir" ] || continue
        candidate="${state_dir##*/}"
        printf '%s\n' "$candidate" |
            grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$' || continue
EOF
    printf "        [ \"\$candidate\" = '%s' ] && continue\n" \
        "$KOMA_ROOTFS_PRIMARY_BUILD"
    cat <<'EOF'
        printf '%s\n' "$candidate"
    done | sort -V | tail -n 1
)"
if [ -n "$previous_build" ]; then
    printf '%s\n' "$previous_build" > /system/data/koma/previous-build
else
    rm -f /system/data/koma/previous-build
fi
if [ -x /linux/resources/bin/koma-kernel-retention ]; then
    /linux/resources/bin/koma-kernel-retention || true
fi
EOF

    cat <<'EOF'

# Remove the bootstrap-only plumbing. The local profile keeps the repository
# because its koma.sources points at file:///system/data/koma/repo; the
# release profile must keep only the final HTTPS koma.sources.
rm -f /etc/apt/sources.list.d/koma-bootstrap.sources
rm -f /run/koma-bootstrap-keyring.gpg
rm -f /usr/share/keyrings/koma-archive-keyring.gpg
EOF
    if [[ "$KOMA_ROOTFS_PROFILE" == "release" ]]; then
        cat <<'EOF'
if [ -f /run/koma.sources.final ]; then
    mv /run/koma.sources.final /etc/apt/sources.list.d/koma.sources
fi
rm -rf /system/data/koma/repo
EOF
    fi
} > "$install_script"
chmod 0755 "$install_script"

log "installing Koma packages from the local bootstrap repository (profile=$KOMA_ROOTFS_PROFILE)"
chroot "$rootfs" /bin/sh /tmp/koma-rootfs-install.sh
rm -f "$install_script"

# Defensive host-side cleanup so a failed or interrupted chroot script can
# never leak the temporary repository, source or bootstrap key into the image.
rm -f "$rootfs/etc/apt/sources.list.d/koma-bootstrap.sources"
rm -f "$rootfs/run/koma-bootstrap-keyring.gpg"
rm -f "$rootfs/usr/share/keyrings/koma-archive-keyring.gpg"

koma_sources="$rootfs/etc/apt/sources.list.d/koma.sources"
[[ -s "$koma_sources" ]] || fail "koma.sources is missing after installation"
grep -Fxq 'Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg' "$koma_sources" \
    || fail "koma.sources does not use the canonical archive keyring path"
[[ -s "$rootfs/linux/resources/share/keyrings/koma-archive-keyring.gpg" ]] \
    || fail "koma-base archive keyring is missing from /linux/resources/share/keyrings"

if [[ "$KOMA_ROOTFS_PROFILE" == "release" ]]; then
    grep -Fxq "URIs: $KOMA_ROOTFS_REPO_URL" "$koma_sources" \
        || fail "release koma.sources does not point to $KOMA_ROOTFS_REPO_URL"
    if grep -Fq 'file://' "$koma_sources"; then
        fail "release koma.sources must not contain a file:// URI"
    fi
    [[ ! -e "$rootfs/system/data/koma/repo" ]] \
        || fail "release production image must not contain /system/data/koma/repo"
    if compgen -G "$rootfs/etc/apt/sources.list.d/koma-bootstrap.sources" >/dev/null; then
        fail "temporary bootstrap source leaked into the release image"
    fi
    [[ ! -e "$rootfs/run/koma-bootstrap-keyring.gpg" ]] \
        || fail "temporary bootstrap keyring leaked into the release image"
else
    grep -Fxq 'URIs: file:///system/data/koma/repo' "$koma_sources" \
        || fail "local koma.sources does not point to the local repository"
    [[ -d "$rootfs/system/data/koma/repo" ]] \
        || fail "local image is missing /system/data/koma/repo"
fi

[[ -x "$rootfs/linux/resources/bin/komad" ]] \
    || fail "komad is missing after the Koma package installation"
[[ -x "$rootfs/linux/resources/bin/koma-selftest" || "$KOMA_ROOTFS_TEST" != "1" ]] \
    || fail "koma-tests was requested but koma-selftest is missing"

log "recording the installed package set"
chroot "$rootfs" dpkg-query -W -f='${Package} ${Version}\n' \
    > "$rootfs/koma-rootfs-packages.txt"

log "rootfs installation complete"
