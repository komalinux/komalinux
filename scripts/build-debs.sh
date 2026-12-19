#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Debian packages for the Koma OS system identity and Rust binaries.
#
# Each package is assembled in a temporary staging tree and packaged with
# dpkg-deb. Rust package versions come from the [package] section of the crate
# manifest and the Debian revision is derived from the packages already present
# in the output directory. koma-base uses KOMA_VERSION/KOMA_STAGE from
# config/release.env and always uses Debian revision -1:
#
#   koma-base_<ver>~<stage>-1_all.deb     /etc identity, APT policies, helpers
#   koma_<ver>-<rev>_amd64.deb            /linux/resources/bin/koma
#   komad_<ver>-<rev>_amd64.deb           /linux/resources/bin/komad
#   komasys_<ver>-<rev>_amd64.deb         /linux/resources/bin/komasys
#   koma-tests_<ver>-<rev>_amd64.deb      /linux/resources/bin/koma-selftest
#
# Usage:
#   scripts/build-debs.sh                 # all five packages
#   scripts/build-debs.sh koma-base       # only the system identity package
#   scripts/build-debs.sh koma komad      # an explicit subset
#
# Environment:
#   KOMA_DEB_OUT         output directory (default: build/output/debs)
#   KOMA_DEB_MAINTAINER  Maintainer field value
#   KOMA_DEB_SKIP_BUILD  set to 1 to package existing release binaries
#   KOMA_REPO_PROFILE    local (default) or release
#   KOMA_REPO_URL        HTTPS repository URL for the release profile

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=../config/versions.env
source "$ROOT/config/versions.env"
# shellcheck source=lib/apt-key.sh
source "$ROOT/scripts/lib/apt-key.sh"
OUT_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
WORK_DIR="$ROOT/build/tmp"
TARGET="x86_64-unknown-linux-musl"
ARCH="amd64"
MAINTAINER="${KOMA_DEB_MAINTAINER:-Koma OS Maintainers <koma@koma.local>}"
SKIP_BUILD="${KOMA_DEB_SKIP_BUILD:-0}"

ALL_PACKAGES=(koma-base koma komad komasys koma-tests)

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

  package: koma-base, koma, komad, komasys or koma-tests
           (omit to build all five packages)

  The Debian revision for Rust packages is calculated automatically from the
  .deb files already present in the output directory: -1, -2, -3, ...
  koma-base uses KOMA_VERSION/KOMA_STAGE from config/release.env with the
  fixed Debian revision -1.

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
    [[ "$package" == "koma-base" || -n "${CRATE[$package]+set}" ]]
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
    local control_version="$2"
    local arch="$3"
    local package_root="$4"
    local section="$5"
    local summary="$6"
    local description="$7"
    local depends="${8:-}"
    local installed_size

    installed_size="$(du -sk --exclude=DEBIAN "$package_root" | awk '{print $1}')"

    {
        printf 'Package: %s\n' "$package"
        printf 'Version: %s\n' "$control_version"
        printf 'Architecture: %s\n' "$arch"
        printf 'Maintainer: %s\n' "$MAINTAINER"
        printf 'Installed-Size: %s\n' "$installed_size"
        printf 'Section: %s\n' "$section"
        printf 'Priority: optional\n'
        if [ -n "$depends" ]; then
            printf 'Depends: %s\n' "$depends"
        fi
        printf 'Description: %s\n' "$summary"
        printf ' %s\n' "$description"
    } > "$package_root/DEBIAN/control"
}

validate_package() {
    local deb="$1"
    local package="$2"
    local control_version="$3"
    local arch="$4"
    local destination="$5"

    [[ -s "$deb" ]] || fail "package was not created: $deb"
    [[ "$(dpkg-deb --field "$deb" Package)" == "$package" ]] \
        || fail "unexpected Package field in $deb"
    [[ "$(dpkg-deb --field "$deb" Version)" == "$control_version" ]] \
        || fail "unexpected Version field in $deb"
    [[ "$(dpkg-deb --field "$deb" Architecture)" == "$arch" ]] \
        || fail "unexpected Architecture field in $deb"

    dpkg-deb --info "$deb" >/dev/null \
        || fail "dpkg-deb could not read package metadata: $deb"
    dpkg-deb --contents "$deb" | awk '{print $NF}' \
        | grep -Fxq "./${destination#/}" \
        || fail "package payload is missing $destination: $deb"
}

