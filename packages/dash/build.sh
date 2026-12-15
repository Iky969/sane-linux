#!/usr/bin/env bash
# Recipe to build dash package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"
DASH_VERSION=0.5.13.6
TARBALL="$CACHE_DIR/dash-$DASH_VERSION.tar.gz"
# Upstream has no https endpoint; the SHA-256 pin below is the integrity gate.
URL="http://gondor.apana.org.au/~herbert/dash/files/dash-$DASH_VERSION.tar.gz"
EXPECTED_SHA256="26aac476f476cef391c600cb064417d82a5465d8fc7c4fd56158c276e86538c1"
# Hash of the locally built payload. The prebuilt branch must not package an
# arbitrary blob: a stale or tampered binary would get a self-consistent
# .META/sha256 and every downstream check would vouch for it.
EXPECTED_PAYLOAD_SHA256="1c394bc05541dd68e14d68c27c2eed15d28588221c54cf6092d548ee0095c1a1"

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
    if ! readelf -h "$1" 2>/dev/null | grep -q 'Machine:.*X86-64'; then
        printf 'ERROR: %s is not an x86-64 ELF binary\n' "$1" >&2
        return 1
    fi
    if readelf -lW "$1" 2>/dev/null | grep -E -q '(^|[[:space:]])INTERP([[:space:]]|$)|PT_INTERP'; then
        printf 'ERROR: %s contains dynamic INTERP segment (must be statically linked)\n' "$1" >&2
        return 1
    fi
    return 0
}

if [ -x "$PKG_DIR/x/usr/bin/dash" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt dash payload in %s/x\n' "$PKG_DIR"
    is_static_elf "$PKG_DIR/x/usr/bin/dash"
    actual_payload_sha256="$(sha256sum "$PKG_DIR/x/usr/bin/dash" | cut -d' ' -f1)"
    if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: prebuilt payload %s/x/usr/bin/dash sha256 mismatch\nExpected: %s\nGot: %s\nRerun with REBUILD=1 to rebuild it from the pinned source.\n' \
            "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
        exit 1
    fi
    chmod 0755 "$PKG_DIR/x/usr/bin/dash"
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
SRC_DIR="$BUILD_ROOT/dash-$DASH_VERSION"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
tar -xzf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# 3. Configure and compile statically against musl
CC="musl-gcc -static" LDFLAGS="-static" ./configure \
    --prefix=/usr \
    --bindir=/usr/bin \
    --mandir=/usr/share/man
make -j"$(nproc)"

# 4. Install into $PKG_DIR/x (binary only: /bin/sh stays BusyBox)
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin"
install -m 0755 src/dash "$PKG_DIR/x/usr/bin/dash"
strip "$PKG_DIR/x/usr/bin/dash" 2>/dev/null || true

# 5. Verify static ELF without dynamic INTERP
is_static_elf "$PKG_DIR/x/usr/bin/dash"

# 6. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
