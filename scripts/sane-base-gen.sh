#!/usr/bin/env bash
# Generate and validate the sane-base metadata from its single source manifest.
#
# v1 decisions: sane-base is a true meta-package (type=meta, empty payload) and
# its full transitive closure is flattened into exact version-release pins in
# .META/depends. The manifest lists only direct members with category/reason.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PACKAGES_DIR="$REPO_ROOT/distro/packages"
MANIFEST="$REPO_ROOT/packages/sane-base/sane-base.manifest"
OUT_DIR="$REPO_ROOT/packages/sane-base/.META"
CHECK_ONLY=0

die() { printf 'ERROR: sane-base-gen: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --packages) [ $# -ge 2 ] || die "--packages requires a directory"; PACKAGES_DIR="$2"; shift 2 ;;
        --manifest) [ $# -ge 2 ] || die "--manifest requires a file"; MANIFEST="$2"; shift 2 ;;
        --out) [ $# -ge 2 ] || die "--out requires a directory"; OUT_DIR="$2"; shift 2 ;;
        --check) CHECK_ONLY=1; shift ;;
        -h|--help)
            printf 'Usage: %s [--packages DIR] [--manifest FILE] [--out DIR] [--check]\n' "$0"
            exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] || die "manifest not found or is a symlink: $MANIFEST"
[ -d "$PACKAGES_DIR" ] || die "packages directory not found: $PACKAGES_DIR"

# Locate the same resolver helper used by spm/build-package.
RESOLVE_HELPER=""
RESOLVE_HELPER_TMP=""
cleanup() { [ -z "$RESOLVE_HELPER_TMP" ] || rm -f "$RESOLVE_HELPER_TMP" 2>/dev/null || true; }
trap cleanup EXIT
if [ -n "${SPM_RESOLVE_HELPER:-}" ] && [ -x "$SPM_RESOLVE_HELPER" ]; then
    RESOLVE_HELPER="$SPM_RESOLVE_HELPER"
elif [ -x "$REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve" ]; then
    RESOLVE_HELPER="$REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve"
elif [ -x "/usr/libexec/spm-resolve" ]; then
    RESOLVE_HELPER="/usr/libexec/spm-resolve"
elif command -v spm-resolve >/dev/null 2>&1; then
    RESOLVE_HELPER="$(command -v spm-resolve)"
elif [ -f "$REPO_ROOT/packages/spm/spm-resolve.c" ] && command -v "${CC:-cc}" >/dev/null 2>&1; then
    RESOLVE_HELPER_TMP="$(mktemp "${TMPDIR:-/tmp}/sane-base-resolve.XXXXXX")" || die "cannot create helper temp path"
    if ! "${CC:-cc}" -O2 -Wall -Wextra -Werror -std=c11 "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$RESOLVE_HELPER_TMP" 2>/dev/null; then
        die "failed to build temporary spm-resolve helper"
    fi
    chmod 0755 "$RESOLVE_HELPER_TMP" 2>/dev/null || true
    RESOLVE_HELPER="$RESOLVE_HELPER_TMP"
fi
[ -n "$RESOLVE_HELPER" ] || die "spm-resolve helper not available"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sane-base-gen.XXXXXX")"
cleanup_all() { rm -rf "$TMP"; cleanup; }
trap cleanup_all EXIT

# Parse the manifest strictly: generation, arch, and direct member rows.
GENERATION=""
BASE_ARCH=""
generation_seen=0
arch_seen=0
declare -A seen_members=()
: > "$TMP/direct.tsv"
line_no=0
while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    line="${line%$'\r'}"
    case "$line" in
        ''|'#'*) continue ;;
    esac
    if printf '%s' "$line" | LC_ALL=C grep -q '[[:cntrl:]]'; then
        die "manifest line $line_no contains control characters"
    fi
    case "$line" in
        generation=*)
            [ "$generation_seen" -eq 0 ] || die "duplicate generation in manifest"
            generation_seen=1
            GENERATION="${line#generation=}"
            ;;
        arch=*)
            [ "$arch_seen" -eq 0 ] || die "duplicate arch in manifest"
            arch_seen=1
            BASE_ARCH="${line#arch=}"
            ;;
        member\|*)
            # Exactly five fields: a trailing empty sixth field is also invalid.
            pipes="${line//[^|]/}"
            [ "${#pipes}" -eq 4 ] || die "manifest line $line_no: member row must have 5 fields: member|name|version-release|category|reason"
            m_kind=""; m_name=""; m_ver=""; m_cat=""; m_reason=""; m_extra=""
            IFS='|' read -r m_kind m_name m_ver m_cat m_reason m_extra <<EOF
