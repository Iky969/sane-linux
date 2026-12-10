#!/usr/bin/env bash
# Recipe to build ninit base package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

mkdir -p "$OUT_DIR" "$PKG_DIR/x/sbin" "$PKG_DIR/x/usr/bin" "$PKG_DIR/x/usr/share/ninit/services"

# When $REPO_ROOT/ninit.c is present, always compile fresh static binary.
# The flag set comes from the SAME source as the Makefile (scripts/ninit-cflags.sh):
# the package/release binary must never lose hardening the development binary has.
if [ -f "$REPO_ROOT/ninit.c" ]; then
    printf '==> Compiling fresh static ninit binary from source...\n'
    CC=${CC:-gcc}
    sh "$REPO_ROOT/scripts/ninit-cflags.sh" --check "$CC"
    read -r -a NINIT_CFLAGS <<< "$(sh "$REPO_ROOT/scripts/ninit-cflags.sh")"
    "$CC" "${NINIT_CFLAGS[@]}" "$REPO_ROOT/ninit.c" -o "$REPO_ROOT/ninit"
fi

[ -f "$REPO_ROOT/ninit" ] || { printf 'ERROR: ninit binary not found at %s\n' "$REPO_ROOT/ninit" >&2; exit 1; }

# Install into $PKG_DIR/x/sbin/init
install -m 0755 "$REPO_ROOT/ninit" "$PKG_DIR/x/sbin/init"
chmod 0755 "$PKG_DIR/x/sbin/poweroff" "$PKG_DIR/x/sbin/reboot" "$PKG_DIR/x/sbin/halt"
[ -f "$PKG_DIR/x/usr/bin/sane-ctl" ] && chmod 0755 "$PKG_DIR/x/usr/bin/sane-ctl"
[ -f "$PKG_DIR/x/usr/bin/sane-net" ] && chmod 0755 "$PKG_DIR/x/usr/bin/sane-net"
chmod 0644 "$PKG_DIR/x/usr/share/ninit/services/getty.service"

# Verify the init ELF is static or static-PIE.
# - PT_INTERP is always rejected: an ordinary dynamic executable needs it.
# - PT_DYNAMIC is accepted only for a static PIE: DF_1_PIE set and no
#   DT_NEEDED entries. A dynamic binary stripped of its interpreter still
#   declares its shared libraries through DT_NEEDED, and a plain shared
#   object has no DF_1_PIE, so both stay rejected.
init_bin="$PKG_DIR/x/sbin/init"
command -v readelf >/dev/null 2>&1 || {
    printf 'ERROR: readelf is required for static ELF verification\n' >&2
    exit 1
}
readelf -h "$init_bin" >/dev/null 2>&1 || {
    printf 'ERROR: %s is not a valid ELF binary\n' "$init_bin" >&2
    exit 1
}
# Capture program headers once and check readelf's exit status explicitly: a
# failed inspection must not read as "no INTERP/DYNAMIC found" (fail closed).
if ! init_phdr=$(readelf -lW "$init_bin" 2>/dev/null); then
    printf 'ERROR: readelf failed to inspect %s\n' "$init_bin" >&2
    exit 1
fi
if printf '%s\n' "$init_phdr" | grep -E -q '(^|[[:space:]])INTERP([[:space:]]|$)|PT_INTERP'; then
    printf 'ERROR: %s contains dynamic INTERP segment (must be statically linked)\n' "$init_bin" >&2
    exit 1
fi
if printf '%s\n' "$init_phdr" | grep -E -q '[[:space:]]DYNAMIC[[:space:]]'; then
    # Static PIE keeps DYNAMIC for self-relocation. Inspect the dynamic
    # section and fail closed if readelf cannot: a DT_NEEDED entry means an
    # ordinary dynamic dependency, not a static PIE.
    if ! init_dyn=$(readelf -dW "$init_bin" 2>/dev/null); then
        printf 'ERROR: readelf -d failed to inspect %s\n' "$init_bin" >&2
        exit 1
    fi
    if printf '%s\n' "$init_dyn" | grep -F -q '(NEEDED)'; then
        printf 'ERROR: %s has DT_NEEDED entries (dynamic dependencies; must be static or static-PIE)\n' "$init_bin" >&2
        exit 1
    fi
    # DF_1_PIE is the marker that separates a static PIE from another ET_DYN
    # payload (e.g. a shared object). glibc and musl static-PIE both set it.
    if ! printf '%s\n' "$init_dyn" | grep -E -q '\(FLAGS_1\).*PIE'; then
        printf 'ERROR: %s has a DYNAMIC segment but no DF_1_PIE (not a static PIE)\n' "$init_bin" >&2
        exit 1
    fi
    printf '==> %s is a static-PIE ELF (DYNAMIC without INTERP/NEEDED)\n' "$init_bin"
fi

"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR" --base
