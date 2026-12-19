# shellcheck shell=bash
# Shared APT repository key support for the Koma OS local and release profiles.
#
# Profiles:
#   KOMA_REPO_PROFILE=local   (default) local test key generated/reused under
#                             build/cache/keys; repository URI is file://.
#   KOMA_REPO_PROFILE=release official release key. The public half is either
#                             versioned at config/koma-archive-keyring.gpg
#                             (override with KOMA_APT_RELEASE_PUBLIC_KEY) or
#                             exported from the key imported in the CI GnuPG
#                             home. The private half is imported from
#                             KOMA_GPG_PRIVATE_KEY_FILE / KOMA_GPG_PRIVATE_KEY
#                             (never stored in Git); KOMA_GPG_PASSPHRASE is
#                             optional.
#
# Callers must set ROOT to the repository root before sourcing this file.

KOMA_REPO_PROFILE="${KOMA_REPO_PROFILE:-local}"
KOMA_REPO_URL="${KOMA_REPO_URL:-https://komalinux.github.io/komalinux/}"
KOMA_REPO_URL="${KOMA_REPO_URL%/}/"
KOMA_APT_PUBLIC_KEY_EXPLICIT="${KOMA_APT_PUBLIC_KEY:-}"

KOMA_APT_KEY_NAME="${KOMA_APT_KEY_NAME:-Koma OS Test Repository}"
KOMA_APT_KEY_EMAIL="${KOMA_APT_KEY_EMAIL:-repo-test@koma.local}"
KOMA_APT_KEY_CACHE="${KOMA_APT_KEY_CACHE:-$ROOT/build/cache/keys}"
KOMA_APT_RELEASE_PUBLIC_KEY="${KOMA_APT_RELEASE_PUBLIC_KEY:-$ROOT/config/koma-archive-keyring.gpg}"
KOMA_APT_RELEASE_PUBLIC_KEY_ARMORED="${KOMA_APT_RELEASE_PUBLIC_KEY_ARMORED:-${KOMA_APT_RELEASE_PUBLIC_KEY}.asc}"
KOMA_APT_KEY_FINGERPRINT="${KOMA_APT_KEY_FINGERPRINT:-${KOMA_GPG_FINGERPRINT:-}}"

if [[ "$KOMA_REPO_PROFILE" == "release" ]]; then
    KOMA_APT_GNUPGHOME="${KOMA_APT_GNUPGHOME:-$ROOT/build/cache/gnupg-repo-release}"
    if [[ -n "$KOMA_APT_PUBLIC_KEY_EXPLICIT" ]]; then
        KOMA_APT_PUBLIC_KEY="$KOMA_APT_PUBLIC_KEY_EXPLICIT"
    else
        KOMA_APT_PUBLIC_KEY="$KOMA_APT_RELEASE_PUBLIC_KEY"
    fi
    KOMA_APT_PUBLIC_KEY_ARMORED="${KOMA_APT_PUBLIC_KEY_ARMORED:-$KOMA_APT_RELEASE_PUBLIC_KEY_ARMORED}"
    KOMA_APT_KEY_FINGERPRINT_FILE="${KOMA_APT_KEY_FINGERPRINT_FILE:-$KOMA_APT_KEY_CACHE/koma-apt-release.fingerprint}"
else
    KOMA_APT_GNUPGHOME="${KOMA_APT_GNUPGHOME:-$ROOT/build/cache/gnupg-repo}"
    KOMA_APT_PUBLIC_KEY="${KOMA_APT_PUBLIC_KEY:-$KOMA_APT_KEY_CACHE/koma-apt-test.gpg}"
    KOMA_APT_PUBLIC_KEY_ARMORED="${KOMA_APT_PUBLIC_KEY_ARMORED:-$KOMA_APT_KEY_CACHE/koma-apt-test.asc}"
    KOMA_APT_KEY_FINGERPRINT_FILE="${KOMA_APT_KEY_FINGERPRINT_FILE:-$KOMA_APT_KEY_CACHE/koma-apt-test.fingerprint}"
fi

koma_apt_key_fail() {
    echo "[FAIL] apt-key: $*" >&2
    exit 1
}

