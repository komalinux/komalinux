# shellcheck shell=bash
# Shared local APT repository key for the Koma OS development builds.
#
# The key is intentionally a local test key. The official release key belongs
# to Phase 2D and must not be committed to the repository. The private keyring
# lives under build/cache (gitignored); only the public keyring is embedded in
# koma-base and in the generated local repository.
#
# Callers must set ROOT to the repository root before sourcing this file.

KOMA_APT_KEY_NAME="${KOMA_APT_KEY_NAME:-Koma OS Test Repository}"
KOMA_APT_KEY_EMAIL="${KOMA_APT_KEY_EMAIL:-repo-test@koma.local}"
KOMA_APT_KEY_CACHE="${KOMA_APT_KEY_CACHE:-$ROOT/build/cache/keys}"
KOMA_APT_GNUPGHOME="${KOMA_APT_GNUPGHOME:-$ROOT/build/cache/gnupg-repo}"
KOMA_APT_PUBLIC_KEY="${KOMA_APT_PUBLIC_KEY:-$KOMA_APT_KEY_CACHE/koma-apt-test.gpg}"
KOMA_APT_PUBLIC_KEY_ARMORED="${KOMA_APT_PUBLIC_KEY_ARMORED:-$KOMA_APT_KEY_CACHE/koma-apt-test.asc}"
KOMA_APT_KEY_FINGERPRINT_FILE="${KOMA_APT_KEY_FINGERPRINT_FILE:-$KOMA_APT_KEY_CACHE/koma-apt-test.fingerprint}"

koma_apt_key_fail() {
    echo "[FAIL] apt-key: $*" >&2
    exit 1
}

koma_apt_key_require_gpg() {
    command -v gpg >/dev/null 2>&1 || koma_apt_key_fail "gpg is required"
    command -v gpgv >/dev/null 2>&1 || koma_apt_key_fail "gpgv is required"
}

koma_apt_key_fingerprint() {
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --with-colons --list-keys \
        "$KOMA_APT_KEY_EMAIL" 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10; exit }'
}

koma_apt_key_ensure() {
    local fingerprint

    koma_apt_key_require_gpg
    mkdir -p "$KOMA_APT_KEY_CACHE"
    chmod 0755 "$KOMA_APT_KEY_CACHE"
    mkdir -p "$KOMA_APT_GNUPGHOME"
    chmod 0700 "$KOMA_APT_GNUPGHOME"

    fingerprint="$(koma_apt_key_fingerprint)"
    if [[ -z "$fingerprint" ]]; then
        echo "[INFO] apt-key: generating local test signing key" >&2
        GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --quiet \
            --pinentry-mode loopback --passphrase '' \
            --quick-generate-key \
            "$KOMA_APT_KEY_NAME <$KOMA_APT_KEY_EMAIL>" \
            rsa4096 sign 0
        fingerprint="$(koma_apt_key_fingerprint)"
        [[ -n "$fingerprint" ]] \
            || koma_apt_key_fail "key generation did not produce a fingerprint"
    fi

    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --export \
        "$fingerprint" > "$KOMA_APT_PUBLIC_KEY"
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --armor --export \
        "$fingerprint" > "$KOMA_APT_PUBLIC_KEY_ARMORED"
    printf '%s\n' "$fingerprint" > "$KOMA_APT_KEY_FINGERPRINT_FILE"
    chmod 0644 "$KOMA_APT_PUBLIC_KEY" "$KOMA_APT_PUBLIC_KEY_ARMORED" \
        "$KOMA_APT_KEY_FINGERPRINT_FILE"

    [[ -s "$KOMA_APT_PUBLIC_KEY" ]] \
        || koma_apt_key_fail "public keyring was not exported"
    printf '%s\n' "$fingerprint"
}

koma_apt_key_sign_release() {
    local release_file="$1"
    local fingerprint="$2"
    local release_dir

    [[ -s "$release_file" ]] || koma_apt_key_fail "Release file is missing: $release_file"
    [[ -n "$fingerprint" ]] || koma_apt_key_fail "missing signing key fingerprint"

    release_dir="$(dirname "$release_file")"

    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --armor \
        --local-user "$fingerprint" \
        --detach-sign --output "$release_file.gpg" "$release_file" >/dev/null
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --clearsign \
        --local-user "$fingerprint" \
        --output "$release_dir/InRelease" "$release_file" >/dev/null
}
