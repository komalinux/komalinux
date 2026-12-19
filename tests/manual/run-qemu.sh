#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MODE="disk"
BUILD_ID=""
PREBUILT=0
if [[ "${KOMA_PREBUILT:-0}" == "1" || "${KOMA_DISK_REUSE:-0}" == "1" ]]; then
    PREBUILT=1
fi

usage() {
    echo "usage: $0 [--disk|--initramfs] [build-id]"
    echo
    echo "  --disk       boot the GPT image through OVMF/GRUB2 (default)"
    echo "  --initramfs  boot the kernel with the generated initramfs directly"
    echo
    echo "  env: KOMA_DISK_IMAGE, KOMA_GRUB_TIMEOUT (disk, default 15)"
    echo "       KOMA_DISK_REUSE=1 (disk: reuse an existing image)"
    echo "       KOMA_PREBUILT=1   (reuse existing initramfs/image; requires only QEMU)"
}

for argument in "$@"; do
    case "$argument" in
        --disk) MODE="disk" ;;
        --initramfs) MODE="initramfs" ;;
        --help|-h) usage; exit 0 ;;
        -*) usage; exit 2 ;;
        *) BUILD_ID="$argument" ;;
    esac
done

if [[ "$PREBUILT" == "1" ]]; then
    for command in sort tail qemu-system-x86_64; do
        if ! command -v "$command" >/dev/null 2>&1; then
            echo "[FAIL] required command is missing: $command"
            exit 1
        fi
    done
else
    for command in python3 cargo busybox cpio sort tail qemu-system-x86_64; do
        if ! command -v "$command" >/dev/null 2>&1; then
            echo "[FAIL] required command is missing: $command"
            exit 1
        fi
    done
fi

if [[ -z "$BUILD_ID" ]]; then
    BUILD_ID="$(
        for build_dir in "$ROOT"/build/output/*; do
            [[ -d "$build_dir" ]] || continue
            candidate="${build_dir##*/}"
            [[ "$candidate" =~ ^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$ ]] || continue
            if [[ -s "$build_dir/vmlinuz" &&
                  -s "$build_dir/modules.tar.zst" &&
                  -s "$build_dir/signing_key.x509" ]]; then
                printf '%s\n' "$candidate"
            fi
        done | sort -V | tail -n 1
    )"
    if [[ -z "$BUILD_ID" ]]; then
        echo "[FAIL] no complete build found in build/output"
        exit 1
    fi
    echo "[INFO] selected latest complete build: $BUILD_ID"
fi

if [[ ! "$BUILD_ID" =~ ^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$ ]]; then
    echo "[FAIL] invalid build id: $BUILD_ID"
    exit 2
fi
BUILD_DIR="$ROOT/build/output/$BUILD_ID"
for asset in vmlinuz modules.tar.zst signing_key.x509; do
    [[ -s "$BUILD_DIR/$asset" ]] \
        || { echo "[FAIL] required build artifact is missing: $asset"; exit 1; }
done

if [[ "$MODE" == "disk" ]]; then
    DISK_IMAGE="${KOMA_DISK_IMAGE:-$BUILD_DIR/koma-disk.img}"
fi

if [[ "$PREBUILT" == "1" ]]; then
    if [[ "$MODE" == "disk" ]]; then
        [[ -s "$DISK_IMAGE" ]] \
            || { echo "[FAIL] prebuilt disk image is missing: $DISK_IMAGE"; exit 1; }
        echo "[INFO] reusing prebuilt disk image: $DISK_IMAGE"
    else
        [[ -s "$BUILD_DIR/initramfs.cpio.zst" ]] \
            || { echo "[FAIL] prebuilt initramfs is missing: $BUILD_DIR/initramfs.cpio.zst"; exit 1; }
        echo "[INFO] reusing prebuilt initramfs: $BUILD_DIR/initramfs.cpio.zst"
    fi
else
    "$ROOT/scripts/build-initramfs.sh" "$BUILD_ID"
    if [[ "$MODE" == "disk" ]]; then
        # Only forward KOMA_DISK_IMAGE when the user chose it; otherwise the
        # build script picks the release name and refreshes the koma-disk.img
        # link that DISK_IMAGE already points to.
        if [[ -n "${KOMA_DISK_IMAGE:-}" ]]; then
            export KOMA_DISK_IMAGE
        fi
        KOMA_GRUB_TIMEOUT="${KOMA_GRUB_TIMEOUT:-15}" \
            "$ROOT/scripts/build-disk-image.sh" "$BUILD_ID"
    fi
fi

QEMU_ACCEL_ARGS=(-accel tcg)
QEMU_CPU_ARGS=(-cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    QEMU_ACCEL_ARGS=(-enable-kvm)
    QEMU_CPU_ARGS=(-cpu host)
fi

if [[ "$MODE" == "disk" ]]; then
    SERIAL_LOG="$BUILD_DIR/manual-qemu-disk-serial.log"
    # shellcheck source=../../scripts/lib/ovmf.sh
    source "$ROOT/scripts/lib/ovmf.sh"
    koma_resolve_ovmf
    koma_ovmf_qemu_args "$BUILD_DIR/OVMF_VARS_manual.fd"
    QEMU_BOOT_ARGS=("${KOMA_OVMF_ARGS[@]}" -drive "file=$DISK_IMAGE,if=virtio,format=raw")
else
    SERIAL_LOG="$BUILD_DIR/manual-qemu-initramfs-serial.log"
    QEMU_BOOT_ARGS=(
        -kernel "$BUILD_DIR/vmlinuz"
        -initrd "$BUILD_DIR/initramfs.cpio.zst"
        -append "console=ttyS0 rdinit=/init panic=-1"
    )
fi

: > "$SERIAL_LOG"
echo "[INFO] serial transcript: $SERIAL_LOG"

set +e
qemu-system-x86_64 \
    "${QEMU_ACCEL_ARGS[@]}" \
    "${QEMU_CPU_ARGS[@]}" \
    "${QEMU_BOOT_ARGS[@]}" \
    -m 1024M \
    -smp 2 \
    -nographic \
    -display none \
    -monitor none \
    -serial stdio \
    -no-reboot \
    -netdev "user,id=koma0" \
    -device "e1000,netdev=koma0" \
    -netdev "user,id=koma1" \
    -device "virtio-net-pci,netdev=koma1" \
    2>&1 | tee "$SERIAL_LOG"
QEMU_STATUS=${PIPESTATUS[0]}
set -e

if [[ "$QEMU_STATUS" -ne 0 && "$QEMU_STATUS" -ne 130 ]]; then
    echo "[FAIL] QEMU exited with status $QEMU_STATUS"
    exit "$QEMU_STATUS"
fi

echo "[INFO] QEMU session ended"
