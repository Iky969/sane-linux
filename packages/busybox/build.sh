#!/usr/bin/env bash
# Recipe to build busybox base package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

# Fetch the published payload only when no source-built or package-local
# BusyBox exists. A source-built binary must not depend on the network.
if [ -z "${BUSYBOX_BIN:-}" ] && \
   [ ! -x "$REPO_ROOT/distro/rootfs/bin/busybox" ] && \
   [ ! -x "$REPO_ROOT/distro/build/busybox-1.36.1/busybox" ] && \
   [ ! -x "$PKG_DIR/x/bin/busybox" ] && \
   [ "${REBUILD:-0}" != "1" ]; then
    sh "$REPO_ROOT/scripts/fetch-prebuilt-packages.sh"
fi

# Find busybox binary. A source-built rootfs/build binary wins; otherwise the
# published prebuilt payload is used. The host /bin/busybox requires an opt-in.
BB_BIN="${BUSYBOX_BIN:-}"
if [ -z "$BB_BIN" ]; then
    if [ -x "$REPO_ROOT/distro/rootfs/bin/busybox" ]; then
        BB_BIN="$REPO_ROOT/distro/rootfs/bin/busybox"
    elif [ -x "$REPO_ROOT/distro/build/busybox-1.36.1/busybox" ]; then
        BB_BIN="$REPO_ROOT/distro/build/busybox-1.36.1/busybox"
    elif [ -x "$PKG_DIR/x/bin/busybox" ] && [ "${REBUILD:-0}" != "1" ]; then
        # Published prebuilt payload, used when no source-built rootfs exists.
        BB_BIN="$PKG_DIR/x/bin/busybox"
    elif [ -x "/bin/busybox" ] && [ "${ALLOW_HOST_BUSYBOX:-0}" = "1" ]; then
        BB_BIN="/bin/busybox"
    else
        printf 'ERROR: No static busybox binary found. Run make rootfs first.\n' >&2
        exit 1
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

# Keep .META/package in sync with the selected BusyBox variant. The published
# prebuilt payload is Ubuntu 1:1.37.0-7ubuntu1; a rootfs/source-built binary is
# generally 1.36.1 (or another version) and must not be mislabeled as 1.37.0.
PREBUILT_BUSYBOX_SHA256="8d4e5a13ce30fb66fa7156a25f738e690b1dfc4823774dfab5a0f1fd7fed48f7"
bb_sha256=""
command -v sha256sum >/dev/null 2>&1 && bb_sha256="$(sha256sum "$BB_BIN" | cut -d' ' -f1)"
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
