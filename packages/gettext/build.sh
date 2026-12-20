#!/usr/bin/env bash
# Recipe to build the gettext package
#
# Ships the GNU gettext tools (gettext, ngettext, envsubst and the msg*
# toolchain + xgettext) as static musl binaries. Locale data is not shipped:
# musl supports only the C and C.UTF-8 locales natively, so glibc-style locale
# archives would be dead weight (a separate musl-locales package would own
# that, if ever wanted).
set -euo pipefail
# Fixed epoch so __DATE__/__TIME__ consumers are deterministic.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"

GETTEXT_VERSION=1.0
TARBALL="$CACHE_DIR/gettext-$GETTEXT_VERSION.tar.xz"
URL="https://ftp.gnu.org/gnu/gettext/gettext-$GETTEXT_VERSION.tar.xz"
EXPECTED_SHA256="71132a3fb71e68245b8f2ac4e9e97137d3e5c02f415636eb508ae607bc01add7"
# Payload pin (tree hash with modes). The payload contains ELF output, so the
# hash is only valid in the reference environment (same policy agreed in
# PR #88): Debian 13, gcc 14.2.0, musl 1.2.5, GNU ld 2.44. Another toolchain is
# deterministic too but yields other bytes: attach the actual hash and the
# toolchain versions to the PR and a maintainer updates the pin.
EXPECTED_PAYLOAD_SHA256="84616af18023d69794e490a37055d0f5dd4e0a4fa40a00874d3d30028d292e38"

# Tools shipped: the runtime programs and the PO/MO toolchain. Maintainer
# helper scripts (gettextize, autopoint, ...) and the LLM pretranslation tools
# (msgpre, spit) are left out.
SHIPPED_BINS="
gettext ngettext envsubst
msgattrib msgcat msgcmp msgcomm msgconv msgen msgexec msgfilter msgfmt
msggrep msginit msgmerge msgunfmt msguniq xgettext
"

mkdir -p "$OUT_DIR"
# Later steps cd into the source tree: a relative output path would then land
# somewhere else (or be deleted by the next rebuild).
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

# One build per package at a time: the payload dir ($PKG_DIR/x) and the staging
# dir are shared between invocations, so overlapping rebuilds would delete each
# other's trees. Fail fast instead of waiting.
mkdir -p "$BUILD_ROOT"
command -v flock >/dev/null 2>&1 || {
    printf 'ERROR: flock is required to serialize gettext builds\n' >&2
    exit 1
}
exec 9>"$BUILD_ROOT/gettext.lock"
flock -n 9 || {
    printf 'ERROR: another gettext build is running (lock %s)\n' "$BUILD_ROOT/gettext.lock" >&2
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
    local bin f
    for bin in $SHIPPED_BINS; do
        [ -f "$tree/usr/bin/$bin" ] || {
            printf 'ERROR: gettext payload missing %s/usr/bin/%s\n' "$tree" "$bin" >&2
            return 1
        }
        is_static_elf "$tree/usr/bin/$bin" || return 1
        [ -f "$tree/usr/share/man/man1/$bin.1" ] || {
            printf 'ERROR: gettext payload missing man page %s.1\n' "$bin" >&2
            return 1
        }
    done
    # Only the shipped tools and their manual pages may appear.
    while IFS= read -r -d '' f; do
        case "$f" in
            ./usr/bin/*|./usr/share/man/man1/*.1) ;;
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
[ -f "$PKG_DIR/x/usr/bin/msgfmt" ] && have_payload=1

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
    printf 'Using prebuilt gettext payload in %s/x\n' "$PKG_DIR"
    package_payload || { printf 'Rerun with REBUILD=1 to rebuild from the pinned sources; if the rebuild also mismatches, the toolchain or sources drifted and the pin needs an update.\n' >&2; exit 1; }
    exit 0
fi

mkdir -p "$CACHE_DIR" "$BUILD_ROOT"
command -v musl-gcc >/dev/null 2>&1 || {
    printf 'ERROR: musl-gcc is required for the static musl build\n' >&2
    exit 1
}
fetch_verified "$URL" "$TARBALL" "$EXPECTED_SHA256"

# Private source tree per invocation: a shared $BUILD_ROOT/gettext-<ver> would
# let a concurrent build rm -rf the tree another build is compiling in.
UNPACK_DIR="$(mktemp -d "$BUILD_ROOT/gettext-unpack.XXXXXX")"
tar -xJf "$TARBALL" -C "$UNPACK_DIR"
SRC_DIR="$UNPACK_DIR/gettext-$GETTEXT_VERSION"
cd "$SRC_DIR"

# -idirafter: musl-gcc does not search the host include dirs, but the kernel
# UAPI headers (linux/version.h) only exist there; musl's own headers stay first.
# -static-pie, not -static: libtool consumes a bare -static as its "prefer
# static libtool libraries" mode flag and never passes it to the compiler.
# musl's gcc specs handle -static-pie (rcrt1.o, no interpreter).
CC="musl-gcc" \
CFLAGS="-O2 -frandom-seed=gettext -ffile-prefix-map=$SRC_DIR=/gettext" \
CPPFLAGS="-idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu" \
LDFLAGS="-static-pie" \
./configure \
    --prefix=/usr \
    --mandir=/usr/share/man \
    --disable-shared \
    --enable-static \
    --disable-java \
    --disable-csharp \
    --disable-d \
    --disable-c++ \
    --disable-libasprintf \
    --disable-openmp \
    --disable-curses \
    --without-emacs \
    --without-git \
    --without-bzip2 \
    --without-xz \
    --disable-rpath \
    --disable-acl \
    --disable-xattr
make -j"$(nproc)"

# Stage the upstream install and curate: only the tools and their man pages.
STAGE="$(mktemp -d "$BUILD_ROOT/gettext-stage.XXXXXX")"
make install DESTDIR="$STAGE"

rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin" "$PKG_DIR/x/usr/share/man/man1"
for bin in $SHIPPED_BINS; do
    install -m 0755 "$STAGE/usr/bin/$bin" "$PKG_DIR/x/usr/bin/$bin"
    install -m 0644 "$STAGE/usr/share/man/man1/$bin.1" "$PKG_DIR/x/usr/share/man/man1/$bin.1"
done
find "$PKG_DIR/x/usr/bin" -type f -exec strip {} +
find "$PKG_DIR/x" -type d -exec chmod 0755 {} +
find "$PKG_DIR/x" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$PKG_DIR/x" -type f -perm -u+x -exec chmod 0755 {} +

# A rebuild must match the pin too: a drifted toolchain or an unintended
# source/flags change must not silently ship different bytes. Packaging runs
# on the same verified snapshot.
package_payload || exit 1
rm -rf "$STAGE"
