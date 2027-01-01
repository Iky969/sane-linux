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
    [ -n "$n" ] || continue
    case "$n" in
        *[!0-9]*) printf 'ERROR: generation/epoch must be a positive integer\n' >&2; exit 1 ;;
    esac
    n_norm="$(printf '%s' "$n" | sed 's/^0*//')"
    if [ -z "$n_norm" ]; then
        printf 'ERROR: generation/epoch must be a positive integer\n' >&2; exit 1
    fi
    if [ "${#n_norm}" -gt 18 ]; then
        printf 'ERROR: generation/epoch must be at most 18 digits\n' >&2; exit 1
    fi
done
[ -z "$GENERATION" ] || GENERATION="$(printf '%s' "$GENERATION" | sed 's/^0*//')"
[ -z "$EPOCH" ] || EPOCH="$(printf '%s' "$EPOCH" | sed 's/^0*//')"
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
REMOTE_LOCK_BUCKETS=()
REMOTE_LOCK_KEYS=()
REMOTE_LOCK_ETAGS=()
LOCAL_OBJ_TMP=""
release_remote_locks() {
    local i
    for i in "${!REMOTE_LOCK_BUCKETS[@]}"; do
        if [ -n "${REMOTE_LOCK_ETAGS[$i]}" ]; then
            if ! aws s3api delete-object --bucket "${REMOTE_LOCK_BUCKETS[$i]}" \
                    --key "${REMOTE_LOCK_KEYS[$i]}" \
                    --if-match "${REMOTE_LOCK_ETAGS[$i]}" >/dev/null 2>&1; then
                printf 'WARNING: could not release remote publisher lock s3://%s/%s; remove it manually only if no publication is running\n' \
                    "${REMOTE_LOCK_BUCKETS[$i]}" "${REMOTE_LOCK_KEYS[$i]}" >&2
            fi
        else
            if ! aws s3api delete-object --bucket "${REMOTE_LOCK_BUCKETS[$i]}" \
                    --key "${REMOTE_LOCK_KEYS[$i]}" >/dev/null 2>&1; then
                printf 'WARNING: could not release remote publisher lock s3://%s/%s; remove it manually only if no publication is running\n' \
                    "${REMOTE_LOCK_BUCKETS[$i]}" "${REMOTE_LOCK_KEYS[$i]}" >&2
            fi
        fi
    done
}
cleanup_stage() {
    [ -z "$LOCAL_OBJ_TMP" ] || rm -f "$LOCAL_OBJ_TMP" 2>/dev/null || true
    release_remote_locks
    rm -rf "$STAGE"
}
trap cleanup_stage EXIT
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

# Serialize the complete read-floor -> assign pair -> publish -> record-state
# sequence. One lock covers the local output directory, and one lock per S3
# target (in a shared local lock directory) covers concurrent publishers using
# different output directories for the same target on this host.
command -v flock >/dev/null 2>&1 || die "flock is required to serialize publication"
PUBLISH_LOCK_FDS=()
PUBLISH_LOCK_FILES=()
acquire_publish_lock() {
    local lock_file="$1" fd existing
    # Acquiring the same lock twice through two open descriptions in one
    # process would deadlock; duplicate --s3 targets share one lock.
    for existing in "${PUBLISH_LOCK_FILES[@]}"; do
        [ "$existing" = "$lock_file" ] && return 0
    done
    mkdir -p "$(dirname "$lock_file")" || die "cannot create publisher lock directory for $lock_file"
    exec {fd}>>"$lock_file" || die "cannot open publisher lock $lock_file"
    flock -x "$fd" || die "cannot acquire publisher lock $lock_file"
    PUBLISH_LOCK_FDS+=("$fd")
    PUBLISH_LOCK_FILES+=("$lock_file")
}
mkdir -p "$OUT_DIR" || die "cannot create output directory $OUT_DIR"
acquire_publish_lock "$OUT_DIR/.publish.lock"
LOCK_DIR="${SANE_PUBLISH_LOCK_DIR:-${TMPDIR:-/tmp}/sane-publish-locks}"
TARGET_LOCK_FILES=()
for i in "${!S3_BUCKETS[@]}"; do
    lock_hash="$(printf '%s' "${S3_BUCKETS[$i]}/${S3_PREFIXES[$i]}" | sha256sum | cut -c1-24)"
    TARGET_LOCK_FILES+=("$LOCK_DIR/$lock_hash.lock")
