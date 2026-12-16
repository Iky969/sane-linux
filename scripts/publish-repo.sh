#!/usr/bin/env bash
# Publish distro/packages/*.spm.tar.xz into the SANE package repository.
#
# Always builds and signs the index locally into a staging directory; uploads
# to S3 only when --s3 is given. Publish order is packages first, index last,
# and the index is switched in with an atomic S3 copy (or rename locally).
#
# Usage:
#   scripts/publish-repo.sh [--packages DIR] [--out DIR] [--s3 s3://bucket[/prefix]]
#                           [--channel stable] [--key ~/.config/sane/minisign.key]
#                           [--pubkey scripts/repo/minisign.pub]
#
# The signing key never enters the repository. The matching public key is
# scripts/repo/minisign.pub and is what fetch-repo.sh trusts.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PACKAGES_DIR="$REPO_ROOT/distro/packages"
OUT_DIR="$REPO_ROOT/distro/repo"
S3_TARGET=""
CHANNEL="stable"
SIGNING_KEY="${SIGNING_KEY:-$HOME/.config/sane/minisign.key}"
PUBKEY="$REPO_ROOT/scripts/repo/minisign.pub"

while [ $# -gt 0 ]; do
    case "$1" in
        --packages) PACKAGES_DIR="$2"; shift 2 ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        --s3) S3_TARGET="$2"; shift 2 ;;
        --channel) CHANNEL="$2"; shift 2 ;;
        --key) SIGNING_KEY="$2"; shift 2 ;;
        --pubkey) PUBKEY="$2"; shift 2 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; exit 1 ;;
    esac
done

command -v minisign >/dev/null 2>&1 || { printf 'ERROR: minisign is required\n' >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { printf 'ERROR: tar is required\n' >&2; exit 1; }
[ -f "$SIGNING_KEY" ] || { printf 'ERROR: signing key not found: %s\n' "$SIGNING_KEY" >&2; exit 1; }
[ -d "$PACKAGES_DIR" ] || { printf 'ERROR: packages dir not found: %s\n' "$PACKAGES_DIR" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/packages"

# 1. Collect and validate package metadata.
entries=""
count=0
seen_sha256=""
for archive in "$PACKAGES_DIR"/*.spm.tar.xz; do
    [ -e "$archive" ] || continue
    # distro/packages also holds version-less aliases (hardlinks/copies of the
    # same archive): publish each payload once, keyed by content hash.
    archive_sha256="$(sha256sum "$archive" | cut -d' ' -f1)"
    case " $seen_sha256 " in
        *" $archive_sha256 "*) continue ;;
    esac
    seen_sha256="$seen_sha256 $archive_sha256"
    meta="$(tar -xOf "$archive" ./.META/package 2>/dev/null)" || {
        printf 'ERROR: cannot read .META/package from %s\n' "$archive" >&2; exit 1; }
    get() { printf '%s\n' "$meta" | sed -n "s/^$1=//p" | head -n1; }
    name="$(get name)"; version="$(get version)"; release="$(get release)"
    arch="$(get arch)"; base="$(get base)"
    depends="$(tar -xOf "$archive" ./.META/depends 2>/dev/null | grep -v '^$' | tr '\n' ',' | sed 's/,$//')" || true
    base="${base:-false}"
    for value in "$name" "$version" "$release" "$arch" "$base"; do
        case "$value" in
            ""|*[!A-Za-z0-9._+-]*) printf 'ERROR: unsafe/empty metadata value %q in %s\n' "$value" "$archive" >&2; exit 1 ;;
        esac
    done
    case "$depends" in
        *[!A-Za-z0-9._,+-]*) printf 'ERROR: unsafe depends value %q in %s\n' "$depends" "$archive" >&2; exit 1 ;;
    esac
    sha256="$archive_sha256"
    file="packages/$(basename "$archive")"
    entries="${entries}{\"name\":\"$name\",\"version\":\"$version\",\"release\":\"$release\",\"arch\":\"$arch\",\"base\":\"$base\",\"depends\":\"$depends\",\"sha256\":\"$sha256\",\"file\":\"$file\"}
"
    cp "$archive" "$STAGE/$file"
    count=$((count + 1))
done
[ "$count" -gt 0 ] || { printf 'ERROR: no .spm.tar.xz packages in %s\n' "$PACKAGES_DIR" >&2; exit 1; }

# 2. Reject duplicate names/versions: the resolver expects exactly one entry per name.
duplicates="$(printf '%s' "$entries" | grep -o '"name":"[^"]*"' | sort | uniq -d)"
if [ -n "$duplicates" ]; then
    printf 'ERROR: duplicate package names in repository: %s\n' "$duplicates" >&2
    exit 1
fi

# 3. Write the canonical index (one package object per line, fixed key order:
#    fetch-repo.sh parses it in the field with awk, so keep the shape stable).
generated="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
{
    printf '{\n'
    printf '"schema":1,\n'
    printf '"channel":"%s",\n' "$CHANNEL"
    printf '"generated":"%s",\n' "$generated"
    printf '"packages":[\n'
    # Commas between array elements only (each entry ends with a newline).
    printf '%s' "$entries" | sed '$! s/}$/},/'
    printf ']\n}\n'
} > "$STAGE/index.json"

# 4. Sign the index (signature over the exact bytes that get published).
minisign -S -s "$SIGNING_KEY" -m "$STAGE/index.json" -x "$STAGE/index.json.sig" >/dev/null

# 5. Verify our own output before publishing it.
minisign -V -m "$STAGE/index.json" -x "$STAGE/index.json.sig" -p "$PUBKEY" >/dev/null || {
    printf 'ERROR: self-verification of index signature failed\n' >&2; exit 1; }

# 6. Local output (always done: usable for tests and inspection).
mkdir -p "$OUT_DIR"
cp "$STAGE/index.json" "$OUT_DIR/index.json.new"
cp "$STAGE/index.json.sig" "$OUT_DIR/index.json.sig"
mv -f "$OUT_DIR/index.json.new" "$OUT_DIR/index.json"
mkdir -p "$OUT_DIR/packages"
cp -f "$STAGE"/packages/* "$OUT_DIR/packages/"
printf 'Published %d package(s) to %s (channel %s)\n' "$count" "$OUT_DIR" "$CHANNEL"

# 7. Optional S3 upload: packages first, index last via atomic copy.
if [ -n "$S3_TARGET" ]; then
    command -v aws >/dev/null 2>&1 || { printf 'ERROR: aws CLI is required for --s3\n' >&2; exit 1; }
    s3="${S3_TARGET%/}"
    # 7a. Immutable package objects: never overwrite a different payload.
    for pkg in "$STAGE"/packages/*; do
        key="$(basename "$pkg")"
        if aws s3api head-object --bucket "${s3#s3://}" --key "packages/$key" >/dev/null 2>&1; then
            printf '  packages/%s already exists, keeping it\n' "$key"
        else
            aws s3 cp "$pkg" "$s3/packages/$key" --only-show-errors
        fi
    done
    # 7b. Index to a temporary key, then atomically copy it over the live key.
    aws s3 cp "$STAGE/index.json" "$s3/index.json.tmp" --only-show-errors
    aws s3 cp "$STAGE/index.json.sig" "$s3/index.json.sig" --only-show-errors
    aws s3api copy-object --bucket "${s3#s3://}" \
        --copy-source "${s3#s3://}/index.json.tmp" --key index.json >/dev/null
    aws s3 rm "$s3/index.json.tmp" --only-show-errors
    printf 'Uploaded index and %d package(s) to %s\n' "$count" "$s3"
fi
