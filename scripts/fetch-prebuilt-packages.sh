#!/bin/sh
# Fetch the prebuilt package payloads used by the package/staging tree.
#
# The package payloads are build outputs (ELF, PE, ar, applet symlinks). They
# are published as a release asset instead of being committed to git. Set
# SANE_PREBUILT_MODE=force to re-fetch, or SANE_PREBUILT_MODE=none to skip and
# build from source where possible.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
CACHE_DIR="$REPO_ROOT/distro/cache/prebuilt"
ASSET_NAME="sane-packages-prebuilt-v1.2.1.tar.xz"
ASSET_URL="${SANE_PREBUILT_URL:-https://github.com/Iky969/sane-linux/releases/download/v1.2.1-prebuilt/$ASSET_NAME}"
EXPECTED_SHA256="ff7f21b497b765e03ae91fe78bd3bae631d65247fc96fb7d6e070c8d573712b1"
MODE="${SANE_PREBUILT_MODE:-auto}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*" >&1; }

case "$MODE" in
    auto|force|none) ;;
    *) die "SANE_PREBUILT_MODE='$MODE' unknown (auto|force|none)" ;;
esac

[ "$MODE" = "none" ] && { info "prebuilt payloads disabled (SANE_PREBUILT_MODE=none)"; exit 0; }

REQUIRED="packages/busybox/x/bin/busybox
packages/kernel/x/boot/vmlinuz-virt
packages/kernel/x/lib/modules/ext4.ko
packages/disk-tools/x/usr/sbin/mkfs.fat
packages/doas/x/usr/bin/doas
packages/wpa-supplicant/x/usr/bin/wpa_supplicant
packages/limine-static/x/usr/bin/limine
packages/ninit/x/sbin/init"

missing=0
for rel in $REQUIRED; do
    [ -e "$REPO_ROOT/$rel" ] || missing=$((missing + 1))
done
if [ "$MODE" = "auto" ] && [ "$missing" -eq 0 ]; then
    info "prebuilt payloads already present"
    exit 0
fi

mkdir -p "$CACHE_DIR"
TARBALL="$CACHE_DIR/$ASSET_NAME"

verify_sha256() {
    [ -f "$1" ] || return 1
    actual="$(sha256sum "$1" | cut -d' ' -f1)"
    [ "$actual" = "$EXPECTED_SHA256" ] || {
        printf 'ERROR: checksum mismatch for %s\n  expected %s\n  got      %s\n' \
            "$1" "$EXPECTED_SHA256" "$actual" >&2
        return 1
    }
}

if ! verify_sha256 "$TARBALL"; then
    rm -f "$TARBALL"
    info "downloading $ASSET_URL"
    curl -fL --retry 3 --connect-timeout 20 -o "$TARBALL.part" "$ASSET_URL" \
        || { rm -f "$TARBALL.part"; die "failed to download prebuilt package payloads"; }
    mv -f "$TARBALL.part" "$TARBALL"
    verify_sha256 "$TARBALL" || die "prebuilt package payload checksum mismatch"
fi

info "extracting prebuilt payloads into $REPO_ROOT"
tar -xJf "$TARBALL" -C "$REPO_ROOT" --no-same-owner

# `sudo sh scripts/build-rootfs.sh` must not leave root-owned payloads behind
# for the non-root `make packages` step that follows in CI.
if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
    for payload in "$REPO_ROOT"/packages/*/x; do
        [ -d "$payload" ] || continue
        find "$payload" -type f -exec chown "$SUDO_UID:$SUDO_GID" {} + 2>/dev/null || true
        find "$payload" -type d -exec chown "$SUDO_UID:$SUDO_GID" {} + 2>/dev/null || true
    done
fi

for rel in $REQUIRED; do
    [ -e "$REPO_ROOT/$rel" ] || die "prebuilt payload is missing required file: $rel"
done
info "prebuilt payloads ready"
