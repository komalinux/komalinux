#!/bin/sh
# Single source of truth for release/build artifact names.
#
# Usage:
#   ./scripts/lib/release-name.sh                  # base name
#   ./scripts/lib/release-name.sh out .img         # artifact path, avoids overwrite
#
# Naming:
#   alpha/beta/rcN -> koma-<version>-<stage>-<YYYYMMDD>
#   release        -> koma-<version>

# Resolve paths from this file, not from $0, so sourcing the library does not
# depend on (or clobber) the caller's ROOT.
if [ -n "${BASH_VERSION:-}" ]; then
    # BASH_SOURCE only exists when the file is sourced by bash.
    # shellcheck disable=SC3028,SC3054
    _KOMA_RELEASE_SOURCE="${BASH_SOURCE[0]}"
else
    _KOMA_RELEASE_SOURCE="$0"
fi
_KOMA_RELEASE_DIR="$(CDPATH='' cd -- "$(dirname -- "$_KOMA_RELEASE_SOURCE")" && pwd)"
_KOMA_RELEASE_ROOT="$(CDPATH='' cd -- "$_KOMA_RELEASE_DIR/../.." && pwd)"
RELEASE_ENV="${KOMA_RELEASE_ENV:-$_KOMA_RELEASE_ROOT/config/release.env}"

koma_release_name() {
    if [ -z "${KOMA_VERSION:-}" ] || [ -z "${KOMA_STAGE:-}" ]; then
        echo "[FAIL] KOMA_VERSION e KOMA_STAGE devem estar definidos em $RELEASE_ENV" >&2
        return 1
    fi

    date_stamp="${KOMA_DATE:-$(date +%Y%m%d)}"

    case "$KOMA_STAGE" in
        alpha|beta)
            printf 'koma-%s-%s-%s\n' "$KOMA_VERSION" "$KOMA_STAGE" "$date_stamp"
            ;;
        rc[0-9]*)
            printf 'koma-%s-%s-%s\n' "$KOMA_VERSION" "$KOMA_STAGE" "$date_stamp"
            ;;
        release)
            printf 'koma-%s\n' "$KOMA_VERSION"
            ;;
        *)
            echo "[FAIL] KOMA_STAGE invalido: '$KOMA_STAGE'. Use alpha, beta, rc1/rc2/... ou release." >&2
            return 1
            ;;
    esac
}

koma_release_artifact() {
    out_dir="$1"
    ext="$2"

    base="$(koma_release_name)" || return 1

    case "$ext" in
        ""|.*) ;;
        *) ext=".$ext" ;;
    esac

    if [ "$out_dir" != "/" ]; then
        out_dir="${out_dir%/}"
    fi

    candidate="$base$ext"
    version=2
    while [ -e "$out_dir/$candidate" ]; do
        candidate="$base-v$version$ext"
        version=$((version + 1))
    done

    printf '%s/%s\n' "$out_dir" "$candidate"
}

main() {
    set -eu

    if [ ! -f "$RELEASE_ENV" ]; then
        echo "[FAIL] arquivo de release nao encontrado: $RELEASE_ENV" >&2
        exit 1
    fi

    # shellcheck source=../../config/release.env
    . "$RELEASE_ENV"

    out_dir="${1:-}"
    ext="${2:-}"

    if [ -z "$out_dir" ]; then
        koma_release_name || exit 1
    else
        koma_release_artifact "$out_dir" "$ext" || exit 1
    fi
}

# Run main only when executed directly, so the file can also be sourced.
case "$0" in
    */release-name.sh|release-name.sh)
        main "$@"
        ;;
esac
