#!/usr/bin/env bash
set -Eeuo pipefail

# Build a raw GPT disk image for the Koma OS canonical layout.
#
#   vda1  EF00  FAT32 512 MiB  label KOMA-ESP   GRUB2 EFI + immutable stub
#   vda2  8300  ext4  rest     label KOMA-ROOT  canonical tree + build cache
#
# The image is created without host root privileges: partition filesystems are
# written directly into the raw image with mkfs.vfat --offset and
# mke2fs -E offset, then populated with mtools and mke2fs -d.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KOMA_REPO_PROFILE="${KOMA_REPO_PROFILE:-local}"
export KOMA_REPO_URL="${KOMA_REPO_URL:-https://komalinux.github.io/komalinux/}"
BUILD_ID="${1:-}"
SECONDARY_BUILD_IDS=()
if (( $# > 1 )); then
    SECONDARY_BUILD_IDS=("${@:2}")
fi
# Phase 2C builds the disk rootfs from the signed local APT repository. Set
# KOMA_ROOTFS_APT=0 to use the legacy initramfs-tree image path for debugging.
ROOTFS_APT="${KOMA_ROOTFS_APT:-1}"
TEST_IMAGE="${KOMA_TEST_IMAGE:-0}"

# shellcheck source=lib/grub-menu.sh
source "$ROOT/scripts/lib/grub-menu.sh"
# shellcheck source=lib/release-name.sh
source "$ROOT/scripts/lib/release-name.sh"

usage() {
    echo "usage: $0 [build-id] [other-build-id ...]"
    echo "  The first build is the default GRUB entry; every build is installed"
    echo "  under /system/data/koma/builds/ and listed in the boot menu."
    echo "  Without a build-id, the newest complete build under build/output is used."
    echo "  env: KOMA_DISK_SIZE (default 9G), KOMA_ESP_SIZE (default 512M)"
    echo "       KOMA_DISK_IMAGE (default: koma-<versao>-<estagio>-<data>.img in the build dir)"
    echo "       KOMA_DISK_MANIFEST, KOMA_GRUB_STUB_OUT, KOMA_GRUB_MENU_OUT"
    echo "       KOMA_GRUB_TIMEOUT (default 10), KOMA_GRUB_EXTRA_CMDLINE (appended to every entry)"
    echo "       KOMA_GRUB_DEFAULT_BUILD (default: first build; must be one of the installed builds)"
    echo "       KOMA_ROOTFS_APT (default 1; 0 uses the legacy initramfs-tree root)"
    echo "       KOMA_TEST_IMAGE (default 0; 1 installs koma-tests and builds the test rootfs)"
    echo "       KOMA_REPO_PROFILE (default local; release builds the production HTTPS image)"
    echo "       KOMA_REPO_URL (HTTPS repository URL for the release profile)"
}

if [[ "${BUILD_ID}" == "--help" || "${BUILD_ID}" == "-h" ]]; then
    usage
    exit 0
fi

BUILD_ID_RE='^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$'
if [[ -z "$BUILD_ID" ]]; then
    BUILD_ID="$(
        for build_dir in "$ROOT"/build/output/*; do
            [[ -d "$build_dir" ]] || continue
            candidate="${build_dir##*/}"
            [[ "$candidate" =~ $BUILD_ID_RE ]] || continue
            [[ -s "$build_dir/vmlinuz" ]] || continue
            [[ -s "$build_dir/initramfs.cpio.zst" ]] || continue
            [[ -s "$build_dir/manifest.json" ]] || continue
            [[ -s "$build_dir/modules.tar.zst" ]] || continue
            [[ -s "$build_dir/signing_key.x509" ]] || continue
            printf '%s\n' "$candidate"
        done | sort -V | tail -n 1
    )"
    if [[ -z "$BUILD_ID" ]]; then
        echo "[FAIL] no complete build found under build/output; run make build first" >&2
        exit 2
    fi
    echo "[INFO] selected latest complete build: $BUILD_ID"
fi

if [[ ! "$BUILD_ID" =~ $BUILD_ID_RE ]]; then
    echo "[FAIL] invalid build ID: $BUILD_ID"
    exit 2
fi
ALL_BUILD_IDS=("$BUILD_ID")
for secondary in "${SECONDARY_BUILD_IDS[@]}"; do
    if [[ ! "$secondary" =~ $BUILD_ID_RE ]]; then
        echo "[FAIL] invalid secondary build ID: $secondary"
        exit 2
    fi
    if [[ " ${ALL_BUILD_IDS[*]} " == *" $secondary "* ]]; then
        echo "[FAIL] duplicate build ID: $secondary"
        exit 2
    fi
    ALL_BUILD_IDS+=("$secondary")
done

REQUIRED_COMMANDS=(sgdisk mkfs.vfat mke2fs mmd mcopy grub-mkstandalone grub-script-check blkid python3 truncate zstd tar fakeroot)
if [[ "$ROOTFS_APT" == "1" ]]; then
    REQUIRED_COMMANDS+=(mmdebstrap sha256sum)
