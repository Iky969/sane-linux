#!/usr/bin/env bash
# Recipe to build the spm package (the package manager itself)
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

mkdir -p "$OUT_DIR"

# spm is a POSIX sh script: install it as-is (no compile step).
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin" "$PKG_DIR/x/usr/libexec"
install -m 0755 "$REPO_ROOT/scripts/spm" "$PKG_DIR/x/usr/bin/spm"
sh -n "$PKG_DIR/x/usr/bin/spm"

# spm-fsync is the tiny durability barrier helper invoked by spm before/after
# rename/unlink commit points. Build it statically so it also runs inside the
# minimal target rootfs without a dynamic loader.
CC="${CC:-cc}"
"$CC" -O2 -Wall -Wextra -Werror -std=c11 -static \
    -Wl,--build-id=none \
    "$PKG_DIR/spm-fsync.c" -o "$PKG_DIR/x/usr/libexec/spm-fsync"
chmod 0755 "$PKG_DIR/x/usr/libexec/spm-fsync"

# spm-resolve is the dependency grammar, version comparator and pure resolver
# helper (issue #123). Static so it runs in the minimal target rootfs too.
"$CC" -O2 -Wall -Wextra -Werror -std=c11 -static \
    -Wl,--build-id=none \
    "$PKG_DIR/spm-resolve.c" -o "$PKG_DIR/x/usr/libexec/spm-resolve"
chmod 0755 "$PKG_DIR/x/usr/libexec/spm-resolve"

"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
