#!/usr/bin/env bash
set -Eeuo pipefail

# Validate the .deb packages produced by scripts/build-debs.sh (koma-base and
# the Rust binaries) and scripts/build-kernel-deb.sh (versioned kernel and the
# koma-kernel metapackage).
#
# The checks cover metadata, payload paths, POSIX syntax of maintainer scripts,
# the identity/policy contract of koma-base (local and release repository
# profiles), kernel retention helpers and postinst/postrm state, the kernel
# payload layout under /linux (initramfs.cpio.zst only), and the absence of
# static payload under /var or /system.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
PROFILE_REQUEST="${KOMA_REPO_PROFILE:-auto}"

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

key_fingerprint() {
    local file="$1"
    gpg --batch --with-colons --show-keys "$file" 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10; exit }'
}

assert_retention_conf() {
    local helper="$1"
    local case_dir="$2"
    local expected_active="$3"
    local expected_previous="$4"
    local allowed="$5"
    local forbidden="$6"
    local running="${7:-}"
    local conf="$case_dir/apt/01koma-kernel-retention"

    mkdir -p "$case_dir/builds" "$case_dir/apt"
    for build in 6.18.64-koma.1 6.18.64-koma.2 6.18.64-koma.3; do
        mkdir -p "$case_dir/builds/$build"
    done
    if [[ -n "$expected_active" ]]; then
        printf '%s\n' "$expected_active" > "$case_dir/active-build"
    else
        rm -f "$case_dir/active-build"
    fi
    if [[ -n "$expected_previous" ]]; then
        printf '%s\n' "$expected_previous" > "$case_dir/previous-build"
    else
        rm -f "$case_dir/previous-build"
    fi
    KOMA_BUILDS_ROOT="$case_dir/builds" \
    KOMA_ACTIVE_BUILD_FILE="$case_dir/active-build" \
    KOMA_PREVIOUS_BUILD_FILE="$case_dir/previous-build" \
    KOMA_KERNEL_RETENTION_CONF="$conf" \
    KOMA_KERNEL_RELEASE="$running" \
        "$helper" >/dev/null
    [[ -s "$conf" ]] || fail "retention helper did not write $conf"
    grep -Fq 'APT::NeverAutoRemove {' "$conf" \
        || fail "retention helper did not emit APT::NeverAutoRemove"
    if [[ -n "$allowed" ]]; then
        local build escaped
        for build in $allowed; do
            escaped="$(printf '%s' "$build" | sed 's/\./\\./g')"
            grep -Fq "^koma-kernel-${escaped}\$" "$conf" \
                || fail "retention conf does not protect $build (anchored/escaped regex)"
        done
    fi
    if [[ -n "$forbidden" ]]; then
        local build
        for build in $forbidden; do
            if grep -Fq "$build" "$conf"; then
                fail "retention conf unexpectedly protects $build"
            fi
        done
    fi
}

test_retention_helper() {
    local helper="$1"
    local base="$TMP_DIR/retention-helper"
    local scenario="$base/scenario"

    rm -rf "$base"
    mkdir -p "$base"

    # Consistent state: retain active + previous only.
    scenario="$base/consistent"
    assert_retention_conf "$helper" "$scenario" \
        6.18.64-koma.2 6.18.64-koma.1 \
        "6.18.64-koma.1 6.18.64-koma.2" "6.18.64-koma.3" \
        6.18.64-koma.99

    # Running kernel is retained only when its build exists in the registry.
    scenario="$base/running-present"
    assert_retention_conf "$helper" "$scenario" \
        6.18.64-koma.2 6.18.64-koma.1 \
        "6.18.64-koma.1 6.18.64-koma.2 6.18.64-koma.3" "" \
        6.18.64-koma.3

    # Missing active state fails safe and protects every installed build.
    scenario="$base/missing-active"
    assert_retention_conf "$helper" "$scenario" \
        "" "" \
        "6.18.64-koma.1 6.18.64-koma.2 6.18.64-koma.3" ""

    # Stale previous reference fails safe and protects every installed build.
    scenario="$base/stale-previous"
    assert_retention_conf "$helper" "$scenario" \
        6.18.64-koma.2 6.18.64-koma.99 \
        "6.18.64-koma.1 6.18.64-koma.2 6.18.64-koma.3" ""
    pass "retention helper state/fail-safe/regex contract"
}

