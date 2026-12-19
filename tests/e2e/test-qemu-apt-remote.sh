#!/usr/bin/env bash
set -Eeuo pipefail

# Phase 2D remote APT E2E test (opt-in):
#   KOMA_E2E_REMOTE=1 tests/e2e/test-qemu-apt-remote.sh [build-id]
#
# Validates the published HTTPS repository (GitHub Pages), polls until the new
# signed InRelease/Release.gpg and package index are visible, builds a release
# profile disk image bootstrapped with the official key, and boots it twice:
#   boot1: apt update, real remote download/install, apt upgrade, active kernel
#          preserved and old builds still in the GRUB menu.
#   boot2: the system boots normally after the upgrade with the same active
#          kernel and build entries.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT/tests/e2e/lib.sh"

if [[ "${KOMA_E2E_REMOTE:-0}" != "1" ]]; then
    echo "[INFO] test-qemu-apt-remote: opt-in test skipped; set KOMA_E2E_REMOTE=1 and publish the Pages repo first"
    exit 0
fi

export KOMA_REPO_PROFILE=release
export KOMA_REPO_URL="${KOMA_REPO_URL:-https://komalinux.github.io/komalinux/}"
export KOMA_REPO_URL="${KOMA_REPO_URL%/}/"
export KOMA_TEST_IMAGE=1
# shellcheck source=../../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=../../config/versions.env
source "$ROOT/config/versions.env"
# shellcheck source=../../scripts/lib/apt-key.sh
source "$ROOT/scripts/lib/apt-key.sh"

BUILD_ID="${1:-}"
koma_select_build "$BUILD_ID"
IMAGE="${KOMA_REMOTE_DISK_IMAGE:-$OUTPUT_DIR/koma-disk-apt-remote.img}"
STUB_ARTIFACT="$OUTPUT_DIR/koma-grub-stub-apt-remote.cfg"
MENU_ARTIFACT="$OUTPUT_DIR/koma-grub-menu-apt-remote.cfg"
MANIFEST_ARTIFACT="$OUTPUT_DIR/koma-disk-apt-remote-manifest.json"
export TIMEOUT_SECONDS="${KOMA_QEMU_TIMEOUT_SECONDS:-600}"
SELFTEST="qemu-apt-remote-$BUILD_ID"
DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
POLL_ATTEMPTS="${KOMA_REPO_POLL_ATTEMPTS:-30}"
POLL_INTERVAL="${KOMA_REPO_POLL_INTERVAL_SECONDS:-10}"
SECONDARY_BUILD_ID="${KOMA_REMOTE_SECONDARY_BUILD_ID:-}"

koma_require_commands curl gpgv gzip sgdisk blkid grub-script-check \
    qemu-system-x86_64 timeout python3 dpkg dpkg-deb tar

koma_apt_profile_validate
fingerprint="$(koma_apt_key_ensure)"
[[ -n "$fingerprint" ]] || koma_test_fail "could not resolve the official release key"
[[ -s "$KOMA_APT_PUBLIC_KEY" ]] \
    || koma_test_fail "official public key is missing: $KOMA_APT_PUBLIC_KEY"
if ! GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --list-secret-keys "$fingerprint" \
    >/dev/null 2>&1; then
    koma_test_fail "official signing key $fingerprint is unavailable; set KOMA_GPG_PRIVATE_KEY_FILE/KOMA_GPG_PRIVATE_KEY to build the release bootstrap repository"
fi

[[ -d "$DEB_DIR" ]] || koma_test_fail "package directory is missing: $DEB_DIR"
if ! compgen -G "$DEB_DIR/koma-kernel-${BUILD_ID}_"*.deb >/dev/null; then
    koma_test_fail "kernel package for $BUILD_ID is missing from $DEB_DIR; run make kernel-deb"
fi
if ! compgen -G "$DEB_DIR/koma-base_"*.deb >/dev/null; then
    koma_test_fail "koma-base is missing from $DEB_DIR; build the release profile packages first"
fi
if ! compgen -G "$DEB_DIR/koma-tests_"*.deb >/dev/null; then
    koma_test_fail "koma-tests is missing from $DEB_DIR; run KOMA_REPO_PROFILE=release make deb"
fi

# Verify the locally selected koma-base really uses the release profile.
latest_base=""
for deb in "$DEB_DIR"/koma-base_*.deb; do
    if [[ -z "$latest_base" ]] ||
        dpkg --compare-versions "$(dpkg-deb --field "$deb" Version)" gt \
            "$(dpkg-deb --field "$latest_base" Version)"; then
        latest_base="$deb"
    fi
