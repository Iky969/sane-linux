#!/usr/bin/env bash
# Shared fixture + oracle helpers for the sane-base generation test suites.
#
# Source this file from a bash test script:
#   SANE_BASE_SUITE_NAME="generation suite"
#   . "$(dirname "$0")/test-sane-base-lib.sh"
#   sb_init
#
# Provides:
#   sb_init                    create isolated TMPDIR + compile helpers, build
#                               the G1/G2/G3 fixture and set SB_SPEC/SB_FIXTURE
#   sb_spm [args...]          run scripts/spm
#   sb_gen_archives <N>       print the archive paths of generation N
#   sb_oracle <root> [args]   run the root consistency oracle against the fixture
#   sb_plan_fingerprint <root>
#   sb_ok / sb_bad / sb_oracle_check / sb_summary

SANE_BASE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SANE_BASE_REPO_ROOT="$(cd "$SANE_BASE_LIB_DIR/.." && pwd -P)"
SANE_BASE_HARNESS="$SANE_BASE_LIB_DIR/test-sane-base-harness.py"
SPM_BIN="${SPM_BIN:-$SANE_BASE_REPO_ROOT/scripts/spm}"
SANE_BASE_SUITE_NAME="${SANE_BASE_SUITE_NAME:-sane-base harness}"
sb_passed=0
sb_failed=0

sb_ok() {
    sb_passed=$((sb_passed + 1))
    printf '[PASS] %s\n' "$1"
}

sb_bad() {
    sb_failed=$((sb_failed + 1))
    printf '[FAIL] %s: %s\n' "$1" "${2:-assertion failed}" >&2
}

sb_summary() {
    printf '\n%s summary: %d passed, %d failed\n' "$SANE_BASE_SUITE_NAME" "$sb_passed" "$sb_failed"
    [ "$sb_failed" -eq 0 ]
}

sb_cleanup() {
    if [ "${SANE_BASE_KEEP_TMP:-0}" = "1" ]; then
        printf 'Keeping temp dir: %s\n' "$SB_TMP"
    else
        rm -rf "$SB_TMP"
    fi
}

sb_init() {
    SB_TMP="$(mktemp -d "${TMPDIR:-/tmp}/sane-base-suite-XXXXXX")" || exit 1
    SB_HOST_TMP="$SB_TMP/host-tmp"
    mkdir -p "$SB_HOST_TMP" "$SB_TMP/bin" || exit 1
    # Keep spm's host-side temp files (helper pins, plan work, pinned resolver)
    # inside a directory the oracle can assert is empty after a clean run.
    export TMPDIR="$SB_HOST_TMP"
    trap sb_cleanup EXIT

    local cc="${CC:-cc}"
    "$cc" -O2 -Wall -Wextra -Werror -std=c11 \
        "$SANE_BASE_REPO_ROOT/packages/spm/spm-resolve.c" \
        -o "$SB_TMP/bin/spm-resolve" || exit 1
    "$cc" -O2 -Wall -Wextra -Werror -std=c11 \
        "$SANE_BASE_REPO_ROOT/packages/spm/spm-fsync.c" \
        -o "$SB_TMP/bin/spm-fsync" || exit 1
    export SPM_RESOLVE_HELPER="$SB_TMP/bin/spm-resolve"
    export SPM_FSYNC_HELPER="$SB_TMP/bin/spm-fsync"

    SB_FIXTURE="$SB_TMP/fixture"
    SB_SPEC="$SB_FIXTURE/spec.json"
    python3 "$SANE_BASE_HARNESS" build-fixture --out "$SB_FIXTURE" >/dev/null || exit 1
}

sb_spm() {
    sh "$SPM_BIN" "$@"
}

