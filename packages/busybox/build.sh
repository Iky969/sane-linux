#!/usr/bin/env bash
# Recipe to build busybox base package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

BB_VERSION="${BB_VERSION:-1.36.1}"
# Official tarball checksum; an empty value fails the build (same policy as
# scripts/build-rootfs.sh).
BB_SHA256="${BB_SHA256-b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314}"
BB_URL="${BB_URL:-https://busybox.net/downloads/busybox-$BB_VERSION.tar.bz2}"
CACHE_DIR="${CACHE_DIR:-$REPO_ROOT/distro/cache}"
BUILD_DIR="${BUILD_DIR:-$REPO_ROOT/distro/build}"

# Default build path is the source build (BusyBox $BB_VERSION with
# CONFIG_STATIC and CONFIG_FLOCK, matching scripts/build-rootfs.sh). The
# published Ubuntu prebuilt payload lacks the flock applet spm requires, so it
# is only used with an explicit BUSYBOX_MODE=prebuilt opt-in; the sane-base
# manifest pins the source-built version, so a prebuilt build fails the
# closure generator instead of silently shipping a flock-less guest shell.
BUSYBOX_MODE="${BUSYBOX_MODE:-auto}"

# Fetch the published payload only when the prebuilt mode is requested.
if [ "$BUSYBOX_MODE" = "prebuilt" ] && [ ! -x "$PKG_DIR/x/bin/busybox" ] && \
   [ -z "${BUSYBOX_BIN:-}" ]; then
    sh "$REPO_ROOT/scripts/fetch-prebuilt-packages.sh"
fi

# Source build mirroring scripts/build-rootfs.sh build_busybox_source(): same
# tarball, committed config, CONFIG_STATIC + CONFIG_FLOCK enforcement and
# flock-applet verification. Produces $BUILD_DIR/busybox-$BB_VERSION/busybox.
build_busybox_from_source() {
    local src="$BUILD_DIR/busybox-$BB_VERSION"
    local tarball="$CACHE_DIR/busybox-$BB_VERSION.tar.bz2"
    local jobs="${JOBS:-$(nproc 2>/dev/null || echo 2)}"

    mkdir -p "$CACHE_DIR" "$BUILD_DIR"
    if [ ! -f "$tarball" ]; then
        printf '==> Downloading BusyBox %s tarball\n' "$BB_VERSION"
        curl -fL --retry 3 --connect-timeout 15 -o "$tarball.part" "$BB_URL" || {
            printf 'ERROR: cannot download %s\n' "$BB_URL" >&2
            return 1
        }
        mv -f "$tarball.part" "$tarball"
    fi
    local expected actual
    expected="$(printf '%s' "$BB_SHA256" | tr 'A-F' 'a-f')"
    actual="$(sha256sum "$tarball" | cut -d' ' -f1 | tr 'A-F' 'a-f')"
    [ "$actual" = "$expected" ] || {
        printf 'ERROR: busybox checksum mismatch:\n  expected %s\n  got      %s\n' "$expected" "$actual" >&2
        return 1
    }
    if [ ! -d "$src" ] || [ "${REBUILD:-0}" = "1" ] || [ "${BUSYBOX_FORCE:-0}" = "1" ]; then
        rm -rf "$src"
        tar -xjf "$tarball" -C "$BUILD_DIR" || {
            printf 'ERROR: busybox tarball extraction failed (is bzip2 installed?)\n' >&2
            return 1
        }
    fi
    if [ ! -f "$src/.config" ] && [ -f "$REPO_ROOT/packages/busybox/config-$BB_VERSION" ]; then
        cp "$REPO_ROOT/packages/busybox/config-$BB_VERSION" "$src/.config"
    fi
    [ -f "$src/.config" ] || ( cd "$src" && make defconfig >/dev/null ) || {
        printf 'ERROR: make defconfig failed\n' >&2
        return 1
    }
    # CONFIG_STATIC: defconfig does not enable it. CONFIG_TC is disabled: the
    # applet no longer compiles against recent kernel headers. CONFIG_FLOCK:
    # spm serializes DB access through the flock applet.
    sed -i -e 's/^# CONFIG_STATIC is not set$/CONFIG_STATIC=y/' \
           -e 's/^CONFIG_TC=y$/# CONFIG_TC is not set/' \
           -e 's/^# CONFIG_FLOCK is not set$/CONFIG_FLOCK=y/' "$src/.config"
    ( cd "$src" && make oldconfig >/dev/null 2>&1 </dev/null ) || true
    grep -q '^CONFIG_STATIC=y' "$src/.config" || {
        printf 'ERROR: CONFIG_STATIC could not be enabled in the busybox .config\n' >&2
        return 1
    }
    grep -q '^CONFIG_FLOCK=y' "$src/.config" || {
        printf 'ERROR: CONFIG_FLOCK could not be enabled in the busybox .config\n' >&2
        return 1
    }
    printf '==> Compiling BusyBox %s statically (%s jobs)\n' "$BB_VERSION" "$jobs"
    ( cd "$src" && make -j"$jobs" LDFLAGS="-static" ) >/dev/null || {
        printf 'ERROR: busybox compilation failed\n' >&2
        return 1
    }
    [ -x "$src/busybox" ] || {
        printf 'ERROR: busybox binary was not produced\n' >&2
        return 1
    }
    "$src/busybox" --list 2>/dev/null | grep -qx flock || {
        printf 'ERROR: compiled busybox is missing the flock applet required by spm\n' >&2
        return 1
    }
    return 0
}