koma_apt_key_require_gpg() {
    command -v gpg >/dev/null 2>&1 || koma_apt_key_fail "gpg is required"
    command -v gpgv >/dev/null 2>&1 || koma_apt_key_fail "gpgv is required"
}

koma_apt_profile_validate() {
    case "$KOMA_REPO_PROFILE" in
        local)
            ;;
        release)
            [[ "$KOMA_REPO_URL" =~ ^https://[^/[:space:]]+/ ]] \
                || koma_apt_key_fail "release profile requires an HTTPS KOMA_REPO_URL (got '$KOMA_REPO_URL')"
            ;;
        *)
            koma_apt_key_fail "invalid KOMA_REPO_PROFILE: '$KOMA_REPO_PROFILE' (use local or release)"
            ;;
    esac
}

koma_apt_repo_uri() {
    case "$KOMA_REPO_PROFILE" in
        local) printf 'file:///system/data/koma/repo\n' ;;
        release) printf '%s\n' "$KOMA_REPO_URL" ;;
        *) koma_apt_key_fail "invalid KOMA_REPO_PROFILE: '$KOMA_REPO_PROFILE'" ;;
    esac
}

koma_apt_key_normalize_fingerprint() {
    printf '%s' "$1" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]'
}

koma_apt_key_is_fingerprint() {
    [[ "$1" =~ ^[0-9A-F]{40}$ ]]
}

koma_apt_key_fingerprint() {
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --with-colons --list-keys \
        "$KOMA_APT_KEY_EMAIL" 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10; exit }'
}

koma_apt_key_file_fingerprint() {
    local file="$1"

    [[ -s "$file" ]] || return 0
    gpg --batch --with-colons --show-keys "$file" 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10; exit }'
}

koma_apt_key_home_secret_fingerprints() {
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --with-colons \
        --list-secret-keys 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10 }'
}

koma_apt_key_home_public_fingerprints() {
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --with-colons \
        --list-keys 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10 }'
}

koma_apt_key_import_release_private() {
    local key_source="${KOMA_GPG_PRIVATE_KEY_FILE:-${KOMA_GPG_PRIVATE_KEY:-}}"

    [[ -n "$key_source" ]] || return 0

    mkdir -p "$KOMA_APT_GNUPGHOME"
    chmod 0700 "$KOMA_APT_GNUPGHOME"

    if [[ -f "$key_source" ]]; then
        GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --quiet \
            --import "$key_source" >/dev/null 2>&1 \
            || koma_apt_key_fail "failed to import private key from file: $key_source"
    else
        printf '%s\n' "$key_source" |
            GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --quiet \
                --import >/dev/null 2>&1 \
            || koma_apt_key_fail "failed to import private key from KOMA_GPG_PRIVATE_KEY"
    fi
}

koma_apt_key_materialize_release_public() {
    local fingerprint="$1"
    local source_file=""
    local derived

    if [[ -n "$KOMA_APT_PUBLIC_KEY_EXPLICIT" && -s "$KOMA_APT_PUBLIC_KEY_EXPLICIT" ]]; then
        source_file="$KOMA_APT_PUBLIC_KEY_EXPLICIT"
    elif [[ -s "$KOMA_APT_RELEASE_PUBLIC_KEY" ]]; then
        source_file="$KOMA_APT_RELEASE_PUBLIC_KEY"
    elif [[ -s "$KOMA_APT_PUBLIC_KEY" ]]; then
        source_file="$KOMA_APT_PUBLIC_KEY"
    fi

    if [[ -n "$source_file" ]]; then
        if head -c 64 "$source_file" | grep -q -- '-----BEGIN PGP'; then
            mkdir -p "$KOMA_APT_KEY_CACHE"
            chmod 0755 "$KOMA_APT_KEY_CACHE"
            derived="$KOMA_APT_KEY_CACHE/koma-archive-keyring.gpg"
            gpg --batch --yes --dearmor --output "$derived" "$source_file" \
                || koma_apt_key_fail "cannot dearmor public key: $source_file"
            KOMA_APT_PUBLIC_KEY="$derived"
            KOMA_APT_PUBLIC_KEY_ARMORED="$source_file"
        else
            KOMA_APT_PUBLIC_KEY="$source_file"
        fi
        [[ -s "$KOMA_APT_PUBLIC_KEY" ]] \
            || koma_apt_key_fail "release public key is missing or empty"
        return 0
    fi

    mkdir -p "$KOMA_APT_KEY_CACHE"
    chmod 0755 "$KOMA_APT_KEY_CACHE"
    derived="$KOMA_APT_KEY_CACHE/koma-archive-keyring.gpg"
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --export \
        "$fingerprint" > "$derived" \
        || koma_apt_key_fail "cannot export release public key $fingerprint from $KOMA_APT_GNUPGHOME"
    [[ -s "$derived" ]] \
        || koma_apt_key_fail "release public key $fingerprint is not available"
    KOMA_APT_PUBLIC_KEY="$derived"
    if [[ -s "$KOMA_APT_PUBLIC_KEY_ARMORED" ]]; then
        :
    else
        GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --armor --export \
            "$fingerprint" > "$KOMA_APT_PUBLIC_KEY_ARMORED" 2>/dev/null || true
    fi
}

