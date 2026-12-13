#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Debian packages for the Koma OS Rust binaries.
#
# Each package is assembled in a temporary staging tree and packaged with
# dpkg-deb. The SemVer comes from the [package] section of the crate manifest
# and the Debian revision is derived from the packages already present in the
# output directory:
#
#   koma_<ver>-<rev>_amd64.deb        /linux/resources/bin/koma
#   komad_<ver>-<rev>_amd64.deb       /linux/resources/bin/komad
#   komasys_<ver>-<rev>_amd64.deb     /linux/resources/bin/komasys
#   koma-tests_<ver>-<rev>_amd64.deb  /linux/resources/bin/koma-selftest
#
# Usage:
#   scripts/build-debs.sh                 # all four packages
#   scripts/build-debs.sh koma            # a single package
#   scripts/build-debs.sh koma komad      # an explicit subset
#
# Environment:
#   KOMA_DEB_OUT         output directory (default: build/output/debs)
#   KOMA_DEB_MAINTAINER  Maintainer field value
#   KOMA_DEB_SKIP_BUILD  set to 1 to package existing release binaries

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
WORK_DIR="$ROOT/build/tmp"
TARGET="x86_64-unknown-linux-musl"
ARCH="amd64"
MAINTAINER="${KOMA_DEB_MAINTAINER:-Koma OS Maintainers <koma@koma.local>}"
SKIP_BUILD="${KOMA_DEB_SKIP_BUILD:-0}"

ALL_PACKAGES=(koma komad komasys koma-tests)

declare -A CRATE=(
    [koma]=koma
    [komad]=komad
    [komasys]=komasys
    [koma-tests]=koma-selftest
)

declare -A DEST=(
    [koma]=/linux/resources/bin/koma
    [komad]=/linux/resources/bin/komad
    [komasys]=/linux/resources/bin/komasys
    [koma-tests]=/linux/resources/bin/koma-selftest
)

declare -A SECTION=(
    [koma]=admin
    [komad]=admin
    [komasys]=admin
    [koma-tests]=devel
)

declare -A SUMMARY=(
    [koma]="Koma OS space isolation CLI"
    [komad]="Koma OS PID 1 supervisor"
    [komasys]="Koma OS administrative CLI"
    [koma-tests]="Koma OS integration test harness"
)

declare -A DESCRIPTION=(
    [koma]="Provides the koma space command for OverlayFS and namespace isolated environments."
    [komad]="The Koma OS init process, responsible for mounting runtime filesystems and supervising services."
    [komasys]="Queries the komad administrative socket and reports the installed builds and active system state."
    [koma-tests]="Contains only the koma-selftest binary, intended for test and CI images and never for production images."
)

STAGING_DIRS=()
shopt -s nullglob

usage() {
    cat <<'EOF'
usage: scripts/build-debs.sh [package ...]

  package: koma, komad, komasys or koma-tests
           (omit to build all four packages)

  The Debian revision is calculated automatically from the .deb files already
  present in the output directory: -1, -2, -3, ...

  env:
    KOMA_DEB_OUT         output directory (default: build/output/debs)
    KOMA_DEB_MAINTAINER  Maintainer field value
    KOMA_DEB_SKIP_BUILD  set to 1 to package existing release binaries
EOF
}

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

