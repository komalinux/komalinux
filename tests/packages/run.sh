#!/usr/bin/env bash
set -Eeuo pipefail

# Validate the .deb packages produced by scripts/build-debs.sh (koma-base and
# the Rust binaries) and scripts/build-kernel-deb.sh (versioned kernel and the
# koma-kernel metapackage).
#
# The checks cover metadata, payload paths, POSIX syntax of maintainer scripts,
# the identity/policy contract of koma-base, the kernel payload layout under
# /linux, and the absence of static payload under /var or /system.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"

# shellcheck source=../../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=../../config/versions.env
source "$ROOT/config/versions.env"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/koma-packages.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

pass() {
    echo "[PASS] $*"
}

if [[ ! -d "$DEB_DIR" ]]; then
    fail "package directory not found: $DEB_DIR (run make deb and make kernel-deb)"
fi

shopt -s nullglob
DEBS=("$DEB_DIR"/*.deb)
if ((${#DEBS[@]} == 0)); then
    fail "no .deb packages found in $DEB_DIR (run make deb and make kernel-deb)"
fi

human_version="$KOMA_VERSION-$KOMA_STAGE"
base_version="$KOMA_VERSION~$KOMA_STAGE-1"
if [[ "$KOMA_STAGE" == "release" ]]; then
    human_version="$KOMA_VERSION"
    base_version="$KOMA_VERSION-1"
fi

BASE_DEBS=()
KERNEL_DEBS=()
META_DEBS=()

field() {
    local deb="$1"
    local name="$2"
    dpkg-deb --field "$deb" "$name"
}

contents_file() {
    local deb="$1"
    local name="$2"
    local output="$TMP_DIR/contents-$name"
    if [[ ! -f "$output" ]]; then
        dpkg-deb --contents "$deb" | awk '{print $NF}' > "$output"
    fi
    printf '%s\n' "$output"
}

require_path() {
    local deb="$1"
    local path="$2"
    local name="$3"
    local listing
    listing="$(contents_file "$deb" "$name")"
    grep -Fxq "./${path#/}" "$listing" \
        || fail "$(field "$deb" Package): missing payload path $path"
}

assert_no_runtime_payload() {
    local deb="$1"
    local name="$2"
    local listing
    listing="$(contents_file "$deb" "$name")"
    if grep -Eq '^\./(var|system)(/|$)' "$listing"; then
        fail "$(field "$deb" Package): static payload under /var or /system"
    fi
}

check_scripts() {
    local deb="$1"
    local name="$2"
    local control_dir="$TMP_DIR/control-$name"
    local script

    rm -rf "$control_dir"
    mkdir -p "$control_dir"
    dpkg-deb --control "$deb" "$control_dir" >/dev/null

    for script in "$control_dir"/*; do
        [[ -f "$script" ]] || continue
        case "${script##*/}" in
            control|conffiles|md5sums|triggers|shlibs|symbols) continue ;;
        esac
        sh -n "$script" \
            || fail "$(field "$deb" Package): maintainer script is not POSIX shell: ${script##*/}"
    done
    printf '%s\n' "$control_dir"
}