done
if [ "${#TARGET_LOCK_FILES[@]}" -gt 0 ]; then
    while IFS= read -r target_lock_file; do
        [ -n "$target_lock_file" ] && acquire_publish_lock "$target_lock_file"
    done < <(printf '%s\n' "${TARGET_LOCK_FILES[@]}" | LC_ALL=C sort -u)
fi

numeric_string() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# Cross-host serialization for S3 targets uses an S3 conditional-create lock
# object (PutObject If-None-Match: *) under each target prefix. Targets are
# locked in sorted order, and release uses the ETag obtained at acquisition.
acquire_remote_lock() {
    local bucket="$1" key="$2"
    local err="$STAGE/remote-lock.err"
    local timeout="${SANE_PUBLISH_LOCK_TIMEOUT:-300}"
    local poll="${SANE_PUBLISH_LOCK_POLL:-2}"
    local deadline rc etag
    numeric_string "$timeout" && [ "$timeout" -gt 0 ] || \
        die "SANE_PUBLISH_LOCK_TIMEOUT must be a positive integer"
    numeric_string "$poll" && [ "$poll" -gt 0 ] || \
        die "SANE_PUBLISH_LOCK_POLL must be a positive integer"
    deadline=$((SECONDS + timeout))
    while :; do
        printf 'spm-publisher pid=%s host=%s time=%s\n' \
            "$$" "$(hostname 2>/dev/null || printf unknown)" \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$STAGE/remote-lock-body"
        if etag="$(aws s3api put-object --bucket "$bucket" --key "$key" \
                --body "$STAGE/remote-lock-body" --if-none-match '*' \
                --query ETag --output text 2>"$err")"; then
            REMOTE_LOCK_BUCKETS+=("$bucket")
            REMOTE_LOCK_KEYS+=("$key")
            REMOTE_LOCK_ETAGS+=("$etag")
            return 0
        else
            rc=$?
        fi
        if grep -qiE 'PreconditionFailed|ConditionalRequestConflict|\(412\)' "$err"; then
            if [ "$SECONDS" -ge "$deadline" ]; then
                cat "$err" >&2 || true
                die "timed out waiting for remote publication lock s3://$bucket/$key (remove it manually only if no publisher is running)"
            fi
            sleep "$poll"
            continue
        fi
        printf 'ERROR: cannot acquire remote publication lock s3://%s/%s (exit %d)\n' \
            "$bucket" "$key" "$rc" >&2
        cat "$err" >&2 || true
        exit 1
    done
}
REMOTE_LOCK_SPECS=()
for i in "${!S3_BUCKETS[@]}"; do
    REMOTE_LOCK_SPECS+=("${S3_BUCKETS[$i]}"$'\t'"${S3_PREFIXES[$i]}.sane-publish.lock")
done
if [ "${#REMOTE_LOCK_SPECS[@]}" -gt 0 ]; then
    while IFS="$(printf '\t')" read -r remote_bucket remote_key; do
        [ -n "$remote_bucket" ] || continue
        acquire_remote_lock "$remote_bucket" "$remote_key"
    done < <(printf '%s\n' "${REMOTE_LOCK_SPECS[@]}" | LC_ALL=C sort -u)
fi

