#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Koma OS Phase 3c device-management userland from pinned upstream
# sources: kmod (modprobe/depmod/... with zstd + xz module support) and the
# systemd udev subset (systemd-udevd, udevadm and the default upstream rules).
#
# The result is a relocatable artifact tree:
#
#   <artifacts>/linux/resources/bin/         kmod tools + udevadm
#   <artifacts>/linux/resources/lib/         runtime libraries + loader
#   <artifacts>/linux/resources/lib/udev/    upstream udev helpers
#   <artifacts>/linux/resources/lib/firmware firmware payload (optional)
#   <artifacts>/linux/config/udev/           udev.conf + rules.d (read-only)
#   <artifacts>/udev-kmod-manifest.json      pinned versions and output hashes
#
# Cache key: build/cache/userland/kmod-<ver>-systemd-<ver>/.  A cached tree is
# only reused when the pinned versions and the build configuration hash match.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

KMOD_VERSION="34.4"
KMOD_SHA256="4c7942dda4793d08f975270322db582c9701438afd4d76ed9e6e7cf4094cb967"
KMOD_URL="https://mirrors.edge.kernel.org/pub/linux/utils/kernel/kmod/kmod-${KMOD_VERSION}.tar.xz"

SYSTEMD_VERSION="256.7"
SYSTEMD_SHA256="896d76ff65c88f5fd9e42f90d152b0579049158a163431dd77cdc57748b1d7b0"
SYSTEMD_URL="https://github.com/systemd/systemd/archive/refs/tags/v${SYSTEMD_VERSION}.tar.gz"

MESON_VERSION="1.6.1"
MESON_SHA256="1eca49eb6c26d58bbee67fd3337d8ef557c0804e30a6d16bfdf269db997464de"
MESON_URL="https://files.pythonhosted.org/packages/source/m/meson/meson-${MESON_VERSION}.tar.gz"

GPERF_VERSION="3.1"
GPERF_SHA256="588546b945bba4b70b6a3a616e80b4ab466e3f33024a352fc2198112cdbb3ae2"
GPERF_URL="https://ftp.gnu.org/gnu/gperf/gperf-${GPERF_VERSION}.tar.gz"

LIBCAP_VERSION="2.70"
LIBCAP_SHA256="23a6ef8aadaf1e3e875f633bb2d116cfef8952dba7bc7c569b13458e1952b30f"
LIBCAP_URL="https://mirrors.edge.kernel.org/pub/linux/libs/security/linux-privs/libcap2/libcap-${LIBCAP_VERSION}.tar.xz"

CACHE_ROOT="${KOMA_USERLAND_CACHE:-$ROOT/build/cache/userland}"
CACHE_KEY="kmod-${KMOD_VERSION}-systemd-${SYSTEMD_VERSION}"
CACHE_DIR="$CACHE_ROOT/$CACHE_KEY"
DOWNLOAD_DIR="$CACHE_ROOT/downloads"
TOOLS_DIR="$CACHE_DIR/tools"
ARTIFACT_DIR="$CACHE_DIR/artifacts"
MANIFEST="$ARTIFACT_DIR/udev-kmod-manifest.json"
JOBS="${JOBS:-$(nproc)}"

# Any change to the configure/build recipe must bump this signature so an old
# cache entry is not silently reused.
BUILD_CONFIG_SIGNATURE="koma-3c-udev-kmod-r2"
BUILD_CONFIG_SHA256="$(
    printf '%s\n' \
        "$BUILD_CONFIG_SIGNATURE" \
        "kmod=$KMOD_VERSION" \
        "systemd=$SYSTEMD_VERSION" \
        "systemd:link-udev-shared=false,libkmod=dlopen,libmount,blkid,libcap,pcre2" \
        "kmod:zstd,xz,zlib,openssl" | sha256sum | awk '{print $1}'
)"

FORCE=0
PRINT_ARTIFACTS=0

