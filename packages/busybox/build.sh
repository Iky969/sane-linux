#!/usr/bin/env bash
# Recipe to build busybox base package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

BB_VERSION="${BB_VERSION:-1.36.1}"
# BB_VERSION is embedded in $BUILD_DIR/busybox-$BB_VERSION (removed with
# rm -rf) and in the tarball/cache paths: a '/' or '..' escapes those dirs.
case "$BB_VERSION" in
    ''|*/*|*..*)
        printf "ERROR: BB_VERSION must be a plain version string without '/' or '..': '%s'\n" "$BB_VERSION" >&2
        exit 1 ;;
esac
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

# Published prebuilt payload identity and metadata. This variant is opt-in
# (BUSYBOX_MODE=prebuilt); the default recipe builds BusyBox from source and
# records the build host's glibc from the actual build artifact.
PREBUILT_BUSYBOX_SHA256="8d4e5a13ce30fb66fa7156a25f738e690b1dfc4823774dfab5a0f1fd7fed48f7"
PREBUILT_GLIBC_VERSION="2.43-2ubuntu2.9"
PREBUILT_GLIBC_DISTRO="ubuntu-26.04"
PREBUILT_GLIBC_SOURCE_PACKAGE="glibc"
PREBUILT_GLIBC_SOURCE_VERSION="2.43-2ubuntu2.9"
PREBUILT_GLIBC_SOURCE="https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9"
PREBUILT_COMPILER="GCC: (Ubuntu 15.2.0-16ubuntu1) 15.2.0"
PROVENANCE_BINARY_PATH="packages/busybox/x/bin/busybox"
PKG_SIDECAR="$PKG_DIR/.META/glibc-provenance"

command -v sha256sum >/dev/null 2>&1 || {
    printf 'ERROR: sha256sum is required to build the busybox package\n' >&2
    exit 1
}

PROV_TMP=""
MANIFEST_TMP=""
cleanup_tmp() {
    [ -z "$PROV_TMP" ] || rm -f "$PROV_TMP" 2>/dev/null || true
    [ -z "$MANIFEST_TMP" ] || rm -f "$MANIFEST_TMP" 2>/dev/null || true
}
trap cleanup_tmp EXIT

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
    HOST_COMPILER="$("${CC:-cc}" --version 2>/dev/null | head -n1 || printf 'unknown')"
}

write_provenance_fields() {
    local dest="$1" variant="$2" sha="$3" glibc_version="$4" glibc_distro="$5"
    local glibc_source_package="$6" glibc_source_version="$7" glibc_source="$8"
    local compiler="$9"
    [ ! -L "$dest" ] || {
        printf 'ERROR: %s must not be a symlink\n' "$dest" >&2
        exit 1
    }
    PROV_TMP="$(mktemp "${dest}.tmp.XXXXXX")"
    chmod 0644 "$PROV_TMP"
    {
        printf 'variant=%s\n' "$variant"
        printf 'binary_path=%s\n' "$PROVENANCE_BINARY_PATH"
        printf 'sha256=%s\n' "$sha"
        printf 'glibc_version=%s\n' "$glibc_version"
        printf 'glibc_distro=%s\n' "$glibc_distro"
        printf 'glibc_source_package=%s\n' "$glibc_source_package"
        printf 'glibc_source_version=%s\n' "$glibc_source_version"
        printf 'glibc_source=%s\n' "$glibc_source"
        printf 'compiler=%s\n' "$compiler"
    } > "$PROV_TMP"
    mv -fT "$PROV_TMP" "$dest"
    PROV_TMP=""
}

write_prebuilt_provenance() {
    write_provenance_fields "$1" prebuilt "$2" \
        "$PREBUILT_GLIBC_VERSION" "$PREBUILT_GLIBC_DISTRO" \
        "$PREBUILT_GLIBC_SOURCE_PACKAGE" "$PREBUILT_GLIBC_SOURCE_VERSION" \
        "$PREBUILT_GLIBC_SOURCE" "$PREBUILT_COMPILER"
}

write_host_provenance() {
    detect_host_glibc
    write_provenance_fields "$1" host-rebuild "$2" \
        "$HOST_GLIBC_VERSION" "$HOST_GLIBC_DISTRO" \
        "$HOST_GLIBC_SOURCE_PACKAGE" "$HOST_GLIBC_SOURCE_VERSION" \
        "$HOST_GLIBC_SOURCE" "$HOST_COMPILER"
}

write_provenance_for_binary() {
    local binary="$1" dest="$2" sha
    command -v sha256sum >/dev/null 2>&1 || {
        printf 'ERROR: sha256sum is required to record busybox glibc provenance\n' >&2
        exit 1
    }
    sha="$(sha256sum "$binary" | cut -d' ' -f1)"
    if [ "$sha" = "$PREBUILT_BUSYBOX_SHA256" ]; then
        write_prebuilt_provenance "$dest" "$sha"
    else
        write_host_provenance "$dest" "$sha"
    fi
}

# Validate a build-time provenance sidecar against the exact binary digest.
sidecar_valid_for() {
    local sidecar="$1" binary="$2" sha source_ref anchor
    [ -f "$sidecar" ] && [ ! -L "$sidecar" ] || return 1
    sha="$(sha256sum "$binary" | cut -d' ' -f1)"
    awk -v want_sha="$sha" -v want_path="$PROVENANCE_BINARY_PATH" \
        -v prebuilt_sha="$PREBUILT_BUSYBOX_SHA256" \
        -v prebuilt_ver="$PREBUILT_GLIBC_VERSION" \
        -v prebuilt_src_ver="$PREBUILT_GLIBC_SOURCE_VERSION" '
        BEGIN {
            n = split("variant binary_path sha256 glibc_version glibc_distro glibc_source_package glibc_source_version glibc_source compiler", req, " ")
            for (i = 1; i <= n; i++) allowed[req[i]] = 1
            ok = 1; seen_count = 0
        }
        /^$/ { next }
        {
            p = index($0, "=")
            if (p == 0) { ok = 0; next }
            k = substr($0, 1, p - 1)
            v = substr($0, p + 1)
            if (!(k in allowed) || (k in seen)) { ok = 0; next }
            seen[k] = 1; val[k] = v; seen_count++
        }
        END {
            if (!ok || seen_count != n) exit 1
            for (i = 1; i <= n; i++) if (!(req[i] in val) || val[req[i]] == "") exit 1
            if (val["sha256"] != want_sha) exit 1
            if (val["binary_path"] != want_path) exit 1
            if (val["variant"] == "prebuilt") {
                if (want_sha != prebuilt_sha) exit 1
                if (val["glibc_version"] != prebuilt_ver) exit 1
                if (val["glibc_source_version"] != prebuilt_src_ver) exit 1
                if (val["glibc_source"] !~ /^https?:\/\//) exit 1
            } else if (val["variant"] == "host-rebuild") {
                if (want_sha == prebuilt_sha) exit 1
                if (val["glibc_source"] ~ /^https?:\/\//) {
                    if (index(val["glibc_source"], val["glibc_source_version"]) == 0) exit 1
                } else if (val["glibc_source"] !~ /^SOURCE-OFFER\.md#.+/) {
                    exit 1
                }
            } else {
                exit 1
            }
        }
    ' "$sidecar" || return 1
    # A host-rebuild sidecar may point at an anchor in SOURCE-OFFER.md. The
    # license checker validates that the anchor exists, so a cached sidecar
    # with a stale/missing anchor must not be reused as valid provenance.
    source_ref="$(sed -n 's/^glibc_source=//p' "$sidecar" | head -n1)"
    case "$source_ref" in
        SOURCE-OFFER.md#*)
            anchor="${source_ref#SOURCE-OFFER.md#}"
            [ -n "$anchor" ] || return 1
            [ -f "$REPO_ROOT/SOURCE-OFFER.md" ] && [ ! -L "$REPO_ROOT/SOURCE-OFFER.md" ] || return 1
            grep -qF -- "id=\"$anchor\"" "$REPO_ROOT/SOURCE-OFFER.md" || \
            grep -qF -- "name=\"$anchor\"" "$REPO_ROOT/SOURCE-OFFER.md" || return 1
            ;;
    esac
    return 0
}

find_matching_provenance() {
    local binary="$1" candidate
    for candidate in \
        "${binary}.glibc-provenance" \
        "$PKG_SIDECAR" \
        "$BUILD_DIR/busybox-$BB_VERSION/busybox.glibc-provenance"; do
        if sidecar_valid_for "$candidate" "$binary"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

copy_provenance_file() {
    local src="$1" dest="$2"
    [ -f "$src" ] && [ ! -L "$src" ] || {
        printf 'ERROR: provenance sidecar is missing or invalid: %s\n' "$src" >&2
        exit 1
    }
    [ ! -L "$dest" ] || {
        printf 'ERROR: %s must not be a symlink\n' "$dest" >&2
        exit 1
    }
    if [ -f "$dest" ] && [ "$src" -ef "$dest" ]; then
        chmod 0644 "$dest"
        return 0
    fi
    PROV_TMP="$(mktemp "${dest}.tmp.XXXXXX")"
    cp "$src" "$PROV_TMP"
    chmod 0644 "$PROV_TMP"
    mv -fT "$PROV_TMP" "$dest"
    PROV_TMP=""
}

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

require_flock_applet() {
    local bin="$1" list
    list="$("$bin" --list 2>/dev/null || true)"
    printf '%s\n' "$list" | grep -qx flock
}

# Source build mirroring scripts/build-rootfs.sh build_busybox_source(): same
# tarball, committed config, CONFIG_STATIC + CONFIG_FLOCK enforcement and
# flock-applet verification. Produces $BUILD_DIR/busybox-$BB_VERSION/busybox
# and its build-time provenance sidecar.
build_busybox_from_source() {
    local src="$BUILD_DIR/busybox-$BB_VERSION"
    local tarball="$CACHE_DIR/busybox-$BB_VERSION.tar.bz2"
    local jobs="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
    local expected actual

    mkdir -p "$CACHE_DIR" "$BUILD_DIR"
    if [ ! -f "$tarball" ]; then
        printf '==> Downloading BusyBox %s tarball\n' "$BB_VERSION"
        curl -fL --retry 3 --connect-timeout 15 -o "$tarball.part.$$" "$BB_URL" || {
            rm -f "$tarball.part.$$"
            printf 'ERROR: cannot download %s\n' "$BB_URL" >&2
            return 1
        }
        mv -f "$tarball.part.$$" "$tarball"
    fi
    expected="$(printf '%s' "$BB_SHA256" | tr 'A-F' 'a-f')"
    actual="$(sha256sum "$tarball" | cut -d' ' -f1 | tr 'A-F' 'a-f')"
    [ "$actual" = "$expected" ] || {
        printf 'ERROR: busybox checksum mismatch:\n  expected %s\n  got      %s\n' "$expected" "$actual" >&2
        return 1
    }
    # Rebuild from a fresh extraction: a cached source tree or binary without
    # matching build-time provenance may come from another host/toolchain.
    rm -rf "$src"
    tar -xjf "$tarball" -C "$BUILD_DIR" || {
        printf 'ERROR: busybox tarball extraction failed (is bzip2 installed?)\n' >&2
        return 1
    }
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
    require_flock_applet "$src/busybox" || {
        printf 'ERROR: compiled busybox is missing the flock applet required by spm\n' >&2
        return 1
    }
    write_provenance_for_binary "$src/busybox" "$src/busybox.glibc-provenance"
    return 0
}

# Select a BusyBox binary. A cached/rootfs/source-built binary is reused only
# with a strictly valid build-time sidecar matching its exact digest; otherwise
# the recipe rebuilds BusyBox from source before recording current-host
# metadata. The published prebuilt payload and host /bin/busybox require
# explicit opt-in.
BB_BIN=""
SIDECAR_SOURCE=""
if [ -n "${BUSYBOX_BIN:-}" ]; then
    # Explicit override: accept the pinned prebuilt digest or require a
    # digest-matching sidecar; never infer host provenance for an external binary.
    BB_BIN="$BUSYBOX_BIN"
    if [ -x "$BB_BIN" ]; then
        candidate_sha="$(sha256sum "$BB_BIN" | cut -d' ' -f1)"
        if [ "$candidate_sha" != "$PREBUILT_BUSYBOX_SHA256" ]; then
            sidecar="$(find_matching_provenance "$BB_BIN")" || {
                printf 'ERROR: cannot attribute build provenance for explicit BUSYBOX_BIN %s; provide a matching %s.glibc-provenance sidecar or use the source build\n' "$BB_BIN" "$BB_BIN" >&2
                exit 1
            }
            SIDECAR_SOURCE="$sidecar"
        fi
    fi
else
    if [ "$BUSYBOX_MODE" = "prebuilt" ] && [ ! -x "$PKG_DIR/x/bin/busybox" ]; then
        sh "$REPO_ROOT/scripts/fetch-prebuilt-packages.sh"
    fi
    if [ -x "$REPO_ROOT/distro/rootfs/bin/busybox" ]; then
        candidate="$REPO_ROOT/distro/rootfs/bin/busybox"
        candidate_sha="$(sha256sum "$candidate" | cut -d' ' -f1)"
        if [ "$candidate_sha" != "$PREBUILT_BUSYBOX_SHA256" ]; then
            if sidecar="$(find_matching_provenance "$candidate")"; then
                BB_BIN="$candidate"
                SIDECAR_SOURCE="$sidecar"
            fi
        fi
    fi
    if [ -z "$BB_BIN" ] && [ "${REBUILD:-0}" != "1" ] && \
       [ -x "$BUILD_DIR/busybox-$BB_VERSION/busybox" ]; then
        candidate="$BUILD_DIR/busybox-$BB_VERSION/busybox"
        candidate_sha="$(sha256sum "$candidate" | cut -d' ' -f1)"
        if [ "$candidate_sha" != "$PREBUILT_BUSYBOX_SHA256" ]; then
            if sidecar="$(find_matching_provenance "$candidate")"; then
                BB_BIN="$candidate"
                SIDECAR_SOURCE="$sidecar"
            fi
        fi
    fi
    if [ -z "$BB_BIN" ] && [ "$BUSYBOX_MODE" = "prebuilt" ] && \
       [ -x "$PKG_DIR/x/bin/busybox" ]; then
        candidate="$PKG_DIR/x/bin/busybox"
        candidate_sha="$(sha256sum "$candidate" | cut -d' ' -f1)"
        if [ "$candidate_sha" = "$PREBUILT_BUSYBOX_SHA256" ]; then
            BB_BIN="$candidate"
        elif sidecar="$(find_matching_provenance "$candidate")"; then
            BB_BIN="$candidate"
            SIDECAR_SOURCE="$sidecar"
        fi
    fi
    if [ -z "$BB_BIN" ] && [ -x "/bin/busybox" ] && [ "${ALLOW_HOST_BUSYBOX:-0}" = "1" ]; then
        candidate="/bin/busybox"
        candidate_sha="$(sha256sum "$candidate" | cut -d' ' -f1)"
        if [ "$candidate_sha" != "$PREBUILT_BUSYBOX_SHA256" ]; then
            if sidecar="$(find_matching_provenance "$candidate")"; then
                BB_BIN="$candidate"
                SIDECAR_SOURCE="$sidecar"
            fi
        fi
    fi
    if [ -z "$BB_BIN" ]; then
        build_busybox_from_source || {
            printf 'ERROR: No usable static busybox binary found and the source build failed. Run make rootfs first.\n' >&2
            exit 1
        }
        BB_BIN="$BUILD_DIR/busybox-$BB_VERSION/busybox"
        SIDECAR_SOURCE="${BB_BIN}.glibc-provenance"
    fi
fi

[ -x "$BB_BIN" ] || { printf 'ERROR: BusyBox binary is not executable: %s\n' "$BB_BIN" >&2; exit 1; }

if ! is_static_elf "$BB_BIN"; then
    printf 'ERROR: %s is not a statically linked ELF binary (dynamic linking or PT_INTERP detected).\n' "$BB_BIN" >&2
    exit 1
fi

# Every recipe-selected binary ships into the base system where spm serializes
# DB access through the flock applet; a flock-less BusyBox breaks the installed
# package manager.
if ! require_flock_applet "$BB_BIN"; then
    printf 'ERROR: selected BusyBox %s lacks the flock applet required by spm; build from source (default) instead\n' "$BB_BIN" >&2
    exit 1
fi

# Keep .META/package in sync with the selected BusyBox variant. The published
# prebuilt payload is Ubuntu 1:1.37.0-7ubuntu1; a rootfs/source-built binary is
# generally 1.36.1 (or another version) and must not be mislabeled as 1.37.0.
command -v sha256sum >/dev/null 2>&1 || {
    printf 'ERROR: sha256sum is required to record busybox glibc provenance\n' >&2
    exit 1
}
bb_sha256="$(sha256sum "$BB_BIN" | cut -d' ' -f1)"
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
if [ -n "$SIDECAR_SOURCE" ]; then
    copy_provenance_file "$SIDECAR_SOURCE" "$PKG_SIDECAR"
else
    write_provenance_for_binary "$BB_BIN" "$PKG_SIDECAR"
fi
MANIFEST_TMP="$(mktemp "${bb_manifest}.tmp.XXXXXX")"
chmod 0644 "$MANIFEST_TMP"
awk -v version="$bb_pkg_version" -v desc="$bb_pkg_desc" '
    BEGIN { saw_version = 0; saw_desc = 0 }
    /^version=/ { print "version=" version; saw_version = 1; next }
    /^description=/ { print "description=" desc; saw_desc = 1; next }
    { print }
    END {
        if (!saw_version) print "version=" version
        if (!saw_desc) print "description=" desc
    }
' "$bb_manifest" > "$MANIFEST_TMP"
mv -fT "$MANIFEST_TMP" "$bb_manifest"
MANIFEST_TMP=""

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
