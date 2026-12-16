#!/usr/bin/env bash
# Publish distro/packages/*.spm.tar.xz into the SANE package repository.
#
# Always builds and signs the index locally into a staging directory; uploads
# to S3 only when --s3 is given. Publish order is packages first, index last,
# and the index is switched in with an atomic S3 copy (or rename locally).
#
# Usage:
#   scripts/publish-repo.sh [--packages DIR] [--out DIR] [--s3 s3://bucket[/prefix]]
#                           [--channel stable] [--generation N] [--expires-days 90]
#                           [--key ~/.config/sane/minisign.key]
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
GENERATION=""
EXPIRES_DAYS=90
SIGNING_KEY="${SIGNING_KEY:-$HOME/.config/sane/minisign.key}"
PUBKEY="$REPO_ROOT/scripts/repo/minisign.pub"

while [ $# -gt 0 ]; do
    case "$1" in
        --packages) PACKAGES_DIR="$2"; shift 2 ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        --s3) S3_TARGET="$2"; shift 2 ;;
        --channel) CHANNEL="$2"; shift 2 ;;
        --generation) GENERATION="$2"; shift 2 ;;
        --expires-days) EXPIRES_DAYS="$2"; shift 2 ;;
        --key) SIGNING_KEY="$2"; shift 2 ;;
        --pubkey) PUBKEY="$2"; shift 2 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; exit 1 ;;
    esac
done

case "$CHANNEL" in
    ""|*[!a-z0-9-]*) printf 'ERROR: invalid channel: %s\n' "$CHANNEL" >&2; exit 1 ;;
esac

bucket=""
key_prefix=""
if [ -n "$S3_TARGET" ]; then
    s3_target="${S3_TARGET%/}"
    s3_path="${s3_target#s3://}"
    bucket="${s3_path%%/*}"
    [ "$s3_path" != "$bucket" ] && key_prefix="${s3_path#*/}/"
    [ -n "$bucket" ] || { printf 'ERROR: invalid --s3 target: %s\n' "$S3_TARGET" >&2; exit 1; }
fi