require_content() {
    local deb="$1"
    local path="$2"

    dpkg-deb --contents "$deb" | awk '{print $NF}' | grep -Fxq "./${path#/}" \
        || fail "package payload is missing $path: $deb"
}

build_package() {
    local package="$1"

    if [[ "$package" == "koma-base" ]]; then
        build_koma_base
        return
    fi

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
    write_control "$package" "$version-$revision" "$ARCH" "$package_root" \
        "${SECTION[$package]}" "${SUMMARY[$package]}" "${DESCRIPTION[$package]}"

    find "$package_root" -type d -exec chmod 0755 {} +
    find "$package_root" -type f -exec chmod 0644 {} +
    chmod 0755 "$package_root$destination"

    temporary_deb="$staging/${package}_${version}-${revision}_${ARCH}.deb"
    dpkg-deb --root-owner-group --build "$package_root" "$temporary_deb" >/dev/null

    deb="$OUT_DIR/${package}_${version}-${revision}_${ARCH}.deb"
    validate_package "$temporary_deb" "$package" "$version-$revision" "$ARCH" "$destination"
    mv "$temporary_deb" "$deb"

    echo "[PASS] deb $deb"
}

koma_human_version() {
    if [[ "$KOMA_STAGE" == "release" ]]; then
        printf '%s\n' "$KOMA_VERSION"
    else
        printf '%s-%s\n' "$KOMA_VERSION" "$KOMA_STAGE"
    fi
}

koma_debian_version() {
    if [[ "$KOMA_STAGE" == "release" ]]; then
        printf '%s-1\n' "$KOMA_VERSION"
    else
        printf '%s~%s-1\n' "$KOMA_VERSION" "$KOMA_STAGE"
    fi
}

write_koma_base_preinst() {
    local path="$1"

    cat > "$path" <<'EOF'
#!/bin/sh
set -e

divert_file() {
    path="$1"

    if [ "$(dpkg-divert --truename "$path" 2>/dev/null || true)" != "$path" ]; then
        return 0
    fi

    if [ -e "$path" ] || [ -L "$path" ]; then
        dpkg-divert --package koma-base --divert "$path.distrib" --rename "$path"
    else
        dpkg-divert --package koma-base --divert "$path.distrib" "$path"
    fi
}

case "$1" in
    install|upgrade)
        divert_file /etc/os-release
        divert_file /etc/issue
        ;;
esac

exit 0
EOF
}

write_koma_base_postrm() {
    local path="$1"

    cat > "$path" <<'EOF'
#!/bin/sh
set -e

undivert_file() {
    path="$1"

    if [ "$(dpkg-divert --truename "$path" 2>/dev/null || true)" = "$path" ]; then
        return 0
    fi

    # dpkg removes the package's /etc files before postrm, but be defensive:
    # dpkg-divert --remove --rename refuses to overwrite an existing path.
    rm -f "$path"
    dpkg-divert --package koma-base --remove --rename "$path"
}

case "$1" in
    remove|purge)
        undivert_file /etc/os-release
        undivert_file /etc/issue
        ;;
esac

exit 0
EOF
}

write_koma_base_postinst() {
    local path="$1"

    cat > "$path" <<'EOF'
#!/bin/sh
set -e

case "$1" in
    configure)
        if [ -x /linux/resources/bin/koma-kernel-retention ]; then
            /linux/resources/bin/koma-kernel-retention || true
        fi
        ;;
esac

exit 0
EOF
}

