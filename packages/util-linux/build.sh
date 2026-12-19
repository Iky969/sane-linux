#!/usr/bin/env bash
# Recipe to build util-linux package (subset: mount, blkid, lsblk, agetty)
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

UTIL_LINUX_VERSION=2.42.4
TARBALL="$CACHE_DIR/util-linux-$UTIL_LINUX_VERSION.tar.xz"
URL="https://cdn.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-$UTIL_LINUX_VERSION.tar.xz"
EXPECTED_SHA256="fbd62a100ab7bb8746ba0661255c3c48185b1e9021507c624da01fbc696330ec"
# Reference-environment pin (same policy agreed in PR #88): ELF output depends
# on the toolchain (Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44).
EXPECTED_PAYLOAD_SHA256="eb9d0ae401e0200a66f23f8c326a1e8b47077748f2e4f6963ff3930ddba65abf"

mkdir -p "$OUT_DIR"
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

# Aggregate tree hash including modes: a mode change must change the pin.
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
    local unexpected bin
    unexpected="$(cd "$PKG_DIR/x" && find . -type f ! -path './usr/bin/*' -print)"
    [ -z "$unexpected" ] || { printf 'ERROR: unexpected files in payload:\n%s\n' "$unexpected" >&2; return 1; }
    for bin in "$PKG_DIR"/x/usr/bin/*; do
        is_static_elf "$bin" || return 1
    done
    local actual
    actual="$(payload_tree_sha256 "$PKG_DIR/x")"
    if [ "$actual" != "$EXPECTED_PAYLOAD_SHA256" ]; then
        printf 'ERROR: payload %s/x tree sha256 mismatch\nExpected: %s\nGot: %s\n' \
            "$PKG_DIR" "$EXPECTED_PAYLOAD_SHA256" "$actual" >&2
        return 1
    fi
}

if [ -d "$PKG_DIR/x/usr/bin" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt util-linux payload in %s/x\n' "$PKG_DIR"
    verify_payload || { printf 'Rerun with REBUILD=1 to rebuild from the pinned source.\n' >&2; exit 1; }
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
SRC_DIR="$BUILD_ROOT/util-linux-$UTIL_LINUX_VERSION"
rm -rf "$SRC_DIR"
tar -xJf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# 3. Configure and compile statically against musl.
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
# musl-gcc hides the kernel headers: -idirafter keeps musl libc headers first.
# Reproducible flags: the build path must not leak into the binaries, otherwise
# the same source built in another worktree yields another hash.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"
CPPFLAGS="${CPPFLAGS:+$CPPFLAGS }-idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
CFLAGS="-O2 -frandom-seed=util-linux -ffile-prefix-map=$SRC_DIR=/util-linux" \
CC="musl-gcc -static" LDFLAGS="-static" ./configure \
    --prefix=/usr \
    --bindir=/usr/bin \
    --sbindir=/usr/sbin \
    --mandir=/usr/share/man \
    --disable-shared \
    --enable-static \
    --disable-nls \
    --disable-all-programs \
    --enable-libblkid \
    --enable-libmount \
    --enable-libsmartcols \
    --enable-blkid \
    --enable-lsblk \
    --enable-mount \
    --enable-agetty \
    --without-python \
    --without-systemd \
    --without-udev \
    --without-tinfo
# libtool treats a plain -static as "prefer static libraries" and still links
# dynamically: -all-static is the mode that passes -static to the compiler.
make -j"$(nproc)" LDFLAGS="-all-static"

# 4. Install the subset into $PKG_DIR/x
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin"
for bin in blkid lsblk mount agetty; do
    install -m 0755 "$SRC_DIR/$bin" "$PKG_DIR/x/usr/bin/$bin"
    if ! strip "$PKG_DIR/x/usr/bin/$bin"; then
        printf 'ERROR: strip failed for %s\n' "$bin" >&2
        exit 1
    fi
done
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# 5. Verify the rebuilt payload against the pin too.
verify_payload || exit 1

# 6. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