$line
EOF
            [ "$m_kind" = "member" ] || die "manifest line $line_no: malformed member row"
            [ -z "$m_extra" ] || die "manifest line $line_no: member row must have 5 fields: member|name|version-release|category|reason"
            printf '%s' "$m_name" | grep -qE '^[a-z0-9][a-z0-9-]*$' || die "manifest line $line_no: invalid member name '$m_name'"
            if [ -n "${seen_members[$m_name]:-}" ]; then
                die "manifest duplicate member '$m_name'"
            fi
            seen_members[$m_name]=1
            [ -n "$m_ver" ] || die "manifest line $line_no: missing exact version-release for '$m_name'"
            [ -n "$m_cat" ] || die "manifest line $line_no: missing category for '$m_name'"
            [ -n "$m_reason" ] || die "manifest line $line_no: missing reason for '$m_name'"
            printf '%s' "$m_cat" | grep -qE '^[a-z0-9][a-z0-9/_-]*$' || die "manifest line $line_no: invalid category '$m_cat'"
            # Canonical complete version-release grammar from resolver #123.
            canon="$("$RESOLVE_HELPER" validate-version "$m_ver" 2>/dev/null)" || \
                die "manifest line $line_no: exact pin '$m_name=$m_ver' is not a complete canonical version-release"
            [ "$canon" = "$m_ver" ] || die "manifest line $line_no: exact pin '$m_name=$m_ver' is not canonical (expected '$canon')"
            "$RESOLVE_HELPER" validate-constraint "$m_name=$m_ver" >/dev/null 2>&1 || \
                die "manifest line $line_no: invalid exact pin '$m_name=$m_ver'"
            printf '%s\t%s\t%s\t%s\n' "$m_name" "$m_ver" "$m_cat" "$m_reason" >> "$TMP/direct.tsv"
            ;;
        *) die "manifest line $line_no: unexpected entry" ;;
    esac
done < "$MANIFEST"

[ -n "$GENERATION" ] || die "manifest missing generation="
printf '%s' "$GENERATION" | grep -qE '^[1-9][0-9]*$' || die "manifest generation must be a positive integer"
[ "$BASE_ARCH" = "x86_64" ] || die "manifest arch must be x86_64"
[ "$(wc -l < "$TMP/direct.tsv")" -gt 0 ] || die "manifest has no direct members"