koma_apt_key_ensure_release() {
    local fingerprint=""
    local file_fingerprint=""
    local secret_fingerprint
    local secret_fingerprints

    koma_apt_key_import_release_private
    mkdir -p "$KOMA_APT_GNUPGHOME"
    chmod 0700 "$KOMA_APT_GNUPGHOME"

    if [[ -n "$KOMA_APT_KEY_FINGERPRINT" ]]; then
        fingerprint="$(koma_apt_key_normalize_fingerprint "$KOMA_APT_KEY_FINGERPRINT")"
        koma_apt_key_is_fingerprint "$fingerprint" \
            || koma_apt_key_fail "invalid release key fingerprint: '$KOMA_APT_KEY_FINGERPRINT'"
    fi

    public_key_source=""
    if [[ -n "$KOMA_APT_PUBLIC_KEY_EXPLICIT" && -s "$KOMA_APT_PUBLIC_KEY_EXPLICIT" ]]; then
        public_key_source="$KOMA_APT_PUBLIC_KEY_EXPLICIT"
    elif [[ -s "$KOMA_APT_RELEASE_PUBLIC_KEY" ]]; then
        public_key_source="$KOMA_APT_RELEASE_PUBLIC_KEY"
    elif [[ -s "$KOMA_APT_PUBLIC_KEY" ]]; then
        public_key_source="$KOMA_APT_PUBLIC_KEY"
    fi
    if [[ -n "$public_key_source" ]]; then
        file_fingerprint="$(koma_apt_key_file_fingerprint "$public_key_source")"
        [[ -n "$file_fingerprint" ]] \
            || koma_apt_key_fail "cannot read release public key: $public_key_source"
        if [[ -z "$fingerprint" ]]; then
            fingerprint="$file_fingerprint"
        elif [[ "$fingerprint" != "$file_fingerprint" ]]; then
            koma_apt_key_fail "release key fingerprint $fingerprint does not match $public_key_source ($file_fingerprint)"
        fi
    fi

    if [[ -z "$fingerprint" ]]; then
        secret_fingerprints="$(koma_apt_key_home_secret_fingerprints)"
        if [[ -n "$secret_fingerprints" && "$(printf '%s\n' "$secret_fingerprints" | sed '/^$/d' | wc -l)" -eq 1 ]]; then
            fingerprint="$secret_fingerprints"
        else
            secret_fingerprints="$(koma_apt_key_home_public_fingerprints)"
            if [[ -n "$secret_fingerprints" && "$(printf '%s\n' "$secret_fingerprints" | sed '/^$/d' | wc -l)" -eq 1 ]]; then
                fingerprint="$secret_fingerprints"
            fi
        fi
    fi

    [[ -n "$fingerprint" ]] || koma_apt_key_fail \
        "release public key is not configured; provide config/koma-archive-keyring.gpg, KOMA_APT_RELEASE_PUBLIC_KEY or import KOMA_GPG_PRIVATE_KEY_FILE"

    if [[ -n "$public_key_source" ]]; then
        file_fingerprint="$(koma_apt_key_file_fingerprint "$public_key_source")"
        [[ "$file_fingerprint" == "$fingerprint" ]] \
            || koma_apt_key_fail "verification key fingerprint mismatch: expected $fingerprint, got $file_fingerprint"
    fi

    koma_apt_key_materialize_release_public "$fingerprint"

    file_fingerprint="$(koma_apt_key_file_fingerprint "$KOMA_APT_PUBLIC_KEY")"
    [[ "$file_fingerprint" == "$fingerprint" ]] \
        || koma_apt_key_fail "public key $KOMA_APT_PUBLIC_KEY does not match fingerprint $fingerprint"

    mkdir -p "$KOMA_APT_KEY_CACHE"
    chmod 0755 "$KOMA_APT_KEY_CACHE"
    printf '%s\n' "$fingerprint" > "$KOMA_APT_KEY_FINGERPRINT_FILE"
    chmod 0644 "$KOMA_APT_PUBLIC_KEY" "$KOMA_APT_KEY_FINGERPRINT_FILE"
    if [[ -s "$KOMA_APT_PUBLIC_KEY_ARMORED" ]]; then
        chmod 0644 "$KOMA_APT_PUBLIC_KEY_ARMORED"
    fi

    # Refuse to silently use the repository's local test key for a release.
    if [[ -s "$ROOT/build/cache/keys/koma-apt-test.fingerprint" ]]; then
        secret_fingerprint="$(koma_apt_key_normalize_fingerprint \
            "$(sed -n '1p' "$ROOT/build/cache/keys/koma-apt-test.fingerprint")")"
        if [[ -n "$secret_fingerprint" && "$fingerprint" == "$secret_fingerprint" ]]; then
            koma_apt_key_fail "release profile must not use the local test key ($fingerprint)"
        fi
    fi

    printf '%s\n' "$fingerprint"
}

