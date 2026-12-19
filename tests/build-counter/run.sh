#!/usr/bin/env bash
set -Eeuo pipefail

# Validate the per-kernel-version Build ID counter:
# - isolated library checks for resolution/commit rules;
# - end-to-end checks of scripts/build-kernel.sh with stubbed build tools.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../scripts/lib/kernel-build-counter.sh
source "$ROOT/scripts/lib/kernel-build-counter.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/koma-build-counter.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

FAKE_BIN="$TMP_DIR/bin"
mkdir -p "$FAKE_BIN"

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

pass() {
    echo "[PASS] $*"
}

expect_eq() {
    local expected="$1"
    local actual="$2"
    local message="$3"
    if [[ "$actual" != "$expected" ]]; then
        fail "$message: expected '$expected', got '$actual'"
    fi
}

expect_next() {
    local cache="$1"
    local outputs="$2"
    local version="$3"
    local expected="$4"
    local actual
    actual="$(koma_kernel_counter_next "$cache" "$outputs" "$version")" \
        || fail "next counter failed for $version"
    expect_eq "$expected" "$actual" "next counter for $version"
}

read_state() {
    local cache="$1"
    local version="$2"
    cat "$cache/build-counters/$version"
}

make_stub_tools() {
    cat > "$FAKE_BIN/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl should not be called in build counter tests" >&2
exit 1
EOF
    cat > "$FAKE_BIN/gcc" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "$FAKE_BIN/depmod" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "$FAKE_BIN/openssl" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
keyout=""
out=""
while (( $# > 0 )); do
    case "$1" in
        -keyout)
            keyout="$2"
            shift 2
            ;;
        -out)
            out="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done
[[ -z "$keyout" ]] || printf 'fake-key\n' > "$keyout"
[[ -z "$out" ]] || printf 'fake-cert\n' > "$out"
EOF
    cat > "$FAKE_BIN/make" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
args=("$@")
i=0
dir=""
while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
        -C)
            dir="${args[$((i + 1))]:-}"
            i=$((i + 2))
            ;;
        -j*)
            i=$((i + 1))
            ;;
        *)
            break
            ;;
    esac
done
target="${args[$i]:-}"
source_version="${dir##*/linux-}"

if [[ "$target" == "bzImage" &&
      -n "${KOMA_FAKE_FAIL_VERSION:-}" &&
      "$source_version" == "$KOMA_FAKE_FAIL_VERSION" ]]; then
    echo "simulated kernel build failure" >&2
    exit 1
fi

if [[ "$target" == "modules_install" ]]; then
    install_path=""
    for ((j = i + 1; j < ${#args[@]}; j++)); do
        case "${args[$j]}" in
            INSTALL_MOD_PATH=*)
                install_path="${args[$j]#INSTALL_MOD_PATH=}"
                ;;
        esac
    done
    localversion="$(sed -n 's/^CONFIG_LOCALVERSION="\(.*\)"$/\1/p' "$dir/.config" | tail -n 1)"
    build_id="${source_version}${localversion}"
    module_dir="$install_path/lib/modules/$build_id"
    mkdir -p "$module_dir"
    printf 'fake module\n' > "$module_dir/fake.ko"
fi
EOF
    chmod +x "$FAKE_BIN/curl" "$FAKE_BIN/gcc" "$FAKE_BIN/depmod" \
        "$FAKE_BIN/openssl" "$FAKE_BIN/make"
}

prepare_source() {
    local sources="$1"
    local cache="$2"
    local version="$3"
    local dir="$sources/linux-$version"

    mkdir -p "$dir/scripts/kconfig" "$dir/arch/x86/boot" "$cache"
    cat > "$dir/.config" <<'EOF'
CONFIG_MODULES=y
CONFIG_MODULE_UNLOAD=y
CONFIG_MODULE_SIG=y
CONFIG_MODULE_SIG_FORCE=y
CONFIG_MODULE_SIG_SHA512=y
CONFIG_KEXEC=y
CONFIG_KEXEC_FILE=y
CONFIG_OVERLAY_FS=y
CONFIG_DUMMY=m
CONFIG_ISO9660_FS=m
CONFIG_VIRTIO_PCI=y
CONFIG_VIRTIO_BLK=y
CONFIG_EXT4_FS=y
CONFIG_VFAT_FS=y
CONFIG_VIRTIO_NET=m
CONFIG_FAILOVER=m
CONFIG_NET_FAILOVER=m
CONFIG_E1000=m
CONFIG_ATA=y
CONFIG_ATA_PIIX=m
CONFIG_INET=y
CONFIG_CRYPTO_USER_API=y
CONFIG_CRYPTO_USER_API_HASH=y
CONFIG_CRYPTO_USER_API_SKCIPHER=y
CONFIG_KEY_DH_OPERATIONS=y
CONFIG_CRYPTO_ECB=y
CONFIG_CRYPTO_MD5=y
CONFIG_CRYPTO_CBC=y
CONFIG_CRYPTO_SHA256=y
CONFIG_CRYPTO_AES=y
CONFIG_CRYPTO_DES=y
CONFIG_CRYPTO_CMAC=y
CONFIG_CRYPTO_HMAC=y
CONFIG_CRYPTO_SHA512=y
CONFIG_CRYPTO_SHA1=y
CONFIG_LOCALVERSION=""
EOF
    cat > "$dir/scripts/config" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "${1:-}" == "--set-str" && "${2:-}" == "LOCALVERSION" ]]; then
    value="${3:-}"
    if grep -q '^CONFIG_LOCALVERSION=' .config; then
        sed -i "s|^CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"${value}\"|" .config
    else
        printf 'CONFIG_LOCALVERSION="%s"\n' "$value" >> .config
    fi
