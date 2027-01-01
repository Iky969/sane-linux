#!/bin/sh
# Fetch packages from the SANE package repository and optionally install them.
#
# Security order (never skip a step):
#   1. download index.json + index.json.sig
#   2. verify the signature with the trusted public key
#   3. only then parse and validate the index
#   4. download packages into private per-run staging, verify SHA-256
#      against the signed index
#   5. hand the verified files to spm
#
# POSIX sh + awk only (runs on the BusyBox installer); minisign must be present
# or the script fails closed - it never falls back to unverified data.
#
# Usage: fetch-repo.sh [-r REPO_URL]... [-d DEST_DIR] [-k PUBKEY] [-c CHANNEL]
#                      [--insecure] [--install] [--allow-downgrade] PKG...
set -eu

REPO_URL="https://spm-repo-sane.s3.ap-southeast-2.amazonaws.com"
MIRRORS=""
DEST_DIR=""
PUBKEY=""
CHANNEL="stable"
INSECURE=0
DO_INSTALL=0
ALLOW_DOWNGRADE=0
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"

usage() { sed -n '2,16p' "$0"; }

while [ $# -gt 0 ]; do
    case "$1" in
        -r|-d|-k|-c)
            [ $# -ge 2 ] && [ -n "$2" ] || { printf 'ERROR: option %s requires a value\n' "$1" >&2; usage >&2; exit 1; }
            case "$1" in
                -r) MIRRORS="$MIRRORS $2" ;;
                -d) DEST_DIR="$2" ;;
                -k) PUBKEY="$2" ;;
                -c) CHANNEL="$2" ;;
            esac
            shift 2 ;;
        --insecure) INSECURE=1; shift ;;
        --install) DO_INSTALL=1; shift ;;
        --allow-downgrade) ALLOW_DOWNGRADE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) printf 'ERROR: unknown option: %s\n' "$1" >&2; exit 1 ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || { printf 'ERROR: no package names given\n' >&2; exit 1; }

MIRRORS="${MIRRORS:-$REPO_URL}"
VALIDATED=""
for mirror in $MIRRORS; do
    mirror="${mirror%/}"
    case "$mirror" in
        https://*) ;;
        http://*)
            # Cleartext can be downgraded by anyone on the path: only for local tests.
            [ "$INSECURE" -eq 1 ] || {
                printf 'ERROR: refusing plain http:// for %s (use --insecure for local tests)\n' "$mirror" >&2
                exit 1
            } ;;
        *) printf 'ERROR: unsupported repository URL: %s\n' "$mirror" >&2; exit 1 ;;
    esac
    VALIDATED="$VALIDATED $mirror"
done
MIRRORS="${VALIDATED# }"
REPO_URL="${MIRRORS%% *}"
case "$CHANNEL" in
    *[!a-z0-9-]*) printf 'ERROR: invalid channel: %s\n' "$CHANNEL" >&2; exit 1 ;;
esac

if [ -z "$PUBKEY" ]; then
    if [ -f "$SCRIPT_DIR/repo/minisign.pub" ]; then
        PUBKEY="$SCRIPT_DIR/repo/minisign.pub"
    else
        printf 'ERROR: public key not found (scripts/repo/minisign.pub); use -k\n' >&2
        exit 1
    fi
fi
[ -f "$PUBKEY" ] || { printf 'ERROR: public key not found: %s\n' "$PUBKEY" >&2; exit 1; }

# Fail closed: without a verifier we must not consume the index at all.
command -v minisign >/dev/null 2>&1 || {
    printf 'ERROR: minisign is required to verify the repository index\n' >&2
    printf '       (refusing to continue without signature verification)\n' >&2
    exit 1
}
if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fsS --retry 2 --connect-timeout 15 -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -q -O "$2" "$1"; }
else
    printf 'ERROR: curl or wget is required\n' >&2
    exit 1
fi

TMP="$(mktemp -d)"
DEST_CREATED=0
cleanup() {
    rm -rf "$TMP"
    # A directory we created ourselves is scratch space, not a deliverable.
    if [ "$DEST_CREATED" -eq 1 ] && [ "$DO_INSTALL" -eq 1 ]; then
        rm -rf "$DEST_DIR"
    fi
}
trap cleanup EXIT
# Cleanup stays on EXIT; the signal handlers must not return into the main flow.
trap 'exit 130' INT
trap 'exit 143' TERM

