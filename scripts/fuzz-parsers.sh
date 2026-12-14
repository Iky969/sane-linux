#!/bin/sh
# fuzz-parsers.sh -- ASan + UBSan fuzz harness for ninit's input parsers.
#
# Driver : tests/fuzz/fuzz_parse.c (includes ninit.c with main() renamed)
# Targets (real code):
#   - parse_config()         : /etc/init.conf parser          (mode "config")
#   - mount_fstab()          : /etc/fstab parser              (mode "fstab")
#   - initctl_parse_next()   : /run/initctl line parser       (mode "initctl")
#   - read_line_checked()    : shared config line reader      (mode "readline")
#   - deterministic token and corpus mutations through all of them
#                              ("mutate" / "mutate-file")
#
# mount_fstab() runs for real in the driver, but mount(2)/mkdir(2)/chmod(2)
# are recording stubs there, so no host filesystem is touched. The syscall
# glue is additionally covered by the chroot/unshare suites (test-cgroup-
# limits.sh, test-integration.sh).
#
# Every generated input (0/1/1000 lines, raw hex bytes, no trailing newline,
# empty/".." names, cyclic :requires=, stacked tags, odd fstab options and
# mountpoints, multi-line initctl, overlong lines, embedded NULs) must leave
# the driver exit code 0 with zero sanitizer report. Exit 0 = PASS, 1 = FAIL,
# 77 = SKIP (sanitizer unsupported).
#
# Usage:
#   make fuzz              # or: sh ./scripts/fuzz-parsers.sh
#
# Environment:
#   CC=gcc                 compiler (must support -fsanitize=address,undefined)
#   MUT_SEED=12345         LCG seed for the mutation loops
#   MUT_ITERS=2000         token-mutation iterations
#   MUT_START=0            first token-mutation iteration (for replay)
#   CORPUS_ITERS=64        byte-mutation iterations per corpus seed
#   CORPUS_DIR=...         seed corpus (default tests/fuzz/corpus)
#   FUZZ_REPRO=...         where the driver saves the first failing mutation input
#
# Longer runs stay reproducible: raise MUT_ITERS/CORPUS_ITERS (optionally set
# MUT_SEED) and a failure prints the exact seed/iteration to replay.

set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DRIVER="$REPO_ROOT/tests/fuzz/fuzz_parse.c"
CORPUS_DIR=${CORPUS_DIR:-$REPO_ROOT/tests/fuzz/corpus}
CC=${CC:-gcc}
MUT_SEED=${MUT_SEED:-12345}
MUT_ITERS=${MUT_ITERS:-2000}
MUT_START=${MUT_START:-0}
CORPUS_ITERS=${CORPUS_ITERS:-64}

[ -f "$DRIVER" ] || { echo "FAIL: fuzz driver not found at $DRIVER"; exit 1; }

# ninit refuses group/world-writable config files, so keep the ambient umask
# from silently turning every generated input into an unparsed refused file.
umask 022

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ninit-fuzz.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

OUT="$WORK/case.out"
# Keep the repro outside WORK: the EXIT trap deletes WORK, and a caller may
# already have chosen a path to collect it.
FUZZ_REPRO=${FUZZ_REPRO:-${TMPDIR:-/tmp}/ninit-fuzz-repro.$$}
export FUZZ_REPRO

PASS=0; FAIL=0
pass() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s: %s\n' "$1" "$2"; FAIL=$((FAIL + 1)); }

dump_repro() {
    [ -f "$FUZZ_REPRO" ] || return 0
    printf '    repro saved in %s\n' "$FUZZ_REPRO"
    if [ -f "$FUZZ_REPRO.meta" ]; then
        sed 's/^/    /' "$FUZZ_REPRO.meta"
    fi
    od -An -tx1 -v "$FUZZ_REPRO" | head -8 | sed 's/^/    hex:/'
}

# ---------------------------------------------------------------------------
# 1. Build the driver with AddressSanitizer + UndefinedBehaviorSanitizer.
#    Fail-closed: no sanitizer support -> SKIP (77), never a fake PASS.
# ---------------------------------------------------------------------------
if ! "$CC" -O1 -g -fno-omit-frame-pointer \
        -fsanitize=address,undefined \
        -o "$WORK/fuzz_parse" "$DRIVER" 2>"$WORK/build.log"; then
    if grep -qiE "unsupported|unrecognized|cannot find|not supported" "$WORK/build.log"; then
        echo "SKIP: compiler $CC has no ASan/UBSan support"
        sed 's/^/    | /' "$WORK/build.log" | head -10
        exit 77
    fi
    echo "FAIL: could not build the ASan/UBSan driver with $CC"
    sed 's/^/    | /' "$WORK/build.log" | head -30
    exit 1
