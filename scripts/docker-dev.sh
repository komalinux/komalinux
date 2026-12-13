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
  disk        build the manual GPT disk image for a build
  artifacts   validate the build artifacts
  deb         build the Rust binary .deb packages
  e2e         run the QEMU E2E suites (uses /dev/kvm when available)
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
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        args+=(--device /dev/kvm --group-add "$(stat -c '%g' /dev/kvm)")
    else
        echo "[INFO] /dev/kvm unavailable; E2E will use TCG" >&2
    fi
    "$ENGINE" "${args[@]}" "$IMAGE" "$@"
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
    disk)
        ensure_image
        container_run ./scripts/build-disk-image.sh "$@"
        ;;
    artifacts)
        ensure_image
        container_run ./tests/run.sh artifacts "$@"
        ;;
    deb)
        ensure_image
        container_run ./scripts/build-debs.sh "$@"
        ;;
    e2e)
        ensure_image
        container_run ./tests/run.sh e2e "$@"
        ;;
    all)
        ensure_image
        container_run ./tests/run.sh all "$@"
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