# 1-2. Download the index and verify its signature before looking inside it.
# The index/signature pair can briefly mismatch while a publisher switches it;
# retry a few times before treating it as an attack.
printf 'Fetching index from mirror(s): %s\n' "$MIRRORS"
verified=0
served=0
for mirror in $MIRRORS; do
    attempt=0
    while [ "$attempt" -lt 3 ]; do
        attempt=$((attempt + 1))
        # A network failure moves on at once; a served-but-unverifiable
        # index is retried, then the next mirror is tried as well.
        if ! fetch "$mirror/index.json" "$TMP/index.json" || \
           ! fetch "$mirror/index.json.sig" "$TMP/index.json.sig"; then
            printf '  mirror unreachable: %s\n' "$mirror" >&2
            break
        fi
        served=1
        if minisign -V -m "$TMP/index.json" -x "$TMP/index.json.sig" -p "$PUBKEY" >/dev/null 2>&1; then
            REPO_URL="$mirror"
            verified=1
            break 2
        fi
        [ "$attempt" -lt 3 ] && sleep 2
    done
done
if [ "$verified" -ne 1 ]; then
    # A mirror that answered but cannot prove the index is an attack, not a flake.
    if [ "$served" -eq 1 ]; then
        printf 'ERROR: repository index signature verification FAILED\n' >&2
    else
        printf 'ERROR: cannot reach any repository mirror\n' >&2
    fi
    exit 1
fi
printf 'Using mirror: %s\n' "$REPO_URL"
# Download order: the mirror that just served the verified index first, then
# the others exactly once.
MIRROR_ORDER="$REPO_URL"
for mirror in $MIRRORS; do
    [ "$mirror" = "$REPO_URL" ] && continue
    MIRROR_ORDER="$MIRROR_ORDER $mirror"
done


# 3. Parse and validate the signed index, then resolve the dependency order.
ORDER="$TMP/order"
awk -v roots="$*" -v expected_channel="$CHANNEL" \
    -f "$SCRIPT_DIR/repo/index-validate.awk" "$TMP/index.json" > "$ORDER" || { printf 'ERROR: index validation failed\n' >&2; exit 1; }

[ -s "$ORDER" ] || { printf 'ERROR: resolver produced no packages\n' >&2; exit 1; }

# 2b. Freshness and replay protection (policy, only on a verified index).
# Schema 2 binds the replay identity to (epoch, generation) and records the
# sane-base generation it points at. Legacy schema 1 has only generation.
schema="$(sed -n 's/^"schema":\([0-9][0-9]*\),$/\1/p' "$TMP/index.json" | head -n1)"
generation="$(sed -n 's/^"generation":\([1-9][0-9]*\),$/\1/p' "$TMP/index.json" | head -n1)"
expires="$(sed -n 's/^"expires":"\([0-9T:Z-]*\)",$/\1/p' "$TMP/index.json" | head -n1)"
epoch=0
sane_generation=0
case "$schema" in
    1)
        ;;
    2)
        epoch="$(sed -n 's/^"epoch":\([1-9][0-9]*\),$/\1/p' "$TMP/index.json" | head -n1)"
        sane_generation="$(sed -n 's/^"sane_generation":\([0-9][0-9]*\),$/\1/p' "$TMP/index.json" | head -n1)"
        if [ -z "$epoch" ] || [ -z "$sane_generation" ]; then
            printf 'ERROR: schema 2 index has no epoch/sane_generation\n' >&2
            exit 1
        fi
        ;;
    *)
        printf 'ERROR: unsupported index schema version: %s\n' "${schema:-missing}" >&2
        exit 1
        ;;
esac
if [ -z "$generation" ] || [ -z "$expires" ]; then
    printf 'ERROR: index has no generation/expires\n' >&2
    exit 1
fi
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# ISO-8601 UTC timestamps compare lexicographically.
if awk -v n="$now" -v e="$expires" 'BEGIN { exit !(n > e) }'; then
    printf 'ERROR: repository index expired at %s (now %s)\n' "$expires" "$now" >&2
    exit 1
fi
STATE_DIR="${SPM_REPO_STATE_DIR:-}"
if [ -z "$STATE_DIR" ]; then
    if [ "$(id -u)" -eq 0 ]; then
        STATE_DIR=/var/lib/spm/repo-state
    else
        STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/sane-repo"
    fi