# Find busybox binary. A source-built rootfs/build binary wins; otherwise the
# recipe source-builds BusyBox. The prebuilt payload and the host /bin/busybox
# both require an explicit opt-in.
BB_BIN="${BUSYBOX_BIN:-}"
if [ -z "$BB_BIN" ]; then
    if [ -x "$REPO_ROOT/distro/rootfs/bin/busybox" ]; then
        BB_BIN="$REPO_ROOT/distro/rootfs/bin/busybox"
    elif [ -x "$BUILD_DIR/busybox-$BB_VERSION/busybox" ] && [ "${REBUILD:-0}" != "1" ]; then
        BB_BIN="$BUILD_DIR/busybox-$BB_VERSION/busybox"
    elif [ "$BUSYBOX_MODE" = "prebuilt" ] && [ -x "$PKG_DIR/x/bin/busybox" ]; then
        # Published prebuilt payload, only on explicit opt-in.
        BB_BIN="$PKG_DIR/x/bin/busybox"
    elif [ -x "/bin/busybox" ] && [ "${ALLOW_HOST_BUSYBOX:-0}" = "1" ]; then
        BB_BIN="/bin/busybox"
    else
        build_busybox_from_source || {
            printf 'ERROR: No static busybox binary found and the source build failed. Run make rootfs first.\n' >&2
            exit 1
        }
        BB_BIN="$BUILD_DIR/busybox-$BB_VERSION/busybox"
    fi
fi

[ -x "$BB_BIN" ] || { printf 'ERROR: BusyBox binary is not executable: %s\n' "$BB_BIN" >&2; exit 1; }

# ELF verification: ensure $BB_BIN is strictly statically linked ELF (no PT_INTERP)
is_static_elf() {
    local bin="$1"
    if command -v readelf >/dev/null 2>&1; then
        readelf -h "$bin" >/dev/null 2>&1 || return 1
        if readelf -l "$bin" 2>/dev/null | grep -E -q '(^|[[:space:]])INTERP([[:space:]]|$)|PT_INTERP'; then
            return 1
        fi
        return 0
    elif command -v file >/dev/null 2>&1; then
        local f_out
        f_out="$(file -b "$bin" 2>/dev/null || true)"
        if echo "$f_out" | grep -q 'ELF' && echo "$f_out" | grep -q 'statically linked'; then
            return 0
        fi
        return 1
    else
        printf 'ERROR: Neither readelf nor file found to verify static ELF linking\n' >&2
        return 1
    fi
}

if ! is_static_elf "$BB_BIN"; then
    printf 'ERROR: %s is not a statically linked ELF binary (dynamic linking or PT_INTERP detected).\n' "$BB_BIN" >&2
    exit 1
fi

# Every recipe-selected binary ships into the base system where spm serializes
# DB access through the flock applet; a flock-less BusyBox breaks the installed
# package manager. An explicit BUSYBOX_BIN opt-in (test fixtures) may skip this.
if [ -z "${BUSYBOX_BIN:-}" ]; then
    "$BB_BIN" --list 2>/dev/null | grep -qx flock || {
        printf 'ERROR: selected BusyBox %s lacks the flock applet required by spm; build from source (default) instead\n' "$BB_BIN" >&2
        exit 1
    }
fi