koma_apt_key_ensure_local() {
    local fingerprint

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

koma_apt_key_ensure() {
    koma_apt_key_require_gpg
    koma_apt_profile_validate

    case "$KOMA_REPO_PROFILE" in
        local)
            koma_apt_key_ensure_local
            ;;
        release)
            koma_apt_key_ensure_release
            ;;
    esac
}

koma_apt_key_require_signing_key() {
    local fingerprint="$1"

    [[ -n "$fingerprint" ]] || koma_apt_key_fail "missing signing key fingerprint"
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --list-secret-keys "$fingerprint" \
        >/dev/null 2>&1 \
        || koma_apt_key_fail "secret signing key $fingerprint is not available in $KOMA_APT_GNUPGHOME (import KOMA_GPG_PRIVATE_KEY_FILE or KOMA_GPG_PRIVATE_KEY)"
}

koma_apt_key_sign_release() {
    local release_file="$1"
    local fingerprint="$2"
    local release_dir
    local -a gpg_passphrase_args

    [[ -s "$release_file" ]] || koma_apt_key_fail "Release file is missing: $release_file"
    [[ -n "$fingerprint" ]] || koma_apt_key_fail "missing signing key fingerprint"
    koma_apt_key_require_signing_key "$fingerprint"

    release_dir="$(dirname "$release_file")"

    gpg_passphrase_args=(--pinentry-mode loopback)
    if [[ -n "${KOMA_GPG_PASSPHRASE:-}" ]]; then
        gpg_passphrase_args+=(--passphrase "$KOMA_GPG_PASSPHRASE")
    else
        gpg_passphrase_args+=(--passphrase '')
    fi

    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --armor \
        "${gpg_passphrase_args[@]}" \
        --local-user "$fingerprint" \
        --detach-sign --output "$release_file.gpg" "$release_file" >/dev/null
    GNUPGHOME="$KOMA_APT_GNUPGHOME" gpg --batch --yes --clearsign \
        "${gpg_passphrase_args[@]}" \
        --local-user "$fingerprint" \
        --output "$release_dir/InRelease" "$release_file" >/dev/null
}
