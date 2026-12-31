#!/usr/bin/env bash
# Publish distro/packages/*.spm.tar.xz into the SANE package repository.
#
# Schema 2 index: versioned constraints, package epoch/type and a paired
# epoch/generation replay identity plus sane_generation (the sane-base
# generation, or 0 when no sane-base package is in the set).
#
# Publish order: immutable package objects first, signed index last.  The
# signing key never enters the repository.
#
# Usage:
#   scripts/publish-repo.sh [--packages DIR] [--out DIR] [--manifest FILE]
#                           [--s3 s3://bucket[/prefix]]... [--channel stable]
#                           [--epoch N] [--generation N] [--expires-days 90]
#                           [--key ~/.config/sane/minisign.key]
#                           [--pubkey scripts/repo/minisign.pub]
#
# --s3 is repeatable so both configured SPM buckets can be updated in one
# publication.  Remote generation rollback is deliberately unsupported in v1:
# rollback uses a caller-retained local snapshot of the generation archives.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PACKAGES_DIR="$REPO_ROOT/distro/packages"
OUT_DIR="$REPO_ROOT/distro/repo"
MANIFEST_FILE="$REPO_ROOT/packages/sane-base/sane-base.manifest"
S3_TARGETS=()
CHANNEL="stable"
GENERATION=""
EPOCH=""
EXPIRES_DAYS=90
SIGNING_KEY="${SIGNING_KEY:-$HOME/.config/sane/minisign.key}"
PUBKEY="$REPO_ROOT/scripts/repo/minisign.pub"

while [ $# -gt 0 ]; do
    case "$1" in
        --packages) PACKAGES_DIR="$2"; shift 2 ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        --manifest) MANIFEST_FILE="$2"; shift 2 ;;
        --s3) S3_TARGETS+=("$2"); shift 2 ;;
        --channel) CHANNEL="$2"; shift 2 ;;
        --epoch) EPOCH="$2"; shift 2 ;;
        --generation) GENERATION="$2"; shift 2 ;;
        --expires-days) EXPIRES_DAYS="$2"; shift 2 ;;
        --key) SIGNING_KEY="$2"; shift 2 ;;
        --pubkey) PUBKEY="$2"; shift 2 ;;
        -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; exit 1 ;;
    esac
done

case "$CHANNEL" in
    ""|*[!a-z0-9-]*) printf 'ERROR: invalid channel: %s\n' "$CHANNEL" >&2; exit 1 ;;
esac
for n in "$GENERATION" "$EPOCH"; do
    case "$n" in
        ""|0|*[!0-9]*) [ -n "$n" ] && { printf 'ERROR: generation/epoch must be a positive integer\n' >&2; exit 1; } ;;
    esac
done
case "$EXPIRES_DAYS" in
    ""|0|*[!0-9]*) printf 'ERROR: --expires-days must be a positive integer\n' >&2; exit 1 ;;
esac

