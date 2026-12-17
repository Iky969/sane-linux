#!/usr/bin/env bash
# Recipe to build nano package
#
# nano is a curses editor, so this recipe also builds a static ncurses from
# source into a private prefix. ncurses is not yet a separate SANE package;
# when it becomes one, nano should depend on it instead of rebuilding it.
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

NCURSES_VERSION=6.6
NANO_VERSION=9.3
NCURSES_TARBALL="$CACHE_DIR/ncurses-$NCURSES_VERSION.tar.gz"
NANO_TARBALL="$CACHE_DIR/nano-$NANO_VERSION.tar.xz"
NCURSES_URL="https://ftp.gnu.org/gnu/ncurses/ncurses-$NCURSES_VERSION.tar.gz"
NANO_URL="https://www.nano-editor.org/dist/latest/nano-$NANO_VERSION.tar.xz"
EXPECTED_NCURSES_SHA256="355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11"
EXPECTED_NANO_SHA256="a9affc52c9596ee0682bcdd4ceb3c0b235eb221d83d733dfd9b0dff45897cb0d"
# Hash of the locally built payload; the prebuilt branch must not package an
# arbitrary blob (a stale or tampered binary would get a self-consistent
# .META/sha256 and every downstream check would vouch for it).
EXPECTED_PAYLOAD_SHA256="3944d2bb01693aa289717082f8a11e069c5ecde8ce5c39bc13df64f2134da5dc"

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

fetch_verified() {
    url="$1" tarball="$2" expected="$3"
    if [ -f "$tarball" ]; then
        actual="$(sha256sum "$tarball" | cut -d' ' -f1)"
        if [ "$actual" != "$expected" ]; then
            printf 'Checksum mismatch for %s, re-downloading...\n' "$tarball" >&2
            rm -f "$tarball"
        fi
    fi
    if [ ! -f "$tarball" ]; then
        printf 'Downloading %s...\n' "$url"
        curl -fSL --retry 3 --connect-timeout 15 -o "$tarball.part" "$url"
        mv "$tarball.part" "$tarball"
        actual="$(sha256sum "$tarball" | cut -d' ' -f1)"
        if [ "$actual" != "$expected" ]; then
            printf 'ERROR: Checksum mismatch for %s\nExpected: %s\nGot: %s\n' "$tarball" "$expected" "$actual" >&2
            rm -f "$tarball"
            exit 1
        fi
    fi
}

if [ -x "$PKG_DIR/x/usr/bin/nano" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt nano payload in %s/x\n' "$PKG_DIR"
    is_static_elf "$PKG_DIR/x/usr/bin/nano"
    actual_payload_sha256="$(sha256sum "$PKG_DIR/x/usr/bin/nano" | cut -d' ' -f1)"
    if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: prebuilt payload %s/x/usr/bin/nano sha256 mismatch\nExpected: %s\nGot: %s\nRerun with REBUILD=1 to rebuild it from the pinned sources.\n' \
            "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
        exit 1
    fi
    chmod 0755 "$PKG_DIR/x/usr/bin/nano"
    "$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
    exit 0
fi

mkdir -p "$CACHE_DIR" "$BUILD_ROOT"
fetch_verified "$NCURSES_URL" "$NCURSES_TARBALL" "$EXPECTED_NCURSES_SHA256"
fetch_verified "$NANO_URL" "$NANO_TARBALL" "$EXPECTED_NANO_SHA256"

# 1. Static ncurses (wide-char) into a private prefix
NCURSES_SRC="$BUILD_ROOT/ncurses-$NCURSES_VERSION"
NCURSES_PREFIX="$BUILD_ROOT/ncurses-install"
rm -rf "$NCURSES_SRC" "$NCURSES_PREFIX"
tar -xzf "$NCURSES_TARBALL" -C "$BUILD_ROOT"
cd "$NCURSES_SRC"
CC="musl-gcc -static" ./configure \
    --prefix="$NCURSES_PREFIX" \
    --without-shared \
    --without-debug \
    --enable-widec \
    --with-termlib \
    --disable-stripping \
    --without-manpages \
    --without-progs \
    --with-default-terminfo-dir=/usr/share/terminfo \
    --with-terminfo-dirs=/usr/share/terminfo
make -j"$(nproc)"
# Skip the full install: it writes the terminfo database to the host prefix.
make install.libs install.includes

# 2. nano against the private ncurses
NANO_SRC="$BUILD_ROOT/nano-$NANO_VERSION"
rm -rf "$NANO_SRC"
tar -xJf "$NANO_TARBALL" -C "$BUILD_ROOT"
cd "$NANO_SRC"
# musl-gcc hides the kernel headers; expose only linux/ and asm/ from the host.
KHEADERS="$BUILD_ROOT/kheaders"
mkdir -p "$KHEADERS"
ln -sfn /usr/include/linux "$KHEADERS/linux"
for asm in /usr/include/x86_64-linux-gnu/asm /usr/include/asm; do
    if [ -d "$asm" ]; then ln -sfn "$asm" "$KHEADERS/asm"; break; fi
done
CC="musl-gcc -static" \
CPPFLAGS="-I$NCURSES_PREFIX/include/ncursesw -I$NCURSES_PREFIX/include -I$KHEADERS" \
LDFLAGS="-static -L$NCURSES_PREFIX/lib" \
LIBS="-lncursesw -ltinfow" \
./configure \
    --prefix=/usr \
    --disable-nls
make -j"$(nproc)"

# 3. Install into $PKG_DIR/x
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin"
install -m 0755 src/nano "$PKG_DIR/x/usr/bin/nano"
if ! strip "$PKG_DIR/x/usr/bin/nano"; then
    printf 'ERROR: strip failed for nano payload\n' >&2
    exit 1
fi

# 4. Verify static ELF without dynamic INTERP
is_static_elf "$PKG_DIR/x/usr/bin/nano"

# 5. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
