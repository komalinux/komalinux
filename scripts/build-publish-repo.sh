#!/usr/bin/env bash
set -Eeuo pipefail

# Build the curated, signed APT repository published on GitHub Pages.
#
# Curation policy:
#   - latest Debian revision/version of each Koma package (koma-base, koma,
#     komad, komasys, koma-tests);
#   - exactly one versioned kernel package (the selected / newest build) and
#     the matching koma-kernel metapackage;
#   - koma-base must have been built with KOMA_REPO_PROFILE=release (HTTPS URI
#     and the official archive keyring at the canonical path).
#
# The resulting tree contains dists/, pool/ and .nojekyll, is signed with the
# release key (Release.gpg + InRelease) and is ready for upload-pages-artifact.
#
# Usage:
#   scripts/build-publish-repo.sh [--deb-dir DIR] [--out DIR]
#                                 [--build-id ID] [--previous-repo DIR]
#
# Environment:
#   KOMA_DEB_OUT          input .deb directory (default build/output/debs)
#   KOMA_PUBLISH_OUT      output repository directory
#                         (default build/output/publish-repo)
#   KOMA_REPO_URL         HTTPS repository URL (default Pages URL)
#   KOMA_REPO_PROFILE     must be release (forced)
#   KOMA_APT_* / KOMA_GPG_* release key configuration from lib/apt-key.sh

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KOMA_REPO_PROFILE="release"
export KOMA_REPO_URL="${KOMA_REPO_URL:-https://komalinux.github.io/komalinux/}"
# shellcheck source=../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=lib/apt-key.sh
source "$ROOT/scripts/lib/apt-key.sh"

DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
OUT_DIR="${KOMA_PUBLISH_OUT:-$ROOT/build/output/publish-repo}"
BUILD_ID=""
PREVIOUS_REPO=""
SUITE="${KOMA_REPO_SUITE:-koma}"
COMPONENT="${KOMA_REPO_COMPONENT:-main}"
ARCH="amd64"
BUILD_ID_RE='^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$'
CURATED_PACKAGES=(koma-base koma komad komasys koma-tests)

usage() {
    cat <<'EOF'
usage: scripts/build-publish-repo.sh [options]

  --deb-dir DIR         input .deb directory (default build/output/debs)
  --out DIR             output repository directory
                        (default build/output/publish-repo)
  --build-id ID         kernel build ID to publish (default: newest present)
  --previous-repo DIR   copy extra pool files from a previous repo into the
                        new pool without indexing them (Pages/CDN grace)
  --help                show this help

  env:
    KOMA_REPO_URL       HTTPS repository URL compiled into koma-base
    KOMA_DEB_OUT        fallback input directory
    KOMA_PUBLISH_OUT    fallback output directory
    KOMA_GPG_PRIVATE_KEY_FILE / KOMA_GPG_PRIVATE_KEY / KOMA_GPG_PASSPHRASE
    KOMA_APT_GNUPGHOME, KOMA_APT_RELEASE_PUBLIC_KEY, KOMA_GPG_FINGERPRINT
EOF
}

