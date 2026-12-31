#!/usr/bin/env bash
# packages/build-all.sh -- Build all base S.A.N.E distro packages
set -euo pipefail

PACKAGES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$PACKAGES_DIR/.." && pwd -P)"
OUT_DIR="${1:-$REPO_ROOT/distro/packages}"

# Package payloads are build outputs and live in a release asset. Fetch them
# when missing; use SANE_PREBUILT_MODE=none to force source builds instead.
sh "$REPO_ROOT/scripts/fetch-prebuilt-packages.sh"

mkdir -p "$OUT_DIR"

PACKAGES=(
    sane-hello
    ninit
    busybox
    kernel
    limine-static
    disk-tools
    musl
    libressl
    ca-certificates
    curl
    doas
    wpa-supplicant
    spm
)

printf '=== Building S.A.N.E Distro Packages ===\n'
printf 'Output directory: %s\n\n' "$OUT_DIR"

for pkg in "${PACKAGES[@]}"; do
    printf '>>> Building package: %s\n' "$pkg"
    "$PACKAGES_DIR/$pkg/build.sh" "$OUT_DIR"
    printf '<<< Completed package: %s\n\n' "$pkg"
done

# Generate sane-base's exact flattened closure from its single manifest against
# the freshly built member archives, then package it last.
printf '>>> Generating sane-base metadata from manifest\n'
"$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$OUT_DIR" --out "$PACKAGES_DIR/sane-base/.META"
printf '>>> Building package: sane-base\n'
"$PACKAGES_DIR/sane-base/build.sh" "$OUT_DIR"
printf '<<< Completed package: sane-base\n\n'

printf '=== All %d packages built successfully ===\n' "$(( ${#PACKAGES[@]} + 1 ))"
ls -lh "$OUT_DIR"/*.spm.tar.xz