validate_common() {
    local deb="$1"
    local name="$2"
    local package
    local version
    local architecture
    local control_dir

    [[ -s "$deb" ]] || fail "package is empty or missing: $deb"
    dpkg-deb --info "$deb" >/dev/null 2>&1 \
        || fail "dpkg-deb cannot read $deb"

    package="$(field "$deb" Package)"
    version="$(field "$deb" Version)"
    architecture="$(field "$deb" Architecture)"
    [[ -n "$package" && -n "$version" && -n "$architecture" ]] \
        || fail "$deb has incomplete metadata"

    control_dir="$(check_scripts "$deb" "$name")"
    assert_no_runtime_payload "$deb" "$name"

    case "$package" in
        koma-base) BASE_DEBS+=("$deb") ;;
        koma-kernel) META_DEBS+=("$deb") ;;
        koma-kernel-*)
            if [[ "${package#koma-kernel-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$ ]]; then
                KERNEL_DEBS+=("$deb")
            fi
            ;;
    esac

    pass "$package $version $architecture (${deb##*/}) -> $control_dir"
}

for index in "${!DEBS[@]}"; do
    validate_common "${DEBS[$index]}" "$index"
done

((${#BASE_DEBS[@]} > 0)) || fail "koma-base .deb was not found"
((${#KERNEL_DEBS[@]} > 0)) || fail "versioned koma-kernel .deb was not found"
((${#META_DEBS[@]} > 0)) || fail "koma-kernel metapackage was not found"

BASE_MATCHING=()
for base_deb in "${BASE_DEBS[@]}"; do
    if [[ "$(field "$base_deb" Version)" == "$base_version" ]]; then
        BASE_MATCHING+=("$base_deb")
    fi
done
((${#BASE_MATCHING[@]} > 0)) \
    || fail "koma-base with current Version $base_version was not found"

# koma-base: identity and policies.
for base_deb in "${BASE_MATCHING[@]}"; do
    package="$(field "$base_deb" Package)"
    version="$(field "$base_deb" Version)"
    architecture="$(field "$base_deb" Architecture)"
    [[ "$version" == "$base_version" ]] \
        || fail "$package: expected Version $base_version, got $version"
    [[ "$architecture" == "all" ]] \
        || fail "$package: expected Architecture all, got $architecture"

    for path in \
        /etc/os-release \
        /etc/issue \
        /etc/apt/keyrings/koma.gpg \
        /etc/apt/preferences.d/koma-pins \
        /etc/apt/sources.list.d/debian.sources \
        /etc/apt/sources.list.d/koma.sources \
        /etc/koma/logs.toml \
        /etc/sudoers.d/koma \
        /linux/resources/bin/koma-grub-menu \
        /linux/resources/lib/koma/grub-menu.sh; do
        require_path "$base_deb" "$path" "base"
    done

    payload="$TMP_DIR/payload-base"
    rm -rf "$payload"
    dpkg-deb -x "$base_deb" "$payload"

    grep -Fq "VERSION=\"$human_version\"" "$payload/etc/os-release" \
        || fail "$package: /etc/os-release has no VERSION=$human_version"
    grep -Fq "VERSION_ID=\"$KOMA_VERSION\"" "$payload/etc/os-release" \
        || fail "$package: /etc/os-release has no VERSION_ID=$KOMA_VERSION"
    if grep -Fq '~' "$payload/etc/os-release"; then
        fail "$package: /etc/os-release contains a Debian tilde version"
    fi

    grep -Fq "$human_version" "$payload/etc/issue" \
        || fail "$package: /etc/issue has no human version $human_version"
    if grep -Fq '~' "$payload/etc/issue"; then
        fail "$package: /etc/issue contains a Debian tilde version"
    fi

    pins="$payload/etc/apt/preferences.d/koma-pins"
    grep -Fq 'Pin-Priority: -1' "$pins" \
        || fail "$package: koma-pins does not block packages"
    for pinned in systemd systemd-sysv libpam-systemd; do
        grep -Fq "Package: $pinned" "$pins" \
            || fail "$package: koma-pins is missing $pinned"
    done
    [[ "$(grep -Fc 'Pin-Priority: -1' "$pins")" -eq 3 ]] \
        || fail "$package: koma-pins must contain exactly three -1 priorities"

    grep -Fq 'Types: deb' "$payload/etc/apt/sources.list.d/debian.sources" \
        || fail "$package: debian.sources is not deb822"
    grep -Fq "Suites: $DEBIAN_SUITE" "$payload/etc/apt/sources.list.d/debian.sources" \
        || fail "$package: debian.sources does not use $DEBIAN_SUITE"

    koma_sources="$payload/etc/apt/sources.list.d/koma.sources"
    grep -Fq 'Types: deb' "$koma_sources" \
        || fail "$package: koma.sources is not deb822"
    if grep -Fq 'Enabled: no' "$koma_sources"; then
        fail "$package: koma.sources must be enabled in 2C"
    fi
    grep -Fq 'Signed-By: /etc/apt/keyrings/koma.gpg' "$koma_sources" \
        || fail "$package: koma.sources does not use the embedded keyring"
    grep -Fq 'file:///system/data/koma/repo' "$koma_sources" \
        || fail "$package: koma.sources does not point to the local 2C repository"
    [[ -s "$payload/etc/apt/keyrings/koma.gpg" ]] \
        || fail "$package: embedded APT public key is empty"
    [[ -s "$payload/etc/koma/logs.toml" ]] \
        || fail "$package: /etc/koma/logs.toml is missing or empty"
    [[ -s "$payload/etc/sudoers.d/koma" ]] \
        || fail "$package: /etc/sudoers.d/koma is missing or empty"
    grep -Fq '%wheel ALL=(ALL:ALL) ALL' "$payload/etc/sudoers.d/koma" \
        || fail "$package: /etc/sudoers.d/koma does not authorize wheel"
    grep -Fq '%sudo ALL=(ALL:ALL) ALL' "$payload/etc/sudoers.d/koma" \
        || fail "$package: /etc/sudoers.d/koma does not authorize sudo"

    [[ -x "$payload/linux/resources/bin/koma-grub-menu" ]] \
        || fail "$package: koma-grub-menu is not executable"
    [[ -r "$payload/linux/resources/lib/koma/grub-menu.sh" ]] \
        || fail "$package: grub-menu renderer library is missing"

    control_dir="$(check_scripts "$base_deb" "base-scripts")"
    grep -Fq 'dpkg-divert' "$control_dir/preinst" \
        || fail "$package: preinst does not use dpkg-divert"
    grep -Fq -- '--rename' "$control_dir/preinst" \
        || fail "$package: preinst does not divert with --rename"
    grep -Eq 'install|upgrade' "$control_dir/preinst" \
        || fail "$package: preinst does not handle install/upgrade"
    grep -Eq 'remove|purge' "$control_dir/postrm" \
        || fail "$package: postrm does not limit restoration to remove/purge"
    grep -Fq -- '--remove' "$control_dir/postrm" \
        || fail "$package: postrm does not remove the diversion"

    registry="$TMP_DIR/registry-base"
    rm -rf "$registry"
    mkdir -p "$registry/6.18.64-koma.1"
    : > "$registry/6.18.64-koma.1/vmlinuz"
    : > "$registry/6.18.64-koma.1/initramfs.cpio"

    KOMA_GRUB_MENU_LIB="$payload/linux/resources/lib/koma/grub-menu.sh" \
        KOMA_BUILDS_ROOT="$registry" \
        KOMA_GRUB_ROOT_UUID="test-uuid" \
        "$payload/linux/resources/bin/koma-grub-menu" \
        --default 6.18.64-koma.1 --output "$TMP_DIR/grub.cfg" >/dev/null
    grep -Fq 'menuentry "Koma OS 6.18.64-koma.1"' "$TMP_DIR/grub.cfg" \
        || fail "$package: koma-grub-menu did not render the installed build"
    grep -Fq 'linux /system/data/koma/builds/6.18.64-koma.1/vmlinuz' "$TMP_DIR/grub.cfg" \
        || fail "$package: koma-grub-menu did not use the /system/data registry"

    pass "$package identity/policy contract ($version, $human_version)"
done

# Versioned kernel packages: immutable payload under /linux only.
for kernel_deb in "${KERNEL_DEBS[@]}"; do
    package="$(field "$kernel_deb" Package)"
    version="$(field "$kernel_deb" Version)"
    architecture="$(field "$kernel_deb" Architecture)"
    build_id="${package#koma-kernel-}"

    [[ "$build_id" =~ ^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$ ]] \
        || fail "$package: invalid build ID in package name"
    [[ "$version" == "${build_id}-1" ]] \
        || fail "$package: expected Version ${build_id}-1, got $version"
    [[ "$architecture" == "amd64" ]] \
        || fail "$package: expected Architecture amd64, got $architecture"
    depends="$(field "$kernel_deb" Depends)"
    [[ "$depends" == *"koma-base"* ]] \
        || fail "$package: kernel package must depend on koma-base"

    for path in \
        "/linux/boot/kernel/$build_id/vmlinuz" \
        "/linux/boot/kernel/$build_id/initramfs.cpio" \
        "/linux/boot/kernel/$build_id/initramfs.cpio.zst" \
        "/linux/boot/kernel/$build_id/signing_key.x509" \
        "/linux/boot/kernel/$build_id/manifest.json" \
        "/linux/boot/kernel/$build_id/manifest.json.sig" \
        "/linux/resources/lib/modules/$build_id/modules.dep"; do
        require_path "$kernel_deb" "$path" "kernel-$build_id"
    done

    if grep -Fxq './linux/resources/bin/koma-grub-menu' "$(contents_file "$kernel_deb" "kernel-$build_id")"; then
        fail "$package: helper must live in koma-base, not in the versioned kernel"
    fi

    control_dir="$(check_scripts "$kernel_deb" "kernel-scripts-$build_id")"
    grep -Fq 'koma-grub-menu' "$control_dir/postinst" \
        || fail "$package: postinst does not call koma-grub-menu"
    grep -Fq 'ln -s' "$control_dir/postinst" \
        || fail "$package: postinst does not create the /system/data registry"
    grep -Fq '/system/data/koma/builds' "$control_dir/postinst" \
        || fail "$package: postinst does not publish state under /system/data/koma/builds"
    grep -Eq 'remove|purge' "$control_dir/postrm" \
        || fail "$package: postrm does not limit cleanup to remove/purge"
    pass "$package payload under /linux/boot/kernel/$build_id and modules/$build_id"
done

# Metapackage: must depend on a versioned kernel package present in the set.
for meta_deb in "${META_DEBS[@]}"; do
    version="$(field "$meta_deb" Version)"
    architecture="$(field "$meta_deb" Architecture)"
    depends="$(field "$meta_deb" Depends)"
    [[ "$architecture" == "all" ]] \
        || fail "koma-kernel: expected Architecture all, got $architecture"
    [[ "$depends" == *"koma-kernel-"* ]] \
        || fail "koma-kernel: Depends does not reference a versioned kernel package"
    [[ "$depends" == *"(= ${version})"* ]] \
        || fail "koma-kernel: Depends does not pin the current build version $version"

    dep_package="${depends%% *}"
    [[ "$dep_package" == koma-kernel-* ]] \
        || fail "koma-kernel: unexpected dependency '$dep_package'"
    dep_found=0
    for kernel_deb in "${KERNEL_DEBS[@]}"; do
        if [[ "$(field "$kernel_deb" Package)" == "$dep_package" &&
              "$(field "$kernel_deb" Version)" == "$version" ]]; then
            dep_found=1
            break
        fi
    done
    [[ "$dep_found" == 1 ]] \
        || fail "koma-kernel: dependency $dep_package (= $version) is not in $DEB_DIR"
    pass "koma-kernel metapackage $version depends on $depends"
done

pass "package validation completed ($((${#DEBS[@]})) packages)"
