#!/usr/bin/env bash
# Recipe to build vim package
#
# vim is a terminal editor: it needs a terminal library for $TERM handling.
# ncurses is not yet a separate S.A.N.E package, so this recipe builds a static
# wide-char ncurses from source into a private prefix (same approach as the
# less, nano and procps-ng recipes); when ncurses becomes a package, vim should
# depend on it instead of rebuilding it.
set -euo pipefail
# Fixed epoch so __DATE__/__TIME__ consumers are deterministic.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

VIM_VERSION=9.2.1559
VIM_DIRNAME="vim-$VIM_VERSION"
NCURSES_VERSION=6.6
TARBALL="$CACHE_DIR/vim-$VIM_VERSION.tar.gz"
# Package-specific cache name: the other editor recipes may repair or replace
# the shared ncurses download while this build reads it.
NCURSES_TARBALL="$CACHE_DIR/ncurses-vim-$NCURSES_VERSION.tar.gz"
URL="https://github.com/vim/vim/archive/refs/tags/v$VIM_VERSION.tar.gz"
NCURSES_URL="https://ftp.gnu.org/gnu/ncurses/ncurses-$NCURSES_VERSION.tar.gz"
EXPECTED_SHA256="4b56eb773002eb1c0b80505fecf21e1505880dceb03817572f0b33b578a20403"
EXPECTED_NCURSES_SHA256="355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11"
# Payload pin (tree hash with modes). The payload contains ELF output, so the
# hash is only valid in the reference environment (same policy agreed in
# PR #88): Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44. Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and the
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="31fbda0003fb14f087213234d3897ce1b708e4186304ea1ea0c5c7a2b7b11ba5"

# Runtime data shipped with the editor. Help pages, spell files, translations,
# tutorials, GUI-only assets and macro/tool/printer scripts are left out: they
# are large and not needed to edit files. All filetype/syntax/ftplugin/indent
# files and the bundled runtime packages (netrw, matchit, ...) stay.
VIM_RUNTIME_DIR=usr/share/vim/vim92
RUNTIME_SKIP="doc spell lang tutor macros print tools bitmaps icons"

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

# Deterministic aggregate hash of a payload tree: a manifest of file modes,
# file digests, symlink targets and directory entries, hashed once more. Any
# added, removed or changed entry (including a retargeted symlink or a mode
# change such as 0755 -> 0700) changes it.
payload_tree_sha256() {
    local tree="$1"
    (
        cd "$tree"
        {
            find . -type f -printf 'F %m %p\n' | LC_ALL=C sort
            find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
            find . -type l -printf 'L %m %p -> %l\n' | LC_ALL=C sort
            find . -type d -printf 'D %m %p\n' | LC_ALL=C sort
        } | sha256sum | cut -d' ' -f1
    )
}