test_kernel_maintainer_state() {
    local control_dir="$1"
    local base="$TMP_DIR/kernel-state"
    local postinst postrm helper_dir boot_root

    rm -rf "$base"
    helper_dir="$base/linux/resources/bin"
    mkdir -p "$helper_dir" "$base/linux"/boot/kernel "$base/system/data/koma/builds"
    cat > "$helper_dir/koma-kernel-retention" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod 0755 "$helper_dir/koma-kernel-retention"

    postinst="$(sed \
        -e "s|/linux/|$base/linux/|g" \
        -e "s|/system/|$base/system/|g" \
        "$control_dir/postinst")"
    postrm="$(sed \
        -e "s|/linux/|$base/linux/|g" \
        -e "s|/system/|$base/system/|g" \
        "$control_dir/postrm")"
    boot_root="$base/linux/boot/kernel"

    make_script() {
        local build="$1"
        local template="$2"
        printf '%s\n' "$template" |
            sed "s|^BUILD_ID='.*'|BUILD_ID='$build'|"
    }

    mkdir -p "$boot_root/6.18.64-koma.1" "$boot_root/6.18.64-koma.2"
    for build in 6.18.64-koma.1 6.18.64-koma.2; do
        for asset in initramfs.cpio.zst vmlinuz manifest.json manifest.json.sig signing_key.x509; do
            printf 'x\n' > "$boot_root/$build/$asset"
        done
    done
    mkdir -p "$base/linux/resources/lib/modules/6.18.64-koma.1" \
        "$base/linux/resources/lib/modules/6.18.64-koma.2"
    mkdir -p "$base/linux/resources/bin"
    cat > "$base/linux/resources/bin/koma-grub-menu" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod 0755 "$base/linux/resources/bin/koma-grub-menu"

    KOMA_SKIP_GRUB_UPDATE=1
    export KOMA_SKIP_GRUB_UPDATE

    make_script 6.18.64-koma.1 "$postinst" > "$base/p1.sh"
    make_script 6.18.64-koma.2 "$postinst" > "$base/p2.sh"
    make_script 6.18.64-koma.1 "$postrm" > "$base/r1.sh"
    make_script 6.18.64-koma.2 "$postrm" > "$base/r2.sh"

    sh "$base/p1.sh" configure
    [[ "$(sed -n '1p' "$base/system/data/koma/active-build")" == "6.18.64-koma.1" ]] \
        || fail "kernel postinst did not write active-build"
    [[ ! -e "$base/system/data/koma/previous-build" ]] \
        || fail "first kernel postinst unexpectedly wrote previous-build"

    sh "$base/p2.sh" configure
    [[ "$(sed -n '1p' "$base/system/data/koma/active-build")" == "6.18.64-koma.2" ]] \
        || fail "second kernel postinst did not update active-build"
    [[ "$(sed -n '1p' "$base/system/data/koma/previous-build")" == "6.18.64-koma.1" ]] \
        || fail "second kernel postinst did not rotate previous-build"

    # Reinstalling the same active build must not rotate/duplicate previous-build.
    sh "$base/p2.sh" configure
    [[ "$(sed -n '1p' "$base/system/data/koma/active-build")" == "6.18.64-koma.2" ]] \
        || fail "reinstalling active kernel changed active-build"
    [[ "$(sed -n '1p' "$base/system/data/koma/previous-build")" == "6.18.64-koma.1" ]] \
        || fail "reinstalling active kernel rotated previous-build"
    [[ "$(grep -Fc '6.18.64-koma.1' "$base/system/data/koma/previous-build")" == "1" ]] \
        || fail "previous-build contains duplicate entries"

    # Removing the previous build discards the reference but keeps active.
    sh "$base/r1.sh" remove
    [[ "$(sed -n '1p' "$base/system/data/koma/active-build")" == "6.18.64-koma.2" ]] \
        || fail "removing previous kernel changed active-build"
    [[ ! -e "$base/system/data/koma/previous-build" ]] \
        || fail "removing previous kernel left a stale previous-build"

    # Removing the active build recalculates state from the remaining build.
    mkdir -p "$base/system/data/koma/builds/6.18.64-koma.1"
    printf '6.18.64-koma.2\n' > "$base/system/data/koma/active-build"
    printf '6.18.64-koma.1\n' > "$base/system/data/koma/previous-build"
    sh "$base/r2.sh" remove
    [[ "$(sed -n '1p' "$base/system/data/koma/active-build")" == "6.18.64-koma.1" ]] \
        || fail "removing active kernel did not promote previous-build"
    [[ ! -e "$base/system/data/koma/previous-build" ]] \
        || fail "removing active kernel left a stale previous-build"
    pass "kernel postinst/postrm active/previous rotation and recalculation"
}