usage() {
    echo "usage: $0 [--force] [--print-artifacts]"
    echo
    echo "  Builds kmod $KMOD_VERSION and the systemd $SYSTEMD_VERSION udev subset"
    echo "  from pinned sources into a versioned local cache."
    echo
    echo "  env: KOMA_USERLAND_CACHE (default build/cache/userland)"
    echo "       KOMA_FIRMWARE_DIR     optional linux-firmware tree to package"
    echo "       JOBS                  parallel build jobs (default nproc)"
}

for argument in "$@"; do
    case "$argument" in
        --force)
            FORCE=1
            ;;
        --print-artifacts)
            PRINT_ARTIFACTS=1
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "[FAIL] unknown argument: $argument" >&2
            usage >&2
            exit 2
            ;;
    esac
done

log() {
    if [[ "$PRINT_ARTIFACTS" -eq 1 ]]; then
        echo "[INFO] $*" >&2
    else
        echo "[INFO] $*"
    fi
}

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

for command in curl tar sha256sum make cc c++ python3 ninja; do
    if ! command -v "$command" >/dev/null 2>&1; then
        fail "required command is missing: $command"
    fi
done

mkdir -p "$CACHE_ROOT" "$DOWNLOAD_DIR" "$CACHE_DIR" "$TOOLS_DIR"

fetch_verified() {
    local url="$1"
    local expected="$2"
    local destination="$3"

    if [[ -s "$destination" ]] && printf '%s  %s\n' "$expected" "$destination" | sha256sum -c --status; then
        return 0
    fi
    rm -f "$destination"
    log "downloading $(basename "$destination")"
    curl -fsSL --retry 3 --continue-at - --max-time 600 "$url" -o "$destination" ||
        fail "cannot download $url"
    printf '%s  %s\n' "$expected" "$destination" | sha256sum -c --status ||
        fail "SHA256 mismatch for $destination"
}