fi
for command in "${REQUIRED_COMMANDS[@]}"; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "[FAIL] required command is missing: $command"
        exit 1
    fi
done

OUTPUT_DIR="$ROOT/build/output/$BUILD_ID"
IMAGE_LINK=""
if [[ -n "${KOMA_DISK_IMAGE:-}" ]]; then
    IMAGE="$KOMA_DISK_IMAGE"
else
    [[ -f "$RELEASE_ENV" ]] || {
        echo "[FAIL] release env not found: $RELEASE_ENV" >&2
        exit 1
    }
    # shellcheck disable=SC1090
    . "$RELEASE_ENV"
    IMAGE="$(koma_release_artifact "$OUTPUT_DIR" .img)"
    IMAGE_LINK="$OUTPUT_DIR/koma-disk.img"
fi
IMAGE_MANIFEST="${KOMA_DISK_MANIFEST:-$OUTPUT_DIR/koma-disk-manifest.json}"
STUB_OUT="${KOMA_GRUB_STUB_OUT:-$OUTPUT_DIR/koma-grub-stub.cfg}"
MENU_OUT="${KOMA_GRUB_MENU_OUT:-$OUTPUT_DIR/koma-grub-menu.cfg}"
USERLAND_MANIFEST="$ROOT/build/output/$BUILD_ID/userland-manifest.json"
USERLAND_BASE_MANIFEST="$ROOT/build/output/$BUILD_ID/userland-base-manifest.json"
DISK_SIZE="${KOMA_DISK_SIZE:-9G}"
ESP_SIZE="${KOMA_ESP_SIZE:-512M}"
GRUB_TIMEOUT="${KOMA_GRUB_TIMEOUT:-10}"
GRUB_EXTRA_CMDLINE="${KOMA_GRUB_EXTRA_CMDLINE:-}"
DEFAULT_BUILD="${KOMA_GRUB_DEFAULT_BUILD:-$BUILD_ID}"
if [[ " ${ALL_BUILD_IDS[*]} " != *" $DEFAULT_BUILD "* ]]; then
    echo "[FAIL] KOMA_GRUB_DEFAULT_BUILD is not an installed build: $DEFAULT_BUILD"
    exit 2
fi

TMP_BASE="${TMPDIR:-/tmp}"
mkdir -p "$TMP_BASE"
WORK_DIR="$(mktemp -d "$TMP_BASE/koma-disk-image.XXXXXX")"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

log() {
    echo "[INFO] $*"
}

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

