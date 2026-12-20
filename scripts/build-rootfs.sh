#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Debian root filesystem for a Koma disk image.
#
# The rootfs is produced by mmdebstrap with a minbase Debian installation plus
# the explicit Koma runtime package set, then converted to the canonical
# /linux, /system and /home layout by scripts/lib/rootfs-customize.sh.
#
# KOMA_REPO_PROFILE=local (default) installs from the signed local test
# repository and keeps file:///system/data/koma/repo in the test image.
# KOMA_REPO_PROFILE=release bootstraps from a temporary local repository signed
# with the local bootstrap key, removes that repository/source/key before
# finishing, and leaves only the HTTPS koma.sources and the official public
# key embedded by koma-base in the production image.
#
# Usage:
#   scripts/build-rootfs.sh [--test] [--force] [build-id ...]
#
# The first build ID is the primary kernel. Additional build IDs are installed
# side by side. Without a build ID, the newest complete build is used.
#
# Environment:
#   KOMA_REPO_OUT        local repository (default build/output/repo)
#   KOMA_DEB_OUT         .deb input directory (default build/output/debs)
#   KOMA_ROOTFS_CACHE    cache root (default build/cache/rootfs)
#   KOMA_ROOTFS_TEST     1 to install koma-tests (default 0)
#   KOMA_REPO_PROFILE    local (default) or release
#   KOMA_REPO_URL        HTTPS repository URL for the release profile
#
# The rootfs path is printed on stdout; progress goes to stderr.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KOMA_REPO_PROFILE="${KOMA_REPO_PROFILE:-local}"
export KOMA_REPO_URL="${KOMA_REPO_URL:-https://komalinux.github.io/komalinux/}"
# shellcheck source=../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=../config/versions.env
source "$ROOT/config/versions.env"
# shellcheck source=lib/apt-key.sh
source "$ROOT/scripts/lib/apt-key.sh"

BUILD_ID_RE='^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$'
REPO_DIR="${KOMA_REPO_OUT:-$ROOT/build/output/repo}"
DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
CACHE_ROOT="${KOMA_ROOTFS_CACHE:-$ROOT/build/cache/rootfs}"
TEST_IMAGE="${KOMA_ROOTFS_TEST:-0}"
FORCE=0
BUILD_IDS=()

# Keep this list explicit and reviewable. The Debian base is minbase; every
# runtime dependency needed by komad, udev/kmod, the network stack, the E2E
# suites and the firmware checks is listed here.
INCLUDE_PACKAGES=(
    ca-certificates
    dbus
    dosfstools
    e2fsprogs
    fdisk
    firmware-atheros
    firmware-brcm80211
    firmware-iwlwifi
    firmware-linux-free
    firmware-realtek
    iwd
    kmod
    login
    network-manager
    openssl
    passwd
    sudo
    systemd-standalone-sysusers
    udev
    util-linux
    xz-utils
    zstd
)
INCLUDE_CSV="$(IFS=,; printf '%s' "${INCLUDE_PACKAGES[*]}")"

usage() {
    cat <<'EOF'
usage: scripts/build-rootfs.sh [--test] [--force] [build-id ...]

  Build (or reuse) the cached Debian root filesystem. The path is printed on
  stdout.

  env:
    KOMA_REPO_PROFILE   local (default) or release
    KOMA_REPO_URL       HTTPS repository URL for the release profile
    KOMA_REPO_OUT       local APT repository for the local profile
                        (default build/output/repo)
    KOMA_DEB_OUT        .deb input directory (default build/output/debs)
    KOMA_ROOTFS_CACHE   cache root (default build/cache/rootfs)
    KOMA_ROOTFS_TEST    1 to include koma-tests
EOF
}

log() {
    echo "[INFO] rootfs: $*" >&2
}

fail() {
    echo "[FAIL] rootfs: $*" >&2
    exit 1
}

latest_complete_build() {
    local build_dir candidate
    for build_dir in "$ROOT"/build/output/*; do
        [[ -d "$build_dir" ]] || continue
        candidate="${build_dir##*/}"
        [[ "$candidate" =~ $BUILD_ID_RE ]] || continue
        [[ -s "$build_dir/vmlinuz" ]] || continue
        [[ -s "$build_dir/manifest.json" ]] || continue
        [[ -s "$build_dir/initramfs.cpio.zst" ]] || continue
        printf '%s\n' "$candidate"
    done | sort -V | tail -n 1
}

