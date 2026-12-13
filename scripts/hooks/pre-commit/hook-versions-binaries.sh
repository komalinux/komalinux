#!/bin/sh
# Bump the SemVer patch of each workspace crate when its code changes without a
# corresponding version bump in Cargo.toml.
set -eu

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "[FAIL] hook-versions-binaries: nao foi possivel localizar a raiz do repositorio" >&2
    exit 1
}
cd "$ROOT"

is_semver() {
    case "$1" in
        *[!0-9.]*|.*|*.|*..*) return 1 ;;
    esac

    dots=$(printf '%s' "$1" | tr -cd '.' | wc -c)
    [ "$dots" -eq 2 ]
}

check_crate_version() {
    crate_name="$1"
    crate_dir="$2"
    cargo_file="$crate_dir/Cargo.toml"

    [ -f "$cargo_file" ] || return 0

    # Code changes inside the crate, excluding Cargo.toml itself.
    staged_files=$(git diff --cached --name-only -- "$crate_dir" \
        | grep -v -x -F -- "$cargo_file" || true)
    [ -n "$staged_files" ] || return 0

    # Respect a version bump that is already staged.
    if git diff --cached -U0 -- "$cargo_file" \
        | grep -Eq '^\+[[:space:]]*version[[:space:]]*='; then
        return 0
    fi

    current_ver=$(awk -F'"' '/^[[:space:]]*version[[:space:]]*=/{print $2; exit}' "$cargo_file")
    if [ -z "$current_ver" ] || ! is_semver "$current_ver"; then
        echo "[FAIL] [$crate_name] versao invalida em $cargo_file: '$current_ver'" >&2
        exit 1
    fi

    major=${current_ver%%.*}
    rest=${current_ver#*.}
    minor=${rest%%.*}
    patch=${rest#*.}
    next_patch="${major}.${minor}.$((patch + 1))"

    if (exec 2>/dev/null 3</dev/tty); then
        exec 3</dev/tty
        printf '[%s] Alteracoes detectadas (atual: %s). Subir para %s? [Enter/sim = %s | digite nova versao (ex: 0.2.0) | n = cancelar]: ' \
            "$crate_name" "$current_ver" "$next_patch" "$next_patch" > /dev/tty
        IFS= read -r reply <&3 || reply=""
        exec 3<&-

        case "$reply" in
            ""|s|S|sim|SIM|y|Y|yes|YES)
                target_ver="$next_patch"
                ;;
            n|N|nao|NAO|não|NÃO|no|NO)
                echo "[$crate_name] Commit cancelado pelo usuario." >&2
                exit 1
                ;;
            *)
                if ! is_semver "$reply"; then
                    echo "[FAIL] [$crate_name] versao invalida: '$reply'. Use o formato X.Y.Z." >&2
                    exit 1
                fi
                target_ver="$reply"
                ;;
        esac
        printf '\n' > /dev/tty
    else
        target_ver="$next_patch"
        echo "[$crate_name] Alteracoes detectadas; incrementando $current_ver -> $target_ver (modo nao-interativo)."
    fi

    [ "$target_ver" != "$current_ver" ] || return 0

    tmp_file=$(mktemp)
    awk -v ver="$target_ver" '
        BEGIN { done = 0 }
        !done && /^[[:space:]]*version[[:space:]]*=/ {
            print "version = \"" ver "\""
            done = 1
            next
        }
        { print }
    ' "$cargo_file" > "$tmp_file"
    mv "$tmp_file" "$cargo_file"

    git add -- "$cargo_file"
    echo "[$crate_name] Cargo.toml atualizado para $target_ver e adicionado ao staging."
}

check_crate_version "koma" "koma"
check_crate_version "komad" "komad"
check_crate_version "komasys" "komasys"
check_crate_version "koma-selftest" "koma-selftest"
check_crate_version "koma-common" "koma-common"
