#!/usr/bin/env bash
# Recipe to build man-pages package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

CACHE_DIR="$REPO_ROOT/distro/cache"
BUILD_ROOT="$REPO_ROOT/distro/build"
MAN_PAGES_VERSION=6.20
TARBALL="$CACHE_DIR/man-pages-$MAN_PAGES_VERSION.tar.xz"
URL="https://www.kernel.org/pub/linux/docs/man-pages/man-pages-$MAN_PAGES_VERSION.tar.xz"
EXPECTED_SHA256="180f0d16a2142dd9671760ac0afeadcc25e861f695eb420293e1206a87ca083f"
# Hash of the installed payload tree (paths relative to x/, sorted). Pinning it
# means the prebuilt branch cannot package an arbitrary blob: a stale or
# tampered tree would otherwise get a self-consistent .META/sha256 and every
# downstream check would vouch for it.
EXPECTED_PAYLOAD_SHA256="f1963aea6f941c7ee9bf76981cc1b9b15e5b004e7e31cc10cce3363d907e7baa"

mkdir -p "$OUT_DIR"
# Later steps cd into the source tree: a relative output path would then land
# somewhere else (or be deleted by the next rebuild).
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

payload_tree_sha256() {
    (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}

# man-pages is documentation only: fail loudly if the payload ever grows a
# symlink or a binary instead of silently shipping something unexpected.
check_payload_shape() {
    local file magic
    local LC_ALL=C
    if [ -n "$(find "$PKG_DIR/x" -type l -print -quit)" ]; then
        printf 'ERROR: man-pages payload must not contain symlinks\n' >&2
        return 1
    fi
    while IFS= read -r -d '' file; do
        magic=""
        IFS= read -r -N 4 magic < "$file" || true
        if [ "$magic" = $'\177ELF' ]; then
            printf 'ERROR: man-pages payload is documentation only, found ELF: %s\n' "$file" >&2
            return 1
        fi
    done < <(find "$PKG_DIR/x" -type f -print0)
}

if [ -d "$PKG_DIR/x/usr/share/man" ] && [ "${REBUILD:-0}" != "1" ]; then
    printf 'Using prebuilt man-pages payload in %s/x\n' "$PKG_DIR"
    check_payload_shape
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
SRC_DIR="$BUILD_ROOT/man-pages-$MAN_PAGES_VERSION"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
tar -xJf "$TARBALL" -C "$BUILD_ROOT"
cd "$SRC_DIR"

# 3. Install the manual pages into the staging payload.
# `install-man` only: the upstream `install` target also ships maintainer
# helper scripts to /usr/bin (diffman-git, grepc, pdfman, ...), which are
# build-time tooling, not system documentation.
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x"
make -R install-man DESTDIR="$PKG_DIR/x" prefix=/usr

# spm only stores payload paths matching ^[a-zA-Z0-9._/+-]+$ (see
# validate_manifest_entry in scripts/spm). man-pages ships three man3attr
# pages named gnu::format, gnu::warning and gnu::aligned; drop them instead
# of renaming, because man(1) looks pages up by their exact file name.
page_list="$(mktemp "${TMPDIR:-/tmp}/man-pages-list.XXXXXX")"
find "$PKG_DIR/x" -type f > "$page_list"
while IFS= read -r file; do
    rel="${file#"$PKG_DIR/x/"}"
    if ! printf '%s\n' "$rel" | grep -qE '^[a-zA-Z0-9._/+-]+$'; then
        printf 'Dropping page that spm cannot store (path charset): %s\n' "$rel"
        rm -f "$file"
    fi
done < "$page_list"
rm -f "$page_list"

# 4. Verify the payload shape and pin its content hash
[ "$(find "$PKG_DIR/x" -type f | wc -l)" -gt 0 ] || {
    printf 'ERROR: man-pages install produced an empty payload\n' >&2
    exit 1
}
check_payload_shape
actual_payload_sha256="$(payload_tree_sha256 "$PKG_DIR/x")"
if [ "$actual_payload_sha256" != "$EXPECTED_PAYLOAD_SHA256" ]; then
    printf 'ERROR: payload tree sha256 mismatch\nExpected: %s\nGot: %s\n' \
        "$EXPECTED_PAYLOAD_SHA256" "$actual_payload_sha256" >&2
    exit 1
fi

# 5. Package
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
