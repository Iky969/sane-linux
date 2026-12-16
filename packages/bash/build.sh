#!/usr/bin/env bash
# Recipe to build bash package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"
BASH_VERSION=5.3
TARBALL="$CACHE_DIR/bash-$BASH_VERSION.tar.gz"
URL="https://ftp.gnu.org/gnu/bash/bash-$BASH_VERSION.tar.gz"
EXPECTED_SHA256="0d5cd86965f869a26cf64f4b71be7b96f90a3ba8b3d74e27e8e9d9d5550f31ba"
# Hash of the locally built payload. The prebuilt branch must not package an
# arbitrary blob: a stale or tampered binary would get a self-consistent
# .META/sha256 and every downstream check would vouch for it.
EXPECTED_PAYLOAD_SHA256="f41cb7517acce86f669ff231a9eaef0b43d0f634e95f05dbf5d242a0f5ec2512"

mkdir -p "$OUT_DIR"
# Later steps cd into the source tree: a relative output path would then land
# somewhere else (or be deleted by the next rebuild).
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

is_static_elf() {
    command -v readelf >/dev/null 2>&1 || {
        printf 'ERROR: readelf is required for static ELF verification\n' >&2
        return 1
    }
    readelf -h "$1" >/dev/null 2>&1 || {
        printf 'ERROR: %s is not a valid ELF binary\n' "$1" >&2
        return 1
    }
    # Force the C locale: localized binutils prints e.g. 'Машина:' instead of 'Machine:'.
    if ! LC_ALL=C readelf -h "$1" 2>/dev/null | grep -q 'Machine:.*X86-64'; then
        printf 'ERROR: %s is not an x86-64 ELF binary\n' "$1" >&2
        return 1
    fi
    if readelf -lW "$1" 2>/dev/null | grep -E -q '(^|[[:space:]])INTERP([[:space:]]|$)|PT_INTERP'; then
        printf 'ERROR: %s contains dynamic INTERP segment (must be statically linked)\n' "$1" >&2
        return 1
    fi
    return 0
}

if [ -x "$PKG_DIR/x/usr/bin/bash" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt bash payload in %s/x\n' "$PKG_DIR"
    is_static_elf "$PKG_DIR/x/usr/bin/bash"
    actual_payload_sha256="$(sha256sum "$PKG_DIR/x/usr/bin/bash" | cut -d' ' -f1)"
    if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: prebuilt payload %s/x/usr/bin/bash sha256 mismatch\nExpected: %s\nGot: %s\nRerun with REBUILD=1 to rebuild it from the pinned source.\n' \
            "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
        exit 1
    fi
    chmod 0755 "$PKG_DIR/x/usr/bin/bash"
    "$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
    exit 0
fi

mkdir -p "$CACHE_DIR" "$BUILD_ROOT"

# 1. Download and verify source tarball
if [ -f "$TARBALL" ]; then
    actual_sha256="$(sha256sum "$TARBALL" | cut -d' ' -f1)"
    if [ "$actual_sha256" != "$EXPECTED_SHA256" ]; then
        printf 'Checksum mismatch for %s, re-downloading...\n' "$TARBALL" >&2
        rm -f "$TARBALL"
    fi
fi
if [ ! -f "$TARBALL" ]; then
    printf 'Downloading %s...\n' "$URL"
    curl -fSL --retry 3 --connect-timeout 15 -o "$TARBALL.part" "$URL"
    mv "$TARBALL.part" "$TARBALL"
    actual_sha256="$(sha256sum "$TARBALL" | cut -d' ' -f1)"
    if [ "$actual_sha256" != "$EXPECTED_SHA256" ]; then
        printf 'ERROR: Checksum mismatch for %s\nExpected: %s\nGot: %s\n' \
            "$TARBALL" "$EXPECTED_SHA256" "$actual_sha256" >&2
        rm -f "$TARBALL"
        exit 1
    fi
fi

# 2. Extract into build scratch directory
SRC_DIR="$BUILD_ROOT/bash-$BASH_VERSION"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
tar -xzf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# 3. Configure and compile statically against musl. Readline and termcap are
# the copies bundled with bash, so no external ncurses/readline package is
# needed; /bin/sh stays BusyBox.
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
CC="musl-gcc -static" LDFLAGS="-static" ./configure \
    --prefix=/usr \
    --bindir=/usr/bin \
    --mandir=/usr/share/man \
    --without-bash-malloc \
    --disable-nls
make -j"$(nproc)"

# 4. Install into $PKG_DIR/x (binary only: /bin/sh stays BusyBox)
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin"
install -m 0755 bash "$PKG_DIR/x/usr/bin/bash"
if ! strip "$PKG_DIR/x/usr/bin/bash"; then
    printf 'ERROR: strip failed for bash payload\n' >&2
    exit 1
fi

# 5. Verify static ELF without dynamic INTERP
is_static_elf "$PKG_DIR/x/usr/bin/bash"

# 6. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
