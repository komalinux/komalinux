#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE="${KOMA_CONTAINER_ENGINE:-}"
IMAGE="${KOMA_DEV_IMAGE:-koma-dev}"

if [[ -z "$ENGINE" ]]; then
    if command -v docker >/dev/null 2>&1; then
        ENGINE=docker
    elif command -v podman >/dev/null 2>&1; then
        ENGINE=podman
    else
        echo "[FAIL] docker or podman is required" >&2
        exit 1
    fi
fi

command -v "$ENGINE" >/dev/null 2>&1 \
    || { echo "[FAIL] container engine not found: $ENGINE" >&2; exit 1; }

DOCKER_STATE="$ROOT/build/docker"
CARGO_HOME_IN_CONTAINER="/workspace/build/docker/cargo"
HOME_IN_CONTAINER="/workspace/build/docker/home"
mkdir -p "$DOCKER_STATE/cargo" "$DOCKER_STATE/home"

usage() {
    cat <<'EOF'
usage: scripts/docker-dev.sh <command> [build-id|args...]

  image       build the development image
  shell       open an interactive shell in the container
  static      run ./tests/run.sh static
  build       run ./scripts/build-kernel.sh
  prepare     rebuild the initramfs for a build
  repo        build the signed local APT repository
  rootfs      build the Phase 2C apt rootfs
  disk        build the manual GPT disk image for a build
  artifacts   validate the build artifacts
  deb         build the Rust binary and koma-base .deb packages
  kernel-deb  build the versioned kernel .deb and metapackage
  packages    validate the generated .deb packages
  publish-repo build the curated signed release repository for Pages
  upload-release create/update a draft GitHub Release and attach kernel .debs
  e2e         run the QEMU E2E suites (uses /dev/kvm when available)
  e2e-remote  run the opt-in remote HTTPS/Pages E2E suite
  all         static + artifacts + prepare + e2e
  run ...     run an arbitrary command in the container

env:
  KOMA_CONTAINER_ENGINE  docker or podman (default: auto)
  KOMA_DEV_IMAGE         image tag (default: koma-dev)

QEMU manual runs are intentionally kept on the host:
  KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh <build-id>
EOF
}

build_image() {
    echo "[INFO] building $IMAGE with $ENGINE"
    "$ENGINE" build -t "$IMAGE" -f "$ROOT/Dockerfile" "$ROOT"
}

ensure_image() {
    if ! "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1; then
        build_image
    fi
}

container_run() {
    local -a args=(run)
    if [[ "${KOMA_CONTAINER_TTY:-0}" == "1" ]]; then
        args+=(-it)
    fi
    args+=(
        --rm
        -v "$ROOT:/workspace"
        -w /workspace
        --user "$(id -u):$(id -g)"
        -e "HOME=$HOME_IN_CONTAINER"
        -e "CARGO_HOME=$CARGO_HOME_IN_CONTAINER"
        -e "RUSTUP_HOME=/usr/local/rustup"
    )
    if [[ "$ENGINE" == "podman" ]]; then
        args+=("--userns=keep-id")
    fi
    for var in \
        KOMA_TEST_IMAGE KOMA_ROOTFS_CACHE \
        KOMA_DISK_IMAGE KOMA_DISK_MANIFEST KOMA_DISK_SIZE KOMA_ESP_SIZE \
        KOMA_DISK_COMPRESS \
        KOMA_GRUB_STUB_OUT KOMA_GRUB_MENU_OUT KOMA_GRUB_TIMEOUT \
        KOMA_GRUB_EXTRA_CMDLINE KOMA_GRUB_DEFAULT_BUILD \
        KOMA_DEB_OUT KOMA_REPO_OUT KOMA_QEMU_TIMEOUT_SECONDS KOMA_PREBUILT \
        KOMA_REPO_PROFILE KOMA_REPO_URL KOMA_PUBLISH_OUT \
        KOMA_E2E_REMOTE KOMA_REPO_POLL_ATTEMPTS KOMA_REPO_POLL_INTERVAL_SECONDS \
        KOMA_REMOTE_DISK_IMAGE KOMA_REMOTE_SECONDARY_BUILD_ID \
        KOMA_GPG_FINGERPRINT KOMA_GPG_PRIVATE_KEY_FILE KOMA_GPG_PRIVATE_KEY \
        KOMA_GPG_PASSPHRASE KOMA_APT_GNUPGHOME KOMA_APT_RELEASE_PUBLIC_KEY \
        KOMA_APT_PUBLIC_KEY KOMA_APT_KEY_CACHE KOMA_APT_KEY_FINGERPRINT_FILE \
        GH_TOKEN GH_HOST; do
        if [[ -n "${!var:-}" ]]; then
            args+=(-e "$var=${!var}")
        fi
    done
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        args+=(--device /dev/kvm --group-add "$(stat -c '%g' /dev/kvm)")
    else
        echo "[INFO] /dev/kvm unavailable; E2E will use TCG" >&2
    fi
    "$ENGINE" "${args[@]}" "$IMAGE" "$@"
}