fi
mkdir -p "$STATE_DIR" || { printf 'ERROR: cannot create state dir %s\n' "$STATE_DIR" >&2; exit 1; }
# Keyed by the signing key, not the mirror URL: switching mirrors must not
# reset replay protection. One key per repository is assumed; use a separate
# SPM_REPO_STATE_DIR for unrelated repos signed by the same key.
PUBKEY_LINE="$(grep -v -e '^untrusted comment:' -e '^$' "$PUBKEY" | head -n1)"
[ -n "$PUBKEY_LINE" ] || { printf 'ERROR: cannot read the public key from %s\n' "$PUBKEY" >&2; exit 1; }
KEY_ID="$(printf '%s' "$PUBKEY_LINE" | sha256sum | cut -c1-16)"
STATE_FILE="$STATE_DIR/$KEY_ID.state"
LEGACY_STATE_FILE="$STATE_DIR/$KEY_ID.generation"
LEGACY_URL_FILE="$STATE_DIR/$(printf '%s' "$REPO_URL" | sha256sum | cut -c1-16).generation"
# Upgrading from the old integer-only generation files must not reset the
# floor. They are kept as a monotonic generation floor for compatibility.
legacy_floor=0
for state_candidate in "$LEGACY_STATE_FILE" "$LEGACY_URL_FILE"; do
    [ -f "$state_candidate" ] || continue
    seen="$(cat "$state_candidate")"
    case "$seen" in
        ""|*[!0-9]*) printf 'ERROR: corrupt generation state %s\n' "$state_candidate" >&2; exit 1 ;;
    esac
    [ "$seen" -gt "$legacy_floor" ] && legacy_floor="$seen"
done
index_sha256="$(sha256sum "$TMP/index.json" | cut -d' ' -f1)"
# The read/check/write replay-state sequence is protected by an exclusive
# flock so two concurrent fetches cannot interleave: an older-index fetch
# must never overwrite a newer floor written in between. Each run also uses a
# private temp path for the atomic replace.
command -v flock >/dev/null 2>&1 || {
    printf 'ERROR: flock(1) is required to protect the replay state but was not found in PATH\n' >&2
    exit 1
}
STATE_LOCK="$STATE_DIR/$KEY_ID.state.lock"
touch "$STATE_LOCK" 2>/dev/null || { printf 'ERROR: cannot create replay-state lock %s\n' "$STATE_LOCK" >&2; exit 1; }
exec 9>>"$STATE_LOCK" || { printf 'ERROR: cannot open replay-state lock %s\n' "$STATE_LOCK" >&2; exit 1; }
flock -x 9 || { printf 'ERROR: cannot lock replay state %s\n' "$STATE_LOCK" >&2; exit 1; }
seen_epoch=0; seen_gen=0; seen_sane=0; seen_sha=""
if [ -f "$STATE_FILE" ]; then
    while IFS= read -r state_line || [ -n "$state_line" ]; do
        [ -n "$state_line" ] || { printf 'ERROR: corrupt replay state %s\n' "$STATE_FILE" >&2; exit 1; }
        state_key="${state_line%%=*}"
        state_val="${state_line#*=}"
        [ "$state_key" != "$state_line" ] || { printf 'ERROR: corrupt replay state %s\n' "$STATE_FILE" >&2; exit 1; }
        case "$state_key" in
            epoch|generation|sane_generation)
                case "$state_val" in ""|*[!0-9]*) printf 'ERROR: corrupt replay state %s\n' "$STATE_FILE" >&2; exit 1 ;; esac
                ;;
            index_sha256)
                case "$state_val" in ""|*[!0-9a-f]*) printf 'ERROR: corrupt replay state %s\n' "$STATE_FILE" >&2; exit 1 ;; esac
                ;;
            *) printf 'ERROR: corrupt replay state %s\n' "$STATE_FILE" >&2; exit 1 ;;
        esac
        case "$state_key" in
            epoch) seen_epoch="$state_val" ;;
            generation) seen_gen="$state_val" ;;
            sane_generation) seen_sane="$state_val" ;;
            index_sha256) seen_sha="$state_val" ;;
        esac
    done < "$STATE_FILE"
    [ -n "$seen_sha" ] || { printf 'ERROR: corrupt replay state %s\n' "$STATE_FILE" >&2; exit 1; }
fi
if [ "$generation" -lt "$legacy_floor" ]; then
    printf 'ERROR: possible rollback: index generation %s is older than last seen %s\n' \
        "$generation" "$legacy_floor" >&2
    exit 1
fi
if [ -f "$STATE_FILE" ]; then
    if [ "$epoch" -lt "$seen_epoch" ] || [ "$generation" -lt "$seen_gen" ]; then
        printf 'ERROR: possible rollback: index epoch %s generation %s is older than last seen epoch %s generation %s\n' \
            "$epoch" "$generation" "$seen_epoch" "$seen_gen" >&2
        exit 1
    fi
    if [ "$generation" -eq "$seen_gen" ]; then
        if [ "$epoch" != "$seen_epoch" ] || [ "$sane_generation" != "$seen_sane" ] || \
           [ "$index_sha256" != "$seen_sha" ]; then
            printf 'ERROR: possible rollback: index generation %s was already seen with different epoch/sane-base content\n' \
                "$generation" >&2
            exit 1
        fi
    fi