# Verify that .META/files is an exact 1:1 record of the actual ./x payload
# and that the archive obeys the payload contract before using its paths for
# closure ownership/collision checks.
verify_archive_files_parity() {
    local archive="$1" files="$2" ptype="$3"
    local pdir declared actual missing unrecorded fline clean
    pdir="$(mktemp -d "$STAGE/parity.XXXXXX")" || die "cannot create payload parity directory"
    while IFS= read -r fline || [ -n "$fline" ]; do
        [ -n "$fline" ] || { rm -rf "$pdir"; die "archive .META/files contains an empty entry: $archive"; }
        case "$fline" in
            /*|*//*)
                rm -rf "$pdir"; die "invalid path in .META/files for $archive: $fline" ;;
        esac
        if printf '%s\n' "$fline" | grep -qE '(^|/)\.\.(/|$)'; then
            rm -rf "$pdir"; die "path traversal in .META/files for $archive: $fline"
        fi
        if printf '%s\n' "$fline" | grep -qE '(^|/)\.(/|$)'; then
            rm -rf "$pdir"; die "invalid dot component in .META/files for $archive: $fline"
        fi
        if ! printf '%s\n' "$fline" | grep -qE '^[a-zA-Z0-9._/+-]+$'; then
            rm -rf "$pdir"; die "invalid characters in .META/files for $archive: $fline"
        fi
        clean="${fline%/}"
        case "$clean" in
            var/lib/spm|var/lib/spm/*)
                rm -rf "$pdir"; die "reserved package-manager path forbidden in payload: $fline" ;;
        esac
    done < "$files"

    case "$ptype" in
        meta)
            if [ -s "$files" ]; then
                rm -rf "$pdir"; die "meta package $archive must have an empty .META/files"
            fi
            if ! tar -xOf "$archive" ./.META/sha256 > "$pdir/.sha256" 2>/dev/null; then
                rm -rf "$pdir"; die "meta package $archive is missing .META/sha256"
            fi
            if [ -s "$pdir/.sha256" ]; then
                rm -rf "$pdir"; die "meta package $archive must have an empty .META/sha256"
            fi
            ;;
        package)
            if [ ! -s "$files" ]; then
                rm -rf "$pdir"; die "regular package $archive must have a non-empty .META/files and ./x payload"
            fi
            ;;
        *) rm -rf "$pdir"; die "invalid package type '$ptype' in $archive" ;;
    esac

    if ! tar -C "$pdir" --no-same-owner -xf "$archive"; then
        rm -rf "$pdir"
        die "cannot extract archive for payload parity check: $archive"
    fi
    if [ -L "$pdir/x" ] || [ ! -d "$pdir/x" ]; then
        rm -rf "$pdir"
        die "archive missing payload root ./x/: $archive"
    fi
    if [ "$ptype" = "meta" ] && [ -n "$(find "$pdir/x" -mindepth 1 -print -quit)" ]; then
        rm -rf "$pdir"
        die "meta package $archive must have an empty ./x payload"
    fi
    declared="$pdir/.declared"
    actual="$pdir/.actual"
    LC_ALL=C sort "$files" > "$declared" || { rm -rf "$pdir"; die "cannot sort declared payload list: $archive"; }
    (
        cd "$pdir/x" || exit 1
        {
            find . -mindepth 1 -type d | sed 's|^\./||' | sed 's|$|/|'
            find . -mindepth 1 ! -type d | sed 's|^\./||'
        } | LC_ALL=C sort > "$actual"
    ) || { rm -rf "$pdir"; die "cannot enumerate archive payload: $archive"; }
    if ! cmp -s "$declared" "$actual"; then
        missing="$(comm -23 "$declared" "$actual" | head -n 1)"
        unrecorded="$(comm -13 "$declared" "$actual" | head -n 1)"
        rm -rf "$pdir"
        die "archive payload parity violation in $archive (declared-not-in-payload='$missing', payload-not-declared='$unrecorded')"
    fi
    rm -rf "$pdir"
}

# Validate an existing index with the same strict client validator before its
# summary is used. This rejects truncated documents whose header alone would
# otherwise skip the component/generation gates.
validate_index_file() {
    local file="$1" sig="$2" roots
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    [ -f "$sig" ] && [ ! -L "$sig" ] || return 1
    minisign -V -m "$file" -x "$sig" -p "$PUBKEY" >/dev/null 2>&1 || return 1
    roots="$(sed -n 's/^{"name":"\([A-Za-z0-9._+-]*\)".*/\1/p' "$file" | tr '\n' ' ')"
    [ -n "$roots" ] || return 1
    awk -v roots="$roots" -v expected_channel="$CHANNEL" \
        -f "$REPO_ROOT/scripts/repo/index-validate.awk" "$file" >/dev/null 2>&1
}

