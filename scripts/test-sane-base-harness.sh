#!/usr/bin/env bash
# scripts/test-sane-base-harness.sh
#
# Run the full sane-base adversarial harness against the host userland.
# Optional arguments select a subset of suites (names without the
# "test-sane-base-" prefix), e.g.:
#   bash scripts/test-sane-base-harness.sh generations crash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
export SANE_BASE_REPO_ROOT="$REPO_ROOT"

if [ $# -gt 0 ]; then
    suites=("$@")
else
    suites=(generations crash rollback corruption stress network selfupgrade)
fi

failed=0
failed_names=""
for suite in "${suites[@]}"; do
    printf '\n========== sane-base harness suite: %s (host userland) ==========\n' "$suite"
    if ! bash "$SCRIPT_DIR/test-sane-base-$suite.sh"; then
        failed=$((failed + 1))
        failed_names="${failed_names}${failed_names:+ }$suite"
    fi
done

printf '\n'
if [ "$failed" -eq 0 ]; then
    printf 'Sane-base harness (host userland): %d suite(s) passed\n' "${#suites[@]}"
    exit 0
fi
printf 'Sane-base harness (host userland): %d suite(s) failed: %s\n' "$failed" "$failed_names" >&2
exit 1