validate_base_profile() {
    local deb="$1"
    local expected_profile="$2"
    local expected_url="$3"
    local expected_fingerprint="${4:-}"
    local name="$5"
    local payload="$TMP_DIR/profile-$name"
    local sources="$payload/etc/apt/sources.list.d/koma.sources"
    local keyring="$payload/linux/resources/share/keyrings/koma-archive-keyring.gpg"

    rm -rf "$payload"
    dpkg-deb -x "$deb" "$payload"
    [[ -s "$sources" ]] || fail "$name: koma.sources is missing"
    [[ -s "$keyring" ]] || fail "$name: $keyring is missing"
    if [[ -e "$payload/etc/apt/keyrings/koma.gpg" ]]; then
        fail "$name: legacy /etc/apt/keyrings/koma.gpg must not be present"
    fi
    grep -Fxq 'Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg' "$sources" \
        || fail "$name: Signed-By does not use /usr/share/keyrings/koma-archive-keyring.gpg"
    if [[ "$expected_profile" == "local" ]]; then
        grep -Fxq 'URIs: file:///system/data/koma/repo' "$sources" \
            || fail "$name: local profile must point to file:///system/data/koma/repo"
        if grep -Fq 'https://' "$sources"; then
            fail "$name: local profile must not reference HTTPS"
        fi
    else
        grep -Fxq "URIs: $expected_url" "$sources" \
            || fail "$name: release profile must point to $expected_url"
        if grep -Fq 'file://' "$sources" || ! grep -Eq '^URIs: https://' "$sources"; then
            fail "$name: release profile must use an HTTPS URI"
        fi
    fi
    if [[ -n "$expected_fingerprint" ]]; then
        local got_fingerprint
        got_fingerprint="$(key_fingerprint "$keyring")"
        [[ "$got_fingerprint" == "$expected_fingerprint" ]] \
            || fail "$name: keyring fingerprint $got_fingerprint != $expected_fingerprint"
    fi
    if [[ -x "$payload/linux/resources/bin/koma-kernel-retention" ]]; then
        :
    else
        fail "$name: koma-kernel-retention helper is missing or not executable"
    fi
}

