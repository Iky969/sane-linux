#!/usr/bin/env bash
# Recipe to build procps-ng package (ps, top, free, vmstat)
#
# procps-ng's top/watch need a curses library. ncurses is not yet a separate
# S.A.N.E package, so this recipe builds a static wide-char ncurses from source
# into a private prefix (same approach as the nano recipe); when ncurses becomes
# a package, procps-ng should depend on it instead of rebuilding it.
set -euo pipefail
# Fixed epoch so __DATE__/__TIME__ consumers are deterministic.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

PROCPS_VERSION=4.0.8
NCURSES_VERSION=6.6
TARBALL="$CACHE_DIR/procps-ng-$PROCPS_VERSION.tar.xz"
# Package-specific cache name: nano's recipe may repair/replace the shared
# ncurses download while this build reads it.
NCURSES_TARBALL="$CACHE_DIR/ncurses-procps-$NCURSES_VERSION.tar.gz"
URL="https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-$PROCPS_VERSION.tar.xz/download"
NCURSES_URL="https://ftp.gnu.org/gnu/ncurses/ncurses-$NCURSES_VERSION.tar.gz"
EXPECTED_SHA256="a809a371a568a35d7d827ab585061e0cea344b2967c3af864cfd3d3ba3c2d0b3"
EXPECTED_NCURSES_SHA256="355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11"
# Payload pin (tree hash with modes). The payload contains ELF output, so the
# hash is only valid in the reference environment (same policy agreed in
# PR #88): Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44. Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and the
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="804c83717dd56f906eec5088a060c9878942e062cc6c0fa064910bd14ce8d2bf"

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

PROGRAMS="ps top free vmstat"

# Where make leaves each program (ps and top live in subdirectories).
program_path() {
    case "$1" in
        ps) printf '%s\n' "$SRC_DIR/src/ps/pscommand" ;;
        top) printf '%s\n' "$SRC_DIR/src/top/top" ;;
        *) printf '%s\n' "$SRC_DIR/src/$1" ;;
    esac
}

verify_payload() {
    local tree="${1:-$PKG_DIR/x}"
    local f base bin
    # Only the four documented programs may ship, at their documented paths.
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        case "$f" in
            ./usr/share/man/man1/ps.1|./usr/share/man/man1/top.1|./usr/share/man/man1/free.1|./usr/share/man/man8/vmstat.8) continue ;;
        esac
        case " $PROGRAMS " in
            *" $base "*)
                if [ "$f" != "./usr/bin/$base" ]; then
                    printf 'ERROR: unexpected path in payload: %s\n' "$f" >&2
                    return 1
                fi
                ;;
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
    for bin in $PROGRAMS; do
        is_static_elf "$tree/usr/bin/$bin" || return 1
    done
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

have_payload=1
for bin in $PROGRAMS; do
    [ -f "$PKG_DIR/x/usr/bin/$bin" ] || have_payload=0
done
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
    printf 'Using prebuilt procps-ng payload in %s/x\n' "$PKG_DIR"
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

# 1. Static ncurses (wide-char) into a private prefix
# Package-specific ncurses build dirs: nano's recipe uses the same source
# name and the two would delete each other's inputs when built concurrently.
NCURSES_SRC="$BUILD_ROOT/ncurses-procps-$NCURSES_VERSION"
NCURSES_PREFIX="$BUILD_ROOT/ncurses-procps-install"
rm -rf "$NCURSES_SRC" "$NCURSES_PREFIX"
# Extract into a private directory first: the tarball's own top-level name is
# shared with nano's build and concurrent runs must not merge into it.
NCURSES_UNPACK="$BUILD_ROOT/ncurses-procps-unpack"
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

# 2. procps-ng against the private ncurses
SRC_DIR="$BUILD_ROOT/procps-ng-$PROCPS_VERSION"
rm -rf "$SRC_DIR"
tar -xJf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# musl-gcc hides the kernel headers: -idirafter keeps musl libc headers first.
# -ffile-prefix-map keeps the build path out of the binaries so the payload is
# reproducible from another worktree.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"
CPPFLAGS="-I$NCURSES_PREFIX/include/ncursesw -I$NCURSES_PREFIX/include -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
CFLAGS="-O2 -frandom-seed=procps-ng -ffile-prefix-map=$SRC_DIR=/procps-ng" \
CC="musl-gcc -static" \
LDFLAGS="-static -L$NCURSES_PREFIX/lib" \
LIBS="-lncursesw -ltinfow" \
NCURSES_CFLAGS="-I$NCURSES_PREFIX/include/ncursesw -I$NCURSES_PREFIX/include" \
NCURSES_LIBS="-L$NCURSES_PREFIX/lib -lncursesw -ltinfow" \
PKG_CONFIG="$PKG_DIR/pkg-config-noop.sh" \
./configure \
    --prefix=/usr \
    --bindir=/usr/bin \
    --sbindir=/usr/sbin \
    --mandir=/usr/share/man \
    --disable-nls \
    --disable-shared \
    --enable-static
# libtool treats a plain -static as "prefer static libraries" and still links
# dynamically: -all-static is the mode that passes -static to the compiler.
make -j"$(nproc)" LDFLAGS="-all-static -L$NCURSES_PREFIX/lib"

# 3. Install the subset into $PKG_DIR/x. BusyBox applets stay in /bin: procps
# tools are added alongside them in /usr/bin.
# Runtime note: top is a curses program and upstream calls
# setupterm("dumb", ...) even in batch mode, so it needs a terminfo entry for
# both modes. The common entries are compiled into this ncurses as built-in
# fallbacks (--with-fallbacks above) instead of bundling the database: nano
# already owns the common files and SPM rejects shared-file ownership, so a
# shared terminfo package is the right long-term owner.
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin"
for bin in $PROGRAMS; do
    bin_path="$(program_path "$bin")"
    [ -f "$bin_path" ] || { printf 'ERROR: %s was not built (%s)\n' "$bin" "$bin_path" >&2; exit 1; }
    install -m 0755 "$bin_path" "$PKG_DIR/x/usr/bin/$bin"
    if ! strip "$PKG_DIR/x/usr/bin/$bin"; then
        printf 'ERROR: strip failed for %s\n' "$bin" >&2
        exit 1
    fi
done
# Manual pages for the shipped programs: man-pages 6.20 does not provide
# ps/top/free/vmstat, so dropping them would lose them entirely.
mkdir -p "$PKG_DIR/x/usr/share/man/man1" "$PKG_DIR/x/usr/share/man/man8"
for page in ps.1 top.1 free.1; do
    [ -f "$SRC_DIR/man/$page" ] || { printf 'ERROR: man page missing: %s\n' "$page" >&2; exit 1; }
    install -m 0644 "$SRC_DIR/man/$page" "$PKG_DIR/x/usr/share/man/man1/$page"
done
[ -f "$SRC_DIR/man/vmstat.8" ] || { printf 'ERROR: man page missing: vmstat.8\n' >&2; exit 1; }
install -m 0644 "$SRC_DIR/man/vmstat.8" "$PKG_DIR/x/usr/share/man/man8/vmstat.8"
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# 4. A rebuild must match the pin too: a drifted toolchain or an unintended
#    source/flags change must not silently ship different bytes. Packaging
#    runs on the same verified snapshot.
package_payload || exit 1
