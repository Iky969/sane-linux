#!/usr/bin/env bash
# scripts/build-package.sh -- S.A.N.E Package Builder CLI
#
# Builds deterministic, SHA-256 integrity-checked .spm.tar.xz (or .spm.tar.gz)
# packages from a staging directory following the S.A.N.E Package Specification.
#
# CLI Contract:
#   scripts/build-package.sh --source <staging_dir> --output <output_dir> [--base] [--gz]

set -euo pipefail

# Print error message and exit
die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# Print info message
log() {
    printf '==> %s\n' "$*"
}

usage() {
    cat <<'EOF'
Usage: scripts/build-package.sh --source <staging_dir> --output <output_dir> [OPTIONS]

Options:
  -s, --source <dir>   Path to package staging directory containing ./x/ and ./.META/
  -o, --output <dir>   Directory where the built package archive will be placed
  -b, --base           Mark package as base system package (base=true)
  -z, --gz             Compress archive using gzip instead of xz
  -h, --help           Show this help message and exit

Required Staging Layout:
  <staging_dir>/
  ├── x/               Payload tree (installed into target rootfs /)
  └── .META/
      └── package      Manifest containing name, version, arch, description, base
EOF
}

SOURCE_DIR=""
OUTPUT_DIR=""
IS_BASE=false
USE_GZ=false

# Parse command line arguments
while [ $# -gt 0 ]; do
    case "$1" in
        -s|--source)
            [ $# -ge 2 ] || die "Option '$1' requires an argument"
            SOURCE_DIR="$2"
            shift 2
            ;;
        -o|--output)
            [ $# -ge 2 ] || die "Option '$1' requires an argument"
            OUTPUT_DIR="$2"
            shift 2
            ;;
        -b|--base)
            IS_BASE=true
            shift
            ;;
        -z|--gz)
            USE_GZ=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1 (see --help for usage)"
            ;;
    esac
done

# Validate required arguments
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
[ -n "$SOURCE_DIR" ] || die "Missing required option: --source <staging_dir>"
[ -n "$OUTPUT_DIR" ] || die "Missing required option: --output <output_dir>"

[ -d "$SOURCE_DIR" ] || die "Source staging directory does not exist: $SOURCE_DIR"
SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd -P)"

REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

