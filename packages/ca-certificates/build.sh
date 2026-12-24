#!/usr/bin/env bash
# Recipe to build ca-certificates package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

# Pinned to the Mozilla CA bundle shipped by Ubuntu ca-certificates
# 20260816ubuntu0.26.04.2 (120 certificates). Both the prebuilt payload and a
# host copy must match this digest before a package is produced.
EXPECTED_SHA256="a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd"

verify_bundle() {
    local bundle="$1" actual
    [ -f "$bundle" ] || {
        printf 'ERROR: ca-certificates bundle not found: %s\n' "$bundle" >&2
        exit 1
    }
    command -v sha256sum >/dev/null 2>&1 || {
        printf 'ERROR: sha256sum is required to verify the ca-certificates bundle\n' >&2
        exit 1
    }
    actual="$(sha256sum "$bundle" | cut -d' ' -f1)"
    if [ "$actual" != "$EXPECTED_SHA256" ]; then
        printf 'ERROR: ca-certificates bundle checksum mismatch for %s\n' "$bundle" >&2
        printf '       expected %s (Ubuntu ca-certificates 20260816ubuntu0.26.04.2)\n' "$EXPECTED_SHA256" >&2
        printf '       actual   %s\n' "$actual" >&2
        exit 1
    fi
}

mkdir -p "$OUT_DIR"

if [ -f "$PKG_DIR/x/etc/ssl/certs/ca-certificates.crt" ] && [ "${REBUILD:-0}" != "1" ]; then
    verify_bundle "$PKG_DIR/x/etc/ssl/certs/ca-certificates.crt"
    printf 'Using prebuilt ca-certificates payload in %s/x\n' "$PKG_DIR"
    [ -L "$PKG_DIR/x/etc/ssl/cert.pem" ] || ln -sf certs/ca-certificates.crt "$PKG_DIR/x/etc/ssl/cert.pem"
    chmod -R u+rwX,go+rX "$PKG_DIR/x"
    "$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
    exit 0
fi

# Clean and recreate staging payload
rm -rf "$PKG_DIR/x"
mkdir -p "$PKG_DIR/x/etc/ssl/certs"

if [ -f "/etc/ssl/certs/ca-certificates.crt" ]; then
    cp -a /etc/ssl/certs/ca-certificates.crt "$PKG_DIR/x/etc/ssl/certs/ca-certificates.crt"
    verify_bundle "$PKG_DIR/x/etc/ssl/certs/ca-certificates.crt"
else
    printf 'ERROR: /etc/ssl/certs/ca-certificates.crt not found\n' >&2
    exit 1
fi

# Create relative symlink: cert.pem -> certs/ca-certificates.crt
ln -sf certs/ca-certificates.crt "$PKG_DIR/x/etc/ssl/cert.pem"

# Standardize permissions
chmod -R u+rwX,go+rX "$PKG_DIR/x"

"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR"