fi
STATE_NEW="$STATE_DIR/$KEY_ID.state.new.$$"
LEGACY_NEW="$STATE_DIR/$KEY_ID.generation.new.$$"
{
    printf 'epoch=%s\n' "$epoch"
    printf 'generation=%s\n' "$generation"
    printf 'sane_generation=%s\n' "$sane_generation"
    printf 'index_sha256=%s\n' "$index_sha256"
} > "$STATE_NEW" || { printf 'ERROR: cannot write replay state %s\n' "$STATE_NEW" >&2; exit 1; }
mv -f "$STATE_NEW" "$STATE_FILE"
printf '%s\n' "$generation" > "$LEGACY_NEW" || { printf 'ERROR: cannot write generation state %s\n' "$LEGACY_NEW" >&2; exit 1; }
mv -f "$LEGACY_NEW" "$LEGACY_STATE_FILE"
# Keep the replay lock held through download and install: an older accepted
# fetch must not apply its archives after a newer generation was accepted and
# installed. The lock is held by this shell and is inherited by its synchronous
# child commands; it is released when this process and those children exit.
# fetch-repo.sh starts no detached daemons or package hooks.

# 4. Download every package into private staging and verify it against the
# signed index. Verified files are only exposed after the whole set is good,
# so a second fetch sharing -d cannot swap a file between check and use.
DL_DIR="$TMP/downloads"
mkdir -p "$DL_DIR"
# Chosen mirror first, then the others: retried only when the download fails
# (a SHA-256 mismatch below is a hard error).
download_package() {
    for mirror in $MIRROR_ORDER; do
        if fetch "$mirror/$1" "$2"; then
            return 0
        fi
    done
    return 1
}
# Extract one string field from a single-line index package entry.
json_field() {
    printf '%s' "$1" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p"
}
# Extract one key=value field from archive .META/package text.
meta_field() {
    printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n1 | tr -d '\r'
}
# Compare the downloaded archive's own metadata with its signed index entry.
# The signed index is the trust anchor for what was fetched: an archive whose
# embedded identity or dependency metadata disagrees with the signed index is
# corrupt or substituted even when its SHA-256 matches the recorded object.
verify_archive_matches_index() {
    archive="$1"; want_name="$2"; want_version="$3"
    entry="$(awk -v n="$want_name" '
        index($0, "{\"name\":\"" n "\",") == 1 { print; found=1; exit }
        END { if (!found) exit 1 }
    ' "$TMP/index.json")" || {
        printf 'ERROR: signed index has no entry for %s\n' "$want_name" >&2
        return 1
    }
    meta="$(tar -xOf "$archive" ./.META/package 2>/dev/null)" || {
        printf 'ERROR: cannot read .META/package from downloaded archive %s\n' "$archive" >&2
        return 1
    }
    a_name="$(meta_field "$meta" name)"
    a_version="$(meta_field "$meta" version)"
    a_release="$(meta_field "$meta" release)"; [ -n "$a_release" ] || a_release="1"
    a_epoch="$(meta_field "$meta" epoch)"; [ -n "$a_epoch" ] || a_epoch="0"
    a_arch="$(meta_field "$meta" arch)"
    if [ "$a_epoch" = "0" ]; then
        a_full="$a_version-$a_release"
    else
        a_full="$a_epoch:$a_version-$a_release"
    fi
    i_version="$(json_field "$entry" version)"
    i_release="$(json_field "$entry" release)"; [ -n "$i_release" ] || i_release="1"
    i_epoch="$(json_field "$entry" epoch)"; [ -n "$i_epoch" ] || i_epoch="0"
    i_arch="$(json_field "$entry" arch)"
    if [ "$a_name" != "$want_name" ] || [ "$a_full" != "$want_version" ] || \
       [ "$a_version" != "$i_version" ] || [ "$a_release" != "$i_release" ] || \
       [ "$a_epoch" != "$i_epoch" ] || [ "$a_arch" != "$i_arch" ]; then
        printf 'ERROR: archive metadata does not match signed index for %s: index %s=%s/%s, archive %s=%s/%s\n' \
            "$want_name" "$want_name" "$want_version" "${i_arch:-unknown}" \
            "$a_name" "$a_full" "${a_arch:-unknown}" >&2
        return 1
    fi
    i_depends="$(json_field "$entry" depends)"
    archive_depends="$(tar -xOf "$archive" ./.META/depends 2>/dev/null | awk '
        NF { out = (out == "" ? $0 : out "," $0) } END { printf "%s", out }')"
    if [ "$i_depends" != "$archive_depends" ]; then
        printf 'ERROR: archive dependency metadata does not match signed index for %s: index "%s", archive "%s"\n' \
            "$want_name" "$i_depends" "$archive_depends" >&2
        return 1
    fi
    return 0
}
while IFS="$(printf '\t')" read -r name file sha version; do
    printf '  %-16s %-8s %s\n' "$name" "$version" "$(basename "$file")"
    download_package "$file" "$DL_DIR/$(basename "$file")" || {
        printf 'ERROR: cannot download %s from any mirror\n' "$file" >&2
        exit 1
    }
    actual="$(sha256sum "$DL_DIR/$(basename "$file")" | cut -d' ' -f1)"
    if [ "$actual" != "$sha" ]; then
        printf 'ERROR: SHA-256 mismatch for %s\nExpected: %s\nGot:      %s\n' "$file" "$sha" "$actual" >&2
        exit 1
    fi
    verify_archive_matches_index "$DL_DIR/$(basename "$file")" "$name" "$version" || exit 1