# Temporary build artifacts are cleaned on every exit path: early validation
# failures, successful builds, and interrupts.
RESOLVE_HELPER=""
RESOLVE_HELPER_TMP=""
TMP_PKG=""
LEGAL_STAGE_DIR=""
cleanup() {
    if [ -n "${TMP_PKG:-}" ]; then
        rm -f "$TMP_PKG" 2>/dev/null || true
    fi
    if [ -n "${RESOLVE_HELPER_TMP:-}" ]; then
        rm -f "$RESOLVE_HELPER_TMP" 2>/dev/null || true
    fi
    if [ -n "${LEGAL_STAGE_DIR:-}" ]; then
        rm -rf "$LEGAL_STAGE_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# Locate the dependency grammar/resolver helper (same binary spm uses).
if [ -n "${SPM_RESOLVE_HELPER:-}" ] && [ -x "${SPM_RESOLVE_HELPER}" ]; then
    RESOLVE_HELPER="${SPM_RESOLVE_HELPER}"
elif [ -x "$REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve" ]; then
    RESOLVE_HELPER="$REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve"
elif [ -x "/usr/libexec/spm-resolve" ]; then
    RESOLVE_HELPER="/usr/libexec/spm-resolve"
elif command -v spm-resolve >/dev/null 2>&1; then
    RESOLVE_HELPER="$(command -v spm-resolve)"
elif [ -f "$REPO_ROOT/packages/spm/spm-resolve.c" ] && command -v "${CC:-cc}" >/dev/null 2>&1; then
    # Clean checkout: the spm package has not been built yet. Prefer a static
    # build, fall back to a dynamic build, and verify the result runs here.
    RESOLVE_HELPER_TMP="$(mktemp "${TMPDIR:-/tmp}/spm-resolve-build.XXXXXX")" || \
        die "Cannot create temporary resolver helper path"
    if ! "${CC:-cc}" -O2 -Wall -Wextra -Werror -std=c11 -static \
        "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$RESOLVE_HELPER_TMP" >/dev/null 2>&1; then
        "${CC:-cc}" -O2 -Wall -Wextra -Werror -std=c11 \
            "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$RESOLVE_HELPER_TMP" || \
            die "Failed to build temporary dependency resolver helper"
    fi
    chmod 0755 "$RESOLVE_HELPER_TMP" 2>/dev/null || true
    if ! "$RESOLVE_HELPER_TMP" package-identity 1.0 1 >/dev/null 2>&1; then
        # A static build may target a runtime that this host cannot load.
        if ! "${CC:-cc}" -O2 -Wall -Wextra -Werror -std=c11 \
            "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$RESOLVE_HELPER_TMP" 2>/dev/null; then
            die "Failed to build temporary dependency resolver helper"
        fi
        chmod 0755 "$RESOLVE_HELPER_TMP" 2>/dev/null || true
        "$RESOLVE_HELPER_TMP" package-identity 1.0 1 >/dev/null 2>&1 || \
            die "Temporary dependency resolver helper does not run on this host; build packages/spm first or set SPM_RESOLVE_HELPER"
    fi
    RESOLVE_HELPER="$RESOLVE_HELPER_TMP"
fi
[ -n "$RESOLVE_HELPER" ] || die "dependency resolver helper 'spm-resolve' not found or not executable (expected $REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve or SPM_RESOLVE_HELPER)"
# Shared with the spm validate-source child below.
export SPM_RESOLVE_HELPER="$RESOLVE_HELPER"
LEGAL_FILES=(LICENSE NOTICE THIRD_PARTY_LICENSES.md SOURCE-OFFER.md)
for legal_rel in "${LEGAL_FILES[@]}"; do
    [ -f "$REPO_ROOT/$legal_rel" ] && [ ! -L "$REPO_ROOT/$legal_rel" ] || \
        die "Required license document missing or not a regular file: $REPO_ROOT/$legal_rel"
done
[ -d "$REPO_ROOT/licenses" ] && [ ! -L "$REPO_ROOT/licenses" ] || \
    die "Required licenses directory missing: $REPO_ROOT/licenses"
for legal_rel in LGPL-2.1.txt glibc-LICENSES.txt glibc-2.43-COPYRIGHT.txt; do
    [ -f "$REPO_ROOT/licenses/$legal_rel" ] && [ ! -L "$REPO_ROOT/licenses/$legal_rel" ] || \
        die "Required license text missing or not a regular file: $REPO_ROOT/licenses/$legal_rel"
done

mkdir -p "$OUTPUT_DIR" || die "Failed to create output directory: $OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"

# 1. Validate payload and metadata root structure (reject symlinks before mutation)
[ ! -L "$SOURCE_DIR/x" ] || die "Payload directory must not be a symlink: $SOURCE_DIR/x"
[ -d "$SOURCE_DIR/x" ] || die "Missing payload directory: $SOURCE_DIR/x"
[ ! -L "$SOURCE_DIR/.META" ] || die "Metadata directory must not be a symlink: $SOURCE_DIR/.META"
[ -d "$SOURCE_DIR/.META" ] || die "Missing metadata directory: $SOURCE_DIR/.META"
[ ! -L "$SOURCE_DIR/.META/package" ] || die "Package manifest must not be a symlink: $SOURCE_DIR/.META/package"
[ ! -e "$SOURCE_DIR/.META/legal" ] && [ ! -L "$SOURCE_DIR/.META/legal" ] || \
    die "Reserved metadata path already exists in source staging: $SOURCE_DIR/.META/legal"

# Shared read-only policy check BEFORE any source mutation (mkdir/touch/chmod
# below must never follow a symlinked .META or service path). The validator
# lives in spm, invoked from this script's own directory: one symlink policy,
# one snippet grammar for builder and installer.
sh "$SCRIPT_DIR/spm" validate-source "$SOURCE_DIR" || die "Source rejected by spm validate-source"

mkdir -p "$SOURCE_DIR/.META"

# 2. Validate .META/package manifest
MANIFEST="$SOURCE_DIR/.META/package"
[ -f "$MANIFEST" ] || die "Missing package manifest: $MANIFEST"

get_manifest_val() {
    local key="$1"
    grep -E "^[[:space:]]*${key}=" "$MANIFEST" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r\n' || true
}

PKG_NAME="$(get_manifest_val "name")"
PKG_VERSION="$(get_manifest_val "version")"
PKG_ARCH="$(get_manifest_val "arch")"
PKG_RELEASE="$(get_manifest_val "release")"
PKG_EPOCH="$(get_manifest_val "epoch")"
PKG_BASE="$(get_manifest_val "base")"
PKG_DESC="$(get_manifest_val "description")"
PKG_DEPS="$(get_manifest_val "dependencies")"
PKG_TYPE="$(get_manifest_val "type")"
PKG_GENERATION="$(get_manifest_val "generation")"

[ -n "$PKG_NAME" ] || die "Missing mandatory field 'name' in $MANIFEST"
[ -n "$PKG_VERSION" ] || die "Missing mandatory field 'version' in $MANIFEST"
[ -n "$PKG_ARCH" ] || die "Missing mandatory field 'arch' in $MANIFEST"
[ -n "$PKG_DESC" ] || die "Missing mandatory field 'description' in $MANIFEST"

# Validate field formats
[[ "$PKG_NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "Invalid package name '$PKG_NAME': must match ^[a-z0-9][a-z0-9-]*$ (lowercase alphanumeric and hyphens only, underscores rejected)"
[ "$PKG_ARCH" = "x86_64" ] || [ "$PKG_ARCH" = "all" ] || die "Invalid package arch '$PKG_ARCH': must be strictly 'x86_64' or 'all'"

# Handle release/epoch fields and validate the full version identity through
# the same helper/grammar spm uses.
if [ -z "$PKG_RELEASE" ]; then
    PKG_RELEASE="1"
fi
if ! IDENT_OUT="$("$RESOLVE_HELPER" package-identity "$PKG_VERSION" "$PKG_RELEASE" "$PKG_EPOCH")"; then
    die "Invalid package version/release/epoch in $MANIFEST"
fi
IDENT_TAB="$(printf '\t')"
OLD_IFS="$IFS"
IFS="$IDENT_TAB"
read -r PKG_EPOCH _ PKG_RELEASE PKG_FULL_IDENTITY <<< "$IDENT_OUT"
IFS="$OLD_IFS"

# Handle base field
if [ "$IS_BASE" = true ]; then
    PKG_BASE="true"
elif [ -z "$PKG_BASE" ]; then
    PKG_BASE="false"
fi

if [ "$PKG_BASE" != "true" ] && [ "$PKG_BASE" != "false" ]; then
    die "Invalid base field value '$PKG_BASE': must be 'true' or 'false'"
fi
if [ -z "$PKG_TYPE" ]; then
    PKG_TYPE="package"
fi
case "$PKG_TYPE" in
    package|meta) ;;
    *) die "Invalid package type '$PKG_TYPE': must be 'package' or 'meta'" ;;
esac
if [ "$PKG_TYPE" = "meta" ]; then
    if find -H "$SOURCE_DIR/x" -mindepth 1 -print -quit | grep -q .; then
        die "Meta package '$PKG_NAME' must have an empty ./x/ payload (type=meta)"
    fi
else
    if [ -z "$(find -H "$SOURCE_DIR/x" -mindepth 1 -print -quit)" ]; then
        die "Package '$PKG_NAME' payload ./x/ is empty; only type=meta packages may have an empty payload"
    fi
fi

# Validate and sync dependencies= and .META/depends
[ ! -L "$SOURCE_DIR/.META/depends" ] || die "Dependency file must not be a symlink: $SOURCE_DIR/.META/depends"
[ ! -L "$SOURCE_DIR/.META/files" ] || die "Files manifest must not be a symlink: $SOURCE_DIR/.META/files"
[ ! -L "$SOURCE_DIR/.META/sha256" ] || die "Checksum manifest must not be a symlink: $SOURCE_DIR/.META/sha256"

# The helper parses, validates and canonicalizes constraints from both
# sources. The canonical .META/depends is sorted, unique, one per line.
deps_from_manifest=""
if [ -n "$PKG_DEPS" ]; then
    deps_from_manifest="$("$RESOLVE_HELPER" normalize-dep-string "$PKG_DEPS")"
fi

deps_from_file=""
if [ -f "$SOURCE_DIR/.META/depends" ]; then
    deps_from_file="$("$RESOLVE_HELPER" normalize-dependencies "$SOURCE_DIR/.META/depends")"
fi

if [ -n "$deps_from_manifest" ] && [ -n "$deps_from_file" ]; then
    if [ "$deps_from_manifest" != "$deps_from_file" ]; then
        die "Dependency mismatch between .META/package dependencies= and .META/depends"
    fi
    canonical_deps="$deps_from_manifest"
elif [ -n "$deps_from_manifest" ]; then
    canonical_deps="$deps_from_manifest"
elif [ -n "$deps_from_file" ]; then
    canonical_deps="$deps_from_file"
else
    canonical_deps=""
fi

if [ -n "$canonical_deps" ]; then
    printf '%s\n' "$canonical_deps" > "$SOURCE_DIR/.META/depends"
    PKG_DEPS="$(printf '%s\n' "$canonical_deps" | awk 'NF { out = (out ? out "," $0 : $0) } END { print out }')"
else
    : > "$SOURCE_DIR/.META/depends"
    PKG_DEPS=""
fi

# Update/sync .META/package
cat > "$MANIFEST.tmp" <<EOF
name=$PKG_NAME
version=$PKG_VERSION
release=$PKG_RELEASE
arch=$PKG_ARCH
description=$PKG_DESC
EOF
if [ "$PKG_TYPE" = "meta" ]; then
    printf 'type=meta\n' >> "$MANIFEST.tmp"
fi
if [ -n "$PKG_GENERATION" ]; then
    printf 'generation=%s\n' "$PKG_GENERATION" >> "$MANIFEST.tmp"
fi
case "$PKG_VERSION" in
    *:*) ;; # epoch already carried as a version prefix
    *)
        if [ -n "$PKG_EPOCH" ] && [ "$PKG_EPOCH" != "0" ]; then
            printf 'epoch=%s\n' "$PKG_EPOCH" >> "$MANIFEST.tmp"
        fi
        ;;