fi

export ASAN_OPTIONS="detect_leaks=1:abort_on_error=0:exitcode=1"
export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"

# ---------------------------------------------------------------------------
# 2. Case runner: exit code 0 AND zero sanitizer report required
# ---------------------------------------------------------------------------
check_result() {
    _cr_name=$1
    _cr_rc=$2
    _cr_out=$3
    if [ "$_cr_rc" -ne 0 ]; then
        fail "$_cr_name" "driver exit code $_cr_rc"
        head -20 "$_cr_out" | sed 's/^/    | /'
        dump_repro
        return
    fi
    if grep -qE "AddressSanitizer|LeakSanitizer|runtime error:|SUMMARY: .*Sanitizer" "$_cr_out"; then
        fail "$_cr_name" "sanitizer report detected"
        grep -E "AddressSanitizer|LeakSanitizer|runtime error:|SUMMARY" "$_cr_out" |
            head -10 | sed 's/^/    | /'
        dump_repro
        return
    fi
    pass "$_cr_name"
}

run_case() {
    _rc_mode=$1
    _rc_name=$2
    _rc_file=$3
    _rc_rc=0
    rm -f "$FUZZ_REPRO" "$FUZZ_REPRO.meta"
    "$WORK/fuzz_parse" "$_rc_mode" "$_rc_file" >"$OUT" 2>&1 || _rc_rc=$?
    check_result "$_rc_name" "$_rc_rc" "$OUT"
}

run_mutate() {
    _rm_name=$1
    shift
    _rm_rc=0
    rm -f "$FUZZ_REPRO" "$FUZZ_REPRO.meta"
    "$WORK/fuzz_parse" "$@" >"$OUT" 2>&1 || _rm_rc=$?
    check_result "$_rm_name" "$_rm_rc" "$OUT"
}

# ---------------------------------------------------------------------------
# 3. Generated inputs
# ---------------------------------------------------------------------------
printf '== fuzz-parsers: ASan+UBSan parser harness ==\n'
printf '   seed=%s token-iters=%s start=%s corpus-iters=%s\n' \
    "$MUT_SEED" "$MUT_ITERS" "$MUT_START" "$CORPUS_ITERS"

# ---- init.conf (parse_config) ----
: > "$WORK/c_empty"
printf 'svc:once:/bin/true\n' > "$WORK/c_one"
: > "$WORK/c_many"
_i=0
while [ "$_i" -lt 1000 ]; do
    printf 's%s:once:/bin/true:memory_max=1M:pids_max=2\n' "$_i" >> "$WORK/c_many"
    _i=$((_i + 1))
done
# POSIX printf has no \x escapes (dash prints them literally): use octal so
# these cases really are raw bytes.
printf '\000\001\002\377\376\375\177' > "$WORK/c_hex"
printf 'svc:once:/bin/true' > "$WORK/c_nonewline"
printf ':once:/bin/true\n' > "$WORK/c_emptyname"
printf '..:once:/bin/true\n' > "$WORK/c_dotdot"
printf 'a/b:once:/bin/true\n' > "$WORK/c_slash"
printf 'a:once:/bin/true:requires=b\nb:once:/bin/true:requires=a\n' > "$WORK/c_cyclic"
printf 'a:once:/bin/true:memory_max=1M:memory_max=2M:cpu_max=1 1:pids_max=1:pids_max=2\n' > "$WORK/c_stacked"
head -c 4096 /dev/zero | tr '\0' 'a' > "$WORK/c_longline"; printf '\n' >> "$WORK/c_longline"
printf 'a:b:c:d:e:f:g:h\n' > "$WORK/c_colons"
printf 'a:once:/bin/true\r\nb:once:/bin/true\r\n' > "$WORK/c_crlf"
printf 'a:once:echo "unclosed :user=nobody\nb:once:echo ok # don'\''t:user=nobody\n' > "$WORK/c_unbalanced"
printf 'a:once:echo "\""; id && echo :user=nobody\nb:once:echo \\'\''; id && echo :user=nobody\nc:once:echo '\''\\\\'\''; echo :on_fail=rescue\n' > "$WORK/c_escapes"
printf 'a:once:/bin/true:usr=nobody\nb:once:/bin/true:deps=a\nc:once:/bin/true:timeout=10:timeout=bad:grace=2:grace=bad:on_fail=rescue:on_fail=bad\n' > "$WORK/c_unknown_repeat"
printf 'a:once:/bin/true:user=4294967295\nb:once:/bin/true:user=root:group=4294967295\n' > "$WORK/c_uidmax"
{ printf 'a:once:true\0'; head -c 1200 /dev/zero | tr '\0' 'z'; printf '\nb:once:true\n'; } > "$WORK/c_nul_long"

