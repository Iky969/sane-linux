#!/usr/bin/env bash
# Recipe to build the screen package
#
# Ships GNU Screen as a static musl binary. screen is a terminal multiplexer:
# it needs a terminal library for $TERM handling. ncurses is not yet a separate
# S.A.N.E package, so this recipe builds a static wide-char ncurses from source
# into a private prefix (same approach as the less, nano, procps-ng and vim
# recipes); when ncurses becomes a package, screen should depend on it instead
# of rebuilding it.
set -euo pipefail
# Fixed epoch so BUILD_DATE (embedded in the version string) and
# __DATE__/__TIME__ consumers are deterministic.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

SCREEN_VERSION=5.0.3
NCURSES_VERSION=6.6
TARBALL="$CACHE_DIR/screen-$SCREEN_VERSION.tar.gz"
# Package-specific cache name: the other recipes may repair or replace the
# shared ncurses download while this build reads it.
NCURSES_TARBALL="$CACHE_DIR/ncurses-screen-$NCURSES_VERSION.tar.gz"
URL="https://ftp.gnu.org/gnu/screen/screen-$SCREEN_VERSION.tar.gz"
NCURSES_URL="https://ftp.gnu.org/gnu/ncurses/ncurses-$NCURSES_VERSION.tar.gz"
EXPECTED_SHA256="941c98ffecdca4bff4bbd1cd6f08fbd18967353affc46521040a999dafbd39a2"
EXPECTED_NCURSES_SHA256="355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11"
# Payload pin (tree hash with modes). The payload contains ELF output, so the
# hash is only valid in the reference environment (same policy agreed in
# PR #88): Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44. Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and the
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="9241a9ae00aa5971485a336402bcce9b071dacf0ecc0a3ceb581f3ad1a5030f8"

# upstream `make install_bin` copies exactly the two-character tables.
ENCODING_FILES="01 02 03 04 18 19 a1 a3 bf c2 c3 c4 c6 c7 c8 cc cd d6"

mkdir -p "$OUT_DIR"
# Later steps cd into the source tree: a relative output path would then land
# somewhere else (or be deleted by the next rebuild).
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

