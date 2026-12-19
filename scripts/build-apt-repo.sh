#!/usr/bin/env bash
set -Eeuo pipefail

# Build the static signed APT repository used by the local image and by the
# release publication workflow (KOMA_REPO_PROFILE=local|release).
#
# Layout:
#   <out>/dists/koma/Release{,.gpg}
#   <out>/dists/koma/InRelease
#   <out>/dists/koma/main/binary-amd64/Packages{,.gz}
#   <out>/pool/main/<package>.deb
#   <out>/.nojekyll
#
# The Release file is signed with the key selected by scripts/lib/apt-key.sh
# for KOMA_REPO_PROFILE: the local test key or the official release key.
# The repository is consumed through /etc/apt/sources.list.d/koma.sources and
# the public key embedded in koma-base at
# /linux/resources/share/keyrings/koma-archive-keyring.gpg.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=lib/apt-key.sh
source "$ROOT/scripts/lib/apt-key.sh"

DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
OUT_DIR="${KOMA_REPO_OUT:-$ROOT/build/output/repo}"
SUITE="${KOMA_REPO_SUITE:-koma}"
COMPONENT="${KOMA_REPO_COMPONENT:-main}"
CODENAME="${KOMA_REPO_CODENAME:-koma}"
ARCH="amd64"

usage() {
    cat <<'EOF'
usage: scripts/build-apt-repo.sh [--deb-dir DIR] [--out DIR]

  Package .deb files as a signed static APT repository.

  env:
    KOMA_DEB_OUT       input .deb directory (default build/output/debs)
    KOMA_REPO_OUT      output repository directory (default build/output/repo)
    KOMA_REPO_SUITE    Release Suite (default koma)
    KOMA_REPO_COMPONENT Release Component (default main)
    KOMA_REPO_PROFILE  local (default) or release key profile
    KOMA_REPO_URL      HTTPS repository URL for the release profile
EOF
}

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

while (($#)); do
    case "$1" in
        --deb-dir)
            (($# >= 2)) || fail "--deb-dir requires a value"
            DEB_DIR="$2"
            shift 2
            ;;
        --out)
            (($# >= 2)) || fail "--out requires a value"
            OUT_DIR="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            usage >&2
            fail "unknown argument: $1"
            ;;
    esac
done

for command in dpkg-scanpackages apt-ftparchive gzip python3 gpg gpgv realpath; do
    command -v "$command" >/dev/null 2>&1 \
        || fail "required command is missing: $command"
done

koma_apt_profile_validate

[[ -d "$DEB_DIR" ]] || fail "package directory does not exist: $DEB_DIR"
DEB_DIR="$(realpath -m "$DEB_DIR")"
OUT_DIR="$(realpath -m "$OUT_DIR")"

shopt -s nullglob
DEBS=("$DEB_DIR"/*.deb)
((${#DEBS[@]})) || fail "no .deb packages found in $DEB_DIR"

# Never delete an arbitrary path: only replace a repository tree that either
# does not exist or is recognisably ours.
if [[ -e "$OUT_DIR" ]]; then
    [[ -f "$OUT_DIR/.koma-apt-repo" || -d "$OUT_DIR/dists" ]] \
        || fail "refusing to replace unrecognised directory: $OUT_DIR"
    rm -rf "$OUT_DIR"
fi

POOL_DIR="$OUT_DIR/pool/$COMPONENT"
DIST_DIR="$OUT_DIR/dists/$SUITE"
BINARY_DIR="$DIST_DIR/$COMPONENT/binary-$ARCH"
mkdir -p "$POOL_DIR" "$BINARY_DIR"
: > "$OUT_DIR/.koma-apt-repo"
: > "$OUT_DIR/.nojekyll"

for deb in "${DEBS[@]}"; do
    target="$POOL_DIR/$(basename "$deb")"
    if ! ln "$deb" "$target" 2>/dev/null; then
        cp -p "$deb" "$target"
    fi
done

echo "[INFO] apt-repo: indexing $((${#DEBS[@]})) packages"
(
    cd "$OUT_DIR"
    dpkg-scanpackages -m "pool/$COMPONENT" /dev/null > "$BINARY_DIR/Packages"
)
gzip -9 -n -c "$BINARY_DIR/Packages" > "$BINARY_DIR/Packages.gz"

release_tmp="$(mktemp "$OUT_DIR/.Release.XXXXXX")"
trap 'rm -f "$release_tmp"' EXIT
apt-ftparchive \
    -o "APT::FTPArchive::Release::Origin=Koma" \
    -o "APT::FTPArchive::Release::Label=Koma" \
    -o "APT::FTPArchive::Release::Suite=$SUITE" \
    -o "APT::FTPArchive::Release::Codename=$CODENAME" \
    -o "APT::FTPArchive::Release::Version=$KOMA_VERSION" \
    -o "APT::FTPArchive::Release::Architectures=$ARCH" \
    -o "APT::FTPArchive::Release::Components=$COMPONENT" \
    -o "APT::FTPArchive::Release::Description=Koma OS ${KOMA_REPO_PROFILE} package repository" \
    release "$DIST_DIR" > "$release_tmp"
mv "$release_tmp" "$DIST_DIR/Release"
trap - EXIT

fingerprint="$(koma_apt_key_ensure)"
koma_apt_key_require_signing_key "$fingerprint"
koma_apt_key_sign_release "$DIST_DIR/Release" "$fingerprint"

gpgv --keyring "$KOMA_APT_PUBLIC_KEY" \
    "$DIST_DIR/Release.gpg" "$DIST_DIR/Release" >/dev/null \
    || fail "Release.gpg verification failed"
gpgv --keyring "$KOMA_APT_PUBLIC_KEY" \
    "$DIST_DIR/InRelease" >/dev/null \
    || fail "InRelease verification failed"

grep -Fxq "Suite: $SUITE" "$DIST_DIR/Release" \
    || fail "Release has no Suite: $SUITE"
grep -Fxq "Codename: $CODENAME" "$DIST_DIR/Release" \
    || fail "Release has no Codename: $CODENAME"
grep -Fxq "Components: $COMPONENT" "$DIST_DIR/Release" \
    || fail "Release has no Components: $COMPONENT"
grep -Fxq "Architectures: $ARCH" "$DIST_DIR/Release" \
    || fail "Release has no Architectures: $ARCH"

python3 - "$OUT_DIR" "$DEB_DIR" "$SUITE" "$COMPONENT" "$ARCH" \
    "$fingerprint" "$KOMA_REPO_PROFILE" "${DEBS[@]}" <<'PY'
import hashlib
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

(
    out_dir,
    deb_dir,
    suite,
    component,
    arch,
    fingerprint,
    profile,
    *debs,
) = sys.argv[1:]

packages = []
for deb in debs:
    path = Path(deb)
    packages.append(
        {
            "file": path.name,
            "size": path.stat().st_size,
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        }
    )

manifest = {
    "schema_version": 1,
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "suite": suite,
    "component": component,
    "architecture": arch,
    "profile": profile,
    "key_fingerprint": fingerprint,
    "package_count": len(packages),
    "packages": sorted(packages, key=lambda item: item["file"]),
}
out = Path(out_dir) / "repo-manifest.json"
out.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"[INFO] apt-repo: manifest {out}")
PY

echo "[PASS] apt-repo $OUT_DIR ($KOMA_REPO_PROFILE)"