while (($#)); do
    case "$1" in
        --test)
            TEST_IMAGE=1
            ;;
        --force)
            FORCE=1
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        -*)
            usage >&2
            fail "unknown argument: $1"
            ;;
        *)
            BUILD_IDS+=("$1")
            ;;
    esac
    shift
done

if ((${#BUILD_IDS[@]} == 0)); then
    primary="$(latest_complete_build)"
    [[ -n "$primary" ]] \
        || fail "no complete build found under build/output; run make build first"
    BUILD_IDS=("$primary")
fi

for build_id in "${BUILD_IDS[@]}"; do
    [[ "$build_id" =~ $BUILD_ID_RE ]] || fail "invalid build ID: $build_id"
    [[ -d "$ROOT/build/output/$build_id" ]] \
        || fail "build output directory is missing: build/output/$build_id"
done

for command in mmdebstrap sha256sum sort tail awk python3 mountpoint; do
    command -v "$command" >/dev/null 2>&1 \
        || fail "required command is missing: $command"
done

[[ -n "$DEBIAN_SUITE" && -n "$DEBIAN_MIRROR" ]] \
    || fail "DEBIAN_SUITE/DEBIAN_MIRROR are not defined in config/versions.env"

koma_apt_profile_validate

if [[ "$KOMA_REPO_PROFILE" == "local" ]]; then
    # The repository must already reflect the current .deb files. The Makefile
    # builds it as the invoking user before the root container starts; generating
    # it here as root would leave the GPG home and keyring inaccessible to later
    # host-user package builds.
    [[ -s "$REPO_DIR/dists/koma/Release" && -s "$REPO_DIR/repo-manifest.json" ]] \
        || fail "local APT repository is missing: $REPO_DIR (run make repo or make build)"
    for build_id in "${BUILD_IDS[@]}"; do
        compgen -G "$REPO_DIR/pool/main/koma-kernel-${build_id}_*.deb" >/dev/null \
            || fail "kernel package for $build_id is missing from $REPO_DIR; run make kernel-deb"
    done
    if [[ "$TEST_IMAGE" == "1" ]]; then
        compgen -G "$REPO_DIR/pool/main/koma-tests_*.deb" >/dev/null \
            || fail "koma-tests package is missing from $REPO_DIR; run make deb"
    fi
else
    [[ -d "$DEB_DIR" ]] \
        || fail "package directory is missing: $DEB_DIR (run make deb and make kernel-deb)"
    for build_id in "${BUILD_IDS[@]}"; do
        compgen -G "$DEB_DIR/koma-kernel-${build_id}_*.deb" >/dev/null \
            || fail "kernel package for $build_id is missing from $DEB_DIR; run make kernel-deb"
    done
    compgen -G "$DEB_DIR/koma-base_*.deb" >/dev/null \
        || fail "koma-base package is missing from $DEB_DIR; run make deb"
    if [[ "$TEST_IMAGE" == "1" ]]; then
        compgen -G "$DEB_DIR/koma-tests_*.deb" >/dev/null \
            || fail "koma-tests package is missing from $DEB_DIR; run make deb"
    fi
fi

fingerprint="$(koma_apt_key_ensure)"
[[ -n "$fingerprint" ]] || fail "could not resolve the APT signing key"
[[ -s "$KOMA_APT_PUBLIC_KEY" ]] \
    || fail "APT public key is missing: $KOMA_APT_PUBLIC_KEY"

if [[ "$KOMA_REPO_PROFILE" == "release" ]]; then
    deb_hash="$(
        find "$DEB_DIR" -maxdepth 1 -type f -name '*.deb' -print0 |
            sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}'
    )"
else
    deb_hash="$(
        sha256sum \
            "$REPO_DIR/dists/koma/main/binary-amd64/Packages" \
            "$REPO_DIR/repo-manifest.json"
    )"
fi

cache_key="$(
    {
        printf 'schema=koma-rootfs-v2\n'
        printf 'version=%s\nstage=%s\n' "$KOMA_VERSION" "$KOMA_STAGE"
        printf 'suite=%s\nmirror=%s\n' "$DEBIAN_SUITE" "$DEBIAN_MIRROR"
        printf 'profile=%s\nurl=%s\n' "$KOMA_REPO_PROFILE" "$KOMA_REPO_URL"
        printf 'test=%s\n' "$TEST_IMAGE"
        printf 'builds=%s\n' "${BUILD_IDS[*]}"
        printf 'packages=%s\n' "$INCLUDE_CSV"
        printf 'key=%s\n' "$fingerprint"
        printf 'debs=%s\n' "$deb_hash"
        sha256sum \
            "$ROOT/scripts/build-rootfs.sh" \
            "$ROOT/scripts/lib/rootfs-customize.sh" \
            "$ROOT/scripts/lib/rootfs-canonicalize.sh" \
            "$ROOT/scripts/koma-kernel-retention.sh"
    } | sha256sum | awk '{print $1}'
)"

