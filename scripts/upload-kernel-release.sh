#!/usr/bin/env bash
set -Eeuo pipefail

# Create or update a draft GitHub Release and attach the locally built kernel
# packages (and optionally the raw or .img.zst disk image). The CI release workflow downloads
# these assets when the release is published or dispatched.
#
# Release tag convention (Phase 2D): the tag is the distribution release name
# from scripts/lib/release-name.sh with the "koma-" prefix replaced by "v",
# e.g. v0.2-alpha-20261218 (same-day collision: v0.2-alpha-20261218-v2). It is
# NOT the kernel Build ID.
#
# Usage:
#   scripts/upload-kernel-release.sh [--tag TAG] [--build-id ID]
#                                    [--image PATH] [--notes TEXT] [--publish]
#
# Without --tag, the tag is derived from scripts/lib/release-name.sh. If the
# derived tag is already taken by a published release/tag, the next -vN suffix
# is used. An explicit tag that collides with a published release/tag fails.
#
# Environment:
#   KOMA_DEB_OUT   .deb directory (default build/output/debs)
#   GH_TOKEN/GH_HOST are handled by gh; the script never reads or prints keys.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEB_DIR="${KOMA_DEB_OUT:-$ROOT/build/output/debs}"
BUILD_ID_RE='^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$'
TAG=""
BUILD_ID=""
IMAGE=""
NOTES=""
PUBLISH=0
EXISTING_RELEASE_STATE="none"

# shellcheck source=../config/release.env
source "$ROOT/config/release.env"
# shellcheck source=lib/release-tag.sh
source "$ROOT/scripts/lib/release-tag.sh"

usage() {
    cat <<'EOF'
usage: scripts/upload-kernel-release.sh [--tag TAG] [options]

  --tag TAG          release tag (default: derived from release-name.sh with
                     the "koma-" prefix replaced by "v", e.g.
                     v0.2-alpha-20261218; collisions get -v2, -v3, ...)
  --build-id ID      kernel build ID to upload (default: newest .deb present)
  --image PATH       optionally attach a disk image (.img or .img.zst) as well
  --notes TEXT       release notes used when creating a new draft release
  --publish          publish (un-draft) the release after uploading assets
  --help             show this help

  env:
    KOMA_DEB_OUT     .deb directory (default build/output/debs)

The release is created as a draft pointing to the current commit (unless an
existing draft is updated). Re-running against a draft is idempotent (assets
are uploaded with --clobber). An already-published release/tag with the same
name is never moved or reused. Requires an authenticated `gh` CLI.
EOF
}

fail() {
    echo "[FAIL] upload-kernel-release: $*" >&2
    exit 1
}

