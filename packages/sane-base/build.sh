#!/usr/bin/env bash
# Build the sane-base meta-package from generated .META metadata.
set -euo pipefail
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"
mkdir -p "$OUT_DIR" "$PKG_DIR/x"
"$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$OUT_DIR" --out "$PKG_DIR/.META" --check
"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
