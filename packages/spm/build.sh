#!/usr/bin/env bash
# Recipe to build the spm package (the package manager itself)
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

mkdir -p "$OUT_DIR"

# spm is a POSIX sh script: install it as-is (no compile step).
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/usr/bin"
install -m 0755 "$REPO_ROOT/scripts/spm" "$PKG_DIR/x/usr/bin/spm"
sh -n "$PKG_DIR/x/usr/bin/spm"

"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
