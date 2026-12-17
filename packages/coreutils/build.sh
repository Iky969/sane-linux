#!/usr/bin/env bash
# Recipe to build GNU coreutils package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"
COREUTILS_VERSION=9.12
TARBALL="$CACHE_DIR/coreutils-$COREUTILS_VERSION.tar.xz"
URL="https://ftp.gnu.org/gnu/coreutils/coreutils-$COREUTILS_VERSION.tar.xz"
EXPECTED_SHA256="a480198559733e9b3da999e90543ac6f888a2caa544d8d664c5a1f17e528e210"
# Hash of the installed payload tree. The prebuilt branch must not package an
# arbitrary blob: a stale or tampered tree would get a self-consistent
# .META/sha256 and every downstream check would vouch for it.
EXPECTED_PAYLOAD_SHA256="98bfa517a72b348c8c2b786670c9ee4ea4d16de778d8aed3c6881ed1e0723760"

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
            find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
            find . -type l -printf 'L %p -> %l\n' | LC_ALL=C sort
            find . -type d -printf 'D %p\n' | LC_ALL=C sort
        } | sha256sum | cut -d' ' -f1
    )
}

if [ -d "$PKG_DIR/x/usr/bin" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt coreutils payload in %s/x\n' "$PKG_DIR"
    while IFS= read -r -d '' bin; do
        is_static_elf "$bin"
    done < <(find "$PKG_DIR/x/usr/bin" -type f -print0)
    actual_payload_sha256="$(payload_tree_sha256 "$PKG_DIR/x")"
    if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: prebuilt payload %s/x tree sha256 mismatch\nExpected: %s\nGot: %s\nRerun with REBUILD=1 to rebuild it from the pinned source.\n' \
            "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
        exit 1
    fi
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
SRC_DIR="$BUILD_ROOT/coreutils-$COREUTILS_VERSION"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
tar -xJf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# 3. Configure and compile statically against musl. libcap/libacl/libattr/libgmp
# are not available for musl here, so they are disabled explicitly rather than
# silently linking host glibc libraries. musl-gcc's include search path has no
# Linux kernel headers: -idirafter keeps musl libc headers first while making
# <linux/*.h> and <asm/*.h> resolvable from the host's kernel headers.
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
# coreutils' configure refuses to run as root unless this is set; root
# builds are normal in CI containers and in this build host.
if [ "$(id -u)" -eq 0 ]; then
    export FORCE_UNSAFE_CONFIGURE=1
fi
CPPFLAGS="${CPPFLAGS:+$CPPFLAGS }-idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
    CC="musl-gcc -static" LDFLAGS="-static" ./configure \
    --prefix=/usr \
    --bindir=/usr/bin \
    --mandir=/usr/share/man \
    --disable-nls \
    --disable-libcap \
    --disable-acl \
    --disable-xattr \
    --without-libgmp \
    --enable-no-install-program=stdbuf
make -j"$(nproc)"

# 4. Install into $PKG_DIR/x (stripped binaries only; docs and locales would
# bloat the payload and are not part of a runtime package). BusyBox applets stay
# in /bin: the GNU tools are added alongside them in /usr/bin.
rm -rf "$PKG_DIR/x"
make install-strip DESTDIR="$PKG_DIR/x"
rm -rf "$PKG_DIR/x/usr/share"
# SPM's path grammar rejects '[' in payload paths, so /usr/bin/[ is omitted;
# GNU /usr/bin/test and the BusyBox /bin/[ applet cover the same functionality.
rm -f "$PKG_DIR/x/usr/bin/["
# stdbuf is disabled at configure time; drop the helper directory if a future
# coreutils release installs it anyway.
rm -rf "$PKG_DIR/x/usr/libexec"

# 5. Verify every installed program is a static ELF without dynamic INTERP
while IFS= read -r -d '' bin; do
    is_static_elf "$bin"
done < <(find "$PKG_DIR/x/usr/bin" -type f -print0)

# 6. The freshly built tree must match the pin too: REBUILD=1 must not silently
# package a drifted toolchain or an unintended source/flags change.
actual_payload_sha256="$(payload_tree_sha256 "$PKG_DIR/x")"
if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
    printf 'ERROR: rebuilt payload %s/x tree sha256 mismatch\nExpected: %s\nGot: %s\nUpdate EXPECTED_PAYLOAD_SHA256 only for a deliberate source or flags change.\n' \
        "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
    exit 1
fi

# 7. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