fail() {
    echo "[FAIL] publish-repo: $*" >&2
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
        --build-id)
            (($# >= 2)) || fail "--build-id requires a value"
            BUILD_ID="$2"
            shift 2
            ;;
        --previous-repo)
            (($# >= 2)) || fail "--previous-repo requires a value"
            PREVIOUS_REPO="$2"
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

for command in dpkg-deb dpkg gpg gpgv realpath cp find sort awk grep du; do
    command -v "$command" >/dev/null 2>&1 \
        || fail "required command is missing: $command"
done

koma_apt_profile_validate
[[ "$KOMA_REPO_URL" =~ ^https://[^/[:space:]]+/ ]] \
    || fail "release repository URL must be HTTPS: $KOMA_REPO_URL"

[[ -d "$DEB_DIR" ]] || fail "package directory does not exist: $DEB_DIR"
DEB_DIR="$(realpath -m "$DEB_DIR")"
OUT_DIR="$(realpath -m "$OUT_DIR")"
if [[ -n "$PREVIOUS_REPO" ]]; then
    [[ -d "$PREVIOUS_REPO" ]] \
        || fail "previous repository does not exist: $PREVIOUS_REPO"
    PREVIOUS_REPO="$(realpath -m "$PREVIOUS_REPO")"
fi

fingerprint="$(koma_apt_key_ensure)"
[[ -n "$fingerprint" ]] || fail "could not resolve the official release key"
koma_apt_key_require_signing_key "$fingerprint"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/koma-publish-repo.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
CURATED_DIR="$TMP_DIR/debs"
mkdir -p "$CURATED_DIR"

shopt -s nullglob

latest_deb_for_package() {
    local package="$1"
    local -a candidates=("$DEB_DIR/${package}_"*.deb)
    local deb version best="" best_version="" best_name=""

    ((${#candidates[@]} > 0)) \
        || fail "no .deb found for package $package in $DEB_DIR"
    for deb in "${candidates[@]}"; do
        version="$(dpkg-deb --field "$deb" Version)"
        [[ -n "$version" ]] || fail "cannot read Version from $deb"
        if [[ -z "$best" ]]; then
            best="$deb"
            best_version="$version"
            best_name="${deb##*/}"
        elif dpkg --compare-versions "$version" gt "$best_version"; then
            best="$deb"
            best_version="$version"
            best_name="${deb##*/}"
        elif dpkg --compare-versions "$version" eq "$best_version" &&
            [[ "${deb##*/}" > "$best_name" ]]; then
            best="$deb"
            best_version="$version"
            best_name="${deb##*/}"
        fi
    done
    printf '%s\n' "$best"
}

SELECTED_DEBS=()
for package in "${CURATED_PACKAGES[@]}"; do
    selected="$(latest_deb_for_package "$package")"
    SELECTED_DEBS+=("$selected")
    echo "[INFO] publish-repo: $package -> $(basename "$selected") ($(dpkg-deb --field "$selected" Version))"
done

# Select the kernel build.
if [[ -n "$BUILD_ID" ]]; then
    [[ "$BUILD_ID" =~ $BUILD_ID_RE ]] || fail "invalid build ID: $BUILD_ID"
else
    latest_build=""
    for deb in "$DEB_DIR"/koma-kernel-*.deb; do
        [[ -f "$deb" ]] || continue
        base="${deb##*/}"
        if [[ "$base" =~ ^koma-kernel-([0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+)_[^_]+_[^_]+\.deb$ ]]; then
            candidate="${BASH_REMATCH[1]}"
            if [[ -z "$latest_build" ]] ||
                [[ "$(printf '%s\n%s\n' "$latest_build" "$candidate" | sort -V | tail -n 1)" == "$candidate" ]]; then
                latest_build="$candidate"
            fi
        fi
    done
    [[ -n "$latest_build" ]] \
        || fail "no versioned koma-kernel-<build-id> .deb found in $DEB_DIR"
    BUILD_ID="$latest_build"
fi

kernel_candidates=("$DEB_DIR"/koma-kernel-"$BUILD_ID"_*.deb)
((${#kernel_candidates[@]} > 0)) \
    || fail "kernel package for build $BUILD_ID is missing from $DEB_DIR"
KERNEL_DEB=""
KERNEL_VERSION=""
for deb in "${kernel_candidates[@]}"; do
    if [[ "$(dpkg-deb --field "$deb" Package)" != "koma-kernel-$BUILD_ID" ]]; then
        fail "unexpected Package in $(basename "$deb")"
    fi
    version="$(dpkg-deb --field "$deb" Version)"
    if [[ -z "$KERNEL_DEB" ]] ||
        dpkg --compare-versions "$version" gt "$KERNEL_VERSION"; then
        KERNEL_DEB="$deb"
        KERNEL_VERSION="$version"
    fi
done
[[ -n "$KERNEL_DEB" ]] || fail "could not select the kernel package for $BUILD_ID"
SELECTED_DEBS+=("$KERNEL_DEB")
echo "[INFO] publish-repo: kernel -> $(basename "$KERNEL_DEB") ($KERNEL_VERSION)"

# Find and validate the metapackage that pins exactly the selected kernel.
EXPECTED_META_DEPENDS="koma-kernel-${BUILD_ID} (= ${KERNEL_VERSION})"
META_DEB=""
META_VERSION=""
for deb in "$DEB_DIR"/koma-kernel_*.deb; do
    [[ -f "$deb" ]] || continue
    [[ "$(dpkg-deb --field "$deb" Package)" == "koma-kernel" ]] || continue
    depends="$(dpkg-deb --field "$deb" Depends)"
    if [[ "$depends" == "$EXPECTED_META_DEPENDS" ]]; then
        version="$(dpkg-deb --field "$deb" Version)"
        if [[ -z "$META_DEB" ]] ||
            dpkg --compare-versions "$version" gt "$META_VERSION"; then
            META_DEB="$deb"
            META_VERSION="$version"
        fi
    fi
done
[[ -n "$META_DEB" ]] || fail \
    "koma-kernel metapackage depending on exactly '$EXPECTED_META_DEPENDS' was not found in $DEB_DIR"
SELECTED_DEBS+=("$META_DEB")
echo "[INFO] publish-repo: metapackage -> $(basename "$META_DEB") ($META_VERSION)"

# Validate the selected koma-base was built in the release profile.
BASE_DEB=""
for deb in "${SELECTED_DEBS[@]}"; do
    if [[ "$(dpkg-deb --field "$deb" Package)" == "koma-base" ]]; then
        BASE_DEB="$deb"
        break
    fi
done
[[ -n "$BASE_DEB" ]] || fail "selected koma-base package is missing"

base_payload="$TMP_DIR/base-payload"
mkdir -p "$base_payload"
dpkg-deb -x "$BASE_DEB" "$base_payload"

base_sources="$base_payload/etc/apt/sources.list.d/koma.sources"
[[ -s "$base_sources" ]] \
    || fail "koma-base $(basename "$BASE_DEB") has no koma.sources"
grep -Fxq "URIs: $KOMA_REPO_URL" "$base_sources" \
    || fail "koma-base was not built for release URL $KOMA_REPO_URL (found: $(grep '^URIs:' "$base_sources" || true))"
grep -Fxq 'Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg' "$base_sources" \
    || fail "koma-base koma.sources does not use Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg"
if grep -Fq 'file://' "$base_sources" || ! grep -Eq '^URIs: https://' "$base_sources"; then
    fail "koma-base must be generated with the release profile (HTTPS URI)"
fi

base_keyring="$base_payload/linux/resources/share/keyrings/koma-archive-keyring.gpg"
[[ -s "$base_keyring" ]] \
    || fail "koma-base is missing /linux/resources/share/keyrings/koma-archive-keyring.gpg"
base_key_fingerprint="$(koma_apt_key_file_fingerprint "$base_keyring")"
[[ "$base_key_fingerprint" == "$fingerprint" ]] \
    || fail "koma-base keyring ($base_key_fingerprint) does not match the official release key ($fingerprint)"
if [[ -e "$base_payload/etc/apt/keyrings/koma.gpg" ]]; then
    fail "koma-base still ships the legacy /etc/apt/keyrings/koma.gpg path"
fi

# Stage only the curated packages and build the signed repository.
for deb in "${SELECTED_DEBS[@]}"; do
    cp -p "$deb" "$CURATED_DIR/"
done

export KOMA_REPO_PROFILE KOMA_REPO_URL
export KOMA_APT_GNUPGHOME KOMA_APT_KEY_CACHE KOMA_APT_PUBLIC_KEY \
    KOMA_APT_PUBLIC_KEY_ARMORED KOMA_APT_KEY_FINGERPRINT_FILE
export KOMA_GPG_FINGERPRINT="$fingerprint"
if [[ -n "${KOMA_GPG_PRIVATE_KEY_FILE:-}" ]]; then
    export KOMA_GPG_PRIVATE_KEY_FILE
fi
if [[ -n "${KOMA_GPG_PRIVATE_KEY:-}" ]]; then
    export KOMA_GPG_PRIVATE_KEY
fi
if [[ -n "${KOMA_GPG_PASSPHRASE:-}" ]]; then
    export KOMA_GPG_PASSPHRASE
fi

KOMA_REPO_PROFILE=release \
KOMA_REPO_URL="$KOMA_REPO_URL" \
KOMA_DEB_OUT="$CURATED_DIR" \
KOMA_REPO_OUT="$OUT_DIR" \
KOMA_REPO_SUITE="$SUITE" \
KOMA_REPO_COMPONENT="$COMPONENT" \
    "$ROOT/scripts/build-apt-repo.sh"

: > "$OUT_DIR/.nojekyll"

# Grace period: keep old pool files reachable for clients/caches that still
# hold the previous Packages index (GitHub Pages/CDN max-age is ~10 minutes).
# They are intentionally not indexed in the new Packages/Release.
if [[ -n "$PREVIOUS_REPO" && -d "$PREVIOUS_REPO/pool/$COMPONENT" ]]; then
    grace_count=0
    for old_deb in "$PREVIOUS_REPO/pool/$COMPONENT"/*.deb; do
        [[ -f "$old_deb" ]] || continue
        name="${old_deb##*/}"
        if [[ ! -e "$OUT_DIR/pool/$COMPONENT/$name" ]]; then
            cp -p "$old_deb" "$OUT_DIR/pool/$COMPONENT/$name"
            grace_count=$((grace_count + 1))
        fi
    done
    echo "[INFO] publish-repo: grace pool files carried over: $grace_count"
fi

# Final validation of the published tree.
[[ -f "$OUT_DIR/.nojekyll" ]] || fail "published repository is missing .nojekyll"
for required in \
    "$OUT_DIR/dists/$SUITE/Release" \
    "$OUT_DIR/dists/$SUITE/Release.gpg" \
    "$OUT_DIR/dists/$SUITE/InRelease" \
    "$OUT_DIR/dists/$SUITE/$COMPONENT/binary-$ARCH/Packages" \
    "$OUT_DIR/dists/$SUITE/$COMPONENT/binary-$ARCH/Packages.gz" \
    "$OUT_DIR/repo-manifest.json"; do
    [[ -s "$required" ]] || fail "published repository is missing $required"
done

for deb in "${SELECTED_DEBS[@]}"; do
    [[ -s "$OUT_DIR/pool/$COMPONENT/${deb##*/}" ]] \
        || fail "curated package missing from pool: ${deb##*/}"
done

gpgv --keyring "$KOMA_APT_PUBLIC_KEY" \
    "$OUT_DIR/dists/$SUITE/InRelease" >/dev/null \
    || fail "published InRelease verification failed"
gpgv --keyring "$KOMA_APT_PUBLIC_KEY" \
    "$OUT_DIR/dists/$SUITE/Release.gpg" "$OUT_DIR/dists/$SUITE/Release" >/dev/null \
    || fail "published Release.gpg verification failed"

packages_list="$OUT_DIR/dists/$SUITE/$COMPONENT/binary-$ARCH/Packages"
for package in koma-base koma komad komasys koma-tests "koma-kernel-$BUILD_ID" koma-kernel; do
    grep -Fxq "Package: $package" "$packages_list" \
        || fail "published Packages does not contain $package"
done
extra_kernels="$(grep -E '^Package: koma-kernel-[0-9]' "$packages_list" |
    grep -Fxv "Package: koma-kernel-$BUILD_ID" || true)"
[[ -z "$extra_kernels" ]] \
    || fail "published Packages contains unexpected kernel packages: $extra_kernels"

oversized="$(find "$OUT_DIR" -type f -size +100M -print -quit)"
[[ -z "$oversized" ]] \
    || fail "file exceeds GitHub Pages 100 MiB limit: $oversized"

total_size="$(du -sh "$OUT_DIR" | awk '{print $1}')"
max_size="$(find "$OUT_DIR" -type f -printf '%s %p\n' | sort -n | tail -n 1 | awk '{print $1}')"
echo "[INFO] publish-repo: $BUILD_ID, key $fingerprint, total $total_size, largest file $max_size bytes"
echo "[PASS] publish-repo $OUT_DIR"