# Keep .META/package in sync with the selected BusyBox variant. The published
# prebuilt payload is Ubuntu 1:1.37.0-7ubuntu1; a rootfs/source-built binary is
# generally 1.36.1 (or another version) and must not be mislabeled as 1.37.0.
PREBUILT_BUSYBOX_SHA256="8d4e5a13ce30fb66fa7156a25f738e690b1dfc4823774dfab5a0f1fd7fed48f7"
PREBUILT_GLIBC_VERSION="2.43-2ubuntu2.9"
PREBUILT_GLIBC_DISTRO="ubuntu-26.04"
PREBUILT_GLIBC_SOURCE_PACKAGE="glibc"
PREBUILT_GLIBC_SOURCE_VERSION="2.43-2ubuntu2.9"
PREBUILT_GLIBC_SOURCE="https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9"
PREBUILT_COMPILER="GCC: (Ubuntu 15.2.0-16ubuntu1) 15.2.0"
bb_sha256=""
command -v sha256sum >/dev/null 2>&1 && bb_sha256="$(sha256sum "$BB_BIN" | cut -d' ' -f1)"

detect_host_glibc() {
    local os_id="" version_id="" pkg_version="" source_pkg="" source_version=""
    if [ -r /etc/os-release ]; then
        os_id="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | head -n1 | tr -d '"' | tr -d "'")"
        version_id="$(sed -n 's/^VERSION_ID=//p' /etc/os-release 2>/dev/null | head -n1 | tr -d '"' | tr -d "'")"
    fi
    if command -v dpkg-query >/dev/null 2>&1; then
        pkg_version="$(dpkg-query -W -f='${Version}' libc6 2>/dev/null || true)"
        source_pkg="$(dpkg-query -W -f='${source:Package}' libc6 2>/dev/null || true)"
        source_version="$(dpkg-query -W -f='${source:Version}' libc6 2>/dev/null || true)"
    fi
    if [ -z "$pkg_version" ]; then
        pkg_version="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)"
    fi
    [ -n "$pkg_version" ] || {
        printf 'ERROR: cannot determine build-host glibc version\n' >&2
        exit 1
    }
    [ -n "$source_pkg" ] || source_pkg="glibc"
    [ -n "$source_version" ] || source_version="$pkg_version"
    HOST_GLIBC_VERSION="$pkg_version"
    HOST_GLIBC_DISTRO="${os_id:-unknown}${version_id:+-$version_id}"
    HOST_GLIBC_SOURCE_PACKAGE="$source_pkg"
    HOST_GLIBC_SOURCE_VERSION="$source_version"
    case "$os_id" in
        ubuntu)
            HOST_GLIBC_SOURCE="https://launchpad.net/ubuntu/+source/$source_pkg/$source_version"
            ;;
        debian)
            HOST_GLIBC_SOURCE="https://sources.debian.org/src/$source_pkg/$source_version/"
            ;;
        *)
            HOST_GLIBC_SOURCE="SOURCE-OFFER.md#build-host-glibc-source"
            ;;
    esac
    HOST_COMPILER="$(cc --version 2>/dev/null | head -n1 || printf 'unknown')"
}

# Record the exact static-glibc provenance of the packaged binary in
# .META/glibc-provenance (validated by scripts/check-license-artifacts.py),
# mirroring the ninit package pattern.
write_glibc_provenance() {
    local binary="$1"
    local dest="$PKG_DIR/.META/glibc-provenance"
    local sha variant glibc_version glibc_distro glibc_source_package
    local glibc_source_version glibc_source compiler tmp
    command -v sha256sum >/dev/null 2>&1 || {
        printf 'ERROR: sha256sum is required to record busybox glibc provenance\n' >&2
        exit 1
    }
    sha="$(sha256sum "$binary" | cut -d' ' -f1)"
    if [ "$sha" = "$PREBUILT_BUSYBOX_SHA256" ]; then
        variant="prebuilt"
        glibc_version="$PREBUILT_GLIBC_VERSION"
        glibc_distro="$PREBUILT_GLIBC_DISTRO"
        glibc_source_package="$PREBUILT_GLIBC_SOURCE_PACKAGE"
        glibc_source_version="$PREBUILT_GLIBC_SOURCE_VERSION"
        glibc_source="$PREBUILT_GLIBC_SOURCE"
        compiler="$PREBUILT_COMPILER"
    else
        variant="host-rebuild"
        detect_host_glibc
        glibc_version="$HOST_GLIBC_VERSION"
        glibc_distro="$HOST_GLIBC_DISTRO"
        glibc_source_package="$HOST_GLIBC_SOURCE_PACKAGE"
        glibc_source_version="$HOST_GLIBC_SOURCE_VERSION"
        glibc_source="$HOST_GLIBC_SOURCE"
        compiler="$HOST_COMPILER"
    fi
    [ ! -L "$dest" ] || {
        printf 'ERROR: %s must not be a symlink\n' "$dest" >&2
        exit 1
    }
    tmp="$(mktemp "${dest}.tmp.XXXXXX")"
    {
        printf 'variant=%s\n' "$variant"
        printf 'binary_path=packages/busybox/x/bin/busybox\n'
        printf 'sha256=%s\n' "$sha"
        printf 'glibc_version=%s\n' "$glibc_version"
        printf 'glibc_distro=%s\n' "$glibc_distro"
        printf 'glibc_source_package=%s\n' "$glibc_source_package"
        printf 'glibc_source_version=%s\n' "$glibc_source_version"
        printf 'glibc_source=%s\n' "$glibc_source"
        printf 'compiler=%s\n' "$compiler"
    } > "$tmp"
    mv -fT "$tmp" "$dest"
}

