#!/usr/bin/env bash
# scripts/test-sane-base-setup.sh
#
# Explicit, reproducible setup for the sane-base test suites. A clean checkout
# has no prebuilt payload cache and no built distro/packages snapshot; CI and
# local test runs must perform this setup instead of relying on oral knowledge.
#
# It:
#   1. fetches/verifies the prebuilt package payloads (required by
#      test-build-package.sh, package recipes and the Sane BusyBox userland run)
#   2. builds the local distro/packages snapshot (required by the
#      test-sane-base.sh repository snapshot check)
#   3. verifies production scripts/spm contains no test-only crash hooks
#   4. verifies the Sane BusyBox payload can execute applets
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

cd "$REPO_ROOT"

log "Fetching/verifying prebuilt package payloads"
sh ./scripts/fetch-prebuilt-packages.sh

snapshot_current=0
if [ -d "$REPO_ROOT/distro/packages" ] && \
   ls "$REPO_ROOT/distro/packages"/*.spm.tar.xz >/dev/null 2>&1 && \
   [ -x "$REPO_ROOT/packages/spm/x/usr/bin/spm" ] && \
   cmp -s "$REPO_ROOT/scripts/spm" "$REPO_ROOT/packages/spm/x/usr/bin/spm" && \
   [ -x "$REPO_ROOT/packages/busybox/x/bin/busybox" ] && \
   "$REPO_ROOT/packages/busybox/x/bin/busybox" --list 2>/dev/null | grep -qx flock && \
   bash ./scripts/sane-base-gen.sh --check >/dev/null 2>&1; then
    snapshot_current=1
fi
if [ "$snapshot_current" = "1" ]; then
    log "Local distro/packages snapshot already current; skipping rebuild"
else
    log "Building local distro/packages snapshot (test-sane-base.sh repository check)"
    bash ./packages/build-all.sh "$REPO_ROOT/distro/packages"
fi

# The published prebuilt asset still carries the flock-less Ubuntu BusyBox;
# packages/build-all.sh source-builds Sane's BusyBox 1.36.1 with flock first.
# Verify the final payload is the usable Sane BusyBox.
busybox="$REPO_ROOT/packages/busybox/x/bin/busybox"
[ -x "$busybox" ] || die "built Sane BusyBox missing at $busybox"
if ! "$busybox" --list 2>/dev/null | grep -qx flock; then
    die "Sane BusyBox at $busybox lacks the flock applet"
fi
for applet in sh ash awk sed grep cp mv stat sha256sum mktemp flock tar xz; do
    if ! "$busybox" --list 2>/dev/null | grep -qx "$applet"; then
        die "Sane BusyBox at $busybox lacks required applet: $applet"
    fi
done
log "Sane BusyBox OK: $("$busybox" 2>/dev/null | head -n1)"

log "Checking production scripts/spm contains no test-only crash hooks"
python3 ./scripts/test-sane-base-instrument.py --check-clean --src scripts/spm

[ -d "$REPO_ROOT/distro/packages" ] || die "distro/packages was not created"
if ! ls "$REPO_ROOT/distro/packages"/*.spm.tar.xz >/dev/null 2>&1; then
    die "distro/packages contains no .spm.tar.xz archives"
fi

printf '\nSetup complete: prebuilt payloads, distro/packages and Sane BusyBox are ready.\n'
printf 'Environment: %s\n' "$(uname -srm)"
printf 'Run: make test-pkg test-spm test-sane-base\n'
printf 'Or:  bash scripts/test-sane-base-harness.sh (host userland)\n'
printf '     bash scripts/test-sane-base-sane-userland.sh (Sane BusyBox userland)\n'
