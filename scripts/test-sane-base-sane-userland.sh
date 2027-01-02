#!/usr/bin/env bash
# scripts/test-sane-base-sane-userland.sh
#
# Run the sane-base adversarial harness with spm executed inside the Sane
# userland: BusyBox ash as the shell and BusyBox applets for every external
# command (stat, cp, mv, awk, sed, grep, sha256sum, tar, xz, flock, mktemp,
# find, ...). This is the same BusyBox payload that boot-image Sane uses.
# Requires `make prebuilt` / scripts/test-sane-base-setup.sh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
export SANE_BASE_REPO_ROOT="$REPO_ROOT"
export SANE_BASE_SPM_USERLAND=busybox

busybox="${SANE_BASE_BUSYBOX:-$REPO_ROOT/packages/busybox/x/bin/busybox}"
if [ ! -x "$busybox" ]; then
    printf 'ERROR: Sane BusyBox payload not found at %s; run: bash scripts/test-sane-base-setup.sh\n' "$busybox" >&2
    exit 1
fi

if [ $# -gt 0 ]; then
    suites=("$@")
else
    suites=(generations crash rollback corruption stress network selfupgrade)
fi

failed=0
failed_names=""
for suite in "${suites[@]}"; do
    printf '\n========== sane-base harness suite: %s (Sane BusyBox userland) ==========\n' "$suite"
    if ! bash "$SCRIPT_DIR/test-sane-base-$suite.sh"; then
        failed=$((failed + 1))
        failed_names="${failed_names}${failed_names:+ }$suite"
    fi
done

printf '\n'
if [ "$failed" -eq 0 ]; then
    printf 'Sane-base harness (Sane BusyBox userland): %d suite(s) passed\n' "${#suites[@]}"
    exit 0
fi
printf 'Sane-base harness (Sane BusyBox userland): %d suite(s) failed: %s\n' "$failed" "$failed_names" >&2
exit 1