build_koma_base() {
    local human_version
    local debian_version
    local fingerprint
    local repo_uri
    local staging
    local package_root
    local temporary_deb
    local deb
    local path

    [[ "$KOMA_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] \
        || fail "invalid KOMA_VERSION in config/release.env: '$KOMA_VERSION'"
    [[ "$KOMA_STAGE" =~ ^(alpha|beta|release|rc[0-9]+)$ ]] \
        || fail "invalid KOMA_STAGE in config/release.env: '$KOMA_STAGE'"

    koma_apt_profile_validate
    human_version="$(koma_human_version)"
    debian_version="$(koma_debian_version)"
    repo_uri="$(koma_apt_repo_uri)"
    fingerprint="$(koma_apt_key_ensure)"

    staging="$(mktemp -d "$WORK_DIR/koma-base.XXXXXX")"
    STAGING_DIRS+=("$staging")
    package_root="$staging/root"

    mkdir -p \
        "$package_root/DEBIAN" \
        "$package_root/etc/apt/preferences.d" \
        "$package_root/etc/apt/sources.list.d" \
        "$package_root/etc/koma" \
        "$package_root/etc/sudoers.d" \
        "$package_root/linux/resources/bin" \
        "$package_root/linux/resources/lib/koma" \
        "$package_root/linux/resources/share/keyrings"

    cat > "$package_root/etc/os-release" <<EOF
NAME="Koma OS"
ID=koma
ID_LIKE=debian
PRETTY_NAME="Koma OS ${human_version}"
VERSION="${human_version}"
VERSION_ID="${KOMA_VERSION}"
EOF

    printf 'Koma OS %s \\n \\l\n' "$human_version" > "$package_root/etc/issue"

    cat > "$package_root/etc/apt/preferences.d/koma-pins" <<'EOF'
Package: systemd
Pin: version *
Pin-Priority: -1

Package: systemd-sysv
Pin: version *
Pin-Priority: -1

Package: libpam-systemd
Pin: version *
Pin-Priority: -1
EOF

    cat > "$package_root/etc/apt/sources.list.d/debian.sources" <<EOF
Types: deb
URIs: ${DEBIAN_MIRROR}
Suites: ${DEBIAN_SUITE}
Components: main non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

    cat > "$package_root/etc/apt/sources.list.d/koma.sources" <<EOF
Types: deb
URIs: ${repo_uri}
Suites: koma
Components: main
Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg
EOF

    if [[ "$KOMA_REPO_PROFILE" == "release" ]]; then
        grep -Fq 'URIs: https://' "$package_root/etc/apt/sources.list.d/koma.sources" \
            || fail "release profile koma.sources must use an HTTPS URI"
        if grep -Fq 'file://' "$package_root/etc/apt/sources.list.d/koma.sources"; then
            fail "release profile koma.sources must not reference a local file:// URI"
        fi
    else
        grep -Fxq 'URIs: file:///system/data/koma/repo' \
            "$package_root/etc/apt/sources.list.d/koma.sources" \
            || fail "local profile koma.sources must point to file:///system/data/koma/repo"
    fi

    install -D -m 0644 "$KOMA_APT_PUBLIC_KEY" \
        "$package_root/linux/resources/share/keyrings/koma-archive-keyring.gpg"
    [[ -s "$package_root/linux/resources/share/keyrings/koma-archive-keyring.gpg" ]] \
        || fail "koma-base archive keyring was not embedded"
    if [[ "$KOMA_REPO_PROFILE" == "release" ]]; then
        package_key_fingerprint="$(koma_apt_key_file_fingerprint \
            "$package_root/linux/resources/share/keyrings/koma-archive-keyring.gpg")"
        [[ "$package_key_fingerprint" == "$fingerprint" ]] \
            || fail "koma-base release keyring does not match the official key fingerprint"
    fi
    install -D -m 0644 "$ROOT/src/userland/etc/koma/logs.toml" \
        "$package_root/etc/koma/logs.toml"

    cat > "$package_root/etc/sudoers.d/koma" <<'EOF'
Defaults secure_path="/linux/resources/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
%wheel ALL=(ALL:ALL) ALL
%sudo ALL=(ALL:ALL) ALL
EOF

    install -D -m 0755 "$ROOT/scripts/koma-grub-menu.sh" \
        "$package_root/linux/resources/bin/koma-grub-menu"
    install -D -m 0644 "$ROOT/scripts/lib/grub-menu.sh" \
        "$package_root/linux/resources/lib/koma/grub-menu.sh"
    install -D -m 0755 "$ROOT/scripts/koma-kernel-retention.sh" \
        "$package_root/linux/resources/bin/koma-kernel-retention"

    write_control "koma-base" "$debian_version" "all" "$package_root" "admin" \
        "Koma OS distribution identity and package policies" \
        "Provides /etc/os-release, /etc/issue, the APT keyring and sources, pins, the sudo policy, the shared GRUB menu and kernel retention helpers. The base-files files are diverted during installation." \
        "base-files, sudo"
    write_koma_base_preinst "$package_root/DEBIAN/preinst"
    write_koma_base_postinst "$package_root/DEBIAN/postinst"
    write_koma_base_postrm "$package_root/DEBIAN/postrm"

    find "$package_root" -type d -exec chmod 0755 {} +
    find "$package_root" -type f -exec chmod 0644 {} +
    chmod 0755 "$package_root/DEBIAN/preinst" "$package_root/DEBIAN/postinst" \
        "$package_root/DEBIAN/postrm"
    chmod 0755 "$package_root/linux/resources/bin/koma-grub-menu" \
        "$package_root/linux/resources/bin/koma-kernel-retention"
    chmod 0440 "$package_root/etc/sudoers.d/koma"

    temporary_deb="$staging/koma-base_${debian_version}_all.deb"
    dpkg-deb --root-owner-group --build "$package_root" "$temporary_deb" >/dev/null

    deb="$OUT_DIR/koma-base_${debian_version}_all.deb"
    validate_package "$temporary_deb" "koma-base" "$debian_version" "all" "/etc/os-release"
    for path in \
        /etc/issue \
        /etc/apt/preferences.d/koma-pins \
        /etc/apt/sources.list.d/debian.sources \
        /etc/apt/sources.list.d/koma.sources \
        /etc/koma/logs.toml \
        /etc/sudoers.d/koma \
        /linux/resources/bin/koma-grub-menu \
        /linux/resources/bin/koma-kernel-retention \
        /linux/resources/lib/koma/grub-menu.sh \
        /linux/resources/share/keyrings/koma-archive-keyring.gpg; do
        require_content "$temporary_deb" "$path"
    done
    if dpkg-deb --contents "$temporary_deb" | awk '{print $NF}' \
        | grep -Fxq './etc/apt/keyrings/koma.gpg'; then
        fail "koma-base must not use the legacy /etc/apt/keyrings/koma.gpg path"
    fi
    mv "$temporary_deb" "$deb"

    echo "[INFO] deb koma-base profile=$KOMA_REPO_PROFILE signed by $fingerprint"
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
                || fail "unknown package: $argument (use koma-base, koma, komad, komasys or koma-tests)"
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
    declare -a cargo_crates=()
    for package in "${PACKAGES[@]}"; do
        [[ -n "${CRATE[$package]+set}" ]] || continue
        cargo_arguments+=(-p "${CRATE[$package]}")
        cargo_crates+=("${CRATE[$package]}")
    done

    if ((${#cargo_arguments[@]})); then
        echo "[INFO] building Rust release binaries for: ${cargo_crates[*]}"
        cd "$ROOT"
        cargo build --release --target "$TARGET" "${cargo_arguments[@]}"
    else
        echo "[INFO] no Rust binaries selected; skipping cargo build"
    fi
else
    echo "[INFO] skipping cargo build (KOMA_DEB_SKIP_BUILD=1)"
fi

for package in "${PACKAGES[@]}"; do
    build_package "$package"
done