CACHE_BASE="$CACHE_ROOT/uid-$(id -u)"
CACHE_DIR="$CACHE_BASE/$cache_key"
ROOTFS="$CACHE_DIR/rootfs"
STAMP="$CACHE_DIR/stamp"
MANIFEST="$CACHE_DIR/rootfs-manifest.json"

if [[ "$FORCE" -eq 0 && -d "$ROOTFS" && -s "$STAMP" ]] &&
    [[ "$(cat "$STAMP")" == "$cache_key" ]]; then
    log "reusing cached rootfs $ROOTFS"
    printf '%s\n' "$ROOTFS"
    exit 0
fi

if [[ "$FORCE" -eq 1 ]]; then
    rm -rf "$CACHE_DIR"
fi
mkdir -p "$CACHE_BASE"

if [[ "$(id -u)" -eq 0 ]]; then
    mmdebstrap_mode="root"
else
    mmdebstrap_mode="unshare"
fi

WORK_TARGET="$CACHE_DIR/rootfs.tmp.$$"
LOG_FILE="$CACHE_DIR/mmdebstrap.log"
BOOTSTRAP_REPO="$REPO_DIR"
BOOTSTRAP_REPO_TMP=""
rm -rf "$WORK_TARGET"
mkdir -p "$CACHE_DIR"

cleanup_tmp() {
    rm -rf "$WORK_TARGET"
    if [[ -n "$BOOTSTRAP_REPO_TMP" ]]; then
        rm -rf "$BOOTSTRAP_REPO_TMP"
    fi
}
trap cleanup_tmp EXIT

if [[ "$KOMA_REPO_PROFILE" == "release" ]]; then
    BOOTSTRAP_REPO="$CACHE_DIR/bootstrap-repo.$$"
    rm -rf "$BOOTSTRAP_REPO"
    BOOTSTRAP_REPO_TMP="$BOOTSTRAP_REPO"
    bootstrap_gnupghome="$ROOT/build/cache/gnupg-repo"
    bootstrap_key_info="$(
        env -u KOMA_APT_PUBLIC_KEY \
            -u KOMA_APT_PUBLIC_KEY_ARMORED \
            -u KOMA_APT_KEY_FINGERPRINT_FILE \
            -u KOMA_APT_KEY_FINGERPRINT \
            -u KOMA_GPG_FINGERPRINT \
            ROOT="$ROOT" \
            KOMA_REPO_PROFILE=local \
            KOMA_APT_KEY_CACHE="$KOMA_APT_KEY_CACHE" \
            KOMA_APT_GNUPGHOME="$bootstrap_gnupghome" \
            bash -c '
                set -Eeuo pipefail
                # shellcheck source=scripts/lib/apt-key.sh
                source "$1/scripts/lib/apt-key.sh"
                bootstrap_fingerprint="$(koma_apt_key_ensure)"
                printf "%s\n%s\n" "$bootstrap_fingerprint" "$KOMA_APT_PUBLIC_KEY"
            ' _ "$ROOT"
    )"
    mapfile -t bootstrap_key_lines <<<"$bootstrap_key_info"
    [[ "${#bootstrap_key_lines[@]}" -eq 2 ]] \
        || fail "could not resolve the local bootstrap key for the release rootfs"
    bootstrap_fingerprint="${bootstrap_key_lines[0]}"
    bootstrap_public_key="${bootstrap_key_lines[1]}"
    [[ -s "$bootstrap_public_key" ]] \
        || fail "bootstrap public key is missing: $bootstrap_public_key"
    [[ "$bootstrap_fingerprint" != "$fingerprint" ]] \
        || fail "release bootstrap key must differ from the official release key ($fingerprint)"

    log "building a temporary local bootstrap repository signed with the local bootstrap key"
    if ! env -u KOMA_APT_PUBLIC_KEY \
        -u KOMA_APT_PUBLIC_KEY_ARMORED \
        -u KOMA_APT_KEY_FINGERPRINT_FILE \
        -u KOMA_APT_KEY_FINGERPRINT \
        -u KOMA_GPG_FINGERPRINT \
        KOMA_REPO_PROFILE=local \
        KOMA_REPO_URL="$KOMA_REPO_URL" \
        KOMA_APT_KEY_CACHE="$KOMA_APT_KEY_CACHE" \
        KOMA_APT_GNUPGHOME="$bootstrap_gnupghome" \
        KOMA_DEB_OUT="$DEB_DIR" \
        KOMA_REPO_OUT="$BOOTSTRAP_REPO" \
        "$ROOT/scripts/build-apt-repo.sh" >&2; then
        fail "failed to build the release bootstrap repository"
    fi