fi
EOF
    cat > "$dir/scripts/kconfig/merge_config.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "$dir/scripts/sign-file" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$dir/scripts/config" "$dir/scripts/kconfig/merge_config.sh" \
        "$dir/scripts/sign-file"
    printf 'fake bzImage\n' > "$dir/arch/x86/boot/bzImage"
    printf 'fake kernel archive\n' > "$cache/linux-$version.tar.xz"
}

run_fake_build() {
    local cache="$1"
    local outputs="$2"
    local sources="$3"
    shift 3

    PATH="$FAKE_BIN:$PATH" \
    KOMA_BUILD_CACHE_DIR="$cache" \
    KOMA_BUILD_OUTPUT_DIR="$outputs" \
    KOMA_BUILD_SOURCE_DIR="$sources" \
    KOMA_FAKE_FAIL_VERSION="${FAKE_FAIL_VERSION:-}" \
        "$ROOT/scripts/build-kernel.sh" "$@"
}

test_counter_library() {
    local base="$TMP_DIR/library"
    local cache="$base/cache"
    local outputs="$base/output"

    mkdir -p "$cache" "$outputs"
    # The old global counter must be ignored completely.
    printf '99\n' > "$cache/build-counter"

    # A new version ignores the old global counter and starts at 1.
    expect_next "$cache" "$outputs" "6.18.69" "1"

    # Existing .1/.2 outputs set the floor to .3 without using the old counter.
    mkdir -p "$outputs/6.18.64-koma.1" "$outputs/6.18.64-koma.2"
    expect_next "$cache" "$outputs" "6.18.64" "3"

    # Successful build .1 advances only that version's next counter to 2.
    koma_kernel_counter_commit "$cache" "6.18.69" "1"
    expect_eq "2" "$(read_state "$cache" "6.18.69")" "state after .1"
    expect_next "$cache" "$outputs" "6.18.69" "2"

    # Explicit .5 advances state to 6.
    koma_kernel_counter_commit "$cache" "6.18.69" "5"
    expect_eq "6" "$(read_state "$cache" "6.18.69")" "state after explicit .5"

    # Explicit lower counter must never regress the stored state.
    printf '3\n' > "$cache/build-counters/6.18.70"
    koma_kernel_counter_commit "$cache" "6.18.70" "1"
    expect_eq "3" "$(read_state "$cache" "6.18.70")" "commit must not regress state"

    # Version and counter validation.
    if koma_kernel_counter_validate_version "6.18" >/dev/null 2>&1; then
        fail "invalid KERNEL_VERSION was accepted"
    fi
    local bad
    for bad in 0 abc -1 01; do
        if koma_kernel_counter_validate_counter "$bad" >/dev/null 2>&1; then
            fail "invalid explicit counter '$bad' was accepted"
        fi
    done

    pass "counter library"
}