run_case config "config: empty file" "$WORK/c_empty"
run_case config "config: single valid line" "$WORK/c_one"
run_case config "config: 1000 lines" "$WORK/c_many"
run_case config "config: raw hex bytes" "$WORK/c_hex"
run_case config "config: no trailing newline" "$WORK/c_nonewline"
run_case config "config: empty service name" "$WORK/c_emptyname"
run_case config "config: '..' service name" "$WORK/c_dotdot"
run_case config "config: name containing '/'" "$WORK/c_slash"
run_case config "config: cyclic :requires=" "$WORK/c_cyclic"
run_case config "config: stacked tags" "$WORK/c_stacked"
run_case config "config: over-long line (> MAX_LINE)" "$WORK/c_longline"
run_case config "config: many colon fields" "$WORK/c_colons"
run_case config "config: CRLF line endings" "$WORK/c_crlf"
run_case config "config: unbalanced quotes" "$WORK/c_unbalanced"
run_case config "config: backslash escapes & single-quote rules" "$WORK/c_escapes"
run_case config "config: unknown :key= & repeated option consistency" "$WORK/c_unknown_repeat"
run_case config "config: (uid_t)-1 / 4294967295 rejection" "$WORK/c_uidmax"
run_case config "config: embedded NUL in overlong line" "$WORK/c_nul_long"

# ---- /etc/fstab (mount_fstab with stubbed syscalls) ----
# Complete records (dev, mountpoint, type, options): mount_fstab skips a line
# with missing fields before the option classifier ever runs, which would make
# these cases pass without testing their labels.
: > "$WORK/f_empty"
printf 'tmpfs /mnt/mixed tmpfs rw,ro,noatime,user,x-foo,size=1M\n' > "$WORK/f_mixed"
printf 'tmpfs /mnt/defaults tmpfs defaults\n' > "$WORK/f_defaults"
printf 'tmpfs /mnt/garbage tmpfs !!!,@@@,###,with space,tab\there,=,,,\n' > "$WORK/f_garbage"
head -c 4096 /dev/zero | tr '\0' 'x' > "$WORK/f_long"; printf '\n' >> "$WORK/f_long"
printf 'tmpfs /mnt/flags tmpfs remount,bind,rbind,user,exec,suid,dev,nouser,auto,_netdev,nofail\n' > "$WORK/f_flags"
printf '\000\001\377\n' > "$WORK/f_hex"
printf 'tmpfs /mnt//spa\\040ce/// tmpfs defaults\n' > "$WORK/f_slashes"
printf 'proc /proc proc defaults 0 0\ntmpfs /mnt/x tmpfs size=1M\n' > "$WORK/f_lines"
printf '/dev/x /mnt//spa\\040ce tmpfs defaults\n/dev/y /mnt/spa\\040ce tmpfs defaults\n' > "$WORK/f_dup"
printf 'tmpfs /mnt/skip-noauto tmpfs noauto\ntmpfs /mnt/skip-bind tmpfs bind\ntmpfs / tmpfs defaults\n' > "$WORK/f_skip"

run_case fstab "fstab: empty options" "$WORK/f_empty"
run_case fstab "fstab: mixed flags + userspace + data" "$WORK/f_mixed"
run_case fstab "fstab: defaults" "$WORK/f_defaults"
run_case fstab "fstab: garbage tokens" "$WORK/f_garbage"
run_case fstab "fstab: over-long option string" "$WORK/f_long"
run_case fstab "fstab: bind/rbind/remount/user implications" "$WORK/f_flags"
run_case fstab "fstab: raw hex bytes" "$WORK/f_hex"
run_case fstab "fstab: double slashes & octal escape" "$WORK/f_slashes"
run_case fstab "fstab: real entries" "$WORK/f_lines"
run_case fstab "fstab: duplicate mountpoint via octal escape" "$WORK/f_dup"
run_case fstab "fstab: noauto/bind skip and root guard" "$WORK/f_skip"

# ---- /run/initctl (initctl_parse_next) ----
: > "$WORK/i_empty"
printf 'poweroff\nreboot\n' > "$WORK/i_multi"
printf '\n\npoweroff\n\nreboot\n\n' > "$WORK/i_blank"
printf 'poweroff' > "$WORK/i_nonewline"
head -c 4096 /dev/zero | tr '\0' 'p' > "$WORK/i_long"; printf '\n' >> "$WORK/i_long"
printf '\000\001\377poweroff\n' > "$WORK/i_hex"
printf '  poweroff  \n\treboot\t\n' > "$WORK/i_spaces"
{ head -c 1023 /dev/zero | tr '\0' 'a'; printf '\n'; } > "$WORK/i_exact1024"
{ printf 'start '; head -c 1025 /dev/zero | tr '\0' 'x'; printf '\npoweroff\n'; } > "$WORK/i_prefix_overflow"
: > "$WORK/i_25cmds"
_i=0
while [ "$_i" -lt 25 ]; do
    printf 'status s%s\n' "$_i" >> "$WORK/i_25cmds"
    _i=$((_i + 1))