while (($#)); do
    case "$1" in
        --tag)
            (($# >= 2)) || fail "--tag requires a value"
            TAG="$2"
            shift 2
            ;;
        --build-id)
            (($# >= 2)) || fail "--build-id requires a value"
            BUILD_ID="$2"
            shift 2
            ;;
        --image)
            (($# >= 2)) || fail "--image requires a path"
            IMAGE="$2"
            shift 2
            ;;
        --notes)
            (($# >= 2)) || fail "--notes requires a value"
            NOTES="$2"
            shift 2
            ;;
        --publish)
            PUBLISH=1
            shift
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

for command in gh git dpkg-deb sort tail awk grep; do
    command -v "$command" >/dev/null 2>&1 \
        || fail "required command is missing: $command"
done
gh auth status >/dev/null 2>&1 \
    || fail "gh is not authenticated; run gh auth login"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || fail "must be run inside a Git worktree"

tag_exists_local() {
    git rev-parse -q --verify "refs/tags/$1" >/dev/null 2>&1
}

release_state() {
    local tag="$1"
    gh release view "$tag" --json isDraft --jq '.isDraft' 2>/dev/null
}

if [[ -z "$TAG" ]]; then
    release_name="$("$ROOT/scripts/lib/release-name.sh")" \
        || fail "could not derive the release name from config/release.env"
    base_tag="$(koma_release_tag_from_name "$release_name")"
    attempt=1
    while ((attempt <= 100)); do
        if ((attempt == 1)); then
            candidate="$base_tag"
        else
            candidate="${base_tag}-v${attempt}"
        fi
        koma_release_tag_validate "$candidate" \
            || fail "derived tag '$candidate' does not follow the release convention for $KOMA_VERSION-$KOMA_STAGE"
        state_rc=0
        state="$(release_state "$candidate")" || state_rc=$?
        if ((state_rc == 0)); then
            if [[ "$state" == "true" ]]; then
                TAG="$candidate"
                EXISTING_RELEASE_STATE="true"
                break
            fi
            attempt=$((attempt + 1))
            continue
        fi
        if tag_exists_local "$candidate"; then
            attempt=$((attempt + 1))
            continue
        fi
        TAG="$candidate"
        EXISTING_RELEASE_STATE="none"
        break
    done
    [[ -n "$TAG" ]] || fail "could not find a free release tag from $base_tag"
else
    koma_release_tag_validate "$TAG" || fail \
        "tag '$TAG' does not follow the Koma release convention (expected v${KOMA_VERSION}-${KOMA_STAGE}-YYYYMMDD[-vN], or v${KOMA_VERSION} for release stage)"
    state_rc=0
    state="$(release_state "$TAG")" || state_rc=$?
    if ((state_rc == 0)); then
        if [[ "$state" == "true" ]]; then
            EXISTING_RELEASE_STATE="true"
        else
            EXISTING_RELEASE_STATE="published"
        fi
    elif tag_exists_local "$TAG"; then
        tag_commit="$(git rev-parse "refs/tags/$TAG^{commit}" 2>/dev/null || true)"
        head_commit="$(git rev-parse HEAD)"
        if [[ -n "$tag_commit" && "$tag_commit" == "$head_commit" ]]; then
            EXISTING_RELEASE_STATE="local-tag"
        else
            fail "git tag $TAG already exists at ${tag_commit:-unknown}, not at current HEAD $head_commit; refusing to move or reuse it (choose a new tag such as ${TAG}-v2)"
        fi
    else
        EXISTING_RELEASE_STATE="none"
    fi
    if [[ "$EXISTING_RELEASE_STATE" == "published" ]]; then
        fail "release $TAG is already published; refusing to move or reuse its tag (choose a new tag such as ${TAG}-v2)"
    fi
fi

[[ -d "$DEB_DIR" ]] || fail "package directory does not exist: $DEB_DIR (run make kernel-deb)"

shopt -s nullglob
if [[ -z "$BUILD_ID" ]]; then
    latest=""
    for deb in "$DEB_DIR"/koma-kernel-*.deb; do
        base="${deb##*/}"
        [[ "$base" =~ ^koma-kernel-([0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+)_[^_]+_[^_]+\.deb$ ]] \
            || continue
        candidate="${BASH_REMATCH[1]}"
        if [[ -z "$latest" ]] ||
            [[ "$(printf '%s\n%s\n' "$latest" "$candidate" | sort -V | tail -n 1)" == "$candidate" ]]; then
            latest="$candidate"
        fi
    done
    [[ -n "$latest" ]] || fail "no koma-kernel-<build-id> .deb found in $DEB_DIR"
    BUILD_ID="$latest"
fi
[[ "$BUILD_ID" =~ $BUILD_ID_RE ]] || fail "invalid build ID: $BUILD_ID"

kernel_candidates=("$DEB_DIR/koma-kernel-${BUILD_ID}_"*.deb)
((${#kernel_candidates[@]} > 0)) \
    || fail "kernel package for $BUILD_ID is missing from $DEB_DIR (run make kernel-deb BUILD_ID=$BUILD_ID)"
KERNEL_DEB="${kernel_candidates[0]}"
KERNEL_VERSION="$(dpkg-deb --field "$KERNEL_DEB" Version)"
[[ "$(dpkg-deb --field "$KERNEL_DEB" Package)" == "koma-kernel-$BUILD_ID" ]] \
    || fail "unexpected Package in $(basename "$KERNEL_DEB")"

EXPECTED_DEPENDS="koma-kernel-${BUILD_ID} (= ${KERNEL_VERSION})"
META_DEB=""
for deb in "$DEB_DIR"/koma-kernel_*.deb; do
    [[ "$(dpkg-deb --field "$deb" Package)" == "koma-kernel" ]] || continue
    if [[ "$(dpkg-deb --field "$deb" Depends)" == "$EXPECTED_DEPENDS" ]]; then
        META_DEB="$deb"
        break
    fi
done
[[ -n "$META_DEB" ]] || fail \
    "koma-kernel metapackage depending on '$EXPECTED_DEPENDS' is missing from $DEB_DIR (run make kernel-deb BUILD_ID=$BUILD_ID)"

ASSETS=("$KERNEL_DEB" "$META_DEB")
if [[ -n "$IMAGE" ]]; then
    [[ -s "$IMAGE" ]] || fail "disk image does not exist or is empty: $IMAGE"
    IMAGE="$(cd "$(dirname "$IMAGE")" && pwd)/$(basename "$IMAGE")"
    ASSETS+=("$IMAGE")
fi

if [[ -z "$NOTES" ]]; then
    NOTES="Koma OS release ${TAG} with kernel build ${BUILD_ID}."
fi

if [[ "$EXISTING_RELEASE_STATE" == "true" ]]; then
    echo "[INFO] upload-kernel-release: updating existing draft release $TAG"
elif [[ "$EXISTING_RELEASE_STATE" == "local-tag" ]]; then
    echo "[INFO] upload-kernel-release: creating draft release $TAG for existing tag at $(git rev-parse HEAD)"
    gh release create "$TAG" --draft --title "$TAG" --notes "$NOTES"
else
    echo "[INFO] upload-kernel-release: creating draft release $TAG at $(git rev-parse HEAD)"
    gh release create "$TAG" --draft --title "$TAG" --notes "$NOTES" \
        --target "$(git rev-parse HEAD)"
fi

echo "[INFO] upload-kernel-release: uploading ${#ASSETS[@]} asset(s) to $TAG"
gh release upload "$TAG" "${ASSETS[@]}" --clobber

if [[ "$PUBLISH" -eq 1 ]]; then
    echo "[INFO] upload-kernel-release: publishing release $TAG"
    gh release edit "$TAG" --draft=false
fi

for asset in "${ASSETS[@]}"; do
    echo "[INFO] upload-kernel-release: attached $(basename "$asset")"
done
echo "[PASS] upload-kernel-release $TAG ($BUILD_ID)"