command -v minisign >/dev/null 2>&1 || { printf 'ERROR: minisign is required\n' >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { printf 'ERROR: tar is required\n' >&2; exit 1; }
[ -f "$SIGNING_KEY" ] || { printf 'ERROR: signing key not found: %s\n' "$SIGNING_KEY" >&2; exit 1; }
[ -d "$PACKAGES_DIR" ] || { printf 'ERROR: packages dir not found: %s\n' "$PACKAGES_DIR" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/packages"

# 1. Collect and validate package metadata from private staged copies: hash
#    and inspect the same bytes that get published, never the live input path.
declare -A entry_line=() entry_canon=() entry_name=()
for archive in "$PACKAGES_DIR"/*.spm.tar.xz; do
    [ -e "$archive" ] || continue
    archive_name="$(basename "$archive")"
    staged="$STAGE/incoming-$archive_name"
    cp "$archive" "$staged"
    archive_sha256="$(sha256sum "$staged" | cut -d' ' -f1)"
    meta="$(tar -xOf "$staged" ./.META/package 2>/dev/null)" || {
        printf 'ERROR: cannot read .META/package from %s\n' "$archive" >&2; exit 1; }
    get() { printf '%s\n' "$meta" | sed -n "s/^$1=//p" | head -n1; }
    name="$(get name)"; version="$(get version)"; release="$(get release)"
    arch="$(get arch)"; base="$(get base)"
    # Normalize dependency lines the way the builder and spm do (trim, drop empties).
    depends="$(tar -xOf "$staged" ./.META/depends 2>/dev/null | tr -d '\r' \
        | awk '{ gsub(/^[ \t]+|[ \t]+$/, ""); if ($0 != "") print }' \
        | tr '\n' ',' | sed 's/,$//')" || true
    base="${base:-false}"
    for value in "$name" "$version" "$release" "$arch" "$base"; do
        case "$value" in
            ""|*[!A-Za-z0-9._+-]*) printf 'ERROR: unsafe/empty metadata value %q in %s\n' "$value" "$archive" >&2; exit 1 ;;
        esac
    done
    case "$depends" in
        *[!A-Za-z0-9._,+-]*) printf 'ERROR: unsafe depends value %q in %s\n' "$depends" "$archive" >&2; exit 1 ;;
    esac
    canonical="$name-$version-$release-$arch.spm.tar.xz"
    is_canon=0
    [ "$archive_name" = "$canonical" ] && is_canon=1
    if [ -n "${entry_line[$archive_sha256]:-}" ]; then
        # Same payload under another name (distro/packages keeps version-less
        # aliases). Keep the canonical name-version-release-arch archive,
        # decided explicitly instead of relying on glob order.
        if [ "$is_canon" -eq 1 ] && [ "${entry_canon[$archive_sha256]}" -eq 0 ]; then
            rm -f "$STAGE/packages/${entry_name[$archive_sha256]}"
        else
            rm -f "$staged"
            continue
        fi
    fi
    entry_line[$archive_sha256]="{\"name\":\"$name\",\"version\":\"$version\",\"release\":\"$release\",\"arch\":\"$arch\",\"base\":\"$base\",\"depends\":\"$depends\",\"sha256\":\"$archive_sha256\",\"file\":\"packages/$archive_name\"}"
    entry_canon[$archive_sha256]="$is_canon"
    entry_name[$archive_sha256]="$archive_name"
    cp "$staged" "$STAGE/packages/$archive_name"
    rm -f "$staged"
done
count="${#entry_line[@]}"
[ "$count" -gt 0 ] || { printf 'ERROR: no .spm.tar.xz packages in %s\n' "$PACKAGES_DIR" >&2; exit 1; }
entries="$(for sha256 in "${!entry_line[@]}"; do printf '%s\n' "${entry_line[$sha256]}"; done | sort)"

# 2. Reject duplicate names/versions: the resolver expects exactly one entry per name.
duplicates="$(printf '%s' "$entries" | grep -o '"name":"[^"]*"' | sort | uniq -d)"
if [ -n "$duplicates" ]; then
    printf 'ERROR: duplicate package names in repository: %s\n' "$duplicates" >&2
    exit 1
fi

# 2b. Monotonic generation + expiry: the client refuses an older generation than
#     the last one it saw, so a compromised mirror cannot serve a stale (still
#     correctly signed) index, and an abandoned mirror stops being trusted.
previous_generation=0
if [ -n "$S3_TARGET" ]; then
    command -v aws >/dev/null 2>&1 || { printf 'ERROR: aws CLI is required for --s3\n' >&2; exit 1; }
    if aws s3 cp "s3://$bucket/${key_prefix}index.json" "$STAGE/previous-index.json" --only-show-errors 2>/dev/null; then
        previous_generation="$(sed -n 's/^"generation":\([0-9][0-9]*\),$/\1/p' "$STAGE/previous-index.json" | head -n1)"
        previous_generation="${previous_generation:-0}"
    fi
elif [ -f "$OUT_DIR/index.json" ]; then
    previous_generation="$(sed -n 's/^"generation":\([0-9][0-9]*\),$/\1/p' "$OUT_DIR/index.json" | head -n1)"
    previous_generation="${previous_generation:-0}"
fi
if [ -n "$GENERATION" ]; then
    case "$GENERATION" in
        ""|*[!0-9]*) printf 'ERROR: --generation must be a positive integer\n' >&2; exit 1 ;;
    esac
    if [ "$GENERATION" -le "$previous_generation" ]; then
        printf 'ERROR: --generation %s must be greater than the published %s\n' "$GENERATION" "$previous_generation" >&2
        exit 1
    fi
else
    GENERATION=$((10#$previous_generation + 1))
fi
case "$EXPIRES_DAYS" in
    ""|0|*[!0-9]*) printf 'ERROR: --expires-days must be a positive integer\n' >&2; exit 1 ;;
esac
expires="$(date -u -d "+$EXPIRES_DAYS days" +%Y-%m-%dT%H:%M:%SZ)"

# 3. Write the canonical index (one package object per line, fixed key order:
#    fetch-repo.sh parses it in the field with awk, so keep the shape stable).
generated="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
{
    printf '{\n'
    printf '"schema":1,\n'
    printf '"channel":"%s",\n' "$CHANNEL"
    printf '"generation":%s,\n' "$GENERATION"
    printf '"expires":"%s",\n' "$expires"
    printf '"generated":"%s",\n' "$generated"
    printf '"packages":[\n'
    # Commas between array elements only (each entry ends with a newline).
    printf '%s\n' "$entries" | sed '$! s/}$/},/'
    printf ']\n}\n'
} > "$STAGE/index.json"

# 3b. Validate the exact bytes the client will parse before signing them.
all_names="$(printf '%s' "$entries" | grep -o '"name":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ')"
awk -v roots="$all_names" -v expected_channel="$CHANNEL" \
    -f "$REPO_ROOT/scripts/repo/index-validate.awk" "$STAGE/index.json" >/dev/null || {
    printf 'ERROR: generated index does not pass the client validator\n' >&2; exit 1; }

# 4. Sign the index (signature over the exact bytes that get published).
minisign -S -s "$SIGNING_KEY" -m "$STAGE/index.json" -x "$STAGE/index.json.sig" >/dev/null

# 5. Verify our own output before publishing it.
minisign -V -m "$STAGE/index.json" -x "$STAGE/index.json.sig" -p "$PUBKEY" >/dev/null || {
    printf 'ERROR: self-verification of index signature failed\n' >&2; exit 1; }

# 6. Local output (always done: usable for tests and inspection).
mkdir -p "$OUT_DIR/packages"
cp -f "$STAGE"/packages/* "$OUT_DIR/packages/"
cp "$STAGE/index.json" "$OUT_DIR/index.json.new"
cp "$STAGE/index.json.sig" "$OUT_DIR/index.json.sig.new"
mv -f "$OUT_DIR/index.json.new" "$OUT_DIR/index.json"
mv -f "$OUT_DIR/index.json.sig.new" "$OUT_DIR/index.json.sig"
printf 'Published %d package(s) to %s (channel %s)\n' "$count" "$OUT_DIR" "$CHANNEL"

# 7. Optional S3 upload: packages first, then index+sig as a verified pair.
if [ -n "$S3_TARGET" ]; then
    command -v aws >/dev/null 2>&1 || { printf 'ERROR: aws CLI is required for --s3\n' >&2; exit 1; }
    verify_remote_pair() {
        verify_dir="$STAGE/verify"
        rm -rf "$verify_dir"
        mkdir -p "$verify_dir"
        aws s3 cp "s3://$bucket/${key_prefix}index.json" "$verify_dir/index.json" --only-show-errors || return 1
        aws s3 cp "s3://$bucket/${key_prefix}index.json.sig" "$verify_dir/index.json.sig" --only-show-errors || return 1
        minisign -V -m "$verify_dir/index.json" -x "$verify_dir/index.json.sig" -p "$PUBKEY" >/dev/null 2>&1
    }

    # 7a. Immutable package objects: an existing object is kept only when its
    # content is identical; a rebuilt package must bump version/release.
    for pkg in "$STAGE"/packages/*; do
        key="$(basename "$pkg")"
        if aws s3api head-object --bucket "$bucket" --key "${key_prefix}packages/$key" >/dev/null 2>&1; then
            remote="$STAGE/remote-$key"
            aws s3 cp "s3://$bucket/${key_prefix}packages/$key" "$remote" --only-show-errors
            remote_sha256="$(sha256sum "$remote" | cut -d' ' -f1)"
            local_sha256="$(sha256sum "$pkg" | cut -d' ' -f1)"
            rm -f "$remote"
            if [ "$remote_sha256" != "$local_sha256" ]; then
                printf 'ERROR: packages/%s already exists in S3 with different content\n' "$key" >&2
                printf '       remote sha256: %s\n       local  sha256: %s\n' "$remote_sha256" "$local_sha256" >&2
                printf '       bump version/release instead of overwriting an immutable package\n' >&2
                exit 1
            fi
            printf '  packages/%s already exists with identical content, keeping it\n' "$key"
        else
            aws s3 cp "$pkg" "s3://$bucket/${key_prefix}packages/$key" --only-show-errors
        fi
    done
    # 7b. Switch the index first, then the signature, then verify the live pair.
    # Clients can briefly see a mismatched pair (fetch-repo.sh retries), and a
    # failed publish is retried here instead of leaving a broken repo behind.
    aws s3 cp "$STAGE/index.json" "s3://$bucket/${key_prefix}index.json.tmp" --only-show-errors
    aws s3api copy-object --bucket "$bucket" \
        --copy-source "$bucket/${key_prefix}index.json.tmp" --key "${key_prefix}index.json" >/dev/null
    aws s3 rm "s3://$bucket/${key_prefix}index.json.tmp" --only-show-errors
    attempts=0
    while :; do
        attempts=$((attempts + 1))
        aws s3 cp "$STAGE/index.json.sig" "s3://$bucket/${key_prefix}index.json.sig" --only-show-errors
        verify_remote_pair && break
        if [ "$attempts" -ge 3 ]; then
            printf 'ERROR: published index/signature pair does not verify after %d attempts\n' "$attempts" >&2
            exit 1
        fi
        printf '  published pair failed verification, retrying (%d/3)\n' "$attempts"
        sleep 2
    done
    printf 'Uploaded index and %d package(s) to %s\n' "$count" "$S3_TARGET"
fi