else
    bootstrap_public_key="$KOMA_APT_PUBLIC_KEY"
fi

export KOMA_ROOTFS_BUILD_IDS="${BUILD_IDS[*]}"
export KOMA_ROOTFS_PRIMARY_BUILD="${BUILD_IDS[0]}"
export KOMA_ROOTFS_TEST="$TEST_IMAGE"
export KOMA_ROOTFS_PROFILE="$KOMA_REPO_PROFILE"
export KOMA_ROOTFS_REPO_URL="$KOMA_REPO_URL"
export KOMA_ROOTFS_REPO="$BOOTSTRAP_REPO"
export KOMA_ROOTFS_BOOTSTRAP_KEY="$bootstrap_public_key"
export DEBIAN_FRONTEND=noninteractive

log "running mmdebstrap ($mmdebstrap_mode) for suite $DEBIAN_SUITE"
if ! mmdebstrap \
    --mode="$mmdebstrap_mode" \
    --arch=amd64 \
    --variant=minbase \
    --components=main,non-free-firmware \
    --include="$INCLUDE_CSV" \
    --customize-hook="$ROOT/scripts/lib/rootfs-customize.sh" \
    "$DEBIAN_SUITE" "$WORK_TARGET" "$DEBIAN_MIRROR" \
    > "$LOG_FILE" 2>&1; then
    tail -n 80 "$LOG_FILE" >&2 || true
    fail "mmdebstrap failed; full log: $LOG_FILE"
fi

if [[ -n "$BOOTSTRAP_REPO_TMP" ]]; then
    rm -rf "$BOOTSTRAP_REPO_TMP"
    BOOTSTRAP_REPO_TMP=""
fi
trap - EXIT

final_keyring="$WORK_TARGET/linux/resources/share/keyrings/koma-archive-keyring.gpg"
[[ -s "$final_keyring" ]] \
    || fail "rootfs archive keyring is missing: $final_keyring"
final_keyring_fingerprint="$(koma_apt_key_file_fingerprint "$final_keyring")"
[[ "$final_keyring_fingerprint" == "$fingerprint" ]] \
    || fail "rootfs archive keyring fingerprint $final_keyring_fingerprint does not match the selected profile key $fingerprint"
[[ ! -e "$WORK_TARGET/run/koma-bootstrap-keyring.gpg" ]] \
    || fail "temporary bootstrap keyring leaked into the rootfs"
[[ ! -e "$WORK_TARGET/etc/apt/sources.list.d/koma-bootstrap.sources" ]] \
    || fail "temporary bootstrap source leaked into the rootfs"

# mmdebstrap unmounts its chroot before returning. Convert the Debian layout
# into the canonical Koma layout now that no apt cleanup is running.
"$ROOT/scripts/lib/rootfs-canonicalize.sh" "$WORK_TARGET"

python3 - "$MANIFEST" "$WORK_TARGET/koma-rootfs-packages.txt" \
    "$KOMA_VERSION" "$KOMA_STAGE" "$DEBIAN_SUITE" \
    "$TEST_IMAGE" "$fingerprint" "$KOMA_REPO_PROFILE" "$KOMA_REPO_URL" \
    "${BUILD_IDS[@]}" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

(
    manifest_path,
    packages_path,
    version,
    stage,
    suite,
    test_image,
    fingerprint,
    repo_profile,
    repo_url,
    *build_ids,
) = sys.argv[1:]

packages = {}
path = Path(packages_path)
if path.is_file():
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) >= 2:
            packages[parts[0]] = parts[1]
    path.unlink()

manifest = {
    "schema_version": 1,
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "version": version,
    "stage": stage,
    "debian_suite": suite,
    "test_image": test_image == "1",
    "repo_profile": repo_profile,
    "repo_url": repo_url,
    "apt_key_fingerprint": fingerprint,
    "builds": build_ids,
    "package_count": len(packages),
    "packages": packages,
}
out = Path(manifest_path)
out.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"[INFO] rootfs: manifest {out}", file=sys.stderr)
PY

mv "$WORK_TARGET" "$ROOTFS"
printf '%s\n' "$cache_key" > "$STAMP"

log "rootfs ready: $ROOTFS"
printf '%s\n' "$ROOTFS"