# Phase 2C needs a real chroot. Docker's default seccomp profile blocks
# unprivileged user namespaces, so the container path runs the rootfs/disk
# steps as container root with mmdebstrap --mode=root. This does not require
# host root or a privileged container. Host builds (HOST=1) use mmdebstrap
# --mode=unshare instead.
container_run_root() {
    local -a args=(run --rm)
    args+=(
        -v "$ROOT:/workspace"
        -w /workspace
        --user 0:0
        -e "HOME=/root"
        -e "CARGO_HOME=/root/.cargo"
        -e "RUSTUP_HOME=/usr/local/rustup"
    )
    if [[ "$ENGINE" == "podman" ]]; then
        args+=("--userns=keep-id")
    fi
    for var in \
        KOMA_TEST_IMAGE KOMA_ROOTFS_CACHE \
        KOMA_DISK_IMAGE KOMA_DISK_MANIFEST KOMA_DISK_SIZE KOMA_ESP_SIZE \
        KOMA_DISK_COMPRESS \
        KOMA_GRUB_STUB_OUT KOMA_GRUB_MENU_OUT KOMA_GRUB_TIMEOUT \
        KOMA_GRUB_EXTRA_CMDLINE KOMA_GRUB_DEFAULT_BUILD \
        KOMA_DEB_OUT KOMA_REPO_OUT KOMA_QEMU_TIMEOUT_SECONDS KOMA_PREBUILT \
        KOMA_REPO_PROFILE KOMA_REPO_URL KOMA_PUBLISH_OUT \
        KOMA_E2E_REMOTE KOMA_REPO_POLL_ATTEMPTS KOMA_REPO_POLL_INTERVAL_SECONDS \
        KOMA_REMOTE_DISK_IMAGE KOMA_REMOTE_SECONDARY_BUILD_ID \
        KOMA_GPG_FINGERPRINT KOMA_GPG_PRIVATE_KEY_FILE KOMA_GPG_PRIVATE_KEY \
        KOMA_GPG_PASSPHRASE KOMA_APT_GNUPGHOME KOMA_APT_RELEASE_PUBLIC_KEY \
        KOMA_APT_PUBLIC_KEY KOMA_APT_KEY_CACHE KOMA_APT_KEY_FINGERPRINT_FILE \
        GH_TOKEN GH_HOST; do
        if [[ -n "${!var:-}" ]]; then
            args+=(-e "$var=${!var}")
        fi
    done
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        args+=(--device /dev/kvm)
    else
        echo "[INFO] /dev/kvm unavailable; E2E will use TCG" >&2
    fi
    "$ENGINE" "${args[@]}" "$IMAGE" "$@"
}

# The rootfs/disk/E2E steps run as container root. Restore ownership of the
# user-visible build artifacts so later host-user package and initramfs builds
# can replace them. The rootfs cache intentionally stays root-owned.
chown_build_output() {
    [[ -d "$ROOT/build/output" ]] || return 0
    "$ENGINE" run --rm -v "$ROOT:/workspace" --user 0:0 "$IMAGE" \
        chown -R "$(id -u):$(id -g)" /workspace/build/output \
        >/dev/null 2>&1 || true
}

MODE="${1:-help}"
shift || true

case "$MODE" in
    help|--help|-h)
        usage
        ;;
    image|build-image)
        build_image
        ;;
    shell)
        ensure_image
        KOMA_CONTAINER_TTY=1 container_run /bin/bash
        ;;
    static)
        ensure_image
        container_run ./tests/run.sh static
        ;;
    build|build-kernel|kernel)
        ensure_image
        container_run ./scripts/build-kernel.sh "$@"
        ;;
    prepare)
        ensure_image
        container_run ./tests/run.sh prepare "$@"
        ;;
    repo)
        ensure_image
        container_run ./scripts/build-apt-repo.sh "$@"
        ;;
    rootfs)
        ensure_image
        container_run_root ./scripts/build-rootfs.sh "$@"
        chown_build_output
        ;;
    disk)
        ensure_image
        container_run_root ./scripts/build-disk-image.sh "$@"
        chown_build_output
        ;;
    artifacts)
        ensure_image
        container_run ./tests/run.sh artifacts "$@"
        ;;
    deb)
        ensure_image
        container_run ./scripts/build-debs.sh "$@"
        ;;
    kernel-deb)
        ensure_image
        container_run ./scripts/build-kernel-deb.sh "$@"
        ;;
    packages)
        ensure_image
        container_run ./tests/run.sh packages
        ;;
    publish-repo)
        ensure_image
        container_run ./scripts/build-publish-repo.sh "$@"
        ;;
    upload-release)
        ensure_image
        container_run ./scripts/upload-kernel-release.sh "$@"
        ;;
    e2e)
        ensure_image
        container_run_root ./tests/run.sh e2e "$@"
        chown_build_output
        ;;
    e2e-remote)
        ensure_image
        container_run_root ./tests/run.sh e2e-remote "$@"
        chown_build_output
        ;;
    all)
        ensure_image
        container_run_root ./tests/run.sh all "$@"
        chown_build_output
        ;;
    run)
        ensure_image
        container_run "$@"
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