done

run_case initctl "initctl: empty buffer" "$WORK/i_empty"
run_case initctl "initctl: multi-line commands" "$WORK/i_multi"
run_case initctl "initctl: blank lines interspersed" "$WORK/i_blank"
run_case initctl "initctl: no trailing newline" "$WORK/i_nonewline"
run_case initctl "initctl: over-long line" "$WORK/i_long"
run_case initctl "initctl: raw hex bytes" "$WORK/i_hex"
run_case initctl "initctl: leading/trailing whitespace" "$WORK/i_spaces"
run_case initctl "initctl: exact 1024-byte command line" "$WORK/i_exact1024"
run_case initctl "initctl: buffered prefix + overflow line" "$WORK/i_prefix_overflow"
run_case initctl "initctl: >16 commands in single read" "$WORK/i_25cmds"

# ---- read_line_checked (shared config/fstab line reader) ----
: > "$WORK/r_empty"
printf 'abc' > "$WORK/r_nonewline"
printf 'a\nb\n' > "$WORK/r_lines"
{ head -c 1023 /dev/zero | tr '\0' 'a'; printf '\n'; } > "$WORK/r_exact1024"
{ head -c 1024 /dev/zero | tr '\0' 'a'; printf '\n'; } > "$WORK/r_over1025"
printf 'a\0b\nc\0\nd' > "$WORK/r_nul"
printf 'a:once:/bin/true\rb:once:/bin/false\r\n' > "$WORK/r_cr"

run_case readline "readline: empty file" "$WORK/r_empty"
run_case readline "readline: no trailing newline" "$WORK/r_nonewline"
run_case readline "readline: two lines" "$WORK/r_lines"
run_case readline "readline: exactly MAX_LINE-1 content bytes" "$WORK/r_exact1024"
run_case readline "readline: MAX_LINE content bytes" "$WORK/r_over1025"
run_case readline "readline: embedded NUL bytes" "$WORK/r_nul"
run_case readline "readline: embedded CR vs trailing CRLF" "$WORK/r_cr"

run_case verify "verify: deterministic parser contracts (P1-1/P1-2/P2)" "dummy"

# ---- deterministic token mutation loop (all parsers) ----
run_mutate "mutations: $MUT_ITERS deterministic iterations (seed $MUT_SEED start $MUT_START)" \
    mutate "$MUT_SEED" "$MUT_ITERS" "$MUT_START"

# ---- deterministic seed corpus + byte-level corpus mutations ----
CORPUS_SEEDS=0
run_corpus() {
    _rp_mode=$1
    if [ ! -d "$CORPUS_DIR/$_rp_mode" ]; then
        # Never skip silently: a missing corpus directory would turn the
        # whole corpus pass into a no-op that still reports PASS.
        printf 'SKIP: no corpus directory for %s (%s)\n' "$_rp_mode" "$CORPUS_DIR/$_rp_mode"
        return 0
    fi
    for _rp_seed in "$CORPUS_DIR/$_rp_mode"/*; do
        [ -f "$_rp_seed" ] || continue
        CORPUS_SEEDS=$((CORPUS_SEEDS + 1))
        _rp_name=${_rp_seed##*/}
        _rp_copy="$WORK/corpus-$_rp_mode-$_rp_name"
        cp "$_rp_seed" "$_rp_copy"
        chmod 0644 "$_rp_copy"
        run_case "$_rp_mode" "corpus $_rp_mode: $_rp_name" "$_rp_copy"
        run_mutate "corpus mutation: $_rp_mode/$_rp_name" \
            mutate-file "$_rp_seed" "$MUT_SEED" "$CORPUS_ITERS"
    done
}
if [ ! -d "$CORPUS_DIR" ]; then
    fail "corpus" "CORPUS_DIR $CORPUS_DIR is not a directory"
else
    run_corpus config
    run_corpus fstab
    run_corpus initctl
    run_corpus readline
    [ "$CORPUS_SEEDS" -gt 0 ] || fail "corpus" "no seed files found under $CORPUS_DIR"
fi

# ---------------------------------------------------------------------------
# 4. Report
# ---------------------------------------------------------------------------
printf '\n'
if [ "$FAIL" -eq 0 ]; then
    printf 'PASS: fuzz-parsers (%s checks passed, zero ASan/UBSan reports)\n' "$PASS"
    exit 0
fi
printf 'FAIL: fuzz-parsers (%s failures)\n' "$FAIL"
exit 1
