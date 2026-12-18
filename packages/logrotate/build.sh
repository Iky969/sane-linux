#!/usr/bin/env bash
# Recipe to build logrotate package
#
# logrotate has no popt package yet, so this recipe builds a static popt from
# source into a private prefix (same pattern as nano's bundled ncurses). When
# popt becomes a SANE package, logrotate should depend on it instead.
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

LOGROTATE_VERSION=3.22.0
POPT_VERSION=1.19
LOGROTATE_TARBALL="$CACHE_DIR/logrotate-$LOGROTATE_VERSION.tar.xz"
POPT_TARBALL="$CACHE_DIR/popt-$POPT_VERSION.tar.gz"
LOGROTATE_URL="https://github.com/logrotate/logrotate/releases/download/$LOGROTATE_VERSION/logrotate-$LOGROTATE_VERSION.tar.xz"
POPT_URL="https://ftp.osuosl.org/pub/rpm/popt/releases/popt-1.x/popt-$POPT_VERSION.tar.gz"
EXPECTED_LOGROTATE_SHA256="42b4080ee99c9fb6a7d12d8e787637d057a635194e25971997eebbe8d5e57618"
EXPECTED_POPT_SHA256="c25a4838fc8e4c1c8aacb8bd620edb3084a3d63bf8987fdad3ca2758c63240f9"
# Hash of the installed payload tree. The prebuilt branch must not package an
# arbitrary blob: a stale or tampered tree would get a self-consistent
# .META/sha256 and every downstream check would vouch for it.
# Reference-environment pin (same policy agreed in PR #88): the payload contains
# ELF output, so the hash is only valid with the reference toolchain
# (Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44). Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and your
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="dd9a50eca35c1bead30129ddf72ee32d51a89ff372143b096fdc5cac7e90a8ac"

mkdir -p "$OUT_DIR"
# Later steps cd into the source tree: a relative output path would then land
# somewhere else (or be deleted by the next rebuild).
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

is_static_elf() {
    [ -x "$1" ] || {
        printf 'ERROR: payload program is not executable: %s\n' "$1" >&2
        return 1
    }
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

# Deterministic aggregate hash of a payload tree: a manifest of file digests,
# symlink targets and directory entries, hashed once more. Any added, removed
# or changed entry (including a retargeted symlink) changes it.
payload_tree_sha256() {
    local tree="$1"
    (
        cd "$tree"
        {
            find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
            find . -type l -printf 'L %p -> %l\n' | LC_ALL=C sort
            find . -type d -printf 'D %p\n' | LC_ALL=C sort
        } | sha256sum | cut -d' ' -f1
    )
}

verify_payload() {
    [ -x "$PKG_DIR/x/usr/sbin/logrotate" ] || {
        printf 'ERROR: logrotate payload missing in %s/x\n' "$PKG_DIR" >&2
        return 1
    }
    is_static_elf "$PKG_DIR/x/usr/sbin/logrotate" || return 1
    # Only the program and its two manual pages may ship.
    unexpected="$(cd "$PKG_DIR/x" && {
        find . -type f \
            ! -path './usr/sbin/logrotate' \
            ! -path './usr/share/man/man8/logrotate.8' \
            ! -path './usr/share/man/man5/logrotate.conf.5' -print
        find . ! -type f ! -type d -print
    })"
    if [ -n "$unexpected" ]; then
        printf 'ERROR: unexpected files in payload:\n%s\n' "$unexpected" >&2
        return 1
    fi
    actual_payload_sha256="$(payload_tree_sha256 "$PKG_DIR/x")"
    if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: payload pin mismatch\n' >&2
        printf '  expected %s\n  got      %s\n' "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
        printf 'Rerun with REBUILD=1 to rebuild from the pinned sources.\n' >&2
        return 1
    fi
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
        if ! curl -fSL --retry 3 --connect-timeout 15 --max-time 600 -o "$part" "$url"; then
            rm -f "$part"
            return 1
        fi
        mv "$part" "$tarball"
        actual="$(sha256sum "$tarball" | cut -d' ' -f1)"
        if [ "$actual" != "$expected" ]; then
            printf 'ERROR: Checksum mismatch for %s\nExpected: %s\nGot: %s\n' \
                "$tarball" "$expected" "$actual" >&2
            rm -f "$tarball"
            return 1
        fi
    fi
}

if [ -x "$PKG_DIR/x/usr/sbin/logrotate" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt logrotate payload in %s/x\n' "$PKG_DIR"
    verify_payload
    "$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
    exit 0
fi

mkdir -p "$CACHE_DIR" "$BUILD_ROOT"

# 1. Download and verify source tarballs
fetch_verified "$LOGROTATE_URL" "$LOGROTATE_TARBALL" "$EXPECTED_LOGROTATE_SHA256"
fetch_verified "$POPT_URL" "$POPT_TARBALL" "$EXPECTED_POPT_SHA256"

# 2. Build static popt into a private prefix
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
POPT_PREFIX="$BUILD_ROOT/popt-$POPT_VERSION-prefix"
POPT_SRC="$BUILD_ROOT/popt-$POPT_VERSION"
rm -rf "$POPT_SRC" "$POPT_PREFIX"
tar -xzf "$POPT_TARBALL" -C "$BUILD_ROOT"
cd "$POPT_SRC"
# sysconfdir must not inherit the private prefix: popt compiles its default
# config path into poptReadDefaultConfig(), so a prefix under the checkout
# would embed that absolute path in the binary and make the payload pin
# depend on where the repository is checked out.
CC="musl-gcc" CFLAGS="-O2" ./configure \
    --prefix="$POPT_PREFIX" \
    --sysconfdir=/etc \
    --disable-shared \
    --enable-static \
    --disable-nls
make -j"$(nproc)"
make install

# 3. Build logrotate statically against musl and the private popt
SRC_DIR="$BUILD_ROOT/logrotate-$LOGROTATE_VERSION"
rm -rf "$SRC_DIR"
tar -xJf "$LOGROTATE_TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"
CPPFLAGS="-I$POPT_PREFIX/include" \
    LDFLAGS="-static -L$POPT_PREFIX/lib" \
    CC="musl-gcc -static" \
    ./configure \
    --prefix=/usr \
    --sbindir=/usr/sbin \
    --mandir=/usr/share/man \
    --without-selinux \
    --without-acl
make -j"$(nproc)"
# glibc's strerror(EOPNOTSUPP) is "Operation not supported", musl's is
# "Not supported". Only that exact wording is aligned so the rest of test-0112
# (no hang on a FIFO, FIFO preserved) still runs on musl. The test keeps
# asserting an error message - this is not a relaxation to accept success.
sed -i 's/Operation not supported/Not supported/' test/test-0112.sh
make check

# 4. Install into $PKG_DIR/x (stripped binary + manual pages)
rm -rf "$PKG_DIR/x"
make install-strip DESTDIR="$PKG_DIR/x"

# 5. Verify payload shape and pin
verify_payload

# 6. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