cache_is_valid() {
    [[ "$FORCE" -eq 0 ]] || return 1
    [[ -s "$MANIFEST" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/udevadm" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/systemd-udevd" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/modprobe" ]] || return 1
    [[ -s "$ARTIFACT_DIR/linux/config/udev/rules.d/80-drivers.rules" ]] || return 1
    python3 - "$MANIFEST" "$BUILD_CONFIG_SHA256" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
raise SystemExit(0 if manifest.get("build_config_sha256") == sys.argv[2] else 1)
PY
}

meson_command() {
    if [[ -n "${KOMA_MESON:-}" ]]; then
        printf '%s\n' "$KOMA_MESON"
        return 0
    fi
    local meson_dir="$TOOLS_DIR/meson-$MESON_VERSION"
    local meson="$meson_dir/meson.py"
    if [[ ! -f "$meson" ]]; then
        local archive="$DOWNLOAD_DIR/meson-$MESON_VERSION.tar.gz"
        fetch_verified "$MESON_URL" "$MESON_SHA256" "$archive"
        rm -rf "$meson_dir"
        tar -xzf "$archive" -C "$TOOLS_DIR"
        [[ -f "$meson" ]] || fail "meson source tree is missing meson.py"
    fi
    printf '%s\n' "$meson"
}

gperf_directory() {
    if [[ -n "${KOMA_GPERF:-}" ]]; then
        dirname "$KOMA_GPERF"
        return 0
    fi
    if command -v gperf >/dev/null 2>&1; then
        dirname "$(command -v gperf)"
        return 0
    fi

    local directory="$TOOLS_DIR/gperf-$GPERF_VERSION"
    if [[ ! -x "$directory/bin/gperf" ]]; then
        local archive="$DOWNLOAD_DIR/gperf-$GPERF_VERSION.tar.gz"
        local source="$TOOLS_DIR/gperf-src-$GPERF_VERSION"
        fetch_verified "$GPERF_URL" "$GPERF_SHA256" "$archive"
        rm -rf "$source"
        tar -xzf "$archive" -C "$TOOLS_DIR"
        mv "$TOOLS_DIR/gperf-$GPERF_VERSION" "$source"
        (
            cd "$source"
            ./configure --prefix="$directory" >/dev/null
            make -j"$JOBS" >/dev/null
            make install >/dev/null
        )
    fi
    printf '%s\n' "$directory/bin"
}

libcap_environment() {
    if pkg-config --exists libcap &&
       printf '#include <sys/capability.h>\n' | cc -E - >/dev/null 2>&1; then
        return 0
    fi

    local directory="$TOOLS_DIR/libcap-$LIBCAP_VERSION"
    if [[ ! -f "$directory/usr/include/sys/capability.h" ]]; then
        local archive="$DOWNLOAD_DIR/libcap-$LIBCAP_VERSION.tar.xz"
        local source="$TOOLS_DIR/libcap-src-$LIBCAP_VERSION"
        fetch_verified "$LIBCAP_URL" "$LIBCAP_SHA256" "$archive"
        rm -rf "$source"
        tar -xf "$archive" -C "$TOOLS_DIR"
        mv "$TOOLS_DIR/libcap-$LIBCAP_VERSION" "$source"
        make -C "$source" -j"$JOBS" >/dev/null
        make -C "$source" DESTDIR="$directory" install >/dev/null
    fi

    local pkgconfig="$directory/lib64/pkgconfig"
    cat > "$pkgconfig/libcap.pc" <<EOF
prefix=$directory
exec_prefix=\${prefix}
libdir=\${prefix}/lib64
includedir=\${prefix}/usr/include

Name: libcap
Description: libcap
Version: $LIBCAP_VERSION
Libs: -L\${libdir} -lcap
Cflags: -I\${includedir}
EOF
    printf '%s\n%s\n%s\n' \
        "-I$directory/usr/include" \
        "-L$directory/lib64" \
        "$pkgconfig"
}

run_meson() {
    local meson
    meson="$(meson_command)"
    if [[ "$meson" == *.py ]]; then
        PYTHONPATH="$(dirname "$meson")${PYTHONPATH:+:$PYTHONPATH}" python3 "$meson" "$@"
    else
        "$meson" "$@"
    fi
}

build_kmod() {
    local source="$CACHE_DIR/kmod-src"
    local build="$CACHE_DIR/kmod-build"
    local install="$CACHE_DIR/kmod-install"
    local archive="$DOWNLOAD_DIR/kmod-$KMOD_VERSION.tar.xz"

    fetch_verified "$KMOD_URL" "$KMOD_SHA256" "$archive"
    rm -rf "$source" "$build" "$install"
    mkdir -p "$source"
    tar -xf "$archive" -C "$source" --strip-components=1

    log "configuring kmod $KMOD_VERSION"
    run_meson setup "$build" "$source" \
        --prefix="$install" \
        --libdir=lib \
        --sysconfdir=/etc \
        --buildtype=release \
        -Dmanpages=false \
        -Dbuild-tests=false \
        -Dtools=true \
        -Dzstd=enabled \
        -Dxz=enabled \
        -Dzlib=enabled \
        -Dopenssl=enabled >/dev/null

    log "building kmod $KMOD_VERSION"
    ninja -C "$build" >/dev/null
    run_meson install -C "$build" --quiet >/dev/null
}

build_systemd() {
    local source="$CACHE_DIR/systemd-src"
    local build="$CACHE_DIR/systemd-build"
    local stage="$CACHE_DIR/systemd-stage"
    local archive="$DOWNLOAD_DIR/systemd-$SYSTEMD_VERSION.tar.gz"
    local kmod_install="$CACHE_DIR/kmod-install"
    local gperf_path
    gperf_path="$(gperf_directory)"
    local cap_flags
    cap_flags="$(libcap_environment)"
    local cap_cflags=""
    local cap_ldflags=""
    local cap_pkgconfig=""
    if [[ -n "$cap_flags" ]]; then
        cap_cflags="$(printf '%s\n' "$cap_flags" | sed -n '1p')"
        cap_ldflags="$(printf '%s\n' "$cap_flags" | sed -n '2p')"
        cap_pkgconfig="$(printf '%s\n' "$cap_flags" | sed -n '3p')"
    fi

    fetch_verified "$SYSTEMD_URL" "$SYSTEMD_SHA256" "$archive"
    rm -rf "$source" "$build" "$stage"
    mkdir -p "$source"
    tar -xzf "$archive" -C "$source" --strip-components=1

    log "configuring systemd $SYSTEMD_VERSION (udev subset)"
    PATH="$gperf_path:$PATH" \
    PKG_CONFIG_PATH="$kmod_install/lib/pkgconfig${cap_pkgconfig:+:$cap_pkgconfig}" \
    CPPFLAGS="$cap_cflags" \
    LDFLAGS="$cap_ldflags" \
    run_meson setup "$build" "$source" \
        --prefix=/usr \
        --libdir=lib \
        --sysconfdir=/etc \
        --localstatedir=/var \
        --buildtype=release \
        -Dmode=release \
        -Dsplit-usr=false \
        -Dlink-udev-shared=false \
        -Dutmp=false \
        -Dhibernate=false \
        -Dldconfig=false \
        -Defi=false \
        -Dtpm=false \
        -Denvironment-d=false \
        -Dbinfmt=false \
        -Drepart=disabled \
        -Dcoredump=false \
        -Dpstore=false \
        -Doomd=false \
        -Dmachined=false \
        -Dportabled=false \
        -Duserdb=false \
        -Dhomed=disabled \
        -Dnetworkd=false \
        -Dtimedated=false \
        -Dtimesyncd=false \
        -Dnss-systemd=false \
        -Dnss-myhostname=false \
        -Dnss-resolve=disabled \
        -Dnss-mymachines=disabled \
        -Dfirstboot=false \
        -Drandomseed=false \
        -Dbacklight=false \
        -Dvconsole=false \
        -Dquotacheck=false \
        -Dsysusers=false \
        -Dtmpfiles=false \
        -Dimportd=disabled \
        -Dhwdb=false \
        -Dman=disabled \
        -Dhtml=disabled \
        -Dtests=false \
        -Dinstall-tests=false \
        -Dselinux=disabled \
        -Dapparmor=disabled \
        -Dpolkit=disabled \
        -Daudit=disabled \
        -Dlibcryptsetup=disabled \
        -Dlibcurl=disabled \
        -Dlibidn2=disabled \
        -Dlibiptc=disabled \
        -Dseccomp=disabled \
        -Dpcre2=enabled \
        -Dglib=disabled \
        -Ddbus=disabled \
        -Dkmod=enabled \
        -Dblkid=enabled >/dev/null

    log "building systemd-udevd and udevadm"
    PATH="$gperf_path:$PATH" ninja -C "$build" >/dev/null
    DESTDIR="$stage" PATH="$gperf_path:$PATH" \
        run_meson install -C "$build" --quiet >/dev/null
}

collect_runtime_libraries() {
    local resources="$ARTIFACT_DIR/linux/resources"
    local libdir="$resources/lib"
    local kmod_install="$CACHE_DIR/kmod-install"
    local -a queue=()

    mkdir -p "$libdir"
    cp -L "$kmod_install/lib/libkmod.so.2" "$libdir/libkmod.so.2"

    queue+=("$resources/bin/"* "$resources/lib/udev/"* "$libdir/libkmod.so.2")

    local pass library soname
    for pass in 1 2 3; do
        local -a next=()
        for library in "${queue[@]}"; do
            [[ -f "$library" ]] || continue
            [[ "$(head -c 4 "$library" 2>/dev/null)" == $'\x7fELF' ]] || continue
            while IFS= read -r resolved; do
                [[ -n "$resolved" ]] || continue
                soname="$(basename "$resolved")"
                if [[ ! -e "$libdir/$soname" ]]; then
                    cp -L "$resolved" "$libdir/$soname"
                    chmod 0644 "$libdir/$soname"
                    next+=("$libdir/$soname")
                fi
            done < <(
                ldd "$library" 2>/dev/null |
                    awk -F' => ' '/=> \// { print $2 } /^[[:space:]]*\/.*ld-linux/ { print $1 }' |
                    awk '{ print $1 }'
            )
        done
        [[ "${#next[@]}" -eq 0 ]] && break
        queue=("${next[@]}")
    done

    if [[ ! -e "$libdir/ld-linux-x86-64.so.2" ]]; then
        local loader
        loader="$(ldd "$resources/bin/udevadm" | awk '/ld-linux/ { print $1; exit }')"
        [[ -n "$loader" ]] || fail "cannot locate the dynamic loader for udevadm"
        cp -L "$loader" "$libdir/ld-linux-x86-64.so.2"
    fi
    # The loader is reachable through /lib64 and must stay executable even when
    # it was first collected as a regular ldd dependency.
    chmod 0755 "$libdir/ld-linux-x86-64.so.2"
}

assemble_artifacts() {
    local stage="$CACHE_DIR/systemd-stage"
    local kmod_install="$CACHE_DIR/kmod-install"
    local resources="$ARTIFACT_DIR/linux/resources"
    local config="$ARTIFACT_DIR/linux/config/udev"

    rm -rf "$ARTIFACT_DIR"
    mkdir -p \
        "$resources/bin" \
        "$resources/lib/systemd" \
        "$resources/lib/udev" \
        "$resources/lib/firmware" \
        "$config/rules.d"

    for tool in kmod modprobe depmod insmod rmmod lsmod modinfo; do
        local source="$kmod_install/bin/$tool"
        [[ -x "$source" ]] || source="$kmod_install/sbin/$tool"
        [[ -x "$source" ]] || fail "kmod tool is missing after install: $tool"
        cp "$source" "$resources/bin/$tool"
        chmod 0755 "$resources/bin/$tool"
    done

    cp "$stage/usr/bin/udevadm" "$resources/bin/udevadm"
    chmod 0755 "$resources/bin/udevadm"
    ln -sfn udevadm "$resources/bin/systemd-udevd"

    cp -L "$stage/usr/lib/systemd/systemd-udevd" "$resources/lib/systemd/systemd-udevd"
    chmod 0755 "$resources/lib/systemd/systemd-udevd"

    if compgen -G "$stage/usr/lib/udev/*" >/dev/null; then
        find "$stage/usr/lib/udev" -maxdepth 1 -type f -exec cp {} "$resources/lib/udev/" \;
    fi
    chmod 0755 "$resources/lib/udev/"* 2>/dev/null || true

    cp "$stage/etc/udev/udev.conf" "$config/udev.conf"
    {
        echo
        echo "# Koma OS Phase 3c override"
        echo 'udev_log=err'
    } >> "$config/udev.conf"
    cp "$stage/usr/lib/udev/rules.d/"*.rules "$config/rules.d/"
    chmod 0644 "$config/udev.conf" "$config/rules.d/"*.rules

    if [[ -n "${KOMA_FIRMWARE_DIR:-}" ]]; then
        [[ -d "$KOMA_FIRMWARE_DIR" ]] || fail "KOMA_FIRMWARE_DIR is not a directory: $KOMA_FIRMWARE_DIR"
        log "packaging firmware from $KOMA_FIRMWARE_DIR"
        cp -a "$KOMA_FIRMWARE_DIR/." "$resources/lib/firmware/"
    else
        cat > "$resources/lib/firmware/README" <<'EOF'
Firmware payload for the Koma OS userland.

Re-run scripts/build-udev-kmod.sh with KOMA_FIRMWARE_DIR=<linux-firmware-tree>
to package the firmware catalog required by the target hardware.
EOF
    fi

    collect_runtime_libraries

    # Verify that the assembled tree is self-consistent before it is cached.
    local binary
    for binary in \
        "$resources/bin/udevadm" \
        "$resources/bin/systemd-udevd" \
        "$resources/bin/modprobe" \
        "$resources/lib/systemd/systemd-udevd"; do
        [[ -x "$binary" ]] || fail "assembled artifact is missing: $binary"
    done
    [[ -s "$config/rules.d/80-drivers.rules" ]] || fail "upstream 80-drivers.rules is missing"
    LD_LIBRARY_PATH="$resources/lib" "$resources/bin/udevadm" --version >/dev/null ||
        fail "assembled udevadm cannot run with the collected libraries"
    LD_LIBRARY_PATH="$resources/lib" "$resources/bin/modprobe" --version >/dev/null ||
        fail "assembled modprobe cannot run with the collected libraries"
}

write_manifest() {
    python3 - \
        "$ARTIFACT_DIR" \
        "$MANIFEST" \
        "$BUILD_CONFIG_SHA256" \
        "$KMOD_VERSION" \
        "$KMOD_SHA256" \
        "$SYSTEMD_VERSION" \
        "$SYSTEMD_SHA256" \
        "$MESON_VERSION" \
        "$GPERF_VERSION" \
        "$LIBCAP_VERSION" <<'PY'
import hashlib
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

(
    artifact_dir,
    manifest_path,
    build_config_sha256,
    kmod_version,
    kmod_sha256,
    systemd_version,
    systemd_sha256,
    meson_version,
    gperf_version,
    libcap_version,
) = sys.argv[1:]

artifact = Path(artifact_dir)
resources = artifact / "linux" / "resources"
config = artifact / "linux" / "config" / "udev"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def relative_files(root):
    if not root.is_dir():
        return []
    return sorted(
        str(path.relative_to(artifact))
        for path in root.rglob("*")
        if path.is_file() and not path.is_symlink()
    )

binaries = [
    "kmod",
    "modprobe",
    "depmod",
    "insmod",
    "rmmod",
    "lsmod",
    "modinfo",
    "udevadm",
    "systemd-udevd",
]
manifest = {
    "schema_version": 1,
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "build_config_sha256": build_config_sha256,
    "cache_key": f"kmod-{kmod_version}-systemd-{systemd_version}",
    "kmod": {
        "version": kmod_version,
        "source_sha256": kmod_sha256,
        "module_compression": ["zstd", "xz", "zlib"],
        "native_module_path": "/linux/resources/lib/modules/<build_id>",
        "binaries": {
            name: {
                "path": f"linux/resources/bin/{name}",
                "sha256": sha256(resources / "bin" / name),
            }
            for name in binaries
            if (resources / "bin" / name).is_file()
        },
    },
    "systemd": {
        "version": systemd_version,
        "source_sha256": systemd_sha256,
        "udev": {
            "systemd_udevd": "linux/resources/lib/systemd/systemd-udevd",
            "udevadm": "linux/resources/bin/udevadm",
            "rules_dir": "/linux/config/udev/rules.d",
            "config_file": "/linux/config/udev/udev.conf",
            "state_dir": "/run/udev",
            "rules_count": len(list((config / "rules.d").glob("*.rules"))),
            "helpers": sorted(
                str(path.relative_to(artifact))
                for path in (resources / "lib" / "udev").iterdir()
                if path.is_file() and not path.is_symlink()
            )
            if (resources / "lib" / "udev").is_dir()
            else [],
        },
    },
    "build_tools": {
        "meson": meson_version,
        "gperf": gperf_version,
        "libcap": libcap_version,
    },
    "runtime_libraries": relative_files(resources / "lib")
    if (resources / "lib").is_dir()
    else [],
}

Path(manifest_path).write_text(
    json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
}

if cache_is_valid; then
    log "reusing cached userland: $ARTIFACT_DIR"
else
    log "building pinned userland in $CACHE_DIR"
    build_kmod
    build_systemd
    assemble_artifacts
    write_manifest
    log "userland artifacts ready: $ARTIFACT_DIR"
fi

if [[ "$PRINT_ARTIFACTS" -eq 1 ]]; then
    printf '%s\n' "$ARTIFACT_DIR"
else
    echo "[PASS] udev-kmod kmod=$KMOD_VERSION systemd=$SYSTEMD_VERSION"
    echo "[INFO] artifacts: $ARTIFACT_DIR"
    echo "[INFO] manifest: $MANIFEST"
fi