done < "$ORDER"

# Verified set: publish it to DEST_DIR only now (or keep it private for install).
if [ -z "$DEST_DIR" ] && [ "$DO_INSTALL" -eq 0 ]; then
    DEST_DIR="$(mktemp -d)"
    DEST_CREATED=1
fi
if [ -n "$DEST_DIR" ]; then
    mkdir -p "$DEST_DIR"
    cp -f "$DL_DIR"/* "$DEST_DIR/"
fi

# 5. Optional install. A sane-base generation is applied through spm's
# persisted planner (one lock, target plan, sane-base recorded last); ordinary
# packages keep the dependency-first per-package path. Packages requested
# alongside sane-base that are outside its flattened closure are installed
# after the generation upgrade, in dependency order.
if [ "$DO_INSTALL" -eq 1 ]; then
    command -v spm >/dev/null 2>&1 || { printf 'ERROR: spm not found in PATH\n' >&2; exit 1; }
    has_sane_base=0
    sane_deps_list=""
    while IFS="$(printf '\t')" read -r name file sha version; do
        if [ "$name" = "sane-base" ]; then
            has_sane_base=1
            sane_deps_list="$(grep '"name":"sane-base"' "$TMP/index.json" | sed -n 's/.*"depends":"\([^"]*\)".*/\1/p' | head -n1 || true)"
        fi
    done < "$ORDER"
    if [ "$has_sane_base" -eq 1 ]; then
        # Split the resolved set: closure members (sane-base plus its flattened
        # exact pins) go to the planner; everything else stays per-package.
        set --
        : > "$TMP/extra.order"
        while IFS="$(printf '\t')" read -r name file sha version; do
            if [ "$name" = "sane-base" ] || \
               printf '%s' "$sane_deps_list" | tr ',' '\n' | grep -qE "^${name}="; then
                set -- "$@" "$DL_DIR/$(basename "$file")"
            else
                printf '%s\n' "$name" >> "$TMP/extra.order"
            fi
        done < "$ORDER"
        # Finish a saved plan first: 'spm upgrade' resumes an unfinished plan
        # and returns before looking at the supplied index/archives. An explicit
        # resume here guarantees the newly downloaded generation is applied
        # after the saved target completes, never mistaken for it.
        spm upgrade --resume
        printf 'Installing sane-base generation via persisted planner (%s package(s))\n' "$#"
        if [ "$ALLOW_DOWNGRADE" -eq 1 ]; then
            spm upgrade --index "$TMP/index.json" --allow-downgrade "$@"
        else
            spm upgrade --index "$TMP/index.json" "$@"
        fi
        if [ -s "$TMP/extra.order" ]; then
            while IFS="$(printf '\t')" read -r name file sha version; do
                grep -qxF "$name" "$TMP/extra.order" || continue
                printf 'Installing %s %s\n' "$name" "$version"
                spm install "$DL_DIR/$(basename "$file")"
            done < "$ORDER"
        fi
    else
        while IFS="$(printf '\t')" read -r name file sha version; do
            printf 'Installing %s %s\n' "$name" "$version"
            spm install "$DL_DIR/$(basename "$file")"
        done < "$ORDER"
    fi
fi
printf 'Done: %d package(s) verified in %s\n' "$(wc -l < "$ORDER")" "${DEST_DIR:-private staging}"
