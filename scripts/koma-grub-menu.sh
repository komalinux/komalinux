#!/bin/sh
# Render the persistent Koma GRUB menu from the builds registered under
# /system/data/koma/builds/.
#
# Installed as /linux/resources/bin/koma-grub-menu by koma-base. The kernel
# packages call it from postinst/postrm, so it must work with BusyBox sh and
# without bash. The path layout stays compatible with komad/komasys: the build
# directory under /system/data/koma/builds/ is a symlink registry, while the
# immutable kernel payload lives under /linux/boot/kernel/<build-id>/.
#
# Usage:
#   koma-grub-menu [--default BUILD_ID] [--output PATH]
#
# Environment:
#   KOMA_BUILDS_ROOT       registry directory (default: /system/data/koma/builds)
#   KOMA_GRUB_MENU         output menu path (default: /system/data/koma/boot/grub.cfg)
#   KOMA_ACTIVE_BUILD_FILE active-build marker (default: /system/data/koma/active-build)
#   KOMA_GRUB_TIMEOUT      GRUB timeout (default: 10)
#   KOMA_GRUB_EXTRA_CMDLINE extra kernel command line suffix
#   KOMA_GRUB_ROOT_UUID    override the autodetected root filesystem UUID
#   KOMA_GRUB_MENU_LIB     override the renderer library path

set -eu

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)"

if [ -n "${KOMA_GRUB_MENU_LIB:-}" ] && [ -r "$KOMA_GRUB_MENU_LIB" ]; then
    # shellcheck source=lib/grub-menu.sh
    . "$KOMA_GRUB_MENU_LIB"
elif [ -r /linux/resources/lib/koma/grub-menu.sh ]; then
    # shellcheck source=lib/grub-menu.sh
    . /linux/resources/lib/koma/grub-menu.sh
elif [ -r "$SCRIPT_DIR/lib/grub-menu.sh" ]; then
    # shellcheck source=lib/grub-menu.sh
    . "$SCRIPT_DIR/lib/grub-menu.sh"
else
    fail "grub-menu renderer library not found"
fi

BUILDS_ROOT="${KOMA_BUILDS_ROOT:-/system/data/koma/builds}"
MENU_PATH="${KOMA_GRUB_MENU:-/system/data/koma/boot/grub.cfg}"
ACTIVE_FILE="${KOMA_ACTIVE_BUILD_FILE:-/system/data/koma/active-build}"
TIMEOUT="${KOMA_GRUB_TIMEOUT:-10}"
EXTRA_CMDLINE="${KOMA_GRUB_EXTRA_CMDLINE:-}"
ROOT_UUID="${KOMA_GRUB_ROOT_UUID:-}"
DEFAULT_BUILD=""

usage() {
    cat <<'EOF'
usage: koma-grub-menu [--default BUILD_ID] [--output PATH]

  --default BUILD_ID    kernel build to mark as the default entry
  --output PATH         menu path (default: /system/data/koma/boot/grub.cfg)
  --builds-root DIR     registry directory (default: /system/data/koma/builds)
  --root-uuid UUID      override the root filesystem UUID
  --timeout SECONDS     GRUB timeout (default: 10)
  --extra-cmdline TEXT  append TEXT to every kernel command line

Without --default, the build recorded in /system/data/koma/active-build is
used; if it is missing or stale, the newest installed build becomes default.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --default)
            [ "$#" -ge 2 ] || fail "--default requires a build ID"
            DEFAULT_BUILD="$2"
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] || fail "--output requires a path"
            MENU_PATH="$2"
            shift 2
            ;;
        --builds-root)
            [ "$#" -ge 2 ] || fail "--builds-root requires a directory"
            BUILDS_ROOT="$2"
            shift 2
            ;;
        --root-uuid)
            [ "$#" -ge 2 ] || fail "--root-uuid requires a UUID"
            ROOT_UUID="$2"
            shift 2
            ;;
        --timeout)
            [ "$#" -ge 2 ] || fail "--timeout requires a value"
            TIMEOUT="$2"
            shift 2
            ;;
        --extra-cmdline)
            [ "$#" -ge 2 ] || fail "--extra-cmdline requires a value"
            EXTRA_CMDLINE="$2"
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

[ -d "$BUILDS_ROOT" ] || fail "build registry not found: $BUILDS_ROOT"

set --
for _koma_dir in "$BUILDS_ROOT"/*; do
    [ -d "$_koma_dir" ] || continue
    _koma_build="${_koma_dir##*/}"
    printf '%s\n' "$_koma_build" |
        grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$' || continue
    [ -e "$_koma_dir/vmlinuz" ] || continue
    [ -e "$_koma_dir/initramfs.cpio.zst" ] || continue
    set -- "$@" "$_koma_build"
done

if [ "$#" -eq 0 ]; then
    [ -z "$DEFAULT_BUILD" ] || fail "default build is not installed: $DEFAULT_BUILD"
    mkdir -p "$(dirname "$MENU_PATH")"
    _koma_tmp="${MENU_PATH}.tmp.$$"
    trap 'rm -f "$_koma_tmp"' EXIT HUP INT TERM
    printf '%s\n' '# No installed Koma builds' > "$_koma_tmp"
    mv "$_koma_tmp" "$MENU_PATH"
    trap - EXIT HUP INT TERM
    echo "[PASS] grub-menu empty -> $MENU_PATH"
    exit 0
fi

if [ -z "$DEFAULT_BUILD" ] && [ -f "$ACTIVE_FILE" ]; then
    _koma_active="$(sed -n '1p' "$ACTIVE_FILE")"
    if [ -n "$_koma_active" ]; then
        for _koma_build in "$@"; do
            if [ "$_koma_build" = "$_koma_active" ]; then
                DEFAULT_BUILD="$_koma_active"
                break
            fi
        done
    fi
fi

if [ -n "$DEFAULT_BUILD" ]; then
    _koma_found=0
    for _koma_build in "$@"; do
        if [ "$_koma_build" = "$DEFAULT_BUILD" ]; then
            _koma_found=1
            break
        fi
    done
    [ "$_koma_found" = 1 ] || fail "default build is not installed: $DEFAULT_BUILD"
else
    DEFAULT_BUILD="$(printf '%s\n' "$@" | sort -V | tail -n 1)"
fi

if [ -z "$ROOT_UUID" ]; then
    _koma_root_source="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
    [ -n "$_koma_root_source" ] ||
        fail "cannot determine the root device; set KOMA_GRUB_ROOT_UUID"
    ROOT_UUID="$(blkid -s UUID -o value "$_koma_root_source" 2>/dev/null || true)"
    [ -n "$ROOT_UUID" ] ||
        fail "cannot determine the root UUID for $_koma_root_source"
fi

mkdir -p "$(dirname "$MENU_PATH")"
_koma_tmp="${MENU_PATH}.tmp.$$"
trap 'rm -f "$_koma_tmp"' EXIT HUP INT TERM

koma_render_grub_menu \
    "$DEFAULT_BUILD" \
    "$ROOT_UUID" \
    "$TIMEOUT" \
    "$EXTRA_CMDLINE" \
    "$@" > "$_koma_tmp"

mv "$_koma_tmp" "$MENU_PATH"
trap - EXIT HUP INT TERM

echo "[PASS] grub-menu $DEFAULT_BUILD -> $MENU_PATH"
