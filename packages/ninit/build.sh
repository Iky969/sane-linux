#!/usr/bin/env bash
# Recipe to build ninit base package
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

# Provenance of the published prebuilt ninit payload. A binary with this exact
# digest keeps the prebuilt metadata; any other binary is a build-host rebuild
# and must record the actual build-host glibc version and source in the
# .META/glibc-provenance sidecar (validated by scripts/check-license-artifacts.py).
PREBUILT_SHA256="dcf7b220fec34d5020dd2a7e778014079d65507a275c5ba722db42270e5e5838"
PREBUILT_GLIBC_VERSION="2.43-2ubuntu2.9"
PREBUILT_GLIBC_DISTRO="ubuntu-26.04"
PREBUILT_GLIBC_SOURCE_PACKAGE="glibc"
PREBUILT_GLIBC_SOURCE_VERSION="2.43-2ubuntu2.9"
PREBUILT_GLIBC_SOURCE="https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9"
PREBUILT_COMPILER="GCC: (Ubuntu 15.2.0-16ubuntu1) 15.2.0"

PROV_TMP=""
cleanup_provenance_tmp() {
    [ -z "$PROV_TMP" ] || rm -f "$PROV_TMP"
}
trap cleanup_provenance_tmp EXIT

detect_host_glibc() {
    local os_id="" version_id="" pkg_version="" source_pkg="" source_version=""
    if [ -r /etc/os-release ]; then
        os_id="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | head -n1 | tr -d '"' | tr -d "'")"
        version_id="$(sed -n 's/^VERSION_ID=//p' /etc/os-release 2>/dev/null | head -n1 | tr -d '"' | tr -d "'")"
    fi
    if command -v dpkg-query >/dev/null 2>&1; then
        pkg_version="$(dpkg-query -W -f='${Version}' libc6 2>/dev/null || true)"
        source_pkg="$(dpkg-query -W -f='${source:Package}' libc6 2>/dev/null || true)"
        source_version="$(dpkg-query -W -f='${source:Version}' libc6 2>/dev/null || true)"
    fi
    if [ -z "$pkg_version" ]; then
        pkg_version="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)"
    fi
    [ -n "$pkg_version" ] || {
        printf 'ERROR: cannot determine build-host glibc version\n' >&2
        exit 1
    }
    [ -n "$source_pkg" ] || source_pkg="glibc"
    [ -n "$source_version" ] || source_version="$pkg_version"
    HOST_GLIBC_VERSION="$pkg_version"
    HOST_GLIBC_DISTRO="${os_id:-unknown}${version_id:+-$version_id}"
    HOST_GLIBC_SOURCE_PACKAGE="$source_pkg"
    HOST_GLIBC_SOURCE_VERSION="$source_version"
    case "$os_id" in
        ubuntu)
            HOST_GLIBC_SOURCE="https://launchpad.net/ubuntu/+source/$source_pkg/$source_version"
            ;;
        debian)
            HOST_GLIBC_SOURCE="https://sources.debian.org/src/$source_pkg/$source_version/"
            ;;
        *)
            HOST_GLIBC_SOURCE="SOURCE-OFFER.md#build-host-glibc-source"
            ;;
    esac
    HOST_COMPILER="$("${CC:-gcc}" --version 2>/dev/null | head -n1 || true)"
    [ -n "$HOST_COMPILER" ] || HOST_COMPILER="unknown"
}

write_glibc_provenance() {
    local binary="$1"
    local dest="$PKG_DIR/.META/glibc-provenance"
    local sha variant glibc_version glibc_distro glibc_source_package
    local glibc_source_version glibc_source compiler tmp
    command -v sha256sum >/dev/null 2>&1 || {
        printf 'ERROR: sha256sum is required to record ninit glibc provenance\n' >&2
        exit 1
    }
    sha="$(sha256sum "$binary" | cut -d' ' -f1)"
    if [ "$sha" = "$PREBUILT_SHA256" ]; then
        variant="prebuilt"
        glibc_version="$PREBUILT_GLIBC_VERSION"
        glibc_distro="$PREBUILT_GLIBC_DISTRO"
        glibc_source_package="$PREBUILT_GLIBC_SOURCE_PACKAGE"
        glibc_source_version="$PREBUILT_GLIBC_SOURCE_VERSION"
        glibc_source="$PREBUILT_GLIBC_SOURCE"
        compiler="$PREBUILT_COMPILER"
    else
        variant="host-rebuild"
        detect_host_glibc
        glibc_version="$HOST_GLIBC_VERSION"
        glibc_distro="$HOST_GLIBC_DISTRO"
        glibc_source_package="$HOST_GLIBC_SOURCE_PACKAGE"
        glibc_source_version="$HOST_GLIBC_SOURCE_VERSION"
        glibc_source="$HOST_GLIBC_SOURCE"
        compiler="$HOST_COMPILER"
    fi
    [ ! -L "$dest" ] || {
        printf 'ERROR: %s must not be a symlink\n' "$dest" >&2
        exit 1
    }
    PROV_TMP="$(mktemp "${dest}.tmp.XXXXXX")"
    chmod 0644 "$PROV_TMP"
    {
        printf 'variant=%s\n' "$variant"
        printf 'binary_path=packages/ninit/x/sbin/init\n'
        printf 'sha256=%s\n' "$sha"
        printf 'glibc_version=%s\n' "$glibc_version"
        printf 'glibc_distro=%s\n' "$glibc_distro"
        printf 'glibc_source_package=%s\n' "$glibc_source_package"
        printf 'glibc_source_version=%s\n' "$glibc_source_version"
        printf 'glibc_source=%s\n' "$glibc_source"
        printf 'compiler=%s\n' "$compiler"
    } > "$PROV_TMP"
    mv -fT "$PROV_TMP" "$dest"
    PROV_TMP=""
}

stage_license_notices() {
    local dest="$PKG_DIR/x/usr/share/doc/sane-linux"
    local notice_file
    mkdir -p "$dest/licenses"
    for notice_file in LICENSE NOTICE THIRD_PARTY_LICENSES.md SOURCE-OFFER.md; do
        [ -f "$REPO_ROOT/$notice_file" ] && [ ! -L "$REPO_ROOT/$notice_file" ] || {
            printf 'ERROR: required license document missing: %s\n' "$REPO_ROOT/$notice_file" >&2
            exit 1
        }
        install -m 0644 "$REPO_ROOT/$notice_file" "$dest/$notice_file"
    done
    [ -d "$REPO_ROOT/licenses" ] && [ ! -L "$REPO_ROOT/licenses" ] || {
        printf 'ERROR: required licenses directory missing: %s\n' "$REPO_ROOT/licenses" >&2
        exit 1
    }
    rm -rf "$dest/licenses"
    mkdir -p "$dest/licenses"
    cp -a "$REPO_ROOT/licenses/." "$dest/licenses/"
    # Ship the exact glibc provenance of this package payload with the
    # installed license notices as well as in .META/glibc-provenance.
    if [ -f "$PKG_DIR/.META/glibc-provenance" ] && [ ! -L "$PKG_DIR/.META/glibc-provenance" ]; then
        install -m 0644 "$PKG_DIR/.META/glibc-provenance" \
            "$dest/ninit-glibc-provenance.txt"
    fi
    chmod -R u+rwX,go+rX,go-w "$dest"
}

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

write_glibc_provenance "$init_bin"
stage_license_notices

"$REPO_ROOT/scripts/build-package.sh" --source "$PKG_DIR" --output "$OUT_DIR" --base