command -v minisign >/dev/null 2>&1 || { printf 'ERROR: minisign is required\n' >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { printf 'ERROR: tar is required\n' >&2; exit 1; }
[ -f "$SIGNING_KEY" ] || { printf 'ERROR: signing key not found: %s\n' "$SIGNING_KEY" >&2; exit 1; }
[ -d "$PACKAGES_DIR" ] || { printf 'ERROR: packages dir not found: %s\n' "$PACKAGES_DIR" >&2; exit 1; }
if [ "${#S3_TARGETS[@]}" -gt 0 ]; then
    command -v aws >/dev/null 2>&1 || { printf 'ERROR: aws CLI is required for --s3\n' >&2; exit 1; }
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/packages"

# Resolver helper: same grammar/comparator as spm and sane-base-gen.
RESOLVE_HELPER=""
if [ -n "${SPM_RESOLVE_HELPER:-}" ] && [ -x "$SPM_RESOLVE_HELPER" ]; then
    RESOLVE_HELPER="$SPM_RESOLVE_HELPER"
elif [ -x "$REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve" ]; then
    RESOLVE_HELPER="$REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve"
elif [ -f "$REPO_ROOT/packages/spm/spm-resolve.c" ] && command -v "${CC:-cc}" >/dev/null 2>&1; then
    RESOLVE_HELPER="$STAGE/spm-resolve"
    "${CC:-cc}" -O2 -Wall -Wextra -Werror -std=c11 \
        "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$RESOLVE_HELPER" || {
        printf 'ERROR: cannot build spm-resolve helper for publication checks\n' >&2; exit 1; }
else
    printf 'ERROR: spm-resolve helper required for publication checks\n' >&2; exit 1
fi

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# S3 target decomposition (bucket/prefix per target).
S3_BUCKETS=(); S3_PREFIXES=()
for target in "${S3_TARGETS[@]}"; do
    t="${target%/}"
    p="${t#s3://}"
    b="${p%%/*}"
    [ "$b" != "$t" ] && [ -n "$b" ] || die "invalid --s3 target: $target"
    case "$t" in s3://*) ;; *) die "invalid --s3 target: $target" ;; esac
    if [ "$p" = "$b" ]; then pref=""; else pref="${p#*/}/"; fi
    S3_BUCKETS+=("$b"); S3_PREFIXES+=("$pref")
done

# Read a previous index document into shell-friendly key=value facts.
# Prints HEADER (schema, epoch, generation, sane_generation) and PACKAGE lines:
#   PACKAGE<TAB>name<TAB>epoch<TAB>version-release<TAB>arch<TAB>sha256<TAB>depends
parse_index_summary() {
    awk '
    function val(body,key, re,s) {
        re = "\"" key "\":\"[^\"]*\""
        if (!match(body,re)) return ""
        s=substr(body,RSTART,RLENGTH); sub("^\"" key "\":\"","",s); sub("\"$","",s); return s
    }
    NR==1 { next }
    /^"schema":/ { s=$0; sub(/^"schema":/,"",s); sub(/,$/,"",s); schema=s+0 }
    /^"epoch":/ { s=$0; sub(/^"epoch":/,"",s); sub(/,$/,"",s); epoch=s+0 }
    /^"generation":/ { s=$0; sub(/^"generation":/,"",s); sub(/,$/,"",s); gener=s+0 }
    /^"sane_generation":/ { s=$0; sub(/^"sane_generation":/,"",s); sub(/,$/,"",s); sgen=s+0 }
    /^\{/ {
        line=$0; sub(/},?$/,"",line); body=substr(line,2)
        n=val(body,"name"); if (n=="") next
        v=val(body,"version"); r=val(body,"release"); e=val(body,"epoch")
        if (e=="") e="0"
        a=val(body,"arch"); sha=val(body,"sha256"); dep=val(body,"depends")
        print "PACKAGE\t" n "\t" e "\t" v "-" r "\t" a "\t" sha "\t" dep
    }
    END { printf "HEADER\t%d\t%d\t%d\t%d\n", schema+0, epoch+0, gener+0, sgen+0 }
    ' "$1"
}

prev_index=""
prev_gen=0; prev_epoch=0; prev_schema=0; prev_sane_gen=0
# Gather a previous index from local output and every S3 target.  The highest
# previous replay generation is the floor; reading all targets keeps the two
# buckets from diverging in generation.
PREV_CANDIDATES=()
if [ -f "$OUT_DIR/index.json" ]; then PREV_CANDIDATES+=("$OUT_DIR/index.json"); fi
for i in "${!S3_BUCKETS[@]}"; do
    b="${S3_BUCKETS[$i]}"; pref="${S3_PREFIXES[$i]}"
    prev_file="$STAGE/prev-s3-$i.json"
    prev_err="$STAGE/prev-s3-$i.err"
    if aws s3 cp "s3://$b/${pref}index.json" "$prev_file" --only-show-errors 2>"$prev_err"; then
        PREV_CANDIDATES+=("$prev_file")
    else
        prev_rc=$?
        # Fail closed: only a confirmed missing object may start a fresh
        # repository. Every other failure (credentials, throttling, region,
        # network) must stop publication, otherwise the anti-replay gates
        # below would silently run against a zero floor.
        if grep -qE 'NoSuchKey|404|Not Found' "$prev_err"; then
            rm -f "$prev_file" "$prev_err"
        else
            printf 'ERROR: cannot read previous index from s3://%s/%sindex.json (exit %d)\n' \
                "$b" "$pref" "$prev_rc" >&2
            cat "$prev_err" >&2 || true
            exit 1
        fi
    fi
done
for prev in "${PREV_CANDIDATES[@]}"; do
    summary="$(parse_index_summary "$prev")"
    hdr="$(printf '%s\n' "$summary" | awk -F'\t' '$1=="HEADER" {print $4" "$3" "$2" "$5}')"
    # Fail closed: a downloaded but malformed/incomplete previous index must
    # never be treated as an empty repository, or the replay floor is lost and
    # an existing repository can be overwritten from generation 1.
    [ -n "$hdr" ] || die "previous index $prev is malformed or incomplete; refusing to derive a replay floor"
    read -r pg pe psch psg <<< "$hdr"
    case "$psch" in
        1|2) ;;
        *) die "previous index $prev has an unknown or missing schema version (got '$psch'); refusing to derive a replay floor" ;;
    esac
    case "$pg" in
        ""|0|*[!0-9]*) die "previous index $prev has no usable generation" ;;
    esac
    if [ "$psch" -eq 2 ]; then
        case "$pe" in
            ""|0|*[!0-9]*) die "previous schema 2 index $prev has no usable epoch" ;;
        esac
    fi
    # Same monotonic ordering the publisher and clients enforce: epoch first,
    # then generation. A diverged bucket with a lower epoch must not win.
    if [ "$pe" -gt "$prev_epoch" ] || { [ "$pe" -eq "$prev_epoch" ] && [ "$pg" -gt "$prev_gen" ]; }; then
        prev_gen="$pg"; prev_epoch="$pe"; prev_schema="$psch"; prev_index="$prev"; prev_sane_gen="$psg"
    fi
