#!/usr/bin/env bash
# Shared GRUB menu renderer for the Koma OS disk image and kernel packages.
#
# The koma-kernel postinst calls the same renderer to emit this structure from
# the builds published under /system/data/koma/builds/. The komad does not
# manage GRUB. Keep both callers aligned.

koma_render_grub_menu() {
    local default_build="$1"
    local root_uuid="$2"
    local timeout="$3"
    local extra_cmdline="$4"
    shift 4
    local -a installed=("$@")
    local -a ordered=("$default_build")
    local build

    while IFS= read -r build; do
        [[ -n "$build" ]] || continue
        [[ "$build" == "$default_build" ]] && continue
        ordered+=("$build")
    done < <(printf '%s\n' "${installed[@]}" | sort -V -r)

    local extra_suffix=""
    if [[ -n "${extra_cmdline// /}" ]]; then
        extra_suffix=" $extra_cmdline"
    fi

    printf '%s\n' \
        "# Generated atomically by komad from installed builds" \
        "# Default build: $default_build" \
        "# Installed builds: ${ordered[*]}" \
        "set timeout=$timeout" \
        "set timeout_style=menu" \
        "set default=0"

    for build in "${ordered[@]}"; do
        printf '\n'
        printf 'menuentry "Koma OS %s" --id koma-%s {\n' "$build" "$build"
        printf '  echo "[KOMA] booting %s"\n' "$build"
        printf '  search --no-floppy --fs-uuid --set=root %s\n' "$root_uuid"
        printf '  linux /system/data/koma/builds/%s/vmlinuz console=ttyS0 root=UUID=%s rootfstype=ext4 rdinit=/init panic=-1%s\n' \
            "$build" "$root_uuid" "$extra_suffix"
        printf '  initrd /system/data/koma/builds/%s/initramfs.cpio\n' "$build"
        printf '}\n'
    done
}