sb_gen_archives() {
    local gen="$1" f
    for f in "$SB_FIXTURE/gen$gen"/*.spm.tar.xz; do
        [ -f "$f" ] || continue
        printf '%s\n' "$f"
    done
}

sb_oracle() {
    python3 "$SANE_BASE_HARNESS" oracle \
        --root "$1" \
        --spec "$SB_SPEC" \
        --resolve-helper "$SPM_RESOLVE_HELPER" \
        --fsync-helper "$SPM_FSYNC_HELPER" \
        --spm "$SPM_BIN" \
        --check-status \
        "${@:2}"
}

# Run the oracle and fold it into one PASS/FAIL check.
sb_oracle_check() {
    local label="$1"
    shift
    local out rc=0
    out="$(sb_oracle "$@" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        sb_ok "$label"
    else
        sb_bad "$label" "$(printf '%s\n' "$out" | tail -n 25)"
    fi
}

sb_plan_fingerprint() {
    python3 "$SANE_BASE_HARNESS" plan-fingerprint --root "$1"
}

sb_install_gen() {
    local root="$1" gen="$2"
    local -a archives=()
    mapfile -t archives < <(sb_gen_archives "$gen")
    sb_spm --root "$root" upgrade "${archives[@]}"
}

# Install a self-consistent minisign stand-in when the real binary is missing
# (same shim as scripts/test-repo.sh; only for throwaway test repositories).
sb_setup_minisign() {
    local dir="$1"
    command -v minisign >/dev/null 2>&1 && return 0
    mkdir -p "$dir"
    cat > "$dir/minisign" <<'SH'
#!/bin/sh
# Test-only minisign shim. Secret and public keys share one generated identity:
# signing refuses a mismatched secret/public key pair, and verification fails
# closed unless the signature's key identity matches the public key given with -p.
set -eu
cmd=""; key=""; msg=""; sig=""; pub=""
while [ $# -gt 0 ]; do
  case "$1" in
    -S) cmd=S; shift;;
    -V) cmd=V; shift;;
    -G) cmd=G; shift;;
    -W) shift;;
    -s) key="$2"; shift 2;;
    -m) msg="$2"; shift 2;;
    -x) sig="$2"; shift 2;;
    -p) pub="$2"; shift 2;;
    *) shift;;
  esac
done
key_tag() { grep -v -e '^untrusted comment:' -e '^$' "$1" | head -n1; }
case "$cmd" in
  G)
    if [ ! -f "$key" ] || [ ! -f "$pub" ]; then
      id="$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
      [ -n "$id" ] || id="$$$(date +%s)"
      printf 'untrusted comment: public key\nFAKEPUBKEY-%s\n' "$id" > "$pub"
      printf 'untrusted comment: secret key\nFAKESECRETKEY-%s\n' "$id" > "$key"
    fi
    ;;
  S)
    [ -f "$key" ] || exit 1
    secret_line="$(key_tag "$key")"
    case "$secret_line" in
      FAKESECRETKEY-*) id="${secret_line#FAKESECRETKEY-}" ;;
      *) exit 1 ;;
    esac
    if [ -n "$pub" ] && [ -f "$pub" ]; then
      [ "$(key_tag "$pub")" = "FAKEPUBKEY-$id" ] || exit 1
    fi
    h="$(sha256sum "$msg" | cut -d' ' -f1)"
    printf 'untrusted comment: fake signature\n%s:%s\n' "$h" "$id" > "$sig"
    ;;
  V)
    [ -f "$sig" ] && [ -f "$msg" ] && [ -f "$pub" ] || exit 1
    h="$(sha256sum "$msg" | cut -d' ' -f1)"
    line="$(grep -v '^untrusted comment:' "$sig" | head -n1)"
    sh="$(printf '%s' "$line" | cut -d: -f1)"
    sk="$(printf '%s' "$line" | cut -d: -f2)"
    pk="$(key_tag "$pub")"
    [ "$h" = "$sh" ] || exit 1
    [ "FAKEPUBKEY-$sk" = "$pk" ] || exit 1
    ;;
  *) exit 1;;
esac
SH
    chmod 0755 "$dir/minisign"
    PATH="$dir:$PATH"
    export PATH
}

# Create a wrapper named `spm` in <dir> that forwards to the repo script with
# --root "$SANE_BASE_TARGET_ROOT" (used by fetch-repo.sh --install).
sb_make_spm_wrapper() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/spm" <<EOF
#!/bin/sh
exec sh "$SPM_BIN" --root "\${SANE_BASE_TARGET_ROOT:?}" "\$@"
EOF
    chmod 0755 "$dir/spm"
}