if [ "$bb_sha256" = "$PREBUILT_BUSYBOX_SHA256" ]; then
    bb_pkg_version="1.37.0"
    bb_pkg_desc="Static BusyBox 1.37.0 multi-call binary and core applets (Ubuntu 1:1.37.0-7ubuntu1)"
else
    bb_pkg_version=""
    if command -v strings >/dev/null 2>&1; then
        bb_pkg_version="$(strings "$BB_BIN" 2>/dev/null | sed -n 's/^BusyBox v\([0-9][0-9A-Za-z._-]*\).*/\1/p' | head -n1 || true)"
    fi
    if [ -z "$bb_pkg_version" ]; then
        bb_line="$("$BB_BIN" 2>&1 | head -n1 || true)"
        bb_pkg_version="$(printf '%s\n' "$bb_line" | sed -n 's/^BusyBox v\([0-9][0-9A-Za-z._-]*\).*/\1/p' || true)"
    fi
    [ -n "$bb_pkg_version" ] || {
        printf 'ERROR: cannot determine BusyBox version from %s for package metadata\n' "$BB_BIN" >&2
        exit 1
    }
    bb_pkg_desc="Static BusyBox $bb_pkg_version multi-call binary and core applets (built from source with the build-host toolchain)"
fi

bb_manifest="$PKG_DIR/.META/package"
[ -f "$bb_manifest" ] && [ ! -L "$bb_manifest" ] || {
    printf 'ERROR: BusyBox package manifest missing or invalid: %s\n' "$bb_manifest" >&2
    exit 1
}
write_glibc_provenance "$BB_BIN"
bb_manifest_tmp="${bb_manifest}.tmp.$$"
awk -v version="$bb_pkg_version" -v desc="$bb_pkg_desc" '
    BEGIN { saw_version = 0; saw_desc = 0 }
    /^version=/ { print "version=" version; saw_version = 1; next }
    /^description=/ { print "description=" desc; saw_desc = 1; next }
    { print }
    END {
        if (!saw_version) print "version=" version
        if (!saw_desc) print "description=" desc
    }
' "$bb_manifest" > "$bb_manifest_tmp"
mv -f "$bb_manifest_tmp" "$bb_manifest"

mkdir -p "$OUT_DIR" "$PKG_DIR/x/bin" "$PKG_DIR/x/sbin" "$PKG_DIR/x/usr/share/udhcpc"
[ -f "$PKG_DIR/x/usr/share/udhcpc/default.script" ] && chmod 0755 "$PKG_DIR/x/usr/share/udhcpc/default.script"

if [ "$BB_BIN" != "$PKG_DIR/x/bin/busybox" ]; then
    install -m 0755 "$BB_BIN" "$PKG_DIR/x/bin/busybox"
else
    chmod 0755 "$PKG_DIR/x/bin/busybox"
fi

# Core /bin applets
BIN_APPLETS=(
    ash cat chmod chown cp cut date dd df dirname dmesg du echo env expr
    false find grep gzip head hostname id kill ln login ls mkdir mknod more mount mountpoint mv cttyhack
    od printf ps pwd readlink realpath rm rmdir sed seq sha256sum sh sleep sort stat stty awk mktemp flock basename cmp comm
    sync tail tar tee touch tr true umount uname uniq wc wget whoami xargs
)

for applet in "${BIN_APPLETS[@]}"; do
    ln -sf /bin/busybox "$PKG_DIR/x/bin/$applet"
done

# Core /sbin applets
SBIN_APPLETS=(
    fdisk getty ifconfig ip login mdev mkswap modprobe insmod lsmod
    route switch_root sysctl udhcpc
)

for applet in "${SBIN_APPLETS[@]}"; do
    ln -sf /bin/busybox "$PKG_DIR/x/sbin/$applet"
done
# kbd's unicode_start/unicode_stop call /usr/bin/tty by absolute path.
mkdir -p "$PKG_DIR/x/usr/bin"
ln -sf /bin/busybox "$PKG_DIR/x/usr/bin/tty"

"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR" --base