# Inspect every candidate archive's metadata once. Duplicate identities with
# different bytes are ambiguous and rejected; identical alias copies are okay.
: > "$TMP/candidates.tsv"
declare -A cand_seen=()
shopt -s nullglob
archives=("$PACKAGES_DIR"/*.spm.tar.xz)
shopt -u nullglob
[ "${#archives[@]}" -gt 0 ] || die "no .spm.tar.xz archives in $PACKAGES_DIR"

for archive in "${archives[@]}"; do
    case "$archive" in *$'\t'*|*$'\n'*) die "archive path contains control characters" ;; esac
    meta_file="$TMP/meta.$$.tmp"
    dep_file="$TMP/deps.$$.tmp"
    rm -f "$meta_file" "$dep_file"
    tar -xOf "$archive" ./.META/package > "$meta_file" 2>/dev/null || die "cannot read .META/package from $archive"
    "$RESOLVE_HELPER" validate-manifest "$meta_file" >/dev/null 2>&1 || die "invalid package manifest in $archive"
    get() { sed -n "s/^$1=//p" "$meta_file" | head -n1 | tr -d '\r'; }
    c_name="$(get name)"; c_version="$(get version)"; c_release="$(get release)"
    c_epoch="$(get epoch)"; c_arch="$(get arch)"; c_base="$(get base)"
    c_type="$(get type)"
    [ -n "$c_release" ] || c_release="1"
    [ -n "$c_base" ] || c_base="false"
    [ -n "$c_type" ] || c_type="package"
    [ -n "$c_name" ] || die "archive missing name: $archive"
    [ "$c_arch" = "x86_64" ] || [ "$c_arch" = "all" ] || die "invalid arch '$c_arch' in $archive"
    [ "$c_base" = "true" ] || [ "$c_base" = "false" ] || die "invalid base flag in $archive"
    case "$c_type" in package|meta) ;; *) die "invalid type '$c_type' in $archive" ;; esac
    ident="$("$RESOLVE_HELPER" package-identity "$c_version" "$c_release" "$c_epoch" 2>/dev/null)" || die "invalid version identity in $archive"
    IFS="$(printf '\t')" read -r c_epoch c_up c_release c_full <<< "$ident"

    # Save the complete listing first: a `tar -tf | grep -q` pipeline exits
    # early and, with pipefail, reports failure after grep finds the member,
    # which would silently discard a valid .META/depends.
    tar -tf "$archive" > "$TMP/tarlist" 2>/dev/null || die "cannot read archive listing: $archive"
    if grep -qxF './.META/depends' "$TMP/tarlist"; then
        tar -xOf "$archive" ./.META/depends > "$dep_file" 2>/dev/null || die "cannot read .META/depends from $archive"
    else
        : > "$dep_file"
    fi
    "$RESOLVE_HELPER" validate-install-depends "$dep_file" >/dev/null 2>&1 || die "invalid .META/depends in $archive"
    "$RESOLVE_HELPER" normalize-dependencies "$dep_file" > "$TMP/deps.norm" || die "cannot normalize depends in $archive"
    "$RESOLVE_HELPER" manifest-dependencies "$meta_file" > "$TMP/deps.mf" || die "cannot parse manifest dependencies in $archive"
    if [ -s "$TMP/deps.norm" ] && [ -s "$TMP/deps.mf" ]; then
        cmp -s "$TMP/deps.norm" "$TMP/deps.mf" || die "dependency mismatch between .META/package and .META/depends in $archive"
        cp "$TMP/deps.norm" "$TMP/deps.use"
    elif [ -s "$TMP/deps.norm" ]; then
        cp "$TMP/deps.norm" "$TMP/deps.use"
    elif [ -s "$TMP/deps.mf" ]; then
        cp "$TMP/deps.mf" "$TMP/deps.use"
    else
        : > "$TMP/deps.use"
    fi

    sha="$(sha256sum "$archive" | cut -d' ' -f1)"
    key="$c_name=$c_epoch:$c_up-$c_release/$c_arch"
    if [ -n "${cand_seen[$key]:-}" ]; then
        prev_src="${cand_seen[$key]}"
        prev_sha="$(sha256sum "$prev_src" | cut -d' ' -f1)"
        [ "$prev_sha" = "$sha" ] || die "ambiguous duplicate candidate identity $key ($prev_src vs $archive)"
        continue
    fi
    cand_seen[$key]="$archive"
    # Save normalized deps per candidate path (source path is unique per key).
    cp "$TMP/deps.use" "$TMP/cdeps.$c_name.$c_epoch.$c_up.$c_release.$c_arch"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$c_name" "$c_epoch" "$c_up" "$c_release" "$c_arch" "$archive" "$sha" "$TMP/cdeps.$c_name.$c_epoch.$c_up.$c_release.$c_arch" >> "$TMP/candidates.tsv"
done
rm -f "$TMP/meta.$$.tmp" "$TMP/deps.$$.tmp" "$TMP/deps.norm" "$TMP/deps.mf" "$TMP/deps.use"

# Every direct member must have its exact version present in the target set.
while IFS=$'\t' read -r d_name d_ver d_cat d_reason; do
    found=0
    while IFS=$'\t' read -r c_name c_epoch c_up c_rel c_arch _c_src _c_sha _c_deps; do
        [ "$c_name" = "$d_name" ] || continue
        if [ "$c_epoch" = "0" ]; then c_full="$c_up-$c_rel"; else c_full="$c_epoch:$c_up-$c_rel"; fi
        [ "$c_full" = "$d_ver" ] || continue
        [ "$c_arch" = "x86_64" ] || [ "$c_arch" = "all" ] || \
            die "direct member '$d_name' has incompatible arch '$c_arch'"
        found=1
        break
    done < "$TMP/candidates.tsv"
    [ "$found" -eq 1 ] || die "direct member $d_name=$d_ver not available in $PACKAGES_DIR"
done < "$TMP/direct.tsv"

# Build resolver input from every candidate; request all direct exact pins.
{
    printf 'arch\tx86_64\n'
    printf 'policy\tinstall\n'
    while IFS=$'\t' read -r d_name d_ver d_cat d_reason; do
        printf 'request\t%s=%s\n' "$d_name" "$d_ver"
    done < "$TMP/direct.tsv"
    while IFS=$'\t' read -r c_name c_epoch c_up c_rel c_arch c_src c_sha _c_deps; do
        printf 'candidate\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tok\n' \
            "$c_name" "$c_epoch" "$c_up" "$c_rel" "$c_arch" "$c_src" "$c_sha"
        dep_path="$TMP/cdeps.$c_name.$c_epoch.$c_up.$c_rel.$c_arch"
        while IFS= read -r dep || [ -n "$dep" ]; do
            [ -n "$dep" ] || continue
            printf 'cdep\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$c_name" "$c_epoch" "$c_up" "$c_rel" "$c_arch" "$dep"
        done < "$dep_path"
    done < "$TMP/candidates.tsv"
} > "$TMP/resolver.in"

if ! "$RESOLVE_HELPER" resolve < "$TMP/resolver.in" > "$TMP/plan.txt" 2> "$TMP/resolver.err"; then
    cat "$TMP/resolver.err" >&2 || true
    die "closure resolution failed (unknown package, missing exact version, cycle, arch mismatch or constraint conflict)"
fi
[ -s "$TMP/plan.txt" ] || die "resolver produced an empty closure"

: > "$TMP/closure.tsv"
: > "$TMP/depends.candidate"
while IFS=$'\t' read -r action p_name p_epoch p_up p_rel _ _ _ _; do
    [ -n "$action" ] || continue
    case "$action" in
        install) ;;
        *) die "unexpected resolver action '$action' while computing closure" ;;
    esac
    if [ "$p_epoch" = "0" ]; then p_full="$p_up-$p_rel"; else p_full="$p_epoch:$p_up-$p_rel"; fi
    printf '%s\t%s\n' "$p_name" "$p_full" >> "$TMP/closure.tsv"
    printf '%s=%s\n' "$p_name" "$p_full" >> "$TMP/depends.candidate"
done < "$TMP/plan.txt"
LC_ALL=C sort -u "$TMP/depends.candidate" -o "$TMP/depends.candidate"
[ "$(wc -l < "$TMP/closure.tsv")" -eq "$(wc -l < "$TMP/depends.candidate")" ] || die "duplicate member in computed closure"

# Provenance of each closure member: direct rows come from the manifest
# (category + reason); transitive members are attributed to the selected
# closure packages that require them. Edges are collected only from the
# identities the resolver actually selected, so an unused archive of another
# version cannot change the recorded via= parents.
: > "$TMP/edges.tsv"
while IFS=$'\t' read -r p_action p_name p_epoch p_up p_rel p_arch _p_rest; do
    [ -n "$p_action" ] || continue
    c_row="$(awk -F'\t' -v n="$p_name" -v e="$p_epoch" -v u="$p_up" -v r="$p_rel" -v a="$p_arch" \
        '($1 "|" $2 "|" $3 "|" $4 "|" $5) == (n "|" e "|" u "|" r "|" a) {print; exit}' "$TMP/candidates.tsv")"
    [ -n "$c_row" ] || die "resolver selected unknown candidate identity $p_name=$p_epoch:$p_up-$p_rel/$p_arch"
    {
        IFS=$'\t' read -r _s_name _s_epoch _s_up _s_rel _s_arch _s_src _s_sha s_deps
    } <<EOF
$c_row
EOF
    while IFS= read -r dep || [ -n "$dep" ]; do
        [ -n "$dep" ] || continue
        dep_name="$(printf '%s' "$dep" | sed 's/[<>=].*$//')"
        [ -n "$dep_name" ] || continue
        printf '%s\t%s\n' "$p_name" "$dep_name" >> "$TMP/edges.tsv"
    done < "$s_deps"
done < "$TMP/plan.txt"
: > "$TMP/closure"
while IFS=$'\t' read -r action p_name p_epoch p_up p_rel _ _ _ _; do
    [ -n "$action" ] || continue
    if [ "$p_epoch" = "0" ]; then p_full="$p_up-$p_rel"; else p_full="$p_epoch:$p_up-$p_rel"; fi
    direct_row="$(awk -F'\t' -v n="$p_name" '$1==n {print; exit}' "$TMP/direct.tsv")"
    if [ -n "$direct_row" ]; then
        {
            IFS=$'\t' read -r d_name d_ver d_cat d_reason
        } <<EOF
$direct_row
EOF
        [ "$d_ver" = "$p_full" ] || die "direct member $p_name pin changed during closure resolution"
        printf 'direct\t%s\t%s\t%s\t%s\n' "$d_name" "$p_full" "$d_cat" "$d_reason" >> "$TMP/closure"
    else
        via="$(awk -F'\t' -v d="$p_name" '
            NR==FNR { if (NF) sel[$1]=1; next }
            sel[$1] && $2==d { print $1 }
        ' "$TMP/closure.tsv" "$TMP/edges.tsv" | LC_ALL=C sort -u | awk 'BEGIN{out=""} {out=(out ? out "," $0 : $0)} END{print out}')"
        printf 'transitive\t%s\t%s\tvia=%s\n' "$p_name" "$p_full" "${via:-unknown}" >> "$TMP/closure"
    fi
done < "$TMP/plan.txt"
LC_ALL=C sort "$TMP/closure" -o "$TMP/closure"

# Confirm every direct request is satisfied at exactly its pinned version.
while IFS=$'\t' read -r d_name d_ver d_cat d_reason; do
    line="$d_name=$d_ver"
    grep -qxF "$line" "$TMP/depends.candidate" || \
        die "resolved closure does not contain requested direct exact pin '$line'"
done < "$TMP/direct.tsv"

# Closure changes require a sane-base generation bump. Existing generated
# metadata is the baseline; a missing baseline is a fresh generation.
old_gen=""
old_depends="$OUT_DIR/depends"
if [ -f "$OUT_DIR/package" ]; then
    old_gen="$(sed -n 's/^generation=//p' "$OUT_DIR/package" | head -n1)"
fi
if [ -f "$old_depends" ]; then
    if [ -n "$old_gen" ]; then
        [ "$GENERATION" -ge "$old_gen" ] || die "generation $GENERATION is lower than existing generation $old_gen"
        if [ "$GENERATION" -eq "$old_gen" ] && ! cmp -s "$old_depends" "$TMP/depends.candidate"; then
            die "sane-base closure changed without a generation bump (generation=$GENERATION)"
        fi
        if [ "$GENERATION" -eq "$old_gen" ] && [ -f "$OUT_DIR/closure" ] && \
           ! cmp -s "$OUT_DIR/closure" "$TMP/closure"; then
            die "sane-base closure provenance changed without a generation bump (generation=$GENERATION)"
        fi
    fi
fi

# Compose generated metadata bytes.
manifest_sha="$(sha256sum "$MANIFEST" | cut -d' ' -f1)"
deps_csv="$(awk 'NF { out = (out ? out "," $0 : $0) } END { print out }' "$TMP/depends.candidate")"
{
    printf 'name=sane-base\n'
    printf 'version=%s\n' "$GENERATION"
    printf 'release=1\n'
    printf 'arch=%s\n' "$BASE_ARCH"
    printf 'description=S.A.N.E sane-base generation %s exact closure\n' "$GENERATION"
    printf 'type=meta\n'
    printf 'generation=%s\n' "$GENERATION"
    printf 'dependencies=%s\n' "$deps_csv"
    printf 'base=true\n'
} > "$TMP/package"
cp "$TMP/depends.candidate" "$TMP/depends"
: > "$TMP/files"
: > "$TMP/sha256"
cp "$MANIFEST" "$TMP/manifest"
printf '%s\n' "$manifest_sha" > "$TMP/manifest.sha256"

"$RESOLVE_HELPER" validate-manifest "$TMP/package" >/dev/null || die "generated manifest failed validation"
"$RESOLVE_HELPER" validate-install-depends "$TMP/depends" >/dev/null || die "generated depends failed validation"
"$RESOLVE_HELPER" normalize-dependencies "$TMP/depends" > "$TMP/depends.canon"
cmp -s "$TMP/depends" "$TMP/depends.canon" || die "generated depends is not canonical"

if [ "$CHECK_ONLY" -eq 1 ]; then
    for f in package depends files sha256 manifest manifest.sha256 closure; do
        [ -f "$OUT_DIR/$f" ] && [ ! -L "$OUT_DIR/$f" ] || die "missing generated metadata $OUT_DIR/$f (run scripts/sane-base-gen.sh)"
        cmp -s "$TMP/$f" "$OUT_DIR/$f" || die "stale generated metadata $OUT_DIR/$f does not match manifest/target archives (run scripts/sane-base-gen.sh)"
    done
    if [ -e "$OUT_DIR/../x" ] || [ -L "$OUT_DIR/../x" ]; then
        if [ -L "$OUT_DIR/../x" ] || [ ! -d "$OUT_DIR/../x" ] || \
           [ -n "$(find -H "$OUT_DIR/../x" -mindepth 1 -print -quit 2>/dev/null)" ]; then
            die "meta package payload x/ must be an empty directory"
        fi
    fi
    log "sane-base metadata is in sync (generation $GENERATION, $(wc -l < "$TMP/depends") closure members)"
    exit 0
fi

# Validate both output directories before creating anything: a symlinked
# $OUT_DIR/../x must not create a sibling directory at the symlink target.
[ ! -L "$OUT_DIR" ] || die "generated metadata directory must not be a symlink: $OUT_DIR"
[ ! -L "$OUT_DIR/../x" ] || die "meta payload directory must not be a symlink"
[ ! -e "$OUT_DIR" ] || [ -d "$OUT_DIR" ] || die "generated metadata path is not a directory: $OUT_DIR"
[ ! -e "$OUT_DIR/../x" ] || [ -d "$OUT_DIR/../x" ] || die "meta payload path is not a directory"
mkdir -p "$OUT_DIR" "$OUT_DIR/../x"
[ ! -L "$OUT_DIR" ] || die "generated metadata directory must not be a symlink: $OUT_DIR"
[ ! -L "$OUT_DIR/../x" ] || die "meta payload directory must not be a symlink"
if [ -n "$(find -H "$OUT_DIR/../x" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    die "meta package payload x/ must be empty"
fi
for f in package depends files sha256 manifest manifest.sha256 closure; do
    # mktemp creates a fresh, exclusive file so a pre-existing symlink at
    # $OUT_DIR/$f.tmp cannot redirect the write outside the output directory.
    tmp_out="$(mktemp "$OUT_DIR/$f.tmp.XXXXXX")" || die "cannot create temp file for $f"
    cp "$TMP/$f" "$tmp_out" || { rm -f "$tmp_out"; die "cannot stage generated $f"; }
    mv -fT "$tmp_out" "$OUT_DIR/$f" || { rm -f "$tmp_out"; die "cannot install generated $f"; }
done
log "generated sane-base generation $GENERATION (flattened closure: $(wc -l < "$TMP/depends") members)"