# Read a complete previous index document into shell-friendly key=value facts.
# Prints HEADER (schema, epoch, generation, sane_generation) and PACKAGE lines:
#   PACKAGE<TAB>name<TAB>epoch<TAB>version-release<TAB>arch<TAB>sha256<TAB>depends
# Header counters stay decimal strings (no awk numeric conversion), so values
# near the 18-digit validator limit are not rounded.
parse_index_summary() {
    local file="$1" sig="$2" schema generation epoch sane_generation
    validate_index_file "$file" "$sig" || return 1
    schema="$(sed -n 's/^"schema":\([12]\),$/\1/p' "$file" | head -n1)"
    generation="$(sed -n 's/^"generation":\([1-9][0-9]*\),$/\1/p' "$file" | head -n1)"
    [ -n "$schema" ] && [ -n "$generation" ] || return 1
    epoch="0"; sane_generation="0"
    if [ "$schema" = "2" ]; then
        epoch="$(sed -n 's/^"epoch":\([1-9][0-9]*\),$/\1/p' "$file" | head -n1)"
        sane_generation="$(sed -n 's/^"sane_generation":\([0-9][0-9]*\),$/\1/p' "$file" | head -n1)"
        [ -n "$epoch" ] && [ -n "$sane_generation" ] || return 1
    fi
    printf 'HEADER\t%s\t%s\t%s\t%s\n' "$schema" "$epoch" "$generation" "$sane_generation"
    awk '
    function val(body,key, re,s) {
        re = "\"" key "\":\"[^\"]*\""
        if (!match(body,re)) return ""
        s=substr(body,RSTART,RLENGTH); sub("^\"" key "\":\"","",s); sub("\"$","",s); return s
    }
    NR==1 { next }
    /^\{/ {
        line=$0; sub(/},?$/,"",line); body=substr(line,2)
        n=val(body,"name"); if (n=="") next
        v=val(body,"version"); r=val(body,"release"); e=val(body,"epoch")
        if (e=="") e="0"
        a=val(body,"arch"); sha=val(body,"sha256"); dep=val(body,"depends")
        print "PACKAGE\t" n "\t" e "\t" v "-" r "\t" a "\t" sha "\t" dep
    }
    ' "$file"
}

CAND_LABELS=()
CAND_SUMMARIES=()
add_prev_candidate() {
    CAND_LABELS+=("$1")
    CAND_SUMMARIES+=("$2")
}

# Gather a previous index from local output, every S3 target, and saved
# publisher state. Every present source must validate completely; only a
# confirmed missing object is absent.
if [ -e "$OUT_DIR/index.json" ]; then
    parse_index_summary "$OUT_DIR/index.json" "$OUT_DIR/index.json.sig" > "$STAGE/prev-local.txt" || \
        die "previous index $OUT_DIR/index.json is malformed or incomplete or has an invalid signature; refusing to derive a replay floor"
    add_prev_candidate "local:$OUT_DIR/index.json" "$STAGE/prev-local.txt"
fi
for i in "${!S3_BUCKETS[@]}"; do
    b="${S3_BUCKETS[$i]}"; pref="${S3_PREFIXES[$i]}"
    prev_file="$STAGE/prev-s3-$i.json"
    prev_sig="$STAGE/prev-s3-$i.json.sig"
    prev_err="$STAGE/prev-s3-$i.err"
    prev_sig_err="$STAGE/prev-s3-$i-sig.err"
    if aws s3 cp "s3://$b/${pref}index.json" "$prev_file" --only-show-errors 2>"$prev_err"; then
        if aws s3 cp "s3://$b/${pref}index.json.sig" "$prev_sig" --only-show-errors 2>"$prev_sig_err"; then
            :
        else
            sig_rc=$?
            printf 'ERROR: cannot read previous index signature from s3://%s/%sindex.json.sig (exit %d)\n' \
                "$b" "$pref" "$sig_rc" >&2
            cat "$prev_sig_err" >&2 || true
            exit 1
        fi
        parse_index_summary "$prev_file" "$prev_sig" > "$STAGE/prev-s3-$i.summary" || \
            die "previous index s3://$b/${pref}index.json is malformed or incomplete or has an invalid signature; refusing to derive a replay floor"
        add_prev_candidate "s3://$b/${pref}index.json" "$STAGE/prev-s3-$i.summary"
    else
        prev_rc=$?
        # Fail closed: only a confirmed missing object may start a fresh
        # repository. Every other failure (credentials, throttling, region,
        # network) must stop publication, otherwise the anti-replay gates
        # below would silently run against a zero floor.
        if grep -qiE 'NoSuchKey|Not Found|NotFound|\(404\)' "$prev_err"; then
            rm -f "$prev_file" "$prev_err"
        else
            printf 'ERROR: cannot read previous index from s3://%s/%sindex.json (exit %d)\n' \
                "$b" "$pref" "$prev_rc" >&2
            cat "$prev_err" >&2 || true
            exit 1
        fi
    fi