done
[[ -n "$latest_base" ]] || koma_test_fail "no koma-base .deb found in $DEB_DIR"
base_sources_text="$(dpkg-deb --fsys-tarfile "$latest_base" |
    tar -xOf - ./etc/apt/sources.list.d/koma.sources)"
grep -Fxq "URIs: $KOMA_REPO_URL" <<<"$base_sources_text" \
    || koma_test_fail "selected koma-base does not use release URL $KOMA_REPO_URL (rebuild with KOMA_REPO_PROFILE=release)"
grep -Fxq 'Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg' <<<"$base_sources_text" \
    || koma_test_fail "selected koma-base does not use the canonical archive keyring"
if grep -Fq 'file://' <<<"$base_sources_text"; then
    koma_test_fail "selected koma-base still contains a file:// source"
fi

if [[ -z "$SECONDARY_BUILD_ID" ]]; then
    for deb in "$DEB_DIR"/koma-kernel-*.deb; do
        base="${deb##*/}"
        [[ "$base" =~ ^koma-kernel-([0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+)_[^_]+_[^_]+\.deb$ ]] \
            || continue
        candidate="${BASH_REMATCH[1]}"
        [[ "$candidate" == "$BUILD_ID" ]] && continue
        if [[ -z "$SECONDARY_BUILD_ID" ]] ||
            [[ "$(printf '%s\n%s\n' "$SECONDARY_BUILD_ID" "$candidate" | sort -V | tail -n 1)" == "$candidate" ]]; then
            SECONDARY_BUILD_ID="$candidate"
        fi
    done
fi

echo "[INFO] polling $KOMA_REPO_URL for a signed InRelease with $BUILD_ID"
poll_tmp="$(mktemp -d "${TMPDIR:-/tmp}/koma-remote-poll.XXXXXX")"
trap 'rm -rf "$poll_tmp"' EXIT
poll_ok=0
attempt=1
while ((attempt <= POLL_ATTEMPTS)); do
    rm -f "$poll_tmp/InRelease" "$poll_tmp/Release" "$poll_tmp/Release.gpg" \
        "$poll_tmp/Packages.gz" "$poll_tmp/.nojekyll"
    if curl -fsS --max-time 20 "$KOMA_REPO_URL/.nojekyll" \
            -o "$poll_tmp/.nojekyll" >/dev/null 2>&1 &&
        curl -fsS --max-time 20 "$KOMA_REPO_URL/dists/koma/InRelease" \
            -o "$poll_tmp/InRelease" &&
        curl -fsS --max-time 20 "$KOMA_REPO_URL/dists/koma/Release" \
            -o "$poll_tmp/Release" &&
        curl -fsS --max-time 20 "$KOMA_REPO_URL/dists/koma/Release.gpg" \
            -o "$poll_tmp/Release.gpg" &&
        curl -fsS --max-time 20 \
            "$KOMA_REPO_URL/dists/koma/main/binary-amd64/Packages.gz" \
            -o "$poll_tmp/Packages.gz" &&
        gpgv --keyring "$KOMA_APT_PUBLIC_KEY" "$poll_tmp/InRelease" >/dev/null 2>&1 &&
        gpgv --keyring "$KOMA_APT_PUBLIC_KEY" "$poll_tmp/Release.gpg" \
            "$poll_tmp/Release" >/dev/null 2>&1; then
        if gzip -dc "$poll_tmp/Packages.gz" |
            grep -Fxq "Package: koma-kernel-$BUILD_ID"; then
            poll_ok=1
            break
        fi
    fi
    echo "[INFO] remote repository not ready yet (attempt $attempt/$POLL_ATTEMPTS); waiting ${POLL_INTERVAL}s"
    sleep "$POLL_INTERVAL"
    attempt=$((attempt + 1))
done
if [[ "$poll_ok" != "1" ]]; then
    koma_test_fail "published repository did not expose a valid signed InRelease/Packages for $BUILD_ID"
fi
echo "[INFO] signed InRelease, Release.gpg, .nojekyll and Packages are visible for $BUILD_ID"
rm -rf "$poll_tmp"
trap - EXIT

koma_setup_ovmf "$OUTPUT_DIR/OVMF_VARS_apt_remote.fd"
koma_setup_qemu
koma_prepare_initramfs "$BUILD_ID"

build_args=("$BUILD_ID")
if [[ -n "$SECONDARY_BUILD_ID" ]]; then
    [[ -d "$ROOT/build/output/$SECONDARY_BUILD_ID" ]] \
        || koma_test_fail "secondary build output directory is missing: build/output/$SECONDARY_BUILD_ID"
    build_args+=("$SECONDARY_BUILD_ID")
fi

echo "[INFO] building Phase 2D release-profile disk image for $BUILD_ID (secondary=${SECONDARY_BUILD_ID:-none})"
KOMA_REPO_PROFILE=release \
KOMA_REPO_URL="$KOMA_REPO_URL" \
KOMA_TEST_IMAGE=1 \
KOMA_DEB_OUT="$DEB_DIR" \
KOMA_DISK_IMAGE="$IMAGE" \
KOMA_DISK_MANIFEST="$MANIFEST_ARTIFACT" \
KOMA_GRUB_STUB_OUT="$STUB_ARTIFACT" \
KOMA_GRUB_MENU_OUT="$MENU_ARTIFACT" \
KOMA_GRUB_TIMEOUT=0 \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=$SELFTEST" \
    "$ROOT/scripts/build-disk-image.sh" "${build_args[@]}"

grub-script-check "$STUB_ARTIFACT" || koma_test_fail "grub-script-check rejected the ESP stub"
grub-script-check "$MENU_ARTIFACT" || koma_test_fail "grub-script-check rejected the mutable menu"
grep -q "koma.selftest=$SELFTEST" "$MENU_ARTIFACT" \
    || koma_test_fail "GRUB entries have no automated remote apt selftest argument"

python3 - "$MANIFEST_ARTIFACT" "$BUILD_ID" "$KOMA_REPO_URL" "$fingerprint" "$SECONDARY_BUILD_ID" <<'PY' \
    || koma_test_fail "invalid Phase 2D release rootfs manifest"
import json
import sys

manifest_path, build_id, repo_url, fingerprint, secondary = sys.argv[1:]
with open(manifest_path, encoding="utf-8") as handle:
    manifest = json.load(handle)

rootfs = manifest.get("rootfs")
assert rootfs, manifest
assert rootfs.get("test_image") is True, rootfs
assert rootfs.get("repo_profile") == "release", rootfs
assert rootfs.get("repo_url") == repo_url, rootfs
assert rootfs.get("apt_key_fingerprint") == fingerprint, rootfs
assert build_id in rootfs.get("builds", []), rootfs
if secondary:
    assert secondary in rootfs.get("builds", []), rootfs
packages = rootfs.get("packages", {})
assert packages.get("koma-base"), rootfs
assert packages.get("koma"), rootfs
assert packages.get("komad"), rootfs
assert packages.get("komasys"), rootfs
assert packages.get("koma-tests"), rootfs
assert not packages.get("systemd"), rootfs
PY
echo "[INFO] host-side Phase 2D release rootfs manifest is consistent"

for label in boot1 boot2; do
    serial_log="$OUTPUT_DIR/qemu-apt-remote-serial-$label.log"
    koma_run_qemu "$serial_log" "$IMAGE"
    koma_check_boot_header "$serial_log" "$BUILD_ID"
    koma_check_serial "$serial_log" "[INFO] running selftest $SELFTEST"
    koma_check_serial "$serial_log" "[INFO] apt-remote: repositório HTTPS, chave e identidade validados"
    koma_check_serial "$serial_log" "[INFO] apt-remote: canonical root symlinks preservados"
    koma_check_serial "$serial_log" "[INFO] apt-remote: pacotes Koma instalados e systemd ausente"
    if [[ "$label" == "boot1" ]]; then
        koma_check_serial "$serial_log" "[INFO] apt-remote: apt-get update remoto concluído"
        koma_check_serial "$serial_log" "[INFO] apt-remote: download/instalação remota validada"
        koma_check_serial "$serial_log" "[INFO] apt-remote: apt-get upgrade remoto concluído"
        koma_check_serial "$serial_log" "[INFO] apt-remote: kernel ativo preservado e builds antigas no GRUB"
        koma_check_serial "$serial_log" "[PASS] $SELFTEST boot1"
    else
        koma_check_serial "$serial_log" "[INFO] apt-remote: boot após upgrade validado"
        koma_check_serial "$serial_log" "[PASS] $SELFTEST boot2"
        koma_check_serial "$serial_log" "[PASS] $SELFTEST"
    fi
    koma_check_common_log "$serial_log"
done

koma_finish "$OUTPUT_DIR/qemu-apt-remote-serial-boot1.log" \
    "$OUTPUT_DIR/qemu-apt-remote-serial-boot2.log"
echo "[PASS] test-qemu-apt-remote $BUILD_ID"
echo "[INFO] serial transcripts: $OUTPUT_DIR/qemu-apt-remote-serial-boot{1,2}.log"
