#!/usr/bin/env bash
# Recipe to build less package
#
# less is a terminal pager: it needs a terminal library for $TERM handling.
# ncurses is not yet a separate S.A.N.E package, so this recipe builds a static
# wide-char ncurses from source into a private prefix (same approach as the
# nano and procps-ng recipes); when ncurses becomes a package, less should
# depend on it instead of rebuilding it.
set -euo pipefail
# Fixed epoch so __DATE__/__TIME__ consumers are deterministic.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

LESS_VERSION=710
NCURSES_VERSION=6.6
TARBALL="$CACHE_DIR/less-$LESS_VERSION.tar.gz"
# Package-specific cache name: the nano/procps recipes may repair or replace
# the shared ncurses download while this build reads it.
NCURSES_TARBALL="$CACHE_DIR/ncurses-less-$NCURSES_VERSION.tar.gz"
URL="https://www.greenwoodsoftware.com/less/less-$LESS_VERSION.tar.gz"
NCURSES_URL="https://ftp.gnu.org/gnu/ncurses/ncurses-$NCURSES_VERSION.tar.gz"
EXPECTED_SHA256="d1008fb78dcae1323ddab664bcb352a61f022b1b131bd8018548e021d975ec7a"
EXPECTED_NCURSES_SHA256="355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11"
# Payload pin (tree hash with modes). The payload contains ELF output, so the
# hash is only valid in the reference environment (same policy agreed in
# PR #88): Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44. Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and the
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="8de5cf74cab62186ff0ce2e2fce70a4c7099220239e7000d9f56fa8354dab44a"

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
    [ -f "$tree/usr/bin/less" ] || {
        printf 'ERROR: less payload missing in %s/usr/bin\n' "$tree" >&2
        return 1
    }
    is_static_elf "$tree/usr/bin/less" || return 1
    # Only the pager and its manual page may ship.
    while IFS= read -r -d '' f; do
        case "$f" in
            ./usr/bin/less|./usr/share/man/man1/less.1) ;;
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
[ -f "$PKG_DIR/x/usr/bin/less" ] && have_payload=1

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
    printf 'Using prebuilt less payload in %s/x\n' "$PKG_DIR"
    package_payload || { printf 'Rerun with REBUILD=1 to rebuild from the pinned sources.\n' >&2; exit 1; }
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
# Package-specific build dirs: the nano and procps recipes use the same
# source name and concurrent runs would delete each other's inputs.
NCURSES_SRC="$BUILD_ROOT/ncurses-less-$NCURSES_VERSION"
NCURSES_PREFIX="$BUILD_ROOT/ncurses-less-install"
rm -rf "$NCURSES_SRC" "$NCURSES_PREFIX"
NCURSES_UNPACK="$BUILD_ROOT/ncurses-less-unpack"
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
    --with-fallbacks="dumb,linux,xterm,xterm-256color,screen,vt100,tmux"
make -j"$(nproc)"
# Skip the full install: it writes the terminfo database to the host prefix.
make install.libs install.includes

# 2. less against the private ncurses
SRC_DIR="$BUILD_ROOT/less-$LESS_VERSION"
rm -rf "$SRC_DIR"
tar -xzf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"
CPPFLAGS="-I$NCURSES_PREFIX/include/ncursesw -I$NCURSES_PREFIX/include -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
CFLAGS="-O2 -frandom-seed=less -ffile-prefix-map=$SRC_DIR=/less" \
CC="musl-gcc -static" \
LDFLAGS="-static -L$NCURSES_PREFIX/lib" \
LIBS="-lncursesw -ltinfow" \
sh ./configure \
    --prefix=/usr \
    --sysconfdir=/etc \
    --mandir=/usr/share/man \
    --with-regex=posix
make -j"$(nproc)"

# 3. Install into $PKG_DIR/x. BusyBox less stays in /bin: GNU less is added
#    alongside it in /usr/bin, which PATH already prefers.
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin" "$PKG_DIR/x/usr/share/man/man1"
install -m 0755 less "$PKG_DIR/x/usr/bin/less"
if ! strip "$PKG_DIR/x/usr/bin/less"; then
    printf 'ERROR: strip failed for less payload\n' >&2
    exit 1
fi
install -m 0644 less.man "$PKG_DIR/x/usr/share/man/man1/less.1"
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# 4. A rebuild must match the pin too: a drifted toolchain or an unintended
#    source/flags change must not silently ship different bytes. Packaging
#    runs on the same verified snapshot.
package_payload || exit 1