done

# Saved publisher state is an extra guard against reusing a generation after
# the live index was removed or rolled back on disk. Convert it to the same
# summary format as an index (schema 2).
STATE_FILE="$OUT_DIR/.publish-state"
if [ -e "$STATE_FILE" ]; then
    [ -f "$STATE_FILE" ] && [ ! -L "$STATE_FILE" ] || \
        die "publisher state is not a regular file: $STATE_FILE"
    state_gen="$(sed -n 's/^generation=//p' "$STATE_FILE" | head -n1)"
    state_epoch="$(sed -n 's/^epoch=//p' "$STATE_FILE" | head -n1)"
    state_sane_gen="$(sed -n 's/^sane_generation=//p' "$STATE_FILE" | head -n1)"
    state_sane_sha="$(sed -n 's/^sane_base_sha256=//p' "$STATE_FILE" | head -n1)"
    numeric_string "$state_gen" && [ "$state_gen" -gt 0 ] || die "publisher state has invalid generation: $STATE_FILE"
    numeric_string "$state_epoch" && [ "$state_epoch" -gt 0 ] || die "publisher state has invalid epoch: $STATE_FILE"
    numeric_string "$state_sane_gen" || die "publisher state has invalid sane_generation: $STATE_FILE"
    {
        printf 'HEADER\t2\t%s\t%s\t%s\n' "$state_epoch" "$state_gen" "$state_sane_gen"
        if [ -n "$state_sane_sha" ]; then
            printf 'PACKAGE\tsane-base\t0\t0-0\tx86_64\t%s\t\n' "$state_sane_sha"
        fi
        sed -n 's/^component=//p' "$STATE_FILE" | while IFS= read -r comp || [ -n "$comp" ]; do
            [ -n "$comp" ] || continue
            case "$comp" in *=*:*) ;; *) die "publisher state has malformed component line: $comp" ;; esac
            cname="${comp%%=*}"; crest="${comp#*=}"
            cepoch="${crest%%:*}"; crest="${crest#*:}"
            case "$crest" in */*) ;; *) die "publisher state has malformed component line: $comp" ;; esac
            cverrel="${crest%%/*}"; crest="${crest#*/}"
            carch="${crest%%/*}"; csha="${crest#*/}"
            [ -n "$cname" ] && [ -n "$cepoch" ] && [ -n "$cverrel" ] && \
                [ -n "$carch" ] && [ -n "$csha" ] || \
                die "publisher state has malformed component line: $comp"
            printf 'PACKAGE\t%s\t%s\t%s\t%s\t%s\t\n' \
                "$cname" "$cepoch" "$cverrel" "$carch" "$csha"
        done
    } > "$STAGE/prev-state.txt"
    add_prev_candidate "state:$STATE_FILE" "$STAGE/prev-state.txt"
fi