# One build per package at a time: the payload dir ($PKG_DIR/x) and the staging
# dir are shared between invocations, so overlapping rebuilds would delete
# each other's trees. Fail fast instead of waiting.
mkdir -p "$BUILD_ROOT"
command -v flock >/dev/null 2>&1 || {
    printf 'ERROR: flock is required to serialize screen builds\n' >&2
    exit 1
}
exec 9>"$BUILD_ROOT/screen.lock"
flock -n 9 || {
    printf 'ERROR: another screen build is running (lock %s)\n' "$BUILD_ROOT/screen.lock" >&2
    exit 1
}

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
    local f rel
    [ -f "$tree/usr/bin/screen" ] || {
        printf 'ERROR: screen payload missing %s/usr/bin/screen\n' "$tree" >&2
        return 1
    }
    is_static_elf "$tree/usr/bin/screen" || return 1
    [ -f "$tree/usr/share/man/man1/screen.1" ] || {
        printf 'ERROR: screen payload missing usr/share/man/man1/screen.1\n' >&2
        return 1
    }
    for rel in $ENCODING_FILES; do
        [ -f "$tree/usr/share/screen/utf8encodings/$rel" ] || {
            printf 'ERROR: screen payload missing utf8encodings/%s\n' "$rel" >&2
            return 1
        }
    done
    # Only the multiplexer, its manual page and the UTF-8 tables may appear.
    while IFS= read -r -d '' f; do
        case "$f" in
            ./usr/bin/screen|./usr/share/man/man1/screen.1|./usr/share/screen/utf8encodings/*) ;;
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
        # --max-time bounds the whole transfer: a stalled download that keeps
        # trickling data would otherwise hang the build forever.
        if ! curl -fSL --retry 3 --connect-timeout 15 --max-time 900 -o "$part" "$url"; then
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
[ -f "$PKG_DIR/x/usr/bin/screen" ] && have_payload=1

# Verify and package the SAME tree: an overlapping build could otherwise
# replace $PKG_DIR/x between the pin check and the packager's reads.
package_payload() {
    local snap tmpout archive rc=0
    # Both callers invoke this in an OR list (set -e disabled): guard the
    # allocations so an empty path can never make cp write toward /x.
    snap="$(mktemp -d)" || return 1
    tmpout="$(mktemp -d)" || { rm -rf "$snap"; return 1; }
    if ! cp -a "$PKG_DIR/x" "$snap/x" || ! cp -a "$PKG_DIR/.META" "$snap/.META"; then
        rm -rf "$snap" "$tmpout"
        return 1
    fi
    if ! verify_payload "$snap/x"; then
        rm -rf "$snap" "$tmpout"
        return 1
    fi
    # Pack into a private directory and only publish the archive after the
    # packager succeeded: a failed or interrupted build never leaves a partial
    # archive under the final name, and never replaces the previous one.
    "$REPO_ROOT/scripts/build-package.sh" --source "$snap" --output "$tmpout" || rc=$?
    rm -rf "$snap"
    if [ "$rc" -ne 0 ]; then
        rm -rf "$tmpout"
        return "$rc"
    fi
    for archive in "$tmpout"/*; do
        [ -f "$archive" ] || continue
        mv -f "$archive" "$OUT_DIR/" || rc=1
        [ "$rc" -ne 0 ] || printf 'Built %s\n' "$OUT_DIR/$(basename "$archive")"
    done
    rm -rf "$tmpout"
    return "$rc"
}

if [ "$have_payload" = 1 ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt screen payload in %s/x\n' "$PKG_DIR"
    package_payload || { printf 'Rerun with REBUILD=1 to rebuild from the pinned sources; if the rebuild also mismatches, the toolchain or sources drifted and the pin needs an update.\n' >&2; exit 1; }
    exit 0
fi

mkdir -p "$CACHE_DIR" "$BUILD_ROOT"
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
command -v strip >/dev/null 2>&1 || {
    printf 'ERROR: strip is required to trim the screen payload\n' >&2
    exit 1
}
fetch_verified "$NCURSES_URL" "$NCURSES_TARBALL" "$EXPECTED_NCURSES_SHA256"
fetch_verified "$URL" "$TARBALL" "$EXPECTED_SHA256"

# 1. Static ncurses (wide-char) into a private prefix.
# Package-specific build dirs: other recipes use the same source name and
# concurrent runs would delete each other's inputs.
NCURSES_SRC="$BUILD_ROOT/ncurses-screen-$NCURSES_VERSION"
NCURSES_PREFIX="$BUILD_ROOT/ncurses-screen-install"
rm -rf "$NCURSES_SRC" "$NCURSES_PREFIX"
NCURSES_UNPACK="$(mktemp -d "$BUILD_ROOT/ncurses-screen-unpack.XXXXXX")"
tar -xzf "$NCURSES_TARBALL" -C "$NCURSES_UNPACK"
mv "$NCURSES_UNPACK/ncurses-$NCURSES_VERSION" "$NCURSES_SRC"
rm -rf "$NCURSES_UNPACK"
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
    --with-fallbacks="ansi,dumb,linux,screen,screen-256color,tmux,tmux-256color,vt100,xterm,xterm-256color"
make -j"$(nproc)"
# Skip the full install: it writes the terminfo database to the host prefix.
make install.libs install.includes

# 2. screen against the private ncurses.
# Private source tree per invocation: a shared $BUILD_ROOT/screen-<ver> would
# let a concurrent build rm -rf the tree another build is compiling in.
SCREEN_UNPACK="$(mktemp -d "$BUILD_ROOT/screen-unpack.XXXXXX")"
tar -xzf "$TARBALL" -C "$SCREEN_UNPACK"
SRC_DIR="$SCREEN_UNPACK/screen-$SCREEN_VERSION"
cd "$SRC_DIR"
# PAM (needs libpam), utmp (needs utmpx updates) and telnet are disabled: the
# static payload stays self-contained. The socket dir stays per-user
# ($HOME/.screen), so no setuid bit is shipped either.
CPPFLAGS="-I$NCURSES_PREFIX/include/ncursesw -I$NCURSES_PREFIX/include -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
CFLAGS="-O2 -frandom-seed=screen -ffile-prefix-map=$SRC_DIR=/screen" \
CC="musl-gcc -static" \
LDFLAGS="-static -L$NCURSES_PREFIX/lib" \
LIBS="-lncursesw -ltinfow" \
./configure \
    --prefix=/usr \
    --mandir=/usr/share/man \
    --disable-pam \
    --disable-utmp \
    --disable-telnet \
    --disable-socket-dir \
    --with-system_screenrc=/etc/screenrc
make -j"$(nproc)"

# 3. Install into $PKG_DIR/x. BusyBox stays untouched: screen is a new tool,
#    not a replacement applet.
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin" \
         "$PKG_DIR/x/usr/share/man/man1" \
         "$PKG_DIR/x/usr/share/screen/utf8encodings"
install -m 0755 screen "$PKG_DIR/x/usr/bin/screen"
if ! strip "$PKG_DIR/x/usr/bin/screen"; then
    printf 'ERROR: strip failed for screen payload\n' >&2
    exit 1
fi
install -m 0644 doc/screen.1 "$PKG_DIR/x/usr/share/man/man1/screen.1"
for rel in $ENCODING_FILES; do
    install -m 0644 "utf8encodings/$rel" "$PKG_DIR/x/usr/share/screen/utf8encodings/$rel"
done
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# 4. A rebuild must match the pin too: a drifted toolchain or an unintended
#    source/flags change must not silently ship different bytes. Packaging
#    runs on the same verified snapshot.
package_payload || exit 1
rm -rf "$SCREEN_UNPACK"
