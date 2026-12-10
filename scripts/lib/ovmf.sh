#!/usr/bin/env bash
# Shared OVMF discovery helpers for QEMU launchers.
#
# Source this file, call `koma_resolve_ovmf`, then call
# `koma_ovmf_qemu_args <writable-vars-copy>`.

koma_resolve_ovmf() {
    KOMA_OVMF_CODE=""
    KOMA_OVMF_VARS=""
    KOMA_OVMF_BIOS=""

    if [[ -n "${KOMA_OVMF_CODE:-}" ]]; then
        KOMA_OVMF_CODE="$KOMA_OVMF_CODE"
        KOMA_OVMF_VARS="${KOMA_OVMF_VARS:-}"
        if [[ ! -r "$KOMA_OVMF_CODE" || ! -r "$KOMA_OVMF_VARS" ]]; then
            echo "[FAIL] KOMA_OVMF_CODE/KOMA_OVMF_VARS are not readable" >&2
            exit 1
        fi
        return 0
    fi

    if [[ -n "${KOMA_OVMF_BIOS:-}" ]]; then
        KOMA_OVMF_BIOS="$KOMA_OVMF_BIOS"
        if [[ ! -r "$KOMA_OVMF_BIOS" ]]; then
            echo "[FAIL] KOMA_OVMF_BIOS is not readable: $KOMA_OVMF_BIOS" >&2
            exit 1
        fi
        return 0
    fi

    local pair code vars
    for pair in \
        "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd" \
        "/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd" \
        "/usr/share/edk2/ovmf/OVMF_CODE.fd:/usr/share/edk2/ovmf/OVMF_VARS.fd" \
        "/usr/share/edk2-ovmf/OVMF_CODE.fd:/usr/share/edk2-ovmf/OVMF_VARS.fd" \
        "/usr/share/ovmf/OVMF_CODE.fd:/usr/share/ovmf/OVMF_VARS.fd"; do
        code="${pair%%:*}"
        vars="${pair#*:}"
        if [[ -r "$code" && -r "$vars" ]]; then
            KOMA_OVMF_CODE="$code"
            KOMA_OVMF_VARS="$vars"
            return 0
        fi
    done

    local candidate
    for candidate in /usr/share/qemu/OVMF.fd /usr/share/ovmf/OVMF.fd /usr/share/OVMF/OVMF.fd; do
        if [[ -r "$candidate" ]]; then
            KOMA_OVMF_BIOS="$candidate"
            return 0
        fi
    done

    echo "[FAIL] no OVMF firmware found; set KOMA_OVMF_CODE/KOMA_OVMF_VARS or KOMA_OVMF_BIOS" >&2
    exit 1
}

# Usage: koma_ovmf_qemu_args <writable-vars-copy>
# Populates the array KOMA_OVMF_ARGS for the caller.
# shellcheck disable=SC2034
koma_ovmf_qemu_args() {
    local vars_copy="$1"
    KOMA_OVMF_ARGS=()
    if [[ -n "${KOMA_OVMF_CODE:-}" ]]; then
        cp "$KOMA_OVMF_VARS" "$vars_copy"
        chmod u+w "$vars_copy"
        KOMA_OVMF_ARGS=(
            -drive "if=pflash,format=raw,readonly=on,file=$KOMA_OVMF_CODE"
            -drive "if=pflash,format=raw,file=$vars_copy"
        )
    else
        KOMA_OVMF_ARGS=(-bios "$KOMA_OVMF_BIOS")
    fi
}