# Resolve a path inside the staged rootfs without following its absolute
# compatibility symlinks (/usr, /etc, /var, ...) through the host root.
resolve_in_rootfs() {
    local path="$1"
    local target

    while [[ -L "$path" ]]; do
        target="$(readlink "$path")"
        case "$target" in
            /linux/*) path="$ROOT_STAGE$target" ;;
            /system/*) path="$ROOT_STAGE$target" ;;
            /usr/*) path="$ROOT_STAGE/linux/resources/${target#/usr/}" ;;
            /etc/*) path="$ROOT_STAGE/system/config/${target#/etc/}" ;;
            /var/*) path="$ROOT_STAGE/system/data/${target#/var/}" ;;
            /bin/*) path="$ROOT_STAGE/linux/resources/bin/${target#/bin/}" ;;
            /sbin/*) path="$ROOT_STAGE/linux/resources/sbin/${target#/sbin/}" ;;
            /lib64/*) path="$ROOT_STAGE/linux/resources/lib64/${target#/lib64/}" ;;
            /lib/*) path="$ROOT_STAGE/linux/resources/lib/${target#/lib/}" ;;
            /boot/*) path="$ROOT_STAGE/linux/boot/${target#/boot/}" ;;
            /srv/*) path="$ROOT_STAGE/system/data/${target#/srv/}" ;;
            /tmp/*) path="$ROOT_STAGE/system/temp/${target#/tmp/}" ;;
            /*) return 1 ;;
            *) path="$(dirname "$path")/$target" ;;
        esac
    done
    printf '%s\n' "$path"
}

require_rootfs_binary() {
    local name="$1"
    local resolved

    resolved="$(resolve_in_rootfs "$ROOT_STAGE/linux/resources/bin/$name")" \
        || fail "userland binary is missing from the disk root: $name"
    [[ -x "$resolved" ]] \
        || fail "userland binary is missing from the disk root: $name"
}

# dbus-daemon-launch-helper must be setuid root with group messagebus, exactly
# like the Debian package post-install step. It does not need the setgid bit:
# dbus-daemon itself runs as messagebus, so the helper inherits that egid. The
# GID is read from the assembled rootfs, because the Debian base and the legacy
# userland tree may allocate different system GIDs.

require_build_artifacts() {
    local target="$1"
    local dir="$ROOT/build/output/$target"
    [[ -d "$dir" ]] || fail "build output directory is missing: build/output/$target"

    local asset
    for asset in vmlinuz manifest.json manifest.json.sig signing_key.x509 modules.tar.zst; do
        [[ -s "$dir/$asset" ]] || fail "required build artifact is missing: build/output/$target/$asset"
    done

    if [[ ! -d "$dir/mvp-initramfs" ||
          ! -s "$dir/initramfs.cpio.zst" ||
          ! -x "$dir/mvp-initramfs/linux/resources/bin/systemd-udevd" ||
          ! -x "$dir/mvp-initramfs/linux/resources/bin/modprobe" ||
          ! -x "$dir/mvp-initramfs/linux/resources/bin/sudo" ||
          ! -s "$dir/userland-manifest.json" ||
          ! -s "$dir/userland-base-manifest.json" ]]; then
        log "initramfs/udev artifacts for $target are missing; invoking scripts/build-initramfs.sh"
        "$ROOT/scripts/build-initramfs.sh" "$target"
    fi
    [[ -d "$dir/mvp-initramfs" ]] || fail "initramfs tree is missing: build/output/$target/mvp-initramfs"
    [[ -s "$dir/initramfs.cpio.zst" ]] || fail "compressed initramfs is missing: build/output/$target/initramfs.cpio.zst"
    [[ -s "$dir/userland-manifest.json" ]] || fail "userland manifest is missing: build/output/$target/userland-manifest.json"
    [[ -s "$dir/userland-base-manifest.json" ]] || fail "userland base manifest is missing: build/output/$target/userland-base-manifest.json"
    [[ -x "$dir/mvp-initramfs/linux/resources/bin/systemd-udevd" ]] \
        || fail "systemd-udevd is missing from the initramfs tree of $target"
    [[ -x "$dir/mvp-initramfs/linux/resources/bin/modprobe" ]] \
        || fail "modprobe is missing from the initramfs tree of $target"
}

populate_build_cache() {
    local target="$1"
    local src="$ROOT/build/output/$target"
    local dest="$ROOT_STAGE/system/data/koma/builds/$target"

    mkdir -p "$dest/modules"
    cp "$src/vmlinuz" "$dest/vmlinuz"
    cp "$src/initramfs.cpio.zst" "$dest/initramfs.cpio.zst"
    cp "$src/manifest.json" "$dest/manifest.json"
    cp "$src/manifest.json.sig" "$dest/manifest.sig"
    cp "$src/signing_key.x509" "$dest/signing_key.x509"
    cp "$src/modules.tar.zst" "$dest/modules.tar.zst"

    if [[ -d "$src/modules/$target" ]]; then
        cp -a "$src/modules/$target/." "$dest/modules/"
    else
        tar --zstd -xf "$src/modules.tar.zst" -C "$dest/modules"
    fi

    # Validate that the cached module catalog matches the signed manifest.
    local expected actual
    expected="$(python3 - "$dest/manifest.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
print(manifest.get("modules_archive", {}).get("total_modules", 0))
PY
)"
    actual="$(find "$dest/modules" -type f -name '*.ko.zst' | wc -l | tr -d '[:space:]')"
    [[ "$expected" == "$actual" ]] || fail "module count mismatch for $target: manifest=$expected extracted=$actual"
    [[ -s "$dest/modules/modules.dep" ]] \
        || fail "module catalog for $target has no modules.dep in its build cache"
    log "build cache $target contains $actual signed modules"
}

install_linux_module_catalog() {
    local target="$1"
    local src="$ROOT/build/output/$target/modules/$target"
    local dest="$ROOT_STAGE/linux/resources/lib/modules/$target"

    # /linux is a single, shared tree. The userland comes from the primary
    # build, but every installed build needs its own depmod catalog next to the
    # others so that modprobe resolves by /proc/sys/kernel/osrelease.
    mkdir -p "$dest"
    if [[ -d "$src" ]]; then
        cp -a "$src/." "$dest/"
    else
        local extraction="$WORK_DIR/modules-$target"
        mkdir -p "$extraction"
        tar --zstd -xf "$ROOT/build/output/$target/modules.tar.zst" -C "$extraction"
        cp -a "$extraction/." "$dest/"
    fi
    [[ -s "$dest/modules.dep" ]] \
        || fail "module catalog for $target has no modules.dep under /linux/resources/lib/modules"
    log "linux module catalog $target installed under /linux/resources/lib/modules/$target"
}

write_stub() {
    local output="$1"
    {
        echo "serial --unit=0 --speed=115200"
        echo "terminal_input serial console"
        echo "terminal_output serial"
        echo "# Installed-build entries live in /system/data/koma/boot/grub.cfg"
        echo "echo \"[KOMA] GRUB stub loaded\""
        echo "search --no-floppy --fs-uuid --set=root $ROOT_FS_UUID"
        echo "if [ -f /system/data/koma/boot/grub.cfg ]; then"
        echo "  echo \"[KOMA] loading mutable menu\""
        echo "  configfile /system/data/koma/boot/grub.cfg"
        echo "fi"
        echo "echo \"[KOMA] ERROR: /system/data/koma/boot/grub.cfg is missing\""
        echo "sleep 10"
    } > "$output"
}

for build_id in "${ALL_BUILD_IDS[@]}"; do
    require_build_artifacts "$build_id"
done

mkdir -p "$(dirname "$IMAGE")"

# Derive deterministic GUIDs/identifiers so rebuilding the same image is
# reproducible and the values can be registered in the image manifest.
IMAGE_KEY="$BUILD_ID:${SECONDARY_BUILD_IDS[*]:-none}"
mapfile -t UUIDS < <(python3 - "$IMAGE_KEY" <<'PY'
import sys
import uuid

namespace = uuid.UUID("5f0c3a3a-9c1b-5b6e-9a2d-6b0f4a8c9d11")
key = sys.argv[1]


def value(kind):
    return str(uuid.uuid5(namespace, f"koma-disk:{key}:{kind}"))


print(value("disk"))
print(value("esp"))
print(value("root"))
print(value("root-fs"))
print(uuid.uuid5(namespace, f"koma-disk:{key}:esp-fs").hex[:8].upper())
PY
)
DISK_GUID="${UUIDS[0]}"
ESP_PART_GUID="${UUIDS[1]}"
ROOT_PART_GUID="${UUIDS[2]}"
ROOT_FS_UUID="${UUIDS[3]}"
ESP_FS_SERIAL="${UUIDS[4]}"

log "creating $IMAGE (size $DISK_SIZE, ESP $ESP_SIZE)"
rm -f "$IMAGE"
truncate -s "$DISK_SIZE" "$IMAGE"

LC_ALL=C sgdisk \
    --clear \
    --set-alignment=2048 \
    --disk-guid="$DISK_GUID" \
    --new=1:0:+"$ESP_SIZE" \
    --typecode=1:EF00 \
    --change-name=1:KOMA-ESP \
    --partition-guid=1:"$ESP_PART_GUID" \
    --new=2:0:0 \
    --typecode=2:8300 \
    --change-name=2:KOMA-ROOT \
    --partition-guid=2:"$ROOT_PART_GUID" \
    "$IMAGE" >/dev/null

partition_field() {
    local number="$1"
    local label="$2"
    LC_ALL=C sgdisk -i "$number" "$IMAGE" \
        | awk -F': *' -v key="$label" '$1 == key { print $2 }'
}

ESP_START_SECTOR="$(partition_field 1 'First sector' | awk '{print $1}')"
ESP_END_SECTOR="$(partition_field 1 'Last sector' | awk '{print $1}')"
ROOT_START_SECTOR="$(partition_field 2 'First sector' | awk '{print $1}')"
ROOT_END_SECTOR="$(partition_field 2 'Last sector' | awk '{print $1}')"

[[ -n "$ESP_START_SECTOR" && -n "$ROOT_START_SECTOR" ]] || fail "cannot read partition offsets from sgdisk"
ESP_OFFSET_BYTES=$((ESP_START_SECTOR * 512))
ROOT_OFFSET_BYTES=$((ROOT_START_SECTOR * 512))
ROOT_SIZE_BYTES=$(((ROOT_END_SECTOR - ROOT_START_SECTOR + 1) * 512))
ROOT_BLOCKS=$((ROOT_SIZE_BYTES / 4096))
ESP_SIZE_BYTES=$(((ESP_END_SECTOR - ESP_START_SECTOR + 1) * 512))

log "ESP sectors $ESP_START_SECTOR..$ESP_END_SECTOR, root sectors $ROOT_START_SECTOR..$ROOT_END_SECTOR"
log "writing FAT32 KOMA-ESP"
mkfs.vfat -F 32 -n KOMA-ESP -i "$ESP_FS_SERIAL" --offset="$ESP_START_SECTOR" "$IMAGE" >/dev/null

# Build the GRUB2 EFI removable image and the immutable UUID-based stub.
STUB_CFG="$WORK_DIR/grub-stub.cfg"
MENU_CFG="$WORK_DIR/grub-menu.cfg"
write_stub "$STUB_CFG"
koma_render_grub_menu \
    "$DEFAULT_BUILD" \
    "$ROOT_FS_UUID" \
    "$GRUB_TIMEOUT" \
    "$GRUB_EXTRA_CMDLINE" \
    "${ALL_BUILD_IDS[@]}" > "$MENU_CFG"

grub-script-check "$STUB_CFG" || fail "grub-script-check rejected the ESP stub"
grub-script-check "$MENU_CFG" || fail "grub-script-check rejected the mutable menu"
cp "$STUB_CFG" "$STUB_OUT"
cp "$MENU_CFG" "$MENU_OUT"

log "building GRUB2 EFI removable binary"
grub-mkstandalone \
    -O x86_64-efi \
    -o "$WORK_DIR/BOOTX64.EFI" \
    --modules="part_gpt part_msdos fat ext2 search search_fs_uuid search_label configfile normal linux echo test serial terminal minicmd boot regexp ls cat read sleep" \
    --locales="" \
    --fonts="" \
    "boot/grub/grub.cfg=$STUB_CFG"

ESP_MTOOLS=(-i "$IMAGE@@$ESP_OFFSET_BYTES")
mmd "${ESP_MTOOLS[@]}" ::EFI ::EFI/BOOT ::EFI/koma
mcopy -o "${ESP_MTOOLS[@]}" "$WORK_DIR/BOOTX64.EFI" ::EFI/BOOT/BOOTX64.EFI
mcopy -o "${ESP_MTOOLS[@]}" "$STUB_CFG" ::EFI/koma/grub.cfg

# Assemble the canonical root tree. Phase 2C uses the signed local APT
# repository and mmdebstrap; KOMA_ROOTFS_APT=0 keeps the legacy initramfs-tree
# path for debugging and for bisecting packaging problems.
ROOT_STAGE="$WORK_DIR/root"
ROOTFS_MANIFEST=""
mkdir -p "$ROOT_STAGE"

if [[ "$ROOTFS_APT" == "1" ]]; then
    log "preparing the Phase 2C apt rootfs"
    rootfs_args=("${ALL_BUILD_IDS[@]}")
    if [[ "$TEST_IMAGE" == "1" ]]; then
        rootfs_args=(--test "${rootfs_args[@]}")
    fi
    ROOTFS_PATH="$(KOMA_ROOTFS_TEST="$TEST_IMAGE" \
        "$ROOT/scripts/build-rootfs.sh" "${rootfs_args[@]}")"
    [[ -d "$ROOTFS_PATH" ]] \
        || fail "rootfs builder returned an invalid path: $ROOTFS_PATH"
    ROOTFS_MANIFEST="$(dirname "$ROOTFS_PATH")/rootfs-manifest.json"
    [[ -s "$ROOTFS_MANIFEST" ]] \
        || fail "rootfs manifest is missing: $ROOTFS_MANIFEST"
    cp -a "$ROOTFS_PATH/." "$ROOT_STAGE/"
    if [[ "$KOMA_REPO_PROFILE" == "release" ]]; then
        if [[ -e "$ROOT_STAGE/system/data/koma/repo" ]]; then
            fail "release production image must not contain /system/data/koma/repo"
        fi
        koma_sources="$ROOT_STAGE/system/config/apt/sources.list.d/koma.sources"
        [[ -s "$koma_sources" ]]             || fail "release image is missing /etc/apt/sources.list.d/koma.sources"
        grep -Fxq "URIs: $KOMA_REPO_URL" "$koma_sources"             || fail "release image koma.sources does not point to $KOMA_REPO_URL"
        grep -Fxq 'Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg' "$koma_sources"             || fail "release image koma.sources does not use /usr/share/keyrings/koma-archive-keyring.gpg"
        if grep -Fq 'file://' "$koma_sources"; then
            fail "release image koma.sources must not contain a file:// URI"
        fi
        if compgen -G "$ROOT_STAGE/system/config/apt/sources.list.d/koma-bootstrap.sources" >/dev/null; then
            fail "temporary bootstrap source leaked into the release image"
        fi
    fi
else
    log "assembling the legacy initramfs-tree rootfs"
    cp -a "$ROOT/build/output/$BUILD_ID/mvp-initramfs/." "$ROOT_STAGE/"

    # The stage-1 initramfs intentionally excludes the large firmware
    # tree. Merge the published firmware stash into the definitive /linux root
    # only. /lib -> /linux/resources/lib makes it visible as /lib/firmware.
    FIRMWARE_STASH="$ROOT/build/output/$BUILD_ID/userland-firmware"
    [[ -d "$FIRMWARE_STASH" ]] \
        || fail "firmware stash is missing: build/output/$BUILD_ID/userland-firmware"
    mkdir -p "$ROOT_STAGE/linux/resources/lib/firmware"
    cp -a "$FIRMWARE_STASH/." "$ROOT_STAGE/linux/resources/lib/firmware/"
    rm -f "$ROOT_STAGE/linux/resources/lib/firmware/README"
fi

for binary in komad komasys koma udevadm modprobe depmod lsmod; do
    require_rootfs_binary "$binary"
done
if [[ "$TEST_IMAGE" == "1" || "$ROOTFS_APT" != "1" ]]; then
    require_rootfs_binary koma-selftest
else
    [[ ! -e "$ROOT_STAGE/linux/resources/bin/koma-selftest" ]] \
        || fail "koma-selftest must not be present in the production image"
fi
if [[ -x "$ROOT_STAGE/linux/resources/lib/systemd/systemd-udevd" ]] ||
   [[ -x "$(resolve_in_rootfs "$ROOT_STAGE/linux/resources/lib/systemd/systemd-udevd" 2>/dev/null || true)" ]]; then
    :
else
    fail "systemd-udevd is missing from the disk root"
fi
if [[ -s "$ROOT_STAGE/linux/resources/lib/libkmod.so.2" ]]; then
    :
elif [[ -s "$ROOT_STAGE/linux/resources/lib/x86_64-linux-gnu/libkmod.so.2" ]]; then
    :
else
    fail "libkmod.so.2 is missing from the disk root"
fi
if ! compgen -G "$ROOT_STAGE/linux/config/udev/rules.d/*.rules" >/dev/null &&
   ! compgen -G "$ROOT_STAGE/linux/resources/lib/udev/rules.d/*.rules" >/dev/null; then
    fail "udev rules are missing from /linux/config/udev and /linux/resources/lib/udev"
fi
[[ -d "$ROOT_STAGE/linux/resources/lib/modules/$BUILD_ID" ]] \
    || fail "primary module catalog is missing from the /linux tree"

mkdir -p \
    "$ROOT_STAGE/linux/boot/efi" \
    "$ROOT_STAGE/system/config" \
    "$ROOT_STAGE/system/data/koma/builds" \
    "$ROOT_STAGE/system/data/koma/boot" \
    "$ROOT_STAGE/system/data/logs" \
    "$ROOT_STAGE/system/spaces" \
    "$ROOT_STAGE/system/temp" \
    "$ROOT_STAGE/home/koma"
chmod 0750 "$ROOT_STAGE/home/koma"

# /etc is a persistent configuration symlink, never a real directory. Its
# content is produced at image build time; there is no runtime seed.
[[ -L "$ROOT_STAGE/etc" && "$(readlink "$ROOT_STAGE/etc")" == "/system/config" ]] \
    || fail "/etc must be a symlink to /system/config in the disk root"
for config in passwd group shadow gshadow hostname hosts sudoers shells nsswitch.conf koma/logs.toml \
    pam.d/login pam.d/sudo pam.d/other; do
    [[ -e "$ROOT_STAGE/system/config/$config" ]] \
        || fail "image-time configuration is missing: $config"
done
[[ -L "$ROOT_STAGE/system/config/udev" && "$(readlink "$ROOT_STAGE/system/config/udev")" == "/linux/config/udev" ]] \
    || fail "/system/config/udev must point to /linux/config/udev"
[[ -L "$ROOT_STAGE/system/config/ssl" && "$(readlink "$ROOT_STAGE/system/config/ssl")" == "/linux/resources/lib/ssl" ]] \
    || fail "/system/config/ssl must point to /linux/resources/lib/ssl"
for binary in sudo mount umount cfdisk setpriv agetty getty login passwd mke2fs e2fsck mkfs.fat fsck.fat \
    dbus-daemon dbus-send NetworkManager nmcli iwctl; do
    require_rootfs_binary "$binary"
done
if [[ "$ROOTFS_APT" != "1" ]]; then
    require_rootfs_binary coreutils
fi
[[ -x "$ROOT_STAGE/linux/resources/libexec/iwd" ]] \
    || fail "iwd is missing from the disk root"
[[ -s "$ROOT_STAGE/linux/resources/lib/ssl/certs/ca-certificates.crt" ]] \
    || fail "CA bundle is missing from the disk root"
[[ -f "$ROOT_STAGE/linux/resources/lib/firmware/rtl_nic/rtl8168h-2.fw" ]] \
    || fail "essential firmware is missing from the disk root"
compgen -G "$ROOT_STAGE/linux/resources/lib/firmware/iwlwifi-*.ucode" >/dev/null \
    || fail "iwlwifi firmware is missing from the disk root"
[[ -d "$ROOT_STAGE/linux/resources/lib/NetworkManager" ]] \
    || fail "NetworkManager data is missing from the disk root"
[[ -d "$ROOT_STAGE/linux/resources/lib/x86_64-linux-gnu/NetworkManager" ]] \
    || fail "NetworkManager plugins are missing from the disk root"
[[ -x "$ROOT_STAGE/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper" ]] \
    || fail "D-Bus launch helper is missing from the disk root"

for build_id in "${ALL_BUILD_IDS[@]}"; do
    if [[ "$ROOTFS_APT" != "1" ]]; then
        populate_build_cache "$build_id"
        install_linux_module_catalog "$build_id"
    fi
done
for build_id in "${ALL_BUILD_IDS[@]}"; do
    [[ -s "$ROOT_STAGE/linux/resources/lib/modules/$build_id/modules.dep" ]] \
        || fail "module catalog for $build_id is incomplete under /linux/resources/lib/modules"
    resolved_vmlinuz="$(resolve_in_rootfs "$ROOT_STAGE/system/data/koma/builds/$build_id/vmlinuz")" \
        || fail "build registry for $build_id is missing vmlinuz under /system/data/koma/builds"
    [[ -s "$resolved_vmlinuz" ]] \
        || fail "build registry for $build_id has no kernel payload"
    resolved_initramfs="$(resolve_in_rootfs "$ROOT_STAGE/system/data/koma/builds/$build_id/initramfs.cpio.zst")" \
        || fail "build registry for $build_id is missing initramfs.cpio.zst under /system/data/koma/builds"
    [[ -s "$resolved_initramfs" ]] \
        || fail "build registry for $build_id has no compressed initramfs payload"
done

# /linux/boot keeps the factory kernel/initramfs and the recovery stub copy.
cp "$ROOT/build/output/$BUILD_ID/vmlinuz" "$ROOT_STAGE/linux/boot/vmlinuz"
cp "$ROOT/build/output/$BUILD_ID/initramfs.cpio.zst" "$ROOT_STAGE/linux/boot/initramfs.cpio.zst"
cp "$STUB_CFG" "$ROOT_STAGE/linux/boot/grub-stub.cfg"

cp "$MENU_CFG" "$ROOT_STAGE/system/data/koma/boot/grub.cfg"

# Resolve the messagebus GID from the assembled rootfs. Debian and the legacy
# userland tree may allocate different system GIDs.
GROUP_FILE="$ROOT_STAGE/system/config/group"
[[ -f "$GROUP_FILE" ]] || GROUP_FILE="$ROOT_STAGE/etc/group"
MESSAGEBUS_GID="$(awk -F: '$1 == "messagebus" { print $3 }' "$GROUP_FILE")"
[[ -n "$MESSAGEBUS_GID" ]] || fail "messagebus group is missing from the assembled rootfs"

log "writing ext4 KOMA-ROOT ($ROOT_SIZE_BYTES bytes)"
write_root_filesystem() {
    if [[ "$(id -u)" -eq 0 ]]; then
        chown -R 0:0 "$ROOT_STAGE"
        chown 1000:1000 "$ROOT_STAGE/home/koma"
        for binary in sudo mount umount su login passwd chsh gpasswd chfn unix_chkpwd; do
            [[ -e "$ROOT_STAGE/linux/resources/bin/$binary" ]] || continue
            chmod 4755 "$ROOT_STAGE/linux/resources/bin/$binary"
        done
        chown 0:"$MESSAGEBUS_GID" \
            "$ROOT_STAGE/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper"
        chmod 4754 \
            "$ROOT_STAGE/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper"
        mke2fs -q -F -t ext4 -b 4096 -i 65536 -m 0 \
            -L KOMA-ROOT \
            -U "$ROOT_FS_UUID" \
            -E "offset=$ROOT_OFFSET_BYTES" \
            -d "$ROOT_STAGE" \
            "$IMAGE" "$ROOT_BLOCKS"
        return
    fi

    if ! command -v fakeroot >/dev/null 2>&1; then
        fail "building a root-owned ext4 image without root requires fakeroot"
    fi
    fakeroot bash -c '
        set -Eeuo pipefail
        root_stage="$1"
        root_uuid="$2"
        root_offset="$3"
        image="$4"
        root_blocks="$5"
        messagebus_gid="$6"
        chown -R 0:0 "$root_stage"
        chown 1000:1000 "$root_stage/home/koma"
        for binary in sudo mount umount su login passwd chsh gpasswd chfn unix_chkpwd; do
            [[ -e "$root_stage/linux/resources/bin/$binary" ]] || continue
            chmod 4755 "$root_stage/linux/resources/bin/$binary"
        done
        chown 0:"$messagebus_gid" \
            "$root_stage/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper"
        chmod 4754 \
            "$root_stage/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper"
        mke2fs -q -F -t ext4 -b 4096 -i 65536 -m 0 \
            -L KOMA-ROOT \
            -U "$root_uuid" \
            -E "offset=$root_offset" \
            -d "$root_stage" \
            "$image" "$root_blocks"
    ' _ "$ROOT_STAGE" "$ROOT_FS_UUID" "$ROOT_OFFSET_BYTES" "$IMAGE" "$ROOT_BLOCKS" "$MESSAGEBUS_GID"
}
write_root_filesystem

# Host-side validation of the finished image.
log "validating GPT and filesystems"
PARTITION_ROWS="$(LC_ALL=C sgdisk -p "$IMAGE" | awk '/^[[:space:]]*[0-9]+[[:space:]]/ {print $1":"$6":"$7}')"
PARTITION_COUNT="$(printf '%s\n' "$PARTITION_ROWS" | sed '/^$/d' | wc -l | tr -d '[:space:]')"
[[ "$PARTITION_COUNT" == "2" ]] || fail "expected exactly 2 GPT partitions, found $PARTITION_COUNT"
printf '%s\n' "$PARTITION_ROWS" | grep -q '^1:EF00:KOMA-ESP$' || fail "vda1 is not EF00/KOMA-ESP"
printf '%s\n' "$PARTITION_ROWS" | grep -q '^2:8300:KOMA-ROOT$' || fail "vda2 is not 8300/KOMA-ROOT"

ESP_BLKID="$(blkid -p -O "$ESP_OFFSET_BYTES" -o export "$IMAGE")"
ROOT_BLKID="$(blkid -p -O "$ROOT_OFFSET_BYTES" -o export "$IMAGE")"
grep -qx 'TYPE=vfat' <<<"$ESP_BLKID" || fail "vda1 is not FAT"
grep -qx 'LABEL=KOMA-ESP' <<<"$ESP_BLKID" || fail "vda1 label is not KOMA-ESP"
grep -qx 'TYPE=ext4' <<<"$ROOT_BLKID" || fail "vda2 is not ext4"
grep -qx 'LABEL=KOMA-ROOT' <<<"$ROOT_BLKID" || fail "vda2 label is not KOMA-ROOT"

mdir "${ESP_MTOOLS[@]}" ::/EFI/BOOT/BOOTX64.EFI >/dev/null || fail "BOOTX64.EFI is missing from the ESP"
mdir "${ESP_MTOOLS[@]}" ::/EFI/koma/grub.cfg >/dev/null || fail "EFI/koma/grub.cfg is missing from the ESP"

grep -q "# Default build: $DEFAULT_BUILD" "$MENU_CFG" || fail "menu does not mark the default build"
for build_id in "${ALL_BUILD_IDS[@]}"; do
    grep -q "menuentry \"Koma OS $build_id\"" "$MENU_CFG" || fail "menu does not list build $build_id"
    grep -q "linux /system/data/koma/builds/$build_id/vmlinuz " "$MENU_CFG" || fail "menu does not reference build $build_id kernel"
    grep -q "initrd /system/data/koma/builds/$build_id/initramfs.cpio.zst$" "$MENU_CFG" \
        || fail "menu does not reference compressed initramfs for build $build_id"
done

python3 - \
    "$IMAGE_MANIFEST" \
    "$IMAGE" \
    "$DEFAULT_BUILD" \
    "${SECONDARY_BUILD_IDS[*]:-}" \
    "$DISK_SIZE" \
    "$DISK_GUID" \
    "$ESP_PART_GUID" \
    "$ROOT_PART_GUID" \
    "$ESP_FS_SERIAL" \
    "$ROOT_FS_UUID" \
    "$ESP_START_SECTOR" \
    "$ESP_END_SECTOR" \
    "$ESP_SIZE_BYTES" \
    "$ROOT_START_SECTOR" \
    "$ROOT_END_SECTOR" \
    "$ROOT_SIZE_BYTES" \
    "$GRUB_TIMEOUT" \
    "$GRUB_EXTRA_CMDLINE" \
    "$USERLAND_MANIFEST" \
    "$USERLAND_BASE_MANIFEST" \
    "$ROOTFS_MANIFEST" <<'PY'
import json
import os
import sys
from datetime import datetime, timezone

(
    manifest_path,
    image_path,
    build_id,
    secondary_build_ids,
    disk_size,
    disk_guid,
    esp_part_guid,
    root_part_guid,
    esp_fs_serial,
    root_fs_uuid,
    esp_start,
    esp_end,
    esp_size,
    root_start,
    root_end,
    root_size,
    grub_timeout,
    grub_extra,
    userland_manifest_path,
    userland_base_manifest_path,
    rootfs_manifest_path,
) = sys.argv[1:]

userland_manifest = None
if userland_manifest_path and os.path.isfile(userland_manifest_path):
    with open(userland_manifest_path, encoding="utf-8") as handle:
        userland_manifest = json.load(handle)

userland_base_manifest = None
if userland_base_manifest_path and os.path.isfile(userland_base_manifest_path):
    with open(userland_base_manifest_path, encoding="utf-8") as handle:
        userland_base_manifest = json.load(handle)

rootfs_manifest = None
if rootfs_manifest_path and os.path.isfile(rootfs_manifest_path):
    with open(rootfs_manifest_path, encoding="utf-8") as handle:
        rootfs_manifest = json.load(handle)

manifest = {
    "schema_version": 1,
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "image": os.path.basename(image_path),
    "image_size_requested": disk_size,
    "image_size_bytes": os.path.getsize(image_path),
    "disk_guid": disk_guid,
    "builds": {
        "default": build_id,
        "installed": [build_id]
        + [value for value in secondary_build_ids.split() if value],
    },
    "grub": {
        "removable_efi": "EFI/BOOT/BOOTX64.EFI",
        "stub": "EFI/koma/grub.cfg",
        "mutable_menu": "/system/data/koma/boot/grub.cfg",
        "timeout_seconds": int(grub_timeout),
        "extra_cmdline": grub_extra or None,
    },
    "userland": userland_manifest,
    "userland_base": userland_base_manifest,
    "rootfs": rootfs_manifest,
    "partitions": [
        {
            "number": 1,
            "role": "esp",
            "label": "KOMA-ESP",
            "type_code": "EF00",
            "guid": esp_part_guid,
            "start_sector": int(esp_start),
            "end_sector": int(esp_end),
            "size_bytes": int(esp_size),
            "filesystem": "vfat",
            "filesystem_id": esp_fs_serial,
            "mountpoint": "/linux/boot/efi",
        },
        {
            "number": 2,
            "role": "root",
            "label": "KOMA-ROOT",
            "type_code": "8300",
            "guid": root_part_guid,
            "start_sector": int(root_start),
            "end_sector": int(root_end),
            "size_bytes": int(root_size),
            "filesystem": "ext4",
            "filesystem_uuid": root_fs_uuid,
            "mountpoint": "/",
        },
    ],
}

with open(manifest_path, "w", encoding="utf-8") as handle:
    json.dump(manifest, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY

if [[ -n "$IMAGE_LINK" ]]; then
    ln -sfn "$(basename "$IMAGE")" "$IMAGE_LINK"
    echo "[INFO] image link: $IMAGE_LINK -> $(basename "$IMAGE")"
fi

echo "[PASS] koma-disk-image $BUILD_ID"
echo "[INFO] image: $IMAGE"
echo "[INFO] manifest: $IMAGE_MANIFEST"