# Reconcile floors independently: the client rejects any decrease in epoch OR
# generation, so taking the maximum of each counter across all sources is the
# only safe floor when targets diverge.
prev_gen=0; prev_epoch=0; prev_schema=0; prev_sane_gen=0
for cand_idx in "${!CAND_SUMMARIES[@]}"; do
    cand_hdr="$(awk -F'\t' '$1=="HEADER" { print $2 "\t" $3 "\t" $4 "\t" $5; exit }' "${CAND_SUMMARIES[$cand_idx]}")"
    IFS="$(printf '\t')" read -r c_schema c_epoch c_gen c_sane <<< "$cand_hdr"
    [ -n "$c_schema" ] && [ -n "$c_epoch" ] && [ -n "$c_gen" ] && [ -n "$c_sane" ] || \
        die "previous publication source ${CAND_LABELS[$cand_idx]} is malformed or incomplete"
    numeric_string "$c_schema" && numeric_string "$c_epoch" && \
        numeric_string "$c_gen" && numeric_string "$c_sane" || \
        die "previous publication source ${CAND_LABELS[$cand_idx]} has invalid counters"
    [ "$c_epoch" -gt "$prev_epoch" ] && prev_epoch="$c_epoch"
    [ "$c_gen" -gt "$prev_gen" ] && prev_gen="$c_gen"
    [ "$c_sane" -gt "$prev_sane_gen" ] && prev_sane_gen="$c_sane"
    [ "$c_schema" -gt "$prev_schema" ] && prev_schema="$c_schema"
done

# Use the component set of the source that established the highest sane-base
# generation (tie-break on highest generation, then epoch) for the
# component-change gate below.
best_gen=-1; best_epoch=-1; best_summary=""
for cand_idx in "${!CAND_SUMMARIES[@]}"; do
    cand_hdr="$(awk -F'\t' '$1=="HEADER" { print $2 "\t" $3 "\t" $4 "\t" $5; exit }' "${CAND_SUMMARIES[$cand_idx]}")"
    IFS="$(printf '\t')" read -r c_schema c_epoch c_gen c_sane <<< "$cand_hdr"
    [ "$c_sane" -eq "$prev_sane_gen" ] || continue
    if [ "$c_gen" -gt "$best_gen" ] || \
       { [ "$c_gen" -eq "$best_gen" ] && [ "$c_epoch" -gt "$best_epoch" ]; }; then
        best_gen="$c_gen"; best_epoch="$c_epoch"
        best_summary="${CAND_SUMMARIES[$cand_idx]}"
    fi
done
prev_non_sane=""; prev_sane_sha=""
if [ -n "$best_summary" ]; then
    prev_non_sane="$(awk -F'\t' '
        $1=="PACKAGE" && $2!="sane-base" { print $2 "=" $3 ":" $4 "/" $5 "/" $6 }
    ' "$best_summary" | LC_ALL=C sort)"
    prev_sane_sha="$(awk -F'\t' '$1=="PACKAGE" && $2=="sane-base" { print $6; exit }' "$best_summary")"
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
    tar -xOf "$staged" ./.META/files > "$STAGE/files-$archive_sha256" || \
        die "cannot read .META/files from $archive"
    verify_archive_files_parity "$staged" "$STAGE/files-$archive_sha256" "$type"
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
    [ -f "$MANIFEST_FILE" ] && [ ! -L "$MANIFEST_FILE" ] || \
        die "sane-base source manifest missing or not a regular file: $MANIFEST_FILE"
    cmp -s "$MANIFEST_FILE" "$sane_stage/manifest" || \
        die "sane-base archive .META/manifest is stale relative to $MANIFEST_FILE (run scripts/sane-base-gen.sh)"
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
    # Any non-directory claim also implies all of its parent directories.
    # Generate those prefixes so a file-versus-directory conflict is rejected
    # even if an archive listing omits the explicit directory entries.
    awk '{
        n = split($1, parts, "/")
        p = ""
        for (i = 1; i < n; i++) {
            p = (i == 1 ? parts[i] : p "/" parts[i])
            print p "/"
        }
    }' "$STAGE/sane-inspect/owned.paths" >> "$STAGE/sane-inspect/owned.dirs"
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

# Resolve requested generation/epoch pair. Keep both within the validator's
# 18-digit bound before and after any automatic increment or Bash arithmetic.
if [ -z "$GENERATION" ]; then
    GENERATION=$((prev_gen + 1))