esac
if [ -n "$PKG_DEPS" ]; then
    printf 'dependencies=%s\n' "$PKG_DEPS" >> "$MANIFEST.tmp"
fi
printf 'base=%s\n' "$PKG_BASE" >> "$MANIFEST.tmp"
mv -fT "$MANIFEST.tmp" "$MANIFEST"

# The generated manifest/depends must stay within the reader's bounds (for
# example the 1024-byte manifest line limit) so the archive is installable.
"$RESOLVE_HELPER" validate-manifest "$MANIFEST" || \
    die "Generated package manifest is invalid or exceeds package format limits: $MANIFEST"
"$RESOLVE_HELPER" validate-install-depends "$SOURCE_DIR/.META/depends" || \
    die "Generated .META/depends is invalid: $SOURCE_DIR/.META/depends"

# 3. Path safety audit -- delegated to spm validate-source above (single
# policy). The private symlink helper below remains for the post-pack archive
# structural audit only; that invariant is unchanged.
log "Staging tree path safety validated by spm: $SOURCE_DIR"

# Helper to verify a symlink does not escape target root
verify_symlink_safety() {
    local link_rel="$1"
    local target="$2"

    local dir_part
    dir_part="$(dirname "$link_rel")"

    if [[ "$target" == /* ]]; then
        # Absolute symlinks are permitted for rootfs targets (e.g. /bin/busybox)
        # but must not contain directory traversal components
        if [[ "$target" =~ (^|/)\.\.(/|$) ]]; then
            die "Path traversal detected in absolute symlink: $link_rel -> $target"
        fi
        case "$target" in
            /etc/shadow*|/etc/passwd*|/etc/sudoers*|/etc/gshadow*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/root|/root/*|/home|/home/*)
                die "Symlink escape attack: forbidden system target $target"
                ;;
            /bin/*|/sbin/*|/usr/bin/*|/usr/sbin/*|/usr/share/*|/lib/*|/usr/lib/*|/boot/*|/opt/*)
                return 0
                ;;
            *)
                die "Symlink escape attack: absolute target outside allowed system directories: $link_rel -> $target"
                ;;
        esac
    fi

    # For relative symlinks, calculate directory depth under payload root
    local depth=0
    if [ "$dir_part" != "." ]; then
        local IFS='/'
        local -a addr
        read -ra addr <<< "$dir_part"
        depth=${#addr[@]}
    fi

    local cur_depth=$depth
    local IFS='/'
    local -a parts
    read -ra parts <<< "$target"
    for p in "${parts[@]}"; do
        if [ "$p" = ".." ]; then
            cur_depth=$((cur_depth - 1))
            if [ $cur_depth -lt 0 ]; then
                die "Relative symlink escapes target root: $link_rel -> $target"
            fi
        elif [ -n "$p" ] && [ "$p" != "." ]; then
            cur_depth=$((cur_depth + 1))
        fi
    done
    return 0
}

# Source-side x/ path and symlink audit is delegated to spm validate-source
# (called before any source mutation). Post-pack archive audit below still
# uses the private helper, unchanged.

# 4. Service snippet mode normalization -- only AFTER validate-source passed.
# Content auditing and vocabulary are exclusively spm's shared validator.
SERVICE_DIR="$SOURCE_DIR/x/usr/share/ninit/services"
if [ -d "$SERVICE_DIR" ] && [ ! -L "$SERVICE_DIR" ]; then
    log "Normalizing validated ninit service snippet modes in $SERVICE_DIR..."
    while IFS= read -r -d '' sfile; do
        [ -f "$sfile" ] && [ ! -L "$sfile" ] || continue
        chmod 0644 "$sfile"
    done < <(find "$SERVICE_DIR" -mindepth 1 -maxdepth 1 -print0)
fi

# T1: a device node, FIFO or socket in the source payload must never reach
# the archive. Reject them here, before .META/files is generated (the old
# `find ! -type d` below would have listed them as payload entries).
special_files=$(find -H "$SOURCE_DIR/x" ! -type f ! -type d ! -type l 2>/dev/null || true)
[ -z "$special_files" ] || die "Special file (device/FIFO/socket) in package payload: $special_files"
special_files=$(find -H "$SOURCE_DIR/.META" ! -type f ! -type d 2>/dev/null || true)
[ -z "$special_files" ] || die "Special file in package metadata: $special_files"

# Static ELF verification across ELF payloads (fail-closed)
while IFS= read -r -d '' pfile; do
    magic="$(od -N 4 -An -tx1 "$pfile" 2>/dev/null | tr -d ' \n' || true)"
    if [ "$magic" = "7f454c46" ]; then
        command -v readelf >/dev/null 2>&1 || die "readelf is required to verify ELF payloads: $pfile"
        readelf -h "$pfile" >/dev/null 2>&1 || die "Invalid ELF binary in package payload: $pfile"
        if readelf -lW "$pfile" 2>/dev/null | grep -E -q '(^|[[:space:]])INTERP([[:space:]]|$)|PT_INTERP'; then
            die "Dynamically linked ELF (PT_INTERP) is forbidden in package payload: $pfile"
        fi
        rel_pfile="${pfile#"$SOURCE_DIR/x/"}"
        case "$rel_pfile" in
            bin/*|sbin/*|usr/bin/*|usr/sbin/*)
                # A static PIE keeps DYNAMIC for self-relocation but has no
                # interpreter and no DT_NEEDED. An ordinary dynamic executable
                # still declares its shared libraries through DT_NEEDED, so
                # only reject when that entry is present.
                if readelf -lW "$pfile" 2>/dev/null | grep -E -q '[[:space:]]DYNAMIC[[:space:]]'; then
                    if ! dyn_out=$(readelf -dW "$pfile" 2>/dev/null); then
                        die "readelf -d failed to inspect executable payload: $pfile"
                    fi
                    if printf '%s\n' "$dyn_out" | grep -F -q '(NEEDED)'; then
                        die "Dynamically linked ELF (DT_NEEDED) is forbidden in executable payload: $pfile"
                    fi
                    # Only a static PIE may keep DYNAMIC: DF_1_PIE is the
                    # marker, so a shared object is still rejected.
                    if ! printf '%s\n' "$dyn_out" | grep -E -q '\(FLAGS_1\).*PIE'; then
                        die "DYNAMIC ELF without DF_1_PIE (not a static PIE) in executable payload: $pfile"
                    fi
                fi
                ;;
        esac
    fi
done < <(find -H "$SOURCE_DIR/x" -type f -print0)

# 5. Auto-generate .META/files
log "Generating .META/files manifest..."
(
    cd "$SOURCE_DIR/x"
    {
        find . -mindepth 1 -type d | sed 's|^\./||' | sed 's|$|/|'
        find . -mindepth 1 ! -type d | sed 's|^\./||'
    } | LC_ALL=C sort > "$SOURCE_DIR/.META/files"
)

# Verify .META/files is clean
while IFS= read -r fline; do
    [ -n "$fline" ] || continue
    if [[ "$fline" =~ ^/ ]] || [[ "$fline" =~ // ]] || printf '%s\n' "$fline" | grep -qE '(^|/)\.\.(/|$)'; then
        die "Invalid entry in generated .META/files: $fline"
    fi
    if [[ "$fline" == */ ]]; then
        [ ! -L "$SOURCE_DIR/x/${fline%/}" ] && [ -d "$SOURCE_DIR/x/$fline" ] || die "Directory entry in .META/files does not exist: $fline"
    else
        [ -f "$SOURCE_DIR/x/$fline" ] || [ -L "$SOURCE_DIR/x/$fline" ] || die "File entry in .META/files does not exist: $fline"
    fi
done < "$SOURCE_DIR/.META/files"

# 6. Auto-generate .META/sha256
log "Generating .META/sha256 checksums..."
(
    cd "$SOURCE_DIR/x"
    find . -type f | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r f; do
        sha256sum "$f"
    done > "$SOURCE_DIR/.META/sha256"
)

# 7. Construct package filenames
if [ "$USE_GZ" = true ]; then
    PKG_EXT="spm.tar.gz"
else
    PKG_EXT="spm.tar.xz"
fi

PKG_FILE_CANONICAL="${OUTPUT_DIR}/${PKG_NAME}-${PKG_VERSION}-${PKG_RELEASE}-${PKG_ARCH}.${PKG_EXT}"
PKG_FILE_SHORT="${OUTPUT_DIR}/${PKG_NAME}-${PKG_VERSION}-${PKG_ARCH}.${PKG_EXT}"
TMP_PKG="${OUTPUT_DIR}/.tmp-${PKG_NAME}-$$.${PKG_EXT}"

log "Packing deterministic archive for $PKG_NAME ($PKG_EXT)..."

# Bundle the license texts and written source/relink offer with EVERY package
# archive (including standalone packages such as ninit) under .META/legal/.
# The legal tree is staged outside the source directory so building a package
# never mutates tracked package sources; it is intentionally not part of the
# installed x/ payload, avoiding file collisions between packages.
LEGAL_STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sane-pkg-legal.XXXXXX")"
mkdir -p "$LEGAL_STAGE_DIR/.META/legal/licenses"
for legal_rel in "${LEGAL_FILES[@]}"; do
    install -m 0644 "$REPO_ROOT/$legal_rel" "$LEGAL_STAGE_DIR/.META/legal/$legal_rel"
done
cp -a "$REPO_ROOT/licenses/." "$LEGAL_STAGE_DIR/.META/legal/licenses/"
chmod -R u+rwX,go+rX,go-w "$LEGAL_STAGE_DIR/.META/legal"

# 8. Create deterministic tarball
# Packing contract:
#   --sort=name : sorted directory entries
#   --owner=0 --group=0 --numeric-owner : root:root UID/GID 0
#   --mtime=@0 : Unix epoch timestamp
#   --mode="u+rw,go-w,a-s" : preserve 0600/0700 secrets, normalize 0664->0644 / 0775->0755, strip setuid/setgid
#   --hard-dereference : avoid packing tar hardlinks from scratch tree copies
TAR_BASE_CMD=(
    tar
    --sort=name
    --owner=0
    --group=0
    --numeric-owner
    --mtime="@${SOURCE_DATE_EPOCH:-0}"
    --mode="u+rw,go-w,a-s"
    --hard-dereference
    -cf -
    -C "$SOURCE_DIR"
    ./.META
    -C "$LEGAL_STAGE_DIR"
    ./.META/legal
    -C "$SOURCE_DIR"
    ./x
)

if [ "$USE_GZ" = true ]; then
    "${TAR_BASE_CMD[@]}" | gzip -n -9 > "$TMP_PKG"
else
    # Single-threaded xz (-T1) for bit-for-bit determinism regardless of stream size or host CPU count;
    # moderate dictionary size (4 MiB) bounds decompression RAM to < 8 MB
    "${TAR_BASE_CMD[@]}" | xz -T1 --lzma2=dict=4MiB > "$TMP_PKG"
fi

# 9. Post-pack archive audit (tar-slip & invariant verification)
log "Verifying archive security and anti-tar-slip invariants..."

# Verify all entry paths
while IFS= read -r member; do
    [ -n "$member" ] || continue
    # Reject leading slashes
    if [[ "$member" =~ ^/ ]]; then
        rm -f "$TMP_PKG"
        die "Archive audit failed: member has leading slash: $member"
    fi
    # Reject path traversal components
    if printf '%s\n' "$member" | grep -qE '(^|/)\.\.(/|$)'; then
        rm -f "$TMP_PKG"
        die "Archive audit failed: member contains traversal component: $member"
    fi
    # Reject entries outside ./.META/ or ./x/
    if [[ ! "$member" =~ ^\./(\.META|x)(/|$) ]]; then
        rm -f "$TMP_PKG"
        die "Archive audit failed: unexpected root entry: $member"
    fi
done < <(tar -tf "$TMP_PKG")

# Verify symlink targets, hardlinks, and special files inside archive
while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
        h*|-*" -> "*)
            rm -f "$TMP_PKG"
            die "Archive audit failed: hard links are forbidden: $line"
            ;;
        b*|c*|p*|s*|\?*)
            rm -f "$TMP_PKG"
            die "Archive audit failed: special files are forbidden: $line"
            ;;
    esac
    # Reject any symlink in ./.META/ or for ./.META or ./x itself
    if [[ "$line" =~ ^l.*[[:space:]](\./\.META(/[^[:space:]]+)?|\./x/?)[[:space:]]-\> ]]; then
        rm -f "$TMP_PKG"
        die "Archive audit failed: symlinks are forbidden for ${BASH_REMATCH[1]}"
    fi
    # Symlink line format in tar -tvf: lrwxrwxrwx ... ./x/path -> target
    if [[ "$line" =~ ^l.*[[:space:]](\./x/[^[:space:]]+)[[:space:]]-\>[[:space:]](.+)$ ]]; then
        link_path="${BASH_REMATCH[1]}"
        link_target="${BASH_REMATCH[2]}"
        rel_link="${link_path#\./x/}"
        verify_symlink_safety "$rel_link" "$link_target"
    fi
