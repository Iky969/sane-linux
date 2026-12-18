#!/usr/bin/env bash
# Recipe to build kbd package (console tools: loadkeys, setfont, ...)
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"
KBD_VERSION=2.9.0
TARBALL="$CACHE_DIR/kbd-$KBD_VERSION.tar.xz"
URL="https://www.kernel.org/pub/linux/utils/kbd/kbd-$KBD_VERSION.tar.xz"
EXPECTED_SHA256="fb3197f17a99eb44d22a3a1a71f755f9622dd963e66acfdea1a45120951b02ed"
# Hash of the installed payload tree. The prebuilt branch must not package an
# arbitrary blob: a stale or tampered tree would get a self-consistent
# .META/sha256 and every downstream check would vouch for it.
# Reference-environment pin (same policy agreed in PR #88): the payload contains
# ELF output, so the hash is only valid with the reference toolchain
# (Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44). Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and your
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="83b3251702318d3fee4f20c3b3a4ef8a3fc1e5bd301e4963e1edab5aa1d97b95"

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

# Every installed program in x/usr/bin must be either a static ELF or a
# shebang script (kbd also installs unicode_start/unicode_stop shell scripts).
verify_payload_programs() {
    local bin magic
    while IFS= read -r -d '' bin; do
        magic="$(head -c 2 "$bin" 2>/dev/null || true)"
        if [ "$magic" = "#!" ]; then
            [ -x "$bin" ] || {
                printf 'ERROR: payload script is not executable: %s\n' "$bin" >&2
                return 1
            }
            continue
        fi
        if LC_ALL=C readelf -h "$bin" >/dev/null 2>&1; then
            is_static_elf "$bin" || return 1
        else
            printf 'ERROR: payload program is neither ELF nor a script: %s\n' "$bin" >&2
            return 1
        fi
    done < <(find "$PKG_DIR/x/usr/bin" -type f -print0)
}

if [ -d "$PKG_DIR/x/usr/bin" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt kbd payload in %s/x\n' "$PKG_DIR"
    verify_payload_programs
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
SRC_DIR="$BUILD_ROOT/kbd-$KBD_VERSION"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
tar -xJf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# 3. Configure and compile statically against musl. vlock is disabled (it wants
# PAM), the test suite needs libcheck, and font/keymap compression is disabled
# so loadkeys/setfont can read the data files without zlib/gzip support.
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
# musl-gcc's include search path has no Linux kernel headers: -idirafter keeps
# musl libc headers first while making <linux/*.h> and <asm/*.h> resolvable from
# the host's kernel headers.
CPPFLAGS="${CPPFLAGS:+$CPPFLAGS }-idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
PKG_CONFIG="$PKG_DIR/pkg-config-noop.sh" \
CC="musl-gcc -static" LDFLAGS="-static" ./configure \
    --prefix=/usr \
    --bindir=/usr/bin \
    --mandir=/usr/share/man \
    --disable-nls \
    --disable-vlock \
    --disable-tests \
    --disable-compress
# libtool consumes plain -static tokens from the link line (it means "prefer
# static libtool libraries"), which silently produced dynamic musl PIEs. Its
# own -all-static mode is the one that actually passes -static to the compiler,
# so it is applied at link time only (configure's probe links keep -static).
make -j"$(nproc)" LDFLAGS="-all-static"

# 4. Install into $PKG_DIR/x. BusyBox applets stay in /bin: kbd is added
# alongside them in /usr/bin.
rm -rf "$PKG_DIR/x"
make install DESTDIR="$PKG_DIR/x"
# Keep the kbd manual pages: man-pages 6.20 does not ship loadkeys/setfont/
# dumpkeys/showkey/kbd_mode, so dropping them would lose them entirely.
# Normalize modes so the payload (and its hash) is independent of the build
# umask: directories 0755, data files 0644, programs/scripts 0755.
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# 5. Strip and verify every installed program is a static ELF without INTERP
# (scripts are left untouched).
while IFS= read -r -d '' bin; do
    if LC_ALL=C readelf -h "$bin" >/dev/null 2>&1; then
        strip "$bin"
    fi
done < <(find "$PKG_DIR/x/usr/bin" -type f -print0)
verify_payload_programs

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
