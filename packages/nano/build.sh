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
# Hash of the whole payload tree (file digests, symlink targets and directory
# entries). Checked on the prebuilt path AND after a rebuild: neither an
# arbitrary blob nor drifted build output may be packaged just because its
# .META/sha256 is self-consistent.
EXPECTED_PAYLOAD_SHA256="cb5645ee99f0856fb1f5028c9f87a75d14da64fe22b9f0112d25b7873e495285"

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

# Deterministic aggregate hash of a payload tree: any added, removed or
# changed entry (including a retargeted symlink) changes it.
payload_tree_sha256() {
    local tree="$1"
    (
        cd "$tree"
        {
            find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
            find . -type l -printf 'L %p -> %l\n' | LC_ALL=C sort
            find . -type d -printf 'D %p\n' | LC_ALL=C sort
        } | sha256sum | cut -d' ' -f1
    )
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
        # Private temp name: concurrent builds must not clobber each other's download.
        part="$(mktemp "${tarball}.part.XXXXXX")"
        if ! curl -fSL --retry 3 --connect-timeout 15 -o "$part" "$url"; then
            rm -f "$part"
            exit 1
        fi
        actual="$(sha256sum "$part" | cut -d' ' -f1)"
        if [ "$actual" != "$expected" ]; then
            printf 'ERROR: Checksum mismatch for %s\nExpected: %s\nGot: %s\n' "$url" "$expected" "$actual" >&2
            rm -f "$part"
            exit 1
        fi
        mv -f "$part" "$tarball"
    fi
}

if [ -x "$PKG_DIR/x/usr/bin/nano" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt nano payload in %s/x\n' "$PKG_DIR"
    is_static_elf "$PKG_DIR/x/usr/bin/nano"
    actual_payload_sha256="$(payload_tree_sha256 "$PKG_DIR/x")"
    if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: prebuilt payload %s/x tree sha256 mismatch\nExpected: %s\nGot: %s\nRerun with REBUILD=1 to rebuild it from the pinned sources.\n' \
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
# Host pkg-config would hand configure the host's -ltinfo instead of our
# private libtinfow.a (and could mix host ncurses into a musl-static binary):
# point it at the private prefix and give the flags explicitly.
PKG_CONFIG_LIBDIR="$NCURSES_PREFIX/lib/pkgconfig" \
NCURSESW_CFLAGS="-I$NCURSES_PREFIX/include/ncursesw" \
NCURSESW_LIBS="-lncursesw -ltinfow" \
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
is_static_elf "$PKG_DIR/x/usr/bin/nano"

# 3b. Terminal database: ncurses resolves $TERM from /usr/share/terminfo and a
#     minimal image has none, so the editor cannot start interactively.
TERMINFO_ENTRIES="ansi dumb linux screen screen-256color tmux tmux-256color vt100 xterm xterm-256color"
# Use the tic built from the pinned ncurses source: the host's tic version
# would leak into the terminfo payload and make the pin host-dependent.
TIC="$NCURSES_SRC/progs/tic"
[ -x "$TIC" ] || { printf 'ERROR: tic was not built from the pinned ncurses source\n' >&2; exit 1; }
TERMINFO_STAGE="$BUILD_ROOT/terminfo-stage"
rm -rf "$TERMINFO_STAGE"
mkdir -p "$TERMINFO_STAGE"
"$TIC" -x -o "$TERMINFO_STAGE" "$NCURSES_SRC/misc/terminfo.src"
for entry in $TERMINFO_ENTRIES; do
    src_entry="$(find "$TERMINFO_STAGE" -type f -name "$entry" | head -n1)"
    [ -n "$src_entry" ] || { printf 'ERROR: terminfo entry %s not found\n' "$entry" >&2; exit 1; }
    rel="${src_entry#"$TERMINFO_STAGE"/}"
    mkdir -p "$PKG_DIR/x/usr/share/terminfo/$(dirname "$rel")"
    cp "$src_entry" "$PKG_DIR/x/usr/share/terminfo/$rel"
done

# 4. A rebuild must match the pin too: a drifted toolchain or source must not
#    silently ship different bytes behind a self-consistent .META/sha256.
actual_payload_sha256="$(payload_tree_sha256 "$PKG_DIR/x")"
if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
    printf 'ERROR: rebuilt payload %s/x tree sha256 mismatch\nExpected: %s\nGot: %s\nUpdate EXPECTED_PAYLOAD_SHA256 only for a deliberate source or flags change.\n' \
        "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
    exit 1
fi

# 5. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