test_profile_fixtures() {
    local local_dir="$TMP_DIR/fixture-local"
    local release_dir="$TMP_DIR/fixture-release"
    local fixture_gnupg="$TMP_DIR/fixture-gnupg"
    local fixture_key="$TMP_DIR/fixture-release.gpg"
    local fixture_fpr release_url local_deb release_deb
    local local_fpr

    rm -rf "$local_dir" "$release_dir" "$fixture_gnupg"
    mkdir -p "$local_dir" "$release_dir" "$fixture_gnupg"
    chmod 0700 "$fixture_gnupg"

    gpg --batch --quiet --homedir "$fixture_gnupg" \
        --pinentry-mode loopback --passphrase '' \
        --quick-generate-key "Koma OS Release Fixture <release-fixture@koma.local>" \
        rsa2048 sign 0
    fixture_fpr="$(
        gpg --batch --with-colons --homedir "$fixture_gnupg" --list-keys |
            awk -F: '$1 == "fpr" { print $10; exit }'
    )"
    [[ -n "$fixture_fpr" ]] || fail "could not generate release fixture key"
    gpg --batch --yes --homedir "$fixture_gnupg" --export "$fixture_fpr" > "$fixture_key"
    [[ -s "$fixture_key" ]] || fail "could not export release fixture public key"

    local_deb="$(
        KOMA_DEB_OUT="$local_dir" \
        KOMA_DEB_SKIP_BUILD=1 \
        KOMA_REPO_PROFILE=local \
            "$ROOT/scripts/build-debs.sh" koma-base |
            sed -n 's/^\[PASS\] deb //p' | tail -n 1
    )"
    [[ -s "$local_deb" ]] || fail "local profile fixture koma-base was not built"
    local_fpr="$(key_fingerprint "$ROOT/build/cache/keys/koma-apt-test.gpg")"
    validate_base_profile "$local_deb" local "" "$local_fpr" "local-fixture"

    release_url="https://packages.example.test/koma/"
    release_deb="$(
        KOMA_DEB_OUT="$release_dir" \
        KOMA_DEB_SKIP_BUILD=1 \
        KOMA_REPO_PROFILE=release \
        KOMA_REPO_URL="$release_url" \
        KOMA_APT_GNUPGHOME="$fixture_gnupg" \
        KOMA_APT_KEY_CACHE="$TMP_DIR/fixture-keys" \
        KOMA_APT_KEY_FINGERPRINT_FILE="$TMP_DIR/fixture-keys/release.fingerprint" \
        KOMA_APT_RELEASE_PUBLIC_KEY="$fixture_key" \
        KOMA_APT_PUBLIC_KEY="$fixture_key" \
        KOMA_GPG_FINGERPRINT="$fixture_fpr" \
            "$ROOT/scripts/build-debs.sh" koma-base |
            sed -n 's/^\[PASS\] deb //p' | tail -n 1
    )"
    [[ -s "$release_deb" ]] || fail "release profile fixture koma-base was not built"
    validate_base_profile "$release_deb" release "$release_url" "$fixture_fpr" "release-fixture"

    if KOMA_DEB_OUT="$release_dir" \
        KOMA_DEB_SKIP_BUILD=1 \
        KOMA_REPO_PROFILE=release \
        KOMA_REPO_URL="file:///tmp/not-https" \
        KOMA_APT_GNUPGHOME="$fixture_gnupg" \
        KOMA_APT_KEY_CACHE="$TMP_DIR/fixture-keys-bad" \
        KOMA_APT_RELEASE_PUBLIC_KEY="$fixture_key" \
        KOMA_APT_PUBLIC_KEY="$fixture_key" \
        KOMA_GPG_FINGERPRINT="$fixture_fpr" \
        "$ROOT/scripts/build-debs.sh" koma-base >/dev/null 2>&1; then
        fail "release profile accepted a non-HTTPS repository URL"
    fi

    pass "koma-base profile fixtures (local test key / release HTTPS fixture key)"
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
        /etc/apt/preferences.d/koma-pins \
        /etc/apt/sources.list.d/debian.sources \
        /etc/apt/sources.list.d/koma.sources \
        /etc/koma/logs.toml \
        /etc/sudoers.d/koma \
        /linux/resources/bin/koma-grub-menu \
        /linux/resources/bin/koma-kernel-retention \
        /linux/resources/lib/koma/grub-menu.sh \
        /linux/resources/share/keyrings/koma-archive-keyring.gpg; do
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
        fail "$package: koma.sources must be enabled"
    fi
    grep -Fxq 'Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg' "$koma_sources" \
        || fail "$package: koma.sources does not use the canonical archive keyring"
    if grep -Fxq 'URIs: file:///system/data/koma/repo' "$koma_sources"; then
        base_profile=local
        expected_base_url=""
    elif grep -Eq '^URIs: https://' "$koma_sources"; then
        base_profile=release
        expected_base_url="${KOMA_REPO_URL:-https://komalinux.github.io/komalinux/}"
        expected_base_url="${expected_base_url%/}/"
        if grep -Fq 'file://' "$koma_sources"; then
            fail "$package: release koma.sources must not contain a file:// URI"
        fi
    else
        fail "$package: koma.sources has an unexpected URIs field"
    fi
    if [[ "$PROFILE_REQUEST" != "auto" && "$PROFILE_REQUEST" != "$base_profile" ]]; then
        fail "$package: expected KOMA_REPO_PROFILE=$PROFILE_REQUEST but payload is $base_profile"
    fi
    if [[ "$base_profile" == "release" ]]; then
        grep -Fxq "URIs: $expected_base_url" "$koma_sources" \
            || fail "$package: release koma.sources does not point to $expected_base_url"
    fi
    [[ -s "$payload/linux/resources/share/keyrings/koma-archive-keyring.gpg" ]] \
        || fail "$package: embedded APT archive keyring is empty"
    if [[ -e "$payload/etc/apt/keyrings/koma.gpg" ]]; then
        fail "$package: legacy /etc/apt/keyrings/koma.gpg must not be present"
    fi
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
    [[ -x "$payload/linux/resources/bin/koma-kernel-retention" ]] \
        || fail "$package: koma-kernel-retention is not executable"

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
    [[ -f "$control_dir/postinst" ]] \
        || fail "$package: postinst is missing"
    grep -Fq 'koma-kernel-retention' "$control_dir/postinst" \
        || fail "$package: postinst does not invoke the kernel retention helper"

    registry="$TMP_DIR/registry-base"
    rm -rf "$registry"
    mkdir -p "$registry/6.18.64-koma.1"
    : > "$registry/6.18.64-koma.1/vmlinuz"
    : > "$registry/6.18.64-koma.1/initramfs.cpio.zst"

    KOMA_GRUB_MENU_LIB="$payload/linux/resources/lib/koma/grub-menu.sh" \
        KOMA_BUILDS_ROOT="$registry" \
        KOMA_GRUB_ROOT_UUID="test-uuid" \
        "$payload/linux/resources/bin/koma-grub-menu" \
        --default 6.18.64-koma.1 --output "$TMP_DIR/grub.cfg" >/dev/null
    grep -Fq 'menuentry "Koma OS 6.18.64-koma.1"' "$TMP_DIR/grub.cfg" \
        || fail "$package: koma-grub-menu did not render the installed build"
    grep -Fq 'linux /system/data/koma/builds/6.18.64-koma.1/vmlinuz' "$TMP_DIR/grub.cfg" \
        || fail "$package: koma-grub-menu did not use the /system/data registry"
    grep -Fq 'initrd /system/data/koma/builds/6.18.64-koma.1/initramfs.cpio.zst' "$TMP_DIR/grub.cfg" \
        || fail "$package: koma-grub-menu did not reference the compressed initramfs"

    test_retention_helper "$payload/linux/resources/bin/koma-kernel-retention"
    pass "$package identity/policy contract ($base_profile, $version, $human_version)"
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
        "/linux/boot/kernel/$build_id/initramfs.cpio.zst" \
        "/linux/boot/kernel/$build_id/signing_key.x509" \
        "/linux/boot/kernel/$build_id/manifest.json" \
        "/linux/boot/kernel/$build_id/manifest.json.sig" \
        "/linux/resources/lib/modules/$build_id/modules.dep"; do
        require_path "$kernel_deb" "$path" "kernel-$build_id"
    done
    if grep -Fxq "./linux/boot/kernel/$build_id/initramfs.cpio" "$(contents_file "$kernel_deb" "kernel-$build_id")"; then
        fail "$package: package must not contain raw initramfs.cpio"
    fi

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
    grep -Fq 'initramfs.cpio.zst' "$control_dir/postinst" \
        || fail "$package: postinst does not publish the compressed initramfs symlink"
    grep -Fq 'koma-kernel-retention' "$control_dir/postinst" \
        || fail "$package: postinst does not invoke the kernel retention helper"
    grep -Fq 'previous-build' "$control_dir/postinst" \
        || fail "$package: postinst does not maintain previous-build"
    grep -Fq 'koma-kernel-retention' "$control_dir/postrm" \
        || fail "$package: postrm does not invoke the kernel retention helper"
    grep -Fq 'previous-build' "$control_dir/postrm" \
        || fail "$package: postrm does not recalculate previous-build"
    grep -Eq 'remove|purge' "$control_dir/postrm" \
        || fail "$package: postrm does not limit cleanup to remove/purge"
    if [[ -e "$control_dir/prerm" ]]; then
        fail "$package: kernel package must not ship a prerm blocker"
    fi
    pass "$package payload under /linux/boot/kernel/$build_id and modules/$build_id"