done
# Local publisher state is an extra guard against reusing a generation after
# the live index was removed or rolled back on disk. The saved state is always
# schema 2 (this publisher never wrote anything else), so restoring it also
# restores the schema-2 explicit epoch/generation checks.
STATE_FILE="$OUT_DIR/.publish-state"
state_gen=0; state_epoch=0; state_sane_gen=0
state_prev_non_sane=""; state_prev_sane_sha=""
if [ -f "$STATE_FILE" ]; then
    state_gen="$(sed -n 's/^generation=//p' "$STATE_FILE" | head -n1)"; state_gen="${state_gen:-0}"
    state_epoch="$(sed -n 's/^epoch=//p' "$STATE_FILE" | head -n1)"; state_epoch="${state_epoch:-0}"
    state_sane_gen="$(sed -n 's/^sane_generation=//p' "$STATE_FILE" | head -n1)"; state_sane_gen="${state_sane_gen:-0}"
    state_prev_non_sane="$(sed -n 's/^component=//p' "$STATE_FILE" | LC_ALL=C sort)"
    state_prev_sane_sha="$(sed -n 's/^sane_base_sha256=//p' "$STATE_FILE" | head -n1)"
    if [ "$state_epoch" -gt "$prev_epoch" ] || { [ "$state_epoch" -eq "$prev_epoch" ] && [ "$state_gen" -gt "$prev_gen" ]; }; then
        prev_gen="$state_gen"; prev_epoch="$state_epoch"; prev_sane_gen="$state_sane_gen"; prev_schema=2; prev_index=""
    fi
fi