cleanup() {
    local dir
    if ((${#STAGING_DIRS[@]})); then
        for dir in "${STAGING_DIRS[@]}"; do
            rm -rf "$dir"
        done
    fi
}
trap cleanup EXIT

valid_package() {
    local package="$1"
    [[ -n "${CRATE[$package]+set}" ]]
}

crate_version() {
    local crate="$1"
    local manifest="$ROOT/$crate/Cargo.toml"

    [[ -f "$manifest" ]] || fail "missing crate manifest: $manifest"

    awk '
        /^[[:space:]]*\[package\][[:space:]]*$/ { in_package = 1; next }
        /^[[:space:]]*\[/ { in_package = 0 }
        in_package && /^[[:space:]]*version[[:space:]]*=/ {
            line = $0
            sub(/^[^=]*=[[:space:]]*"/, "", line)
            sub(/".*$/, "", line)
            print line
            exit
        }
    ' "$manifest"
}

next_revision() {
    local package="$1"
    local version="$2"
    local existing base suffix revision maximum=0

    for existing in "$OUT_DIR/${package}_${version}"-*_"$ARCH".deb; do
        base="$(basename "$existing")"
        suffix="${base#"${package}_${version}-"}"
        revision="${suffix%_"$ARCH".deb}"
        [[ "$revision" =~ ^[0-9]+$ ]] || continue
        if ((10#$revision > maximum)); then
            maximum=$((10#$revision))
        fi
    done

    printf '%s\n' "$((maximum + 1))"
}

write_control() {
    local package="$1"
    local version="$2"
    local revision="$3"
    local package_root="$4"
    local installed_size

    installed_size="$(du -sk --exclude=DEBIAN "$package_root" | awk '{print $1}')"

    cat > "$package_root/DEBIAN/control" <<EOF
Package: $package
Version: $version-$revision
Architecture: $ARCH
Maintainer: $MAINTAINER
Installed-Size: $installed_size
Section: ${SECTION[$package]}
Priority: optional
Description: ${SUMMARY[$package]}
 ${DESCRIPTION[$package]}
EOF
}

validate_package() {
    local deb="$1"
    local package="$2"
    local version="$3"
    local revision="$4"
    local destination="$5"

    [[ -s "$deb" ]] || fail "package was not created: $deb"
    [[ "$(dpkg-deb --field "$deb" Package)" == "$package" ]] \
        || fail "unexpected Package field in $deb"
    [[ "$(dpkg-deb --field "$deb" Version)" == "$version-$revision" ]] \
        || fail "unexpected Version field in $deb"
    [[ "$(dpkg-deb --field "$deb" Architecture)" == "$ARCH" ]] \
        || fail "unexpected Architecture field in $deb"

    dpkg-deb --info "$deb" >/dev/null \
        || fail "dpkg-deb could not read package metadata: $deb"
    dpkg-deb --contents "$deb" | awk '{print $NF}' \
        | grep -Fxq "./${destination#/}" \
        || fail "package payload is missing $destination: $deb"
}

build_package() {
    local package="$1"
    local crate="${CRATE[$package]}"
    local destination="${DEST[$package]}"
    local version
    local revision
    local binary
    local staging
    local package_root
    local temporary_deb
    local deb

    version="$(crate_version "$crate")"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] \
        || fail "invalid SemVer for $crate: '$version'"

    revision="$(next_revision "$package" "$version")"
    binary="$ROOT/target/$TARGET/release/$crate"
    [[ -x "$binary" ]] || fail "release binary is missing: $binary"
    if readelf -l "$binary" 2>/dev/null | grep -q "INTERP"; then
        fail "dynamically linked Rust binary: $binary"
    fi

    staging="$(mktemp -d "$WORK_DIR/${package}.XXXXXX")"
    STAGING_DIRS+=("$staging")
    package_root="$staging/root"

    mkdir -p "$package_root/DEBIAN"
    install -D -m 0755 "$binary" "$package_root$destination"
    write_control "$package" "$version" "$revision" "$package_root"

    find "$package_root" -type d -exec chmod 0755 {} +
    find "$package_root" -type f -exec chmod 0644 {} +
    chmod 0755 "$package_root$destination"

    temporary_deb="$staging/${package}_${version}-${revision}_${ARCH}.deb"
    dpkg-deb --root-owner-group --build "$package_root" "$temporary_deb" >/dev/null

    deb="$OUT_DIR/${package}_${version}-${revision}_${ARCH}.deb"
    validate_package "$temporary_deb" "$package" "$version" "$revision" "$destination"
    mv "$temporary_deb" "$deb"

    echo "[PASS] deb $deb"
}

PACKAGES=()
for argument in "$@"; do
    case "$argument" in
        --help|-h)
            usage
            exit 0
            ;;
        -*)
            usage >&2
            fail "unknown argument: $argument"
            ;;
        *)
            valid_package "$argument" \
                || fail "unknown package: $argument (use koma, komad, komasys or koma-tests)"
            duplicate=0
            if ((${#PACKAGES[@]})); then
                for existing in "${PACKAGES[@]}"; do
                    [[ "$existing" == "$argument" ]] && duplicate=1
                done
            fi
            if ((duplicate == 0)); then
                PACKAGES+=("$argument")
            fi
            ;;
    esac
done

if ((${#PACKAGES[@]} == 0)); then
    PACKAGES=("${ALL_PACKAGES[@]}")
fi

for command in dpkg-deb readelf install du awk sed find grep mv; do
    command -v "$command" >/dev/null 2>&1 \
        || fail "required command is missing: $command"
done

mkdir -p "$OUT_DIR" "$WORK_DIR"

if [[ "$SKIP_BUILD" != "1" ]]; then
    command -v cargo >/dev/null 2>&1 \
        || fail "required command is missing: cargo"

    if command -v rustup >/dev/null 2>&1; then
        rustup target list --installed | grep -qx "$TARGET" \
            || fail "Rust target is missing: $TARGET"
    fi

    declare -a cargo_arguments=()
    for package in "${PACKAGES[@]}"; do
        cargo_arguments+=(-p "${CRATE[$package]}")
    done

    echo "[INFO] building Rust release binaries for: ${PACKAGES[*]}"
    cd "$ROOT"
    cargo build --release --target "$TARGET" "${cargo_arguments[@]}"
else
    echo "[INFO] skipping cargo build (KOMA_DEB_SKIP_BUILD=1)"
fi

for package in "${PACKAGES[@]}"; do
    build_package "$package"
done