done

first_kernel_deb="${KERNEL_DEBS[0]}"
first_kernel_control="$TMP_DIR/control-kernel-state"
rm -rf "$first_kernel_control"
mkdir -p "$first_kernel_control"
dpkg-deb --control "$first_kernel_deb" "$first_kernel_control" >/dev/null
test_kernel_maintainer_state "$first_kernel_control"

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

test_release_tag_convention() {
    local saved_version="$KOMA_VERSION"
    local saved_stage="$KOMA_STAGE"
    # shellcheck source=../../scripts/lib/release-tag.sh
    source "$ROOT/scripts/lib/release-tag.sh"

    KOMA_VERSION=0.2
    KOMA_STAGE=alpha
    koma_release_tag_validate v0.2-alpha-20261218 \
        || fail "valid alpha release tag was rejected"
    koma_release_tag_validate v0.2-alpha-20261218-v2 \
        || fail "valid alpha collision tag was rejected"
    if koma_release_tag_validate v6.18.64-koma.2; then
        fail "kernel Build ID was accepted as a distribution release tag"
    fi
    [[ "$(koma_release_tag_from_name koma-0.2-alpha-20261218)" == "v0.2-alpha-20261218" ]] \
        || fail "release-name to tag conversion failed"
    [[ "$(koma_release_name_from_tag v0.2-alpha-20261218)" == "koma-0.2-alpha-20261218" ]] \
        || fail "tag to release-name conversion failed"

    KOMA_STAGE=release
    koma_release_tag_validate v0.2 || fail "valid release-stage tag was rejected"
    if koma_release_tag_validate v0.2-alpha-20261218; then
        fail "alpha tag was accepted for release stage"
    fi

    KOMA_VERSION="$saved_version"
    KOMA_STAGE="$saved_stage"
    pass "release tag convention (distribution tag vs kernel Build ID)"
}

test_release_tag_convention

test_profile_fixtures

pass "package validation completed ($((${#DEBS[@]})) packages)"