done < <(tar -tvf "$TMP_PKG")

# 10. Atomic commit
# Archive names omit the epoch, so refuse to silently replace an existing
# archive that carries a different package identity (for example epoch 0 vs 1).
if [ -e "$PKG_FILE_CANONICAL" ] || [ -L "$PKG_FILE_CANONICAL" ]; then
    existing_manifest="$(tar -xOf "$PKG_FILE_CANONICAL" ./.META/package 2>/dev/null)" || \
        die "Refusing to replace existing archive with unreadable metadata: $PKG_FILE_CANONICAL"
    ex_name="$(printf '%s\n' "$existing_manifest" | grep -E '^[[:space:]]*name=' | head -n 1 | cut -d= -f2- | tr -d '\r\n' || true)"
    ex_version="$(printf '%s\n' "$existing_manifest" | grep -E '^[[:space:]]*version=' | head -n 1 | cut -d= -f2- | tr -d '\r\n' || true)"
    ex_release="$(printf '%s\n' "$existing_manifest" | grep -E '^[[:space:]]*release=' | head -n 1 | cut -d= -f2- | tr -d '\r\n' || true)"
    ex_epoch="$(printf '%s\n' "$existing_manifest" | grep -E '^[[:space:]]*epoch=' | head -n 1 | cut -d= -f2- | tr -d '\r\n' || true)"
    [ -n "$ex_release" ] || ex_release="1"
    ex_identity_out="$("$RESOLVE_HELPER" package-identity "$ex_version" "$ex_release" "$ex_epoch" 2>/dev/null)" || \
        die "Refusing to replace existing archive with invalid package identity: $PKG_FILE_CANONICAL"
    ex_full_identity="$(printf '%s\n' "$ex_identity_out" | cut -f4)"
    if [ "$ex_name" != "$PKG_NAME" ] || [ "$ex_full_identity" != "$PKG_FULL_IDENTITY" ]; then
        die "Refusing to replace existing archive with different package identity: $PKG_FILE_CANONICAL (existing ${ex_name}=${ex_full_identity}, new ${PKG_NAME}=${PKG_FULL_IDENTITY})"
    fi
fi
mv -fT "$TMP_PKG" "$PKG_FILE_CANONICAL"

# Provide short alias if different
if [ "$PKG_FILE_CANONICAL" != "$PKG_FILE_SHORT" ]; then
    ln -f "$PKG_FILE_CANONICAL" "$PKG_FILE_SHORT" 2>/dev/null || cp -p "$PKG_FILE_CANONICAL" "$PKG_FILE_SHORT"
fi

log "SUCCESS: Package created -> $PKG_FILE_CANONICAL"
if [ "$PKG_FILE_CANONICAL" != "$PKG_FILE_SHORT" ]; then
    log "Alias created -> $PKG_FILE_SHORT"
fi
