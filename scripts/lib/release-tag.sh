# shellcheck shell=bash
# Git tag convention for Koma distribution releases (Phase 2D).
#
# A GitHub Release tag is the distribution release name produced by
# scripts/lib/release-name.sh with the "koma-" prefix replaced by "v":
#   koma-0.2-alpha-20261218      -> v0.2-alpha-20261218
#   koma-0.2-alpha-20261218-v2   -> v0.2-alpha-20261218-v2
#   koma-0.2 (release stage)     -> v0.2
#
# The tag is NOT the kernel Build ID (6.18.64-koma.<N> is a package version).
# Callers must source config/release.env (KOMA_VERSION/KOMA_STAGE) first.

koma_release_tag_from_name() {
    local name="$1"
    name="${name#koma-}"
    printf 'v%s\n' "$name"
}

koma_release_name_from_tag() {
    local tag="$1"
    [[ "$tag" == v* ]] || return 1
    printf 'koma-%s\n' "${tag#v}"
}

koma_release_tag_validate() {
    local tag="$1"
    local version_escaped pattern

    [[ -n "${KOMA_VERSION:-}" && -n "${KOMA_STAGE:-}" ]] || return 1
    [[ -n "$tag" ]] || return 1
    version_escaped="${KOMA_VERSION//./\\.}"

    case "$KOMA_STAGE" in
        alpha|beta)
            pattern="^v${version_escaped}-${KOMA_STAGE}-[0-9]{8}(-v[0-9]+)?$"
            ;;
        rc[0-9]*)
            pattern="^v${version_escaped}-${KOMA_STAGE}-[0-9]{8}(-v[0-9]+)?$"
            ;;
        release)
            pattern="^v${version_escaped}(-v[0-9]+)?$"
            ;;
        *)
            return 1
            ;;
    esac

    [[ "$tag" =~ $pattern ]]
}
