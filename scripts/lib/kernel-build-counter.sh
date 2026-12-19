#!/usr/bin/env bash
# Per-kernel-version Build ID counter.
#
# State layout:
#   <cache>/build-counters/<KERNEL_VERSION> -> next counter (1-based)
#
# Existing build outputs under <output>/<version>-koma.<N> are also used as a
# collision floor. The old global <cache>/build-counter is neither read nor
# written.

_koma_kernel_counter_fail() {
    echo "[FAIL] $*" >&2
    return 1
}

koma_kernel_counter_validate_version() {
    local version="${1:-}"

    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        _koma_kernel_counter_fail "invalid KERNEL_VERSION '$version' (expected MAJOR.MINOR.PATCH)"
        return 1
    fi
}

koma_kernel_counter_validate_counter() {
    local counter="${1:-}"

    if [[ ! "$counter" =~ ^[1-9][0-9]*$ ]]; then
        _koma_kernel_counter_fail "invalid build counter '$counter' (expected positive integer)"
        return 1
    fi
}

_koma_kernel_counter_read_file() {
    local file="$1"
    local value

    [[ -f "$file" ]] || return 1
    value="$(<"$file")"
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s\n' "$value"
}

_koma_kernel_counter_max_output() {
    local output_root="$1"
    local version="$2"
    local prefix="$version-koma."
    local entry name suffix
    local max=0

    if [[ ! -d "$output_root" ]]; then
        printf '0\n'
        return 0
    fi

    for entry in "$output_root/$prefix"*; do
        [[ -e "$entry" ]] || continue
        name="${entry##*/}"
        suffix="${name#"$prefix"}"
        [[ "$suffix" =~ ^[1-9][0-9]*$ ]] || continue
        if (( suffix > max )); then
            max="$suffix"
        fi
    done

    printf '%s\n' "$max"
}

# Print the next counter for a kernel version.
# Args: <cache-dir> <output-root> <kernel-version>
koma_kernel_counter_next() {
    local cache_dir="$1"
    local output_root="$2"
    local version="$3"
    local state_file state max_output floor next

    koma_kernel_counter_validate_version "$version" || return 1

    state_file="$cache_dir/build-counters/$version"
    if state="$(_koma_kernel_counter_read_file "$state_file")"; then
        :
    else
        state=""
    fi

    max_output="$(_koma_kernel_counter_max_output "$output_root" "$version")"
    floor=0
    if (( max_output >= 1 )); then
        floor=$((max_output + 1))
    fi

    if [[ -n "$state" ]]; then
        next="$state"
        if (( floor > next )); then
            next="$floor"
        fi
    elif (( floor >= 1 )); then
        next="$floor"
    else
        next=1
    fi

    printf '%s\n' "$next"
}

# Commit a successful build, never regressing the version's stored counter.
# Args: <cache-dir> <kernel-version> <used-counter>
koma_kernel_counter_commit() {
    local cache_dir="$1"
    local version="$2"
    local used_counter="$3"
    local state_file previous next tmp_file

    koma_kernel_counter_validate_version "$version" || return 1
    koma_kernel_counter_validate_counter "$used_counter" || return 1

    state_file="$cache_dir/build-counters/$version"
    if previous="$(_koma_kernel_counter_read_file "$state_file")"; then
        :
    else
        previous=0
    fi

    next=$((used_counter + 1))
    if (( previous > next )); then
        next="$previous"
    fi

    mkdir -p "$cache_dir/build-counters"
    tmp_file="$state_file.tmp.$$"
    printf '%s\n' "$next" > "$tmp_file"
    mv -f "$tmp_file" "$state_file"
}