test_integration_sequences() {
    local base="$TMP_DIR/sequences"
    local cache="$base/cache"
    local outputs="$base/output"
    local sources="$base/source"

    mkdir -p "$cache" "$outputs" "$sources"
    # Legacy global counter is intentionally absurd; it must not affect builds.
    printf '99\n' > "$cache/build-counter"
    mkdir -p "$outputs/6.18.64-koma.1" "$outputs/6.18.64-koma.2"
    prepare_source "$sources" "$cache" "6.18.64"
    prepare_source "$sources" "$cache" "6.18.69"

    run_fake_build "$cache" "$outputs" "$sources" "6.18.69" >/dev/null
    [[ -d "$outputs/6.18.69-koma.1" ]] \
        || fail "new version did not build 6.18.69-koma.1"
    expect_eq "2" "$(read_state "$cache" "6.18.69")" "state for 6.18.69 after .1"

    run_fake_build "$cache" "$outputs" "$sources" "6.18.64" >/dev/null
    [[ -d "$outputs/6.18.64-koma.3" ]] \
        || fail "existing version did not continue at 6.18.64-koma.3"
    expect_eq "4" "$(read_state "$cache" "6.18.64")" "state for 6.18.64 after .3"

    run_fake_build "$cache" "$outputs" "$sources" "6.18.69" >/dev/null
    [[ -d "$outputs/6.18.69-koma.2" ]] \
        || fail "new version did not continue at 6.18.69-koma.2"
    expect_eq "3" "$(read_state "$cache" "6.18.69")" "state for 6.18.69 after .2"

    pass "build-kernel.sh version sequences"
}

test_integration_failure() {
    local base="$TMP_DIR/failure"
    local cache="$base/cache"
    local outputs="$base/output"
    local sources="$base/source"
    local log="$base/build.log"

    mkdir -p "$cache/build-counters" "$outputs" "$sources"
    printf '2\n' > "$cache/build-counters/6.18.71"
    prepare_source "$sources" "$cache" "6.18.71"

    if FAKE_FAIL_VERSION=6.18.71 \
        run_fake_build "$cache" "$outputs" "$sources" "6.18.71" >"$log" 2>&1; then
        fail "simulated build failure unexpectedly succeeded"
    fi
    expect_eq "2" "$(read_state "$cache" "6.18.71")" "failed build advanced state"

    pass "failed build keeps counter unchanged"
}

test_integration_existing_output() {
    local base="$TMP_DIR/existing-output"
    local cache="$base/cache"
    local outputs="$base/output"
    local sources="$base/source"
    local log="$base/build.log"

    mkdir -p "$cache/build-counters" "$outputs/6.18.72-koma.1" "$sources"
    printf '3\n' > "$cache/build-counters/6.18.72"
    prepare_source "$sources" "$cache" "6.18.72"

    if run_fake_build "$cache" "$outputs" "$sources" "6.18.72-koma.1" \
        >"$log" 2>&1; then
        fail "existing output directory was not rejected"
    fi
    grep -Fq "build output already exists" "$log" \
        || fail "existing output failure message is missing"
    expect_eq "3" "$(read_state "$cache" "6.18.72")" "existing output changed state"

    pass "existing output rejected without changing counter"
}

test_integration_explicit_counters() {
    local base="$TMP_DIR/explicit"
    local cache="$base/cache"
    local outputs="$base/output"
    local sources="$base/source"

    mkdir -p "$cache" "$outputs" "$sources"
    prepare_source "$sources" "$cache" "6.18.73"
    prepare_source "$sources" "$cache" "6.18.74"

    run_fake_build "$cache" "$outputs" "$sources" "6.18.73-koma.5" >/dev/null
    [[ -d "$outputs/6.18.73-koma.5" ]] \
        || fail "explicit build ID 6.18.73-koma.5 was not honored"
    expect_eq "6" "$(read_state "$cache" "6.18.73")" "state after explicit .5"

    mkdir -p "$cache/build-counters"
    printf '3\n' > "$cache/build-counters/6.18.74"
    run_fake_build "$cache" "$outputs" "$sources" "6.18.74" "1" >/dev/null
    [[ -d "$outputs/6.18.74-koma.1" ]] \
        || fail "explicit second-argument counter was not honored"
    expect_eq "3" "$(read_state "$cache" "6.18.74")" "explicit lower counter regressed state"

    pass "explicit counters"
}

make_stub_tools
test_counter_library
test_integration_sequences
test_integration_failure
test_integration_existing_output
test_integration_explicit_counters

echo "[PASS] build counter checks"