verify_payload() {
    local tree="${1:-$PKG_DIR/x}"
    local f
    [ -f "$tree/usr/bin/vim" ] || {
        printf 'ERROR: vim payload missing in %s/usr/bin\n' "$tree" >&2
        return 1
    }
    is_static_elf "$tree/usr/bin/vim" || return 1
    # Only the editor, its man page and the runtime data may ship.
    while IFS= read -r -d '' f; do
        case "$f" in
            ./usr/bin/vim|./usr/share/man/man1/vim.1|./$VIM_RUNTIME_DIR/*) ;;
            *)
                printf 'ERROR: unexpected file in payload: %s\n' "$f" >&2
                return 1
                ;;
        esac
    done < <(cd "$tree" && find . -type f -print0)
    if [ -n "$(cd "$tree" && find . ! -type f ! -type d -print)" ]; then
        printf 'ERROR: unexpected non-file entries in payload\n' >&2
        return 1
    fi
    local actual
    actual="$(payload_tree_sha256 "$tree")"
    if [ "$actual" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: payload %s/x tree sha256 mismatch\nExpected: %s\nGot: %s\n' \
            "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual" >&2
        printf 'The pin is toolchain-specific (see the comment above): if the toolchain or the sources changed, update the pin in the PR instead of rebuilding again.\n' >&2
        return 1
    fi
}

fetch_verified() {
    local url="$1" tarball="$2" expected="$3" actual part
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

have_payload=0
[ -f "$PKG_DIR/x/usr/bin/vim" ] && have_payload=1

# Verify and package the SAME tree: an overlapping build could otherwise
# replace $PKG_DIR/x between the pin check and the packager's reads.
package_payload() {
    local snap rc=0
    snap="$(mktemp -d)"
    if ! cp -a "$PKG_DIR/x" "$snap/x" || ! cp -a "$PKG_DIR/.META" "$snap/.META"; then
        rm -rf "$snap"
        return 1
    fi
    if ! verify_payload "$snap/x"; then
        rm -rf "$snap"
        return 1
    fi
    "$REPO_ROOT/scripts/build-package.sh" --source "$snap" --output "$OUT_DIR" || rc=$?
    rm -rf "$snap"
    return $rc
}

if [ "$have_payload" = 1 ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt vim payload in %s/x\n' "$PKG_DIR"
    package_payload || { printf 'Rerun with REBUILD=1 to rebuild from the pinned sources; if the rebuild also mismatches, the toolchain or sources drifted and the pin needs an update.\n' >&2; exit 1; }
    exit 0
fi

mkdir -p "$CACHE_DIR" "$BUILD_ROOT"
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
fetch_verified "$NCURSES_URL" "$NCURSES_TARBALL" "$EXPECTED_NCURSES_SHA256"
fetch_verified "$URL" "$TARBALL" "$EXPECTED_SHA256"

# 1. Static ncurses (wide-char) into a private prefix.
# Package-specific build dirs: the other editor recipes use the same source
# name and concurrent runs would delete each other's inputs.
NCURSES_SRC="$BUILD_ROOT/ncurses-vim-$NCURSES_VERSION"
NCURSES_PREFIX="$BUILD_ROOT/ncurses-vim-install"
rm -rf "$NCURSES_SRC" "$NCURSES_PREFIX"
NCURSES_UNPACK="$BUILD_ROOT/ncurses-vim-unpack"
rm -rf "$NCURSES_UNPACK"
mkdir -p "$NCURSES_UNPACK"
tar -xzf "$NCURSES_TARBALL" -C "$NCURSES_UNPACK"
mv "$NCURSES_UNPACK/ncurses-$NCURSES_VERSION" "$NCURSES_SRC"
rmdir "$NCURSES_UNPACK" 2>/dev/null || rm -rf "$NCURSES_UNPACK"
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
    --with-terminfo-dirs=/usr/share/terminfo \
    --with-fallbacks="dumb,linux,xterm,xterm-256color,screen,screen-256color,tmux,tmux-256color,alacritty,kitty,foot,st-256color,vt100"
make -j"$(nproc)"
# Skip the full install: it writes the terminfo database to the host prefix.
make install.libs install.includes

# 2. vim against the private ncurses.
SRC_DIR="$BUILD_ROOT/$VIM_DIRNAME"
rm -rf "$SRC_DIR"
tar -xzf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"
CPPFLAGS="-I$NCURSES_PREFIX/include/ncursesw -I$NCURSES_PREFIX/include -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
CFLAGS="-O2" \
CC="musl-gcc -static" \
LDFLAGS="-static -L$NCURSES_PREFIX/lib" \
LIBS="-lncursesw -ltinfow" \
sh ./configure \
    --prefix=/usr \
    --with-features=huge \
    --disable-gui \
    --without-x \
    --disable-nls \
    --disable-selinux \
    --disable-xsmp \
    --disable-xsmp-interact \
    --disable-netbeans \
    --disable-channel \
    --disable-terminal \
    --disable-gpm \
    --disable-sysmouse \
    --disable-pythoninterp \
    --disable-python3interp \
    --disable-rubyinterp \
    --disable-luainterp \
    --disable-mzschemeinterp \
    --disable-perlinterp \
    --disable-tclinterp \
    --with-tlib=ncursesw \
    --with-compiledby="SANE Linux"
# vim embeds its compile and link flags in the :version string, so absolute
# paths here would make the binary depend on the checkout location. Compiles
# run from src/: the same ncurses prefix is addressed relative to it.
make -j"$(nproc)" \
    CPPFLAGS="-I../../ncurses-vim-install/include/ncursesw -I../../ncurses-vim-install/include -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
    LDFLAGS="-static -L../../ncurses-vim-install/lib -Wl,--as-needed"

# 3. Install into $PKG_DIR/x. BusyBox vi stays in /bin: vim is added alongside
#    it in /usr/bin, which PATH already prefers.
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin" "$PKG_DIR/x/usr/share/man/man1" \
    "$PKG_DIR/x/$VIM_RUNTIME_DIR"
install -m 0755 src/vim "$PKG_DIR/x/usr/bin/vim"
if ! strip "$PKG_DIR/x/usr/bin/vim"; then
    printf 'ERROR: strip failed for vim payload\n' >&2
    exit 1
fi
cp -a runtime/. "$PKG_DIR/x/$VIM_RUNTIME_DIR/"
for skip in $RUNTIME_SKIP; do
    rm -rf "${PKG_DIR:?}/x/$VIM_RUNTIME_DIR/$skip"
done
# GUI-only files at the runtime root (the terminal launcher vim.desktop and the
# terminal examples stay).
RUNTIME_SKIP_FILES="gvim.desktop gvimrc_example.vim hi16-action-make.png hi22-action-make.png vim16x16.gif vim16x16.png vim16x16.xpm vim16x16_png.h vim32x32.gif vim32x32.png vim32x32.xpm vim32x32_png.h vim48x48.gif vim48x48.png vim48x48.xpm vim48x48_png.h vimlogo.gif vimlogo.xpm"
for skip in $RUNTIME_SKIP_FILES; do
    rm -f "${PKG_DIR:?}/x/$VIM_RUNTIME_DIR/$skip"
done
# The man page lives in runtime/doc, which is not shipped as help text.
install -m 0644 runtime/doc/vim.1 "$PKG_DIR/x/usr/share/man/man1/vim.1"
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# 4. A rebuild must match the pin too: a drifted toolchain or an unintended
#    source/flags change must not silently ship different bytes. Packaging
#    runs on the same verified snapshot.
package_payload || exit 1