else
    GENERATION=$((10#$GENERATION))
    [ "$GENERATION" -gt "$prev_gen" ] || die "--generation $GENERATION must be greater than the published $prev_gen (same generation may not be reused)"
fi
[ "${#GENERATION}" -le 18 ] || die "generation exceeds the 18-digit limit: $GENERATION"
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
[ "${#EPOCH}" -le 18 ] || die "epoch exceeds the 18-digit limit: $EPOCH"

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

# Local output: package objects are immutable. Check every staged object
# against existing local objects before copying any of them: overwriting a
# same-name object with different bytes before a later S3 failure would leave
# the retained local index referencing the old hash but serving new bytes.
for pkg in "$STAGE"/packages/*; do
    key="$(basename "$pkg")"
    local_obj="$OUT_DIR/packages/$key"
    if [ -e "$local_obj" ] || [ -L "$local_obj" ]; then
        if [ ! -f "$local_obj" ] || [ -L "$local_obj" ]; then
            die "local package object $local_obj is not a regular file"
        fi
        if ! cmp -s "$pkg" "$local_obj"; then
            die "packages/$key already exists in $OUT_DIR with different content; bump version/release"
        fi
    fi
done
for pkg in "$STAGE"/packages/*; do
    key="$(basename "$pkg")"
    local_obj="$OUT_DIR/packages/$key"
    if [ -e "$local_obj" ]; then
        continue
    fi
    LOCAL_OBJ_TMP="$(mktemp "${OUT_DIR}/packages/.spm-object.XXXXXX")" || \
        die "cannot create temporary package object in $OUT_DIR/packages"
    if ! cp "$pkg" "$LOCAL_OBJ_TMP"; then
        rm -f "$LOCAL_OBJ_TMP"; LOCAL_OBJ_TMP=""
        die "cannot copy package object $key to $OUT_DIR/packages"
    fi
    chmod 0644 "$LOCAL_OBJ_TMP" 2>/dev/null || true
    if ! mv -fT "$LOCAL_OBJ_TMP" "$local_obj"; then
        rm -f "$LOCAL_OBJ_TMP"; LOCAL_OBJ_TMP=""
        die "cannot install package object $key in $OUT_DIR/packages"
    fi
    LOCAL_OBJ_TMP=""
done

s3_object_exists() {
    local bucket="$1" key="$2" err="$STAGE/head-object.err" rc
    if aws s3api head-object --bucket "$bucket" --key "$key" >/dev/null 2>"$err"; then
        return 0
    else
        rc=$?
    fi
    if grep -qiE 'NoSuchKey|Not Found|NotFound|\(404\)' "$err"; then
        return 1
    fi
    printf 'ERROR: cannot check existing S3 object s3://%s/%s (exit %d)\n' \
        "$bucket" "$key" "$rc" >&2
    cat "$err" >&2 || true
    exit 1
}

# 6. Optional S3 upload to one or more buckets: upload every package object
#    first, then switch signed index+sig and verify the live pair.
if [ "${#S3_TARGETS[@]}" -gt 0 ]; then
    for i in "${!S3_BUCKETS[@]}"; do
        bucket="${S3_BUCKETS[$i]}"; key_prefix="${S3_PREFIXES[$i]}"
        for pkg in "$STAGE"/packages/*; do
            key="$(basename "$pkg")"
            if s3_object_exists "$bucket" "${key_prefix}packages/$key"; then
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

# Switch the local signed index only after all S3 work succeeded.
cp "$STAGE/index.json" "$OUT_DIR/index.json.new" || die "cannot stage local index"
cp "$STAGE/index.json.sig" "$OUT_DIR/index.json.sig.new" || die "cannot stage local index signature"
mv -f "$OUT_DIR/index.json.new" "$OUT_DIR/index.json" || die "cannot install local index"
mv -f "$OUT_DIR/index.json.sig.new" "$OUT_DIR/index.json.sig" || die "cannot install local index signature"
printf 'Published %d package(s) to %s (channel %s epoch %s generation %s sane_generation %s)\n' \
    "$count" "$OUT_DIR" "$CHANNEL" "$EPOCH" "$GENERATION" "$sane_gen"

# Every publication step succeeded: only now record the replay state.
mv -fT "$STAGE/publish-state.content" "$STATE_FILE" || die "cannot record publisher state"