# 1. Collect and validate package metadata from private staged copies.
declare -A entry_line=() entry_canon=() entry_name=() entry_sha=()
declare -A m_name=() m_version=() m_release=() m_epoch=() m_arch=() m_base=() m_type=() m_depends=() m_generation=()
shopt -s nullglob
archives=("$PACKAGES_DIR"/*.spm.tar.xz)
shopt -u nullglob
[ "${#archives[@]}" -gt 0 ] || die "no .spm.tar.xz packages in $PACKAGES_DIR"

for archive in "${archives[@]}"; do
    [ -f "$archive" ] || continue
    archive_name="$(basename "$archive")"
    case "$archive_name" in *$'\t'*|*$'\n'*|*$'\r'*) die "unsafe archive filename: $archive_name" ;; esac
    staged="$STAGE/incoming-$archive_name"
    cp "$archive" "$staged" || die "cannot copy $archive"
    archive_sha256="$(sha256sum "$staged" | cut -d' ' -f1)"
    tar -xOf "$staged" ./.META/package > "$STAGE/meta" 2>/dev/null || die "cannot read .META/package from $archive"
    "$RESOLVE_HELPER" validate-manifest "$STAGE/meta" >/dev/null 2>&1 || die "invalid .META/package in $archive"
    get() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n1 | tr -d '\r'; }
    meta_content="$(cat "$STAGE/meta")"
    name="$(get "$meta_content" name)"
    raw_version="$(get "$meta_content" version)"
    release="$(get "$meta_content" release)"; release="${release:-1}"
    epoch_field="$(get "$meta_content" epoch)"
    arch="$(get "$meta_content" arch)"
    base="$(get "$meta_content" base)"; base="${base:-false}"
    type="$(get "$meta_content" type)"; type="${type:-package}"
    generation_field="$(get "$meta_content" generation)"

    identity="$("$RESOLVE_HELPER" package-identity "$raw_version" "$release" "$epoch_field" 2>/dev/null)" || \
        die "invalid package version identity in $archive"
    IFS="$(printf '\t')" read -r epoch version release _ <<< "$identity"

    tar -xOf "$staged" ./.META/depends > "$STAGE/raw.depends" 2>/dev/null || : > "$STAGE/raw.depends"
    if [ -e "$STAGE/raw.depends" ]; then
        "$RESOLVE_HELPER" validate-install-depends "$STAGE/raw.depends" >/dev/null 2>&1 || \
            die "invalid .META/depends in $archive"
    fi
    "$RESOLVE_HELPER" normalize-dependencies "$STAGE/raw.depends" > "$STAGE/depends.norm" || \
        die "cannot normalize .META/depends in $archive"
    "$RESOLVE_HELPER" manifest-dependencies "$STAGE/meta" > "$STAGE/depends.manifest" || \
        die "cannot parse manifest dependencies in $archive"
    if [ -s "$STAGE/depends.norm" ] && [ -s "$STAGE/depends.manifest" ]; then
        cmp -s "$STAGE/depends.norm" "$STAGE/depends.manifest" || \
            die "dependency mismatch between .META/package and .META/depends in $archive"
        cp "$STAGE/depends.norm" "$STAGE/depends.effective"
    elif [ -s "$STAGE/depends.norm" ]; then
        cp "$STAGE/depends.norm" "$STAGE/depends.effective"
    elif [ -s "$STAGE/depends.manifest" ]; then
        cp "$STAGE/depends.manifest" "$STAGE/depends.effective"
    else
        : > "$STAGE/depends.effective"
    fi
    depends="$(awk 'NF { out = (out ? out "," $0 : $0) } END { print out }' "$STAGE/depends.effective")"

    for value in "$name" "$version" "$release" "$epoch" "$arch" "$base" "$type"; do
        case "$value" in
            ""|*[!A-Za-z0-9._+-]*) die "unsafe/empty metadata value in $archive" ;;
        esac
    done
    [ "$arch" = "x86_64" ] || [ "$arch" = "all" ] || die "invalid arch in $archive"
    [ "$base" = "true" ] || [ "$base" = "false" ] || die "invalid base flag in $archive"
    [ "$type" = "package" ] || [ "$type" = "meta" ] || die "invalid package type in $archive"
    if printf '%s' "$depends" | LC_ALL=C grep -q '[^A-Za-z0-9._,+~:=<>-]'; then
        die "unsafe depends value in $archive"
    fi

    canonical="$name-$version-$release-$arch.spm.tar.xz"
    is_canon=0
    [ "$archive_name" = "$canonical" ] && is_canon=1
    if [ -n "${entry_sha[$archive_sha256]:-}" ]; then
        # Same bytes under an alias (distro/packages keeps version-less names).
        if [ "$is_canon" -eq 1 ] && [ "${entry_canon[$archive_sha256]}" -eq 0 ]; then
            old_name="${entry_name[$archive_sha256]}"
            rm -f "$STAGE/packages/$old_name"
        else
            rm -f "$staged"
            continue
        fi
    fi
    entry_sha[$archive_sha256]="$archive_sha256"
    entry_canon[$archive_sha256]="$is_canon"
    entry_name[$archive_sha256]="$archive_name"
    m_name[$archive_sha256]="$name"; m_version[$archive_sha256]="$version"
    m_release[$archive_sha256]="$release"; m_epoch[$archive_sha256]="$epoch"
    m_arch[$archive_sha256]="$arch"; m_base[$archive_sha256]="$base"
    m_type[$archive_sha256]="$type"; m_depends[$archive_sha256]="$depends"
    m_generation[$archive_sha256]="$generation_field"
    entry_line[$archive_sha256]="{\"name\":\"$name\",\"version\":\"$version\",\"release\":\"$release\",\"epoch\":\"$epoch\",\"arch\":\"$arch\",\"base\":\"$base\",\"type\":\"$type\",\"depends\":\"$depends\",\"sha256\":\"$archive_sha256\",\"file\":\"packages/$archive_name\"}"
    tar -xOf "$staged" ./.META/files > "$STAGE/files-$archive_sha256" 2>/dev/null || : > "$STAGE/files-$archive_sha256"
    cp "$staged" "$STAGE/packages/$archive_name"
    rm -f "$staged"
done

count="${#entry_line[@]}"
[ "$count" -gt 0 ] || die "no packages collected"
entries="$(for sha256 in "${!entry_line[@]}"; do printf '%s\n' "${entry_line[$sha256]}"; done | sort)"

# 2. Single version per name (v1 index); duplicate names are rejected.
duplicates="$(printf '%s' "$entries" | grep -o '"name":"[^"]*"' | sort | uniq -d)"
[ -z "$duplicates" ] || die "duplicate package names in repository: $duplicates"

# 3. Sane-base generated metadata and publication gates.
sane_sha=""; sane_gen=0; sane_closure=""
candidate_non_sane=""
for sha256 in "${!entry_line[@]}"; do
    if [ "${m_name[$sha256]}" = "sane-base" ]; then
        sane_sha="$sha256"
        sane_gen="${m_generation[$sha256]}"
        sane_closure="${m_depends[$sha256]}"
    else
        candidate_non_sane="$candidate_non_sane${m_name[$sha256]}=${m_epoch[$sha256]}:${m_version[$sha256]}-${m_release[$sha256]}/${m_arch[$sha256]}/$sha256
"
    fi
done
candidate_non_sane="$(printf '%s' "$candidate_non_sane" | LC_ALL=C sort)"
if [ -n "$sane_sha" ]; then
    [ "${m_type[$sane_sha]}" = "meta" ] || die "sane-base must be type=meta"
    [ "${m_base[$sane_sha]}" = "true" ] || die "sane-base must be base=true"
    [ "${m_arch[$sane_sha]}" = "x86_64" ] || die "sane-base must be arch=x86_64"
    case "$sane_gen" in ""|0|*[!0-9]*) die "sane-base manifest missing positive generation=" ;; esac
    [ "${m_version[$sane_sha]}" = "$sane_gen" ] && [ "${m_release[$sane_sha]}" = "1" ] && [ "${m_epoch[$sane_sha]}" = "0" ] || \
        die "sane-base version must be generation=$sane_gen (release 1, epoch 0)"
    sane_stage="$STAGE/sane-inspect"
    rm -rf "$sane_stage"; mkdir -p "$sane_stage"
    sane_archive="$STAGE/packages/${entry_name[$sane_sha]}"
    tar -xOf "$sane_archive" ./.META/manifest > "$sane_stage/manifest" 2>/dev/null || \
        die "sane-base archive missing .META/manifest (stale generated metadata; run scripts/sane-base-gen.sh)"
    tar -xOf "$sane_archive" ./.META/manifest.sha256 > "$sane_stage/manifest.sha256" 2>/dev/null || \
        die "sane-base archive missing .META/manifest.sha256"
    embedded_sha="$(awk 'NR==1 {print $1}' "$sane_stage/manifest.sha256")"
    actual_manifest_sha="$(sha256sum "$sane_stage/manifest" | cut -d' ' -f1)"
    [ "$embedded_sha" = "$actual_manifest_sha" ] || die "sane-base embedded manifest checksum mismatch (stale metadata)"
    if [ -f "$MANIFEST_FILE" ] && [ ! -L "$MANIFEST_FILE" ]; then
        cmp -s "$MANIFEST_FILE" "$sane_stage/manifest" || \
            die "sane-base archive .META/manifest is stale relative to $MANIFEST_FILE (run scripts/sane-base-gen.sh)"
    fi
    manifest_gen="$(sed -n 's/^generation=//p' "$sane_stage/manifest" | head -n1 | tr -d '\r')"
    [ "$manifest_gen" = "$sane_gen" ] || die "sane-base manifest generation ($manifest_gen) differs from package generation ($sane_gen)"
    # Validate manifest direct member rows and collect exact pins.
    : > "$sane_stage/direct.pins"
    awk -F'|' '
        BEGIN { ok=1 }
        /^#/ || /^$/ { next }
        /^generation=/ { next }
        /^arch=/ { next }
        $1=="member" {
            if (NF != 5) { print "bad member row" > "/dev/stderr"; ok=0; exit 1 }
            if ($2 !~ /^[a-z0-9][a-z0-9-]*$/ || $3 !~ /^[A-Za-z0-9.+_~:-]+$/ || $4=="" || $5=="") {
                print "invalid member row" > "/dev/stderr"; ok=0; exit 1
            }
            if (seen[$2]++) { print "duplicate member " $2 > "/dev/stderr"; ok=0; exit 1 }
            print $2 "=" $3
            next
        }
        { print "unexpected manifest line" > "/dev/stderr"; ok=0; exit 1 }
        END { if (!ok) exit 1 }
    ' "$sane_stage/manifest" > "$sane_stage/direct.pins" || die "invalid sane-base manifest embedded in archive"
    # Archived depends must be a strictly flattened exact-pin closure.
    if [ -s "$STAGE/depends.norm" ] && [ -n "$sane_sha" ]; then :; fi
    # Re-read this archive's normalized depends into a per-sha file.
    raw_dep_file="$STAGE/sane-inspect/depends.norm"
    # Use the already-normalized value saved for this archive.
    tar -xOf "$sane_archive" ./.META/depends > "$raw_dep_file" 2>/dev/null || : > "$raw_dep_file"
    "$RESOLVE_HELPER" normalize-dependencies "$raw_dep_file" > "$STAGE/sane-inspect/depends.canon" || \
        die "invalid sane-base .META/depends"
    awk -F'=' '
        NF != 2 || $1 !~ /^[a-z0-9][a-z0-9-]*$/ || $2 !~ /^[A-Za-z0-9.+_~:-]+$/ || index($2,":") > 1 && 0 { bad=1 }
        $2 !~ /^([1-9][0-9]*:)?[A-Za-z0-9.+_~-]+-[0-9]+$/ { bad=1 }
        { if (seen[$1]++) bad=1; print }
        END { if (bad) exit 1 }
    ' "$STAGE/sane-inspect/depends.canon" > "$sane_stage/closure.pins" || \
        die "sane-base .META/depends must contain only flattened exact version-release pins"
    # Every direct pin must appear verbatim in the flattened closure.
    while IFS= read -r pin; do
        [ -n "$pin" ] || continue
        grep -qxF "$pin" "$sane_stage/closure.pins" || die "sane-base direct member pin '$pin' missing from flattened depends"
    done < "$sane_stage/direct.pins"
    # Resolver closure from direct manifest pins must equal the flattened closure.
    {
        printf 'arch\tx86_64\npolicy\tinstall\n'
        while IFS= read -r pin; do [ -n "$pin" ] && printf 'request\t%s\n' "$pin"; done < "$sane_stage/direct.pins"
        for s in "${!entry_line[@]}"; do
            printf 'candidate\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tok\n' \
                "${m_name[$s]}" "${m_epoch[$s]}" "${m_version[$s]}" "${m_release[$s]}" "${m_arch[$s]}" "$s" "$s"
            printf '%s\n' "${m_depends[$s]}" | tr ',' '\n' | while IFS= read -r d; do
                [ -n "$d" ] || continue
                printf 'cdep\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                    "${m_name[$s]}" "${m_epoch[$s]}" "${m_version[$s]}" "${m_release[$s]}" "${m_arch[$s]}" "$d"
            done
        done
    } > "$STAGE/sane-resolve.in"
    "$RESOLVE_HELPER" resolve < "$STAGE/sane-resolve.in" > "$STAGE/sane-plan.txt" 2> "$STAGE/sane-resolve.err" || {
        cat "$STAGE/sane-resolve.err" >&2 || true
        die "sane-base closure cannot be resolved from repository candidates"
    }
    awk -F'\t' '$1=="install" || $1=="keep" || $1=="upgrade" || $1=="downgrade" {
        v=($3=="0" ? $4 "-" $5 : $3 ":" $4 "-" $5)
        print $2 "=" v
    }' "$STAGE/sane-plan.txt" | LC_ALL=C sort -u > "$STAGE/sane-inspect/computed.closure"
    LC_ALL=C sort -u "$sane_stage/closure.pins" > "$STAGE/sane-inspect/declared.closure"
    cmp -s "$STAGE/sane-inspect/computed.closure" "$STAGE/sane-inspect/declared.closure" || \
        die "sane-base generated .META/depends is stale: flattened closure differs from manifest/package closure (run scripts/sane-base-gen.sh)"
    # Payload ownership conflicts inside the closure would make the published
    # generation uninstallable: the client planner rejects any non-directory
    # path claimed by two members before applying it. This also covers the
    # file-vs-directory case: a non-directory path and a parent directory
    # claimed by different members cannot both be installed. Directory
    # entries are shared by design and exempt.
    : > "$STAGE/sane-inspect/owned.paths"
    : > "$STAGE/sane-inspect/owned.dirs"
    while IFS= read -r closure_pin; do
        [ -n "$closure_pin" ] || continue
        closure_name="${closure_pin%%=*}"
        closure_entry=""
        for s in "${!entry_line[@]}"; do
            [ "${m_name[$s]}" = "$closure_name" ] || continue
            closure_entry="$s"
            break
        done
        [ -n "$closure_entry" ] || die "closure member $closure_name has no archive in the candidate set"
        awk '$1 !~ /\/$/ { print $1 }' "$STAGE/files-$closure_entry" >> "$STAGE/sane-inspect/owned.paths"
        awk '$1 ~  /\/$/ { print $1 }' "$STAGE/files-$closure_entry" >> "$STAGE/sane-inspect/owned.dirs"
    done < "$STAGE/sane-inspect/declared.closure"
    owned_conflicts="$(LC_ALL=C sort "$STAGE/sane-inspect/owned.paths" | uniq -d)"
    [ -z "$owned_conflicts" ] || \
        die "sane-base closure file ownership conflict between members: $owned_conflicts"
    # A non-directory path cannot be a prefix of (or equal to) a directory
    # claimed by another member: install order would let one create the file
    # and the other fail on the existing non-directory parent.
    file_dir_conflicts=""
    if [ -s "$STAGE/sane-inspect/owned.paths" ] && [ -s "$STAGE/sane-inspect/owned.dirs" ]; then
        LC_ALL=C sort -u "$STAGE/sane-inspect/owned.paths" > "$STAGE/sane-inspect/owned.paths.sorted"
        LC_ALL=C sort -u "$STAGE/sane-inspect/owned.dirs"  > "$STAGE/sane-inspect/owned.dirs.sorted"
        file_dir_conflicts="$(awk '
            NR==FNR { files[$1]=1; next }
            {
                d = $1
                sub(/\/$/, "", d)
                if (d in files) { print d; next }
                n = split(d, parts, "/")
                p = ""
                for (i = 1; i <= n; i++) {
                    p = (i == 1 ? parts[i] : p "/" parts[i])
                    if (p in files) { print p; break }
                }
            }
        ' "$STAGE/sane-inspect/owned.paths.sorted" "$STAGE/sane-inspect/owned.dirs.sorted")"
        rm -f "$STAGE/sane-inspect/owned.paths.sorted" "$STAGE/sane-inspect/owned.dirs.sorted"
    fi
    [ -z "$file_dir_conflicts" ] || \
        die "sane-base closure file/directory conflict between members: $file_dir_conflicts"
else
    [ -z "${sane_sha:-}" ] || true
fi
# Reject non-exact pins in any sane-base depends (done above); capture closure hash.
sane_closure_hash=""
if [ -n "$sane_sha" ]; then
    sane_closure_hash="$(printf '%s\n' "$sane_closure" | tr ',' '\n' | LC_ALL=C sort -u | sha256sum | cut -d' ' -f1)"
fi

# 3b. Compare with previous publication: no component change without a
#     sane-base generation bump, and no reuse of a generation pair.
prev_non_sane=""; prev_sane_sha=""
if [ -n "$prev_index" ]; then
    prev_summary="$(parse_index_summary "$prev_index")"
    prev_non_sane="$(printf '%s\n' "$prev_summary" | awk -F'\t' '
        $1=="PACKAGE" && $2!="sane-base" { print $2 "=" $3 ":" $4 "/" $5 "/" $6 }
    ' | LC_ALL=C sort)"
    prev_sane_sha="$(printf '%s\n' "$prev_summary" | awk -F'\t' '$1=="PACKAGE" && $2=="sane-base" { print $6; exit }')"
else
    prev_non_sane="$state_prev_non_sane"
    prev_sane_sha="$state_prev_sane_sha"
fi
if [ "$sane_gen" -gt 0 ] || [ "$prev_sane_gen" -gt 0 ]; then
    if [ "$sane_gen" -eq 0 ] && [ "$prev_sane_gen" -gt 0 ]; then
        die "sane-base package missing from candidate while previous index had generation $prev_sane_gen"
    fi
    if [ "$sane_gen" -lt "$prev_sane_gen" ]; then
        die "sane-base generation regressed: candidate $sane_gen is lower than published $prev_sane_gen"
    fi
    if [ "$sane_gen" -eq "$prev_sane_gen" ]; then
        if [ -n "$prev_non_sane" ] && [ "$candidate_non_sane" != "$prev_non_sane" ]; then
            die "component set changed without a sane-base generation bump (generation=$sane_gen); bump sane-base generation and publish a new index"
        fi
        if [ -n "$prev_sane_sha" ] && [ "$prev_sane_sha" != "$sane_sha" ]; then
            die "sane-base content changed without bumping generation=$sane_gen"
        fi
    fi
fi

# Resolve requested generation/epoch pair.
if [ -z "$GENERATION" ]; then
    GENERATION=$((prev_gen + 1))
else
    GENERATION=$((10#$GENERATION))
    [ "$GENERATION" -gt "$prev_gen" ] || die "--generation $GENERATION must be greater than the published $prev_gen (same generation may not be reused)"
fi
sane_changed=0
if [ "$sane_gen" -gt "$prev_sane_gen" ]; then sane_changed=1; fi
if [ -z "$EPOCH" ]; then
    if [ "$prev_epoch" -gt 0 ]; then
        if [ "$sane_changed" -eq 1 ]; then EPOCH=$((prev_epoch + 1)); else EPOCH="$prev_epoch"; fi
    else
        EPOCH=1
    fi
else
    EPOCH=$((10#$EPOCH))
    if [ "$prev_schema" -eq 2 ]; then
        if [ "$sane_changed" -eq 1 ] && [ "$prev_sane_gen" -gt 0 ] && [ "$EPOCH" -le "$prev_epoch" ]; then
            die "new sane-base generation $sane_gen requires index epoch higher than published $prev_epoch (use --epoch)"
        fi
        if [ "$EPOCH" -lt "$prev_epoch" ] || { [ "$EPOCH" -eq "$prev_epoch" ] && [ "$GENERATION" -le "$prev_gen" ]; }; then
            die "index epoch/generation pair must increase monotonically"
        fi
    fi
fi

expires="$(date -u -d "+$EXPIRES_DAYS days" +%Y-%m-%dT%H:%M:%SZ)"
generated="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# 4. Write schema 2 index and validate exact bytes with client validator.
{
    printf '{\n'
    printf '"schema":2,\n'
    printf '"channel":"%s",\n' "$CHANNEL"
    printf '"epoch":%s,\n' "$EPOCH"
    printf '"generation":%s,\n' "$GENERATION"
    printf '"sane_generation":%s,\n' "$sane_gen"
    printf '"expires":"%s",\n' "$expires"
    printf '"generated":"%s",\n' "$generated"
    printf '"packages":[\n'
    printf '%s\n' "$entries" | sed '$! s/}$/},/'
    printf ']\n}\n'
} > "$STAGE/index.json"

all_names="$(printf '%s' "$entries" | grep -o '"name":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ')"
awk -v roots="$all_names" -v expected_channel="$CHANNEL" \
    -f "$REPO_ROOT/scripts/repo/index-validate.awk" "$STAGE/index.json" > "$STAGE/resolved.tsv" || \
    die "generated index does not pass the client validator (missing exact dependency, constraint mismatch, cycle or arch error)"
[ -s "$STAGE/resolved.tsv" ] || die "generated index resolved to an empty closure"

# 5. Sign and self-verify before publication.
minisign -S -s "$SIGNING_KEY" -p "$PUBKEY" -m "$STAGE/index.json" -x "$STAGE/index.json.sig" >/dev/null
minisign -V -m "$STAGE/index.json" -x "$STAGE/index.json.sig" -p "$PUBKEY" >/dev/null || \
    die "self-verification of index signature failed"

# Record the local publisher state for generation-reuse/component checks.
# It is written only after every publication step below succeeds, so a failed
# run never records a generation that was never published.
idx_sha="$(sha256sum "$STAGE/index.json" | cut -d' ' -f1)"
mkdir -p "$OUT_DIR/packages"
{
    printf 'epoch=%s\n' "$EPOCH"
    printf 'generation=%s\n' "$GENERATION"
    printf 'sane_generation=%s\n' "$sane_gen"
    printf 'index_sha256=%s\n' "$idx_sha"
    printf 'sane_closure_sha256=%s\n' "$sane_closure_hash"
    printf 'sane_base_sha256=%s\n' "$sane_sha"
    printf '%s\n' "$candidate_non_sane" | awk 'NF { print "component=" $0 }'
    printf '%s\n' "$entries" | while IFS= read -r line; do
        printf 'package_sha256=%s\n' "$(printf '%s' "$line" | sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p')"
    done
} > "$STAGE/publish-state.content"

# Local output: objects first, index last.
cp -f "$STAGE"/packages/* "$OUT_DIR/packages/"
cp "$STAGE/index.json" "$OUT_DIR/index.json.new"
cp "$STAGE/index.json.sig" "$OUT_DIR/index.json.sig.new"
mv -f "$OUT_DIR/index.json.new" "$OUT_DIR/index.json"
mv -f "$OUT_DIR/index.json.sig.new" "$OUT_DIR/index.json.sig"
printf 'Published %d package(s) to %s (channel %s epoch %s generation %s sane_generation %s)\n' \
    "$count" "$OUT_DIR" "$CHANNEL" "$EPOCH" "$GENERATION" "$sane_gen"

# 6. Optional S3 upload to one or more buckets: upload every package object
#    first, then switch signed index+sig and verify the live pair.
if [ "${#S3_TARGETS[@]}" -gt 0 ]; then
    for i in "${!S3_BUCKETS[@]}"; do
        bucket="${S3_BUCKETS[$i]}"; key_prefix="${S3_PREFIXES[$i]}"
        for pkg in "$STAGE"/packages/*; do
            key="$(basename "$pkg")"
            if aws s3api head-object --bucket "$bucket" --key "${key_prefix}packages/$key" >/dev/null 2>&1; then
                remote="$STAGE/remote-$key"
                aws s3 cp "s3://$bucket/${key_prefix}packages/$key" "$remote" --only-show-errors
                remote_sha="$(sha256sum "$remote" | cut -d' ' -f1)"
                local_sha="$(sha256sum "$pkg" | cut -d' ' -f1)"
                rm -f "$remote"
                if [ "$remote_sha" != "$local_sha" ]; then
                    die "packages/$key already exists in S3 with different content (bucket $bucket); bump version/release"
                fi
                printf '  packages/%s already exists in %s with identical content, keeping it\n' "$key" "$bucket"
            else
                aws s3 cp "$pkg" "s3://$bucket/${key_prefix}packages/$key" --only-show-errors
            fi
        done
    done
    for i in "${!S3_BUCKETS[@]}"; do
        bucket="${S3_BUCKETS[$i]}"; key_prefix="${S3_PREFIXES[$i]}"
        verify_remote_pair() {
            verify_dir="$STAGE/verify-$i"
            rm -rf "$verify_dir"; mkdir -p "$verify_dir"
            aws s3 cp "s3://$bucket/${key_prefix}index.json" "$verify_dir/index.json" --only-show-errors || return 1
            aws s3 cp "s3://$bucket/${key_prefix}index.json.sig" "$verify_dir/index.json.sig" --only-show-errors || return 1
            minisign -V -m "$verify_dir/index.json" -x "$verify_dir/index.json.sig" -p "$PUBKEY" >/dev/null 2>&1
        }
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
                die "published index/signature pair in $bucket does not verify after $attempts attempts"
            fi
            printf '  published pair in %s failed verification, retrying (%d/3)\n' "$bucket" "$attempts"
            sleep 2
        done
    done
    printf 'Uploaded index and %d package(s) to %s\n' "$count" "${S3_TARGETS[*]}"
fi

# Every publication step succeeded: only now record the replay state.
mv -fT "$STAGE/publish-state.content" "$STATE_FILE" || die "cannot record publisher state"
