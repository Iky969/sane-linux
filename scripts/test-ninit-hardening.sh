#!/bin/sh
# scripts/test-ninit-hardening.sh
#
# Extra adversarial ninit tests from test.txt:
#   - parser and dependency graph matrix: empty config, comments only, last
#     line without newline, duplicate service, unknown option, duplicate
#     option, self-dependency, 2-node cycle, long cycle, cycle hidden in a
#     diamond, duplicate dependency, deep chain, wide fan-out, missing
#     executable, non-executable script, relative path, script with missing
#     interpreter, critical service exec failure -> rescue
#   - supervised rescue shell from a failed critical service
#   - FIFO control / ppoll: idle CPU without writers, high inherited fd
#     (>1024), split/multi/no-newline/very long commands, many concurrent
#     writers, untrusted pre-existing FIFO (wrong owner/regular file/symlink)
#   - fd leak check across restart cycles
#
# The 1000-child SIGCHLD storm is exercised by scripts/test-zombie-reap-500.sh
# with ZOMBIE_COUNT=1000.
#
# Uses the same unshare + chroot + NINIT_CGROUP_BASE isolation as test-config.sh.
# Environment: BIN=./ninit-test BUSYBOX=/bin/busybox READY_TIMEOUT=10

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

BIN=${BIN:-}
if [ -z "$BIN" ]; then
	if [ -x "./ninit-test" ]; then
		BIN="./ninit-test"
	else
		BIN="./ninit"
	fi
fi
BUSYBOX=${BUSYBOX:-/bin/busybox}
READY_TIMEOUT=${READY_TIMEOUT:-10}

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

fail_count=0
ok()  { printf '  [ OK ]   %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; fail_count=$((fail_count + 1)); }
check() { if grep -q "$2" "$LOG"; then ok "$1"; else bad "$1"; fi; }
check_absent() { if [ ! -s "$LOG" ]; then bad "$1 (no evidence: '$LOG' missing or empty)"; elif grep -q "$2" "$LOG"; then bad "$1"; else ok "$1"; fi; }

[ -x "$BIN" ] || fail "binary '$BIN' not found/not executable (run: make)"
[ -f "$BUSYBOX" ] || fail "static busybox missing at '$BUSYBOX' (apt-get install busybox-static)"
for t in unshare chroot timeout ps mktemp; do
	command -v "$t" >/dev/null 2>&1 || fail "tool '$t' not found"
done
$SUDO true 2>/dev/null || fail "root or passwordless sudo required (unshare + chroot)"

ROOTS=""
LOGS=""
HELPERS=""
JOB=""
INIT_PID=""
HOLDER=""
SLOT_HOLDER=""
INIT_STDIN=/dev/null
INIT_CMD_PREFIX=""
TEST_ROOT_BASE=""
INIT_CG_TARGET=""

RUN_ID="ninit-config-$$-$(date +%s%N 2>/dev/null || date +%s)"
SUITE_CG="/sys/fs/cgroup/$RUN_ID"
SUITE_CG_BASE="$SUITE_CG/ninit"
STARVE_CG=""
STARVE_CG_DEV_INO=""
if [ -e "$SUITE_CG" ]; then
	fail "cgroup collision: path '$SUITE_CG' already exists before test starts"
fi
$SUDO mkdir "$SUITE_CG" || fail "failed to create isolation root '$SUITE_CG'"
SUITE_CG_DEV_INO=$($SUDO stat -c '%d:%i' "$SUITE_CG" 2>/dev/null || true)
[ -n "$SUITE_CG_DEV_INO" ] || fail "failed to read dev:ino for '$SUITE_CG'"
$SUDO mkdir -p "$SUITE_CG/init"

is_descendant_of() {
	_cand=$1
	_anc=$2
	_hops=0
	[ -n "$_anc" ] || return 1
	while [ "$_hops" -lt 32 ]; do
		[ "$_cand" = "$_anc" ] && return 0
		[ "$_cand" = "0" ] && return 1
		_ppid=$(awk '/^PPid:/ { print $2 }' "/proc/$_cand/status" 2>/dev/null || true)
		[ -n "${_ppid:-}" ] || return 1
		[ "$_ppid" = "$_anc" ] && return 0
		[ "$_ppid" = "$_cand" ] && return 1
		_cand=$_ppid
		_hops=$((_hops + 1))
	done
	return 1
}

is_test_process() {
	p=$1
	[ -n "$p" ] && [ -d "/proc/$p" ] || return 1
	if [ -n "${SUITE_CG:-}" ] && [ -d "$SUITE_CG" ]; then
		p_cg_path=""
		if [ -r "/proc/$p/cgroup" ]; then
			p_cg_path=$(sed -n 's/^0::\([^[:space:]]*\).*$/\1/p' "/proc/$p/cgroup" 2>/dev/null | head -n 1)
		fi
		[ -n "$p_cg_path" ] || return 1
		case "/sys/fs/cgroup$p_cg_path" in
			"$SUITE_CG"|"$SUITE_CG"/*|"${STARVE_CG:-}"|"${STARVE_CG:-}"/*) ;;
			*) return 1 ;;
		esac
		[ -d "/sys/fs/cgroup$p_cg_path" ] || return 1
	else
		return 1
	fi
	p_root=$($SUDO readlink /proc/"$p"/root 2>/dev/null || true)
	[ -n "$p_root" ] || return 1
	for r in ${ROOTS:-}; do
		case "$p_root" in
			"$r"|"$r"/*|"$r (deleted)"|"$r/"*) return 0 ;;
		esac
	done
	return 1
}

clean_suite_cgroup() {
	cg_target="${1:-}"
	expected_dev_ino="${2:-}"
	[ -n "$cg_target" ] || return 0
	[ -d "$cg_target" ] || return 0
	if [ -L "$cg_target" ]; then
		printf 'SECURITY: %s is a symlink, cleanup aborted!\n' "$cg_target" >&2
		return 1
	fi
	if [ -n "$expected_dev_ino" ]; then
		cur_ino=$($SUDO stat -c '%d:%i' "$cg_target" 2>/dev/null || true)
		if [ "$cur_ino" != "$expected_dev_ino" ]; then
			printf 'SECURITY: %s dev:ino changed (expected %s, got %s)!\n' "$cg_target" "$expected_dev_ino" "$cur_ino" >&2
			return 1
		fi
	fi

	kill_ok=0
	if [ -f "$cg_target/cgroup.kill" ]; then
		echo 1 | $SUDO tee "$cg_target/cgroup.kill" >/dev/null 2>&1 || true
		waited=0
		while [ "$waited" -lt 20 ]; do
			has_proc=0
			set -f
			for pf in $(find "$cg_target" -type f -name "cgroup.procs" 2>/dev/null); do
				procs=$($SUDO cat "$pf" 2>/dev/null || true)
				for p in $procs; do
					[ -n "$p" ] && { has_proc=1; break; }
				done
				[ "$has_proc" -eq 1 ] && break
			done
			set +f
			[ "$has_proc" -eq 0 ] && { kill_ok=1; break; }
			sleep 0.05
			waited=$((waited + 1))
		done
	fi

	if [ "$kill_ok" -ne 1 ]; then
		set -f
		for pf in $(find "$cg_target" -type f -name "cgroup.procs" 2>/dev/null); do
			procs=$($SUDO cat "$pf" 2>/dev/null || true)
			for p in $procs; do
				if is_test_process "$p"; then
					$SUDO kill -9 "$p" 2>/dev/null || true
				fi
			done
		done
		set +f
	fi

	find "$cg_target" -depth -mindepth 1 -type d -exec $SUDO rmdir {} + 2>/dev/null || {
		sleep 0.1
		find "$cg_target" -depth -mindepth 1 -type d -exec $SUDO rmdir {} + 2>/dev/null || true
	}

	$SUDO rmdir "$cg_target" 2>/dev/null || {
		sleep 0.1
		$SUDO rmdir "$cg_target" 2>/dev/null || true
	}
}

clean_suite_leaves() {
	[ -n "${SUITE_CG:-}" ] && [ -d "$SUITE_CG" ] || return 0
	find "$SUITE_CG" -depth -mindepth 1 -type d -exec $SUDO rmdir {} + 2>/dev/null || true
}

cleanup() {
	[ -n "${SLOT_HOLDER:-}" ] && $SUDO kill -KILL "$SLOT_HOLDER" 2>/dev/null || true
	clean_suite_cgroup "${STARVE_CG:-}" "${STARVE_CG_DEV_INO:-}" || true
	clean_suite_cgroup "${SUITE_CG:-}" "${SUITE_CG_DEV_INO:-}" || printf 'WARN: clean_suite_cgroup failed (status %d), continuing...\n' $? >&2
	[ -n "${HOLDER:-}" ] && kill "$HOLDER" 2>/dev/null || true
	[ -n "${INIT_PID:-}" ] && is_test_process "$INIT_PID" && $SUDO kill -KILL "$INIT_PID" 2>/dev/null || true
	for d in ${ROOTS:-}; do
		$SUDO umount "$d/proc" 2>/dev/null || true
		rm -rf "$d"
	done
	for f in ${LOGS:-}; do rm -f "$f"; done
	for h in ${HELPERS:-}; do rm -f "$h"; done
}
trap cleanup EXIT INT TERM

# Prepare a separate test rootfs for each scenario ($1 = test name/tag).
start_root() {
	ROOT=$(mktemp -d "${TEST_ROOT_BASE:-/tmp}/ninit-$1.XXXXXX")
	chmod 0755 "$ROOT"
	LOG=$(mktemp "/tmp/ninit-$1-log.XXXXXX")
	ROOTS="$ROOTS $ROOT"
	LOGS="$LOGS $LOG"
	mkdir -p "$ROOT/proc" "$ROOT/sys" "$ROOT/dev" "$ROOT/run" "$ROOT/tmp" \
	         "$ROOT/etc" "$ROOT/var/log" "$ROOT/bin"
	cp "$BIN" "$ROOT/ninit"
	cp "$BUSYBOX" "$ROOT/bin/sh"
}

# Run ninit as PID 1 inside a new PID + mount namespace.
run_init() {
	cg_target="${INIT_CG_TARGET:-$SUITE_CG/init}"
	if [ "$cg_target" = "$SUITE_CG/init" ]; then
		$SUDO mkdir -p "$cg_target"
	fi
	(
		$SUDO timeout -k 5 30 unshare --pid --fork --kill-child=SIGKILL \
			--mount --propagation private ${TEST_UNSHARE_OPTS:-} \
			${INIT_SHELL:-sh} -c "umask ${TEST_UMASK:-0022}; mount -t proc proc '$ROOT/proc' && ${INIT_PRE_CMD:-} export NINIT_CGROUP_BASE='$SUITE_CG_BASE' && echo \$\$ > '$cg_target/cgroup.procs' && exec chroot '$ROOT' ${INIT_CMD_PREFIX:-} /ninit ${INIT_ARGS:-}" \
			>"$LOG" 2>&1 <"$INIT_STDIN"
	) &
	JOB=$!
	INIT_PID=""
}

find_init_pid() {
	target_root=${1:-$ROOT}
	parent_pid=${2:-${JOB:-}}
	cg_target="${INIT_CG_TARGET:-$SUITE_CG/init}"
	cg_procs=$($SUDO cat "$cg_target/cgroup.procs" 2>/dev/null || true)
	for p in $cg_procs; do
		[ -d "/proc/$p" ] || continue
		comm=$(cat "/proc/$p/comm" 2>/dev/null || true)
		[ "$comm" = "ninit" ] || continue
		p_root=$($SUDO readlink "/proc/$p/root" 2>/dev/null || true)
		[ "$p_root" = "$target_root" ] || continue
		is_test_process "$p" || continue
		if [ -n "$parent_pid" ]; then
			is_descendant_of "$p" "$parent_pid" || continue
		fi
		ns_inner=$(awk '/^NSpid:/ { if (NF >= 2) print $NF }' "/proc/$p/status" 2>/dev/null || true)
		[ "$ns_inner" = "1" ] || continue
		printf '%s\n' "$p"
		return 0
	done
	return 1
}

# Wait until the pattern appears in the log. 0 = found, 1 = timeout.
wait_for() {
	i=0
	while [ "$i" -lt $((READY_TIMEOUT * 5)) ]; do
		if grep -q "$1" "$LOG" 2>/dev/null; then return 0; fi
		sleep 0.2
		i=$((i + 1))
	done
	return 1
}

stop_init() {
	if [ -n "${INIT_PID:-}" ] && is_test_process "$INIT_PID"; then $SUDO kill -KILL "$INIT_PID" 2>/dev/null || true; fi
	wait "$JOB" 2>/dev/null || true
	INIT_PID=""
	clean_suite_leaves
}

# --- supervised rescue helpers (T15) -----------------------------------------
# Find the rescue SHELL: a process whose root filesystem is $ROOT and whose
# argv[0] is "sh". With supervised rescue, PID 1 keeps running /ninit and the
# shell is its child; the init pid is excluded explicitly so this can never
# return PID 1 itself. (Under the old execl() implementation PID 1 *was* the
# shell, which is exactly the behaviour this test now rejects.)
find_rescue_pid() {
	for s in /proc/[0-9]*/status; do
		p=${s#/proc/}; p=${p%/status}
		is_test_process "$p" || continue
		r=$(readlink "/proc/$p/root" 2>/dev/null) || continue
		[ "$r" = "$ROOT" ] || continue
		[ "$p" = "${INIT_PID:-}" ] && continue
		c=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null) || continue
		[ "$c" = "sh " ] || continue
		printf '%s\n' "$p"; return 0
	done
	return 1
}

# Assert supervised rescue: PID 1 alive AND the shell is its child. An exited
# PID 1 panics the kernel ("Attempted to kill init!"), so "PID 1 still alive"
# is the core promise of T15. $1 = scenario tag used in the messages.
assert_supervised_rescue() {
	tag=$1

	# Resolve PID 1 here (bounded poll), never before the guest has booted:
	# ninit only exists a moment after run_init returns.
	if [ -z "${INIT_PID:-}" ]; then
		j=0
		while [ "$j" -lt 50 ]; do
			init_pid=$(find_init_pid || true)
			[ -n "${init_pid:-}" ] && break
			sleep 0.1
			j=$((j + 1))
		done
		INIT_PID="${init_pid:-}"
	fi

	rescue_pid=""
	i=0
	while [ "$i" -lt 50 ]; do
		rescue_pid=$(find_rescue_pid || true)
		[ -n "$rescue_pid" ] && break
		sleep 0.1
		i=$((i + 1))
	done

	if [ -n "${INIT_PID:-}" ] && kill -0 "$INIT_PID" 2>/dev/null; then
		ok "$tag: PID 1 (ninit) is STILL ALIVE in rescue mode (no execl replacement)"
	else
		bad "$tag: PID 1 is gone after entering rescue mode (kernel panic risk)"
	fi

	if [ -z "$rescue_pid" ]; then
		bad "$tag: supervised rescue shell not found (no forked /bin/sh child)"
		return 0
	fi
	ok "$tag: rescue shell child is running (pid $rescue_pid)"

	ppid=$(awk '/^PPid:/ { print $2; exit }' "/proc/$rescue_pid/status" 2>/dev/null || true)
	if [ -n "${INIT_PID:-}" ] && [ "$ppid" = "$INIT_PID" ]; then
		ok "$tag: rescue shell is a CHILD of PID 1 (PPid=$ppid), PID 1 supervises it"
	else
		bad "$tag: rescue shell PPid=$ppid (expected PID 1 = ${INIT_PID:-?})"
	fi
}

printf '== test binary : %s\n' "$BIN"

# =============================================================================
# Additions on top of the test-config.sh scaffolding
# =============================================================================

# Only look at direct children of the ninit under test: scanning every host
# PID with subprocesses is slow on busy hosts and the rescue shell may exit
# quickly (EOF on /dev/null) if it is not held open.
find_rescue_pid() {
	[ -n "${INIT_PID:-}" ] || return 1
	local c p
	for c in /proc/"$INIT_PID"/task/*/children; do
		[ -r "$c" ] || continue
		for p in $(cat "$c" 2>/dev/null); do
			[ -d "/proc/$p" ] || continue
			if [ "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" = "sh " ]; then
				printf '%s\n' "$p"
				return 0
			fi
		done
	done
	return 1
}

stop_init() {
	if [ -z "${INIT_PID:-}" ]; then
		resolve_init_pid || true
	fi
	if [ -n "${INIT_PID:-}" ] && is_test_process "$INIT_PID"; then
		$SUDO kill -KILL "$INIT_PID" 2>/dev/null || true
	fi
	wait "$JOB" 2>/dev/null || true
	INIT_PID=""
	clean_suite_leaves
}

start_rescue_input() {
	mkfifo "$ROOT/rescue.stdin"
	sleep 15 > "$ROOT/rescue.stdin" &
	HOLDER=$!
	INIT_STDIN="$ROOT/rescue.stdin"
}

end_rescue_input() {
	INIT_STDIN=/dev/null
	if [ -n "${HOLDER:-}" ]; then
		kill "$HOLDER" 2>/dev/null || true
		HOLDER=""
	fi
}
add_applet() {
	ln -sf sh "$ROOT/bin/$1"
}

start_case() {
	INIT_PID=""
	INIT_STDIN=/dev/null
	INIT_PRE_CMD=""
	INIT_SHELL=sh
	start_root "$1"
}

resolve_init_pid() {
	local p="" j=0
	if [ -n "${INIT_PID:-}" ] && is_test_process "$INIT_PID"; then
		return 0
	fi
	while [ "$j" -lt 100 ]; do
		p=$(find_init_pid || true)
		if [ -n "$p" ]; then
			INIT_PID="$p"
			return 0
		fi
		sleep 0.1
		j=$((j + 1))
	done
	return 1
}

wait_file_content() {
	local path="$1" want="$2" i=0
	while [ "$i" -lt 100 ]; do
		if [ -f "$path" ] && [ "$(cat "$path" 2>/dev/null || true)" = "$want" ]; then
			return 0
		fi
		sleep 0.05
		i=$((i + 1))
	done
	return 1
}

wait_log_count() {
	local pattern="$1" want="$2" i=0 n=0
	while [ "$i" -lt 200 ]; do
		n=$(grep -cF -- "$pattern" "$LOG" 2>/dev/null || true)
		[ "$n" -ge "$want" ] && return 0
		sleep 0.05
		i=$((i + 1))
	done
	return 1
}

# =============================================================================
# A. Parser and dependency graph matrix
# =============================================================================
printf '\n== P1. empty config -> supervised rescue ==\n'
start_case p-empty
: > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'No services configured or all entries rejected!'; then
	ok "empty config: zero services reported"
else
	bad "empty config: zero services reported"
fi
check "empty config: enters rescue mode" 'Entering rescue mode (shell).'
assert_supervised_rescue "p-empty"
end_rescue_input
stop_init

printf '\n== P2. comments-only config -> supervised rescue ==\n'
start_case p-comments
printf '# only comments\n# second comment\n' > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'No services configured or all entries rejected!'; then
	ok "comments-only config: zero services reported"
else
	bad "comments-only config: zero services reported"
fi
check "comments-only config: enters rescue mode" 'Entering rescue mode (shell).'
assert_supervised_rescue "p-comments"
end_rescue_input
stop_init

printf '\n== P3. last line without trailing newline ==\n'
start_case p-nonewline
printf 'svc:once:echo RAN > /var/ran.marker' > "$ROOT/etc/init.conf"
run_init
if wait_for 'ninit: started svc (pid'; then
	if wait_file_content "$ROOT/var/ran.marker" "RAN"; then
		ok "last config line without newline is parsed and executed"
	else
		bad "last config line without newline is parsed and executed (marker missing)"
	fi
else
	bad "last config line without newline is parsed and executed (service did not start)"
fi
check_absent "no FATAL on config without trailing newline" 'FATAL'
stop_init

printf '\n== P4. duplicate service ==\n'
start_case p-dup
printf 'dup:once:echo FIRST > /var/dup.marker\ndup:once:echo SECOND > /var/dup.marker\n' > "$ROOT/etc/init.conf"
run_init
if wait_for "service name 'dup' already registered, duplicate entry rejected"; then
	ok "duplicate service name is rejected"
else
	bad "duplicate service name is rejected"
fi
if wait_file_content "$ROOT/var/dup.marker" "FIRST"; then
	ok "duplicate service: first entry wins and second is not run"
else
	bad "duplicate service: first entry wins and second is not run (marker=$(cat "$ROOT/var/dup.marker" 2>/dev/null))"
fi
stop_init

printf '\n== P5. unknown option ==\n'
start_case p-unknown-opt
printf 'good:once:echo GOOD > /var/good.marker\nsvc:once:echo BAD > /var/bad.marker:unknownopt=1\n' > "$ROOT/etc/init.conf"
run_init
if wait_for "unknown option 'unknownopt=1' on service 'svc', entry rejected"; then
	ok "unknown service option is rejected with a clear parse error"
else
	bad "unknown service option is rejected with a clear parse error"
fi
if wait_file_content "$ROOT/var/good.marker" "GOOD" && [ ! -e "$ROOT/var/bad.marker" ]; then
	ok "unknown option: valid service runs and rejected service does not"
else
	bad "unknown option: valid service runs and rejected service does not"
fi
check_absent "unknown option: service with unknown option not started" 'ninit: started svc'
stop_init

printf '\n== P6. duplicate option ==\n'
start_case p-dup-opt
printf 'svc:once:echo DUPOPT > /var/dupopt.marker:timeout=5:timeout=6\n' > "$ROOT/etc/init.conf"
run_init
if wait_file_content "$ROOT/var/dupopt.marker" "DUPOPT"; then
	ok "repeated service option is tolerated and the service runs"
else
	bad "repeated service option is tolerated and the service runs"
fi
check_absent "duplicate option: no FATAL" 'FATAL'
stop_init

printf '\n== P7. self-dependency ==\n'
start_case p-self
printf 'a:once:echo A:requires=a\n' > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'FATAL: CYCLE DETECTED at a -> a'; then
	ok "self-dependency is reported as a FATAL cycle"
else
	bad "self-dependency is reported as a FATAL cycle"
fi
check "self-dependency enters rescue" 'Entering rescue mode (shell).'
assert_supervised_rescue "p-self"
end_rescue_input
stop_init

printf '\n== P8. two-node dependency cycle ==\n'
start_case p-cycle2
printf 'a:once:echo A:requires=b\nb:once:echo B:requires=a\n' > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'FATAL: CYCLE DETECTED'; then
	ok "two-node dependency cycle is reported as FATAL"
else
	bad "two-node dependency cycle is reported as FATAL"
fi
check "two-node cycle enters rescue" 'Entering rescue mode (shell).'
assert_supervised_rescue "p-cycle2"
end_rescue_input
stop_init

printf '\n== P9. long dependency cycle ==\n'
start_case p-cycle6
printf 'a:once:echo A:requires=b\nb:once:echo B:requires=c\nc:once:echo C:requires=d\nd:once:echo D:requires=e\ne:once:echo E:requires=f\nf:once:echo F:requires=a\n' > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'FATAL: CYCLE DETECTED'; then
	ok "six-node dependency cycle is reported as FATAL"
else
	bad "six-node dependency cycle is reported as FATAL"
fi
check "six-node cycle enters rescue" 'Entering rescue mode (shell).'
assert_supervised_rescue "p-cycle6"
end_rescue_input
stop_init

printf '\n== P10. cycle hidden in a diamond ==\n'
start_case p-diamond-cycle
printf 'a:once:echo A:requires=b,c\nb:once:echo B:requires=d\nc:once:echo C:requires=d\nd:once:echo D:requires=a\n' > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'FATAL: CYCLE DETECTED'; then
	ok "cycle hidden in a diamond graph is reported as FATAL"
else
	bad "cycle hidden in a diamond graph is reported as FATAL"
fi
check "diamond cycle enters rescue" 'Entering rescue mode (shell).'
assert_supervised_rescue "p-diamond-cycle"
end_rescue_input
stop_init

printf '\n== P11. duplicate dependency token ==\n'
start_case p-dupdep
printf 'a:once:echo A > /var/a.marker:requires=b,b\nb:once:echo B > /var/b.marker\n' > "$ROOT/etc/init.conf"
run_init
if wait_file_content "$ROOT/var/a.marker" "A" && wait_file_content "$ROOT/var/b.marker" "B"; then
	ok "duplicate dependency token is tolerated and both services run"
else
	bad "duplicate dependency token is tolerated and both services run"
fi
b_starts=$(grep -c "ninit: started b (pid" "$LOG" || true)
if [ "$b_starts" -eq 1 ]; then
	ok "duplicate dependency token does not start b twice"
else
	bad "duplicate dependency token does not start b twice (got $b_starts)"
fi
check_absent "duplicate dependency: no FATAL" 'FATAL'
stop_init

printf '\n== P12. deep dependency chain (50 services) ==\n'
start_case p-deep
i=0
while [ "$i" -lt 50 ]; do
	if [ "$i" -lt 49 ]; then
		printf 's%02d:once:echo %02d:requires=s%02d\n' "$i" "$i" $((i + 1))
	else
		printf 's%02d:once:echo %02d\n' "$i" "$i"
	fi
	i=$((i + 1))
done > "$ROOT/etc/init.conf"
run_init
if wait_for 'ninit: started s00 (pid'; then
	:
else
	bad "deep chain: root s00 did not start within timeout"
fi
deep_count=$(grep -cE 'ninit: started s[0-9][0-9] \(pid' "$LOG" || true)
if [ "$deep_count" -eq 50 ]; then
	ok "deep chain: all 50 services started"
else
	bad "deep chain: only $deep_count/50 services started"
fi
deep_order=$(sed -n 's/.*ninit: started \(s[0-9][0-9]\) (pid.*/\1/p' "$LOG" | tr '\n' ' ')
deep_first=${deep_order%% *}
deep_last=$(printf '%s' "$deep_order" | awk '{print $NF}')
if [ "$deep_first" = "s49" ] && [ "$deep_last" = "s00" ]; then
	ok "deep chain: order is dependency-first (s49 first, s00 last)"
else
	bad "deep chain: order is dependency-first (first=$deep_first last=$deep_last)"
fi
check_absent "deep chain: no FATAL (stack overflow)" 'FATAL'
stop_init

printf '\n== P13. wide fan-out (60 leaves) ==\n'
start_case p-wide
{
	printf 'wroot:once:echo ROOT:requires='
	j=1; sep=""
	while [ "$j" -le 60 ]; do
		printf '%sw%02d' "$sep" "$j"
		sep=","
		j=$((j + 1))
	done
	printf '\n'
	j=1
	while [ "$j" -le 60 ]; do
		printf 'w%02d:once:echo %02d\n' "$j" "$j"
		j=$((j + 1))
	done
} > "$ROOT/etc/init.conf"
run_init
if wait_for 'ninit: started wroot (pid'; then
	ok "wide fan-out: wroot started after all 60 leaves"
else
	bad "wide fan-out: wroot did not start within timeout"
fi
wide_count=$(grep -cE 'ninit: started w[0-9][0-9] \(pid' "$LOG" || true)
if [ "$wide_count" -eq 60 ]; then
	ok "wide fan-out: all 60 leaves started"
else
	bad "wide fan-out: only $wide_count/60 leaves started"
fi
wroot_line=$(grep -n "ninit: started wroot (pid" "$LOG" | head -n1 | cut -d: -f1 || true)
last_leaf_line=$(grep -nE "ninit: started w[0-9][0-9] \(pid" "$LOG" | tail -n1 | cut -d: -f1 || true)
if [ -n "$wroot_line" ] && [ -n "$last_leaf_line" ] && [ "$last_leaf_line" -lt "$wroot_line" ]; then
	ok "wide fan-out: every leaf started before wroot"
else
	bad "wide fan-out: every leaf started before wroot (leaf=$last_leaf_line root=$wroot_line)"
fi
check_absent "wide fan-out: no FATAL" 'FATAL'
stop_init

printf '\n== P14. missing executable ==\n'
start_case p-missing-exe
printf 'svc:once:/nonexistent/binary\ngood:once:echo GOOD > /var/good.marker\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'exit status=0x7f'; then
	ok "missing executable: service shell exits 127 (0x7f) and is reported"
else
	bad "missing executable: service shell exits 127 (0x7f) and is reported"
fi
if wait_file_content "$ROOT/var/good.marker" "GOOD"; then
	ok "missing executable: unrelated service still runs"
else
	bad "missing executable: unrelated service still runs"
fi
check_absent "missing executable: no FATAL" 'FATAL'
stop_init

printf '\n== P15. non-executable script ==\n'
start_case p-nonexec
printf '#!/bin/sh\necho NONEXEC\n' > "$ROOT/var/nonexec"
chmod 0644 "$ROOT/var/nonexec"
printf 'svc:once:/var/nonexec\ngood:once:echo GOOD > /var/good.marker\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'exit status=0x7e'; then
	ok "non-executable script: service shell exits 126 (0x7e) and is reported"
else
	bad "non-executable script: service shell exits 126 (0x7e) and is reported"
fi
if wait_file_content "$ROOT/var/good.marker" "GOOD"; then
	ok "non-executable script: unrelated service still runs"
else
	bad "non-executable script: unrelated service still runs"
fi
check_absent "non-executable script: no FATAL" 'FATAL'
stop_init

printf '\n== P16. script with missing interpreter ==\n'
start_case p-badinterp
printf '#!/no/such/interpreter\necho BADINTERP\n' > "$ROOT/var/badinterp"
chmod 0755 "$ROOT/var/badinterp"
printf 'svc:once:/var/badinterp\ngood:once:echo GOOD > /var/good.marker\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'exit status=0x7f'; then
	ok "missing interpreter: service shell exits 127 (0x7f) and is reported"
else
	bad "missing interpreter: service shell exits 127 (0x7f) and is reported"
fi
if wait_file_content "$ROOT/var/good.marker" "GOOD"; then
	ok "missing interpreter: unrelated service still runs"
else
	bad "missing interpreter: unrelated service still runs"
fi
check_absent "missing interpreter: no FATAL" 'FATAL'
stop_init

printf '\n== P17. relative path command ==\n'
start_case p-relpath
printf '#!/bin/sh\necho RELOK > /var/rel.marker\n' > "$ROOT/var/rel.sh"
chmod 0755 "$ROOT/var/rel.sh"
printf 'svc:once:var/rel.sh\n' > "$ROOT/etc/init.conf"
run_init
if wait_file_content "$ROOT/var/rel.marker" "RELOK"; then
	ok "relative path command resolves from / and runs"
else
	bad "relative path command resolves from / and runs"
fi
check_absent "relative path command: no FATAL" 'FATAL'
stop_init

printf '\n== P18. critical service exec failure with on_fail=rescue ==\n'
start_case p-crit-rescue
printf '#!/no/such/interpreter\necho BAD\n' > "$ROOT/var/badinterp"
chmod 0755 "$ROOT/var/badinterp"
printf 'crit:once:/var/badinterp:on_fail=rescue\n' > "$ROOT/etc/init.conf"
start_rescue_input
run_init
if wait_for 'Entering rescue mode (shell).'; then
	ok "critical service failure with on_fail=rescue enters rescue mode"
else
	bad "critical service failure with on_fail=rescue enters rescue mode"
fi
assert_supervised_rescue "p-crit-rescue"
end_rescue_input
stop_init

# =============================================================================
# B. FIFO control / ppoll
# =============================================================================
printf '\n== F1. FIFO O_RDWR without writers does not busy-loop ==\n'
start_case f-idle
add_applet sleep
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'main loop ready'; then
	:
else
	bad "fifo idle: ninit did not reach main loop ready"
fi
if resolve_init_pid; then
	sleep 0.3
	t1=$(awk '{print $14+$15}' "/proc/$INIT_PID/stat" 2>/dev/null || echo 0)
	sleep 1
	t2=$(awk '{print $14+$15}' "/proc/$INIT_PID/stat" 2>/dev/null || echo 0)
	delta=$((t2 - t1))
	if [ "$delta" -le 20 ]; then
		ok "no-writer FIFO: CPU ticks over 1s = $delta (<= 20, no busy-loop)"
	else
		bad "no-writer FIFO: CPU ticks over 1s = $delta (> 20, suspected busy-loop)"
	fi
	l1=$(wc -l < "$LOG")
	sleep 0.5
	l2=$(wc -l < "$LOG")
	if [ "$l1" = "$l2" ]; then
		ok "no-writer FIFO: log is not spammed while idle"
	else
		bad "no-writer FIFO: log grew from $l1 to $l2 lines while idle"
	fi
else
	bad "no-writer FIFO: could not resolve ninit pid"
fi
stop_init

printf '\n== F2. FIFO control fd above 1024 (many inherited fds) ==\n'
start_case f-highfd
add_applet sleep
printf 'bg:respawn:/bin/sleep 60\nstopper:once:/bin/sh -c "/bin/sleep 1; echo status > /run/initctl; echo poweroff > /run/initctl":requires=bg\n' > "$ROOT/etc/init.conf"
INIT_SHELL=bash
INIT_PRE_CMD="mount --bind '$ROOT/run' '$ROOT/run' && ulimit -n 4096; for _i in \$(seq 3 1100); do eval \"exec \$_i>/dev/null\"; done; "
run_init
if wait_for 'main loop ready'; then
	ok "high-fd: ninit starts with 1100 inherited fds"
else
	bad "high-fd: ninit starts with 1100 inherited fds"
fi
if resolve_init_pid; then
	ctl_fd=""
	for f in /proc/"$INIT_PID"/fd/*; do
		t=$(readlink "$f" 2>/dev/null || true)
		case "$t" in
			*/run/initctl) ctl_fd="${f##*/}"; break ;;
		esac
	done
	if [ -n "$ctl_fd" ] && [ "$ctl_fd" -gt 1024 ] 2>/dev/null; then
		ok "high-fd: control FIFO fd is $ctl_fd (> 1024)"
	else
		bad "high-fd: control FIFO fd is '${ctl_fd:-none}' (expected > 1024)"
	fi
	if wait_for "initctl cmd: 'poweroff'"; then
		ok "high-fd: ninit still processes control commands and powers off"
	else
		bad "high-fd: ninit still processes control commands and powers off"
	fi
else
	bad "high-fd: could not resolve ninit pid"
fi
INIT_SHELL=sh
INIT_PRE_CMD=""
stop_init

printf '\n== F3. pre-existing untrusted FIFO/regular/symlink at /run/initctl ==\n'
start_case f-untrusted-reg
add_applet sleep
INIT_PRE_CMD="mount -t tmpfs tmpfs '$ROOT/run' && echo regular-file > '$ROOT/run/initctl'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'is not a trusted FIFO, refusing to use it'; then
	ok "regular file at /run/initctl is refused as untrusted"
else
	bad "regular file at /run/initctl is refused as untrusted"
fi
check "regular file: initctl_fd invalid warning" 'Warning: initctl_fd invalid'
check "regular file: services still start" 'ninit: started bg'
stop_init

start_case f-untrusted-link
add_applet sleep
INIT_PRE_CMD="mount -t tmpfs tmpfs '$ROOT/run' && ln -s /tmp/evil-target '$ROOT/run/initctl'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'Warning: open /run/initctl failed'; then
	ok "symlink at /run/initctl is refused (O_NOFOLLOW)"
else
	bad "symlink at /run/initctl is refused (O_NOFOLLOW)"
fi
check "symlink: initctl_fd invalid warning" 'Warning: initctl_fd invalid'
check "symlink: services still start" 'ninit: started bg'
stop_init

start_case f-untrusted-owner
add_applet sleep
INIT_PRE_CMD="mount -t tmpfs tmpfs '$ROOT/run' && mkfifo '$ROOT/run/initctl' && chown 1000:1000 '$ROOT/run/initctl'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'is not a trusted FIFO, refusing to use it'; then
	ok "pre-existing FIFO owned by another user is refused"
else
	bad "pre-existing FIFO owned by another user is refused"
fi
check "wrong owner: services still start" 'ninit: started bg'
stop_init

printf '\n== F4. split / multi / no-newline commands ==\n'
start_case f-split
add_applet sleep
INIT_PRE_CMD="mount --bind '$ROOT/run' '$ROOT/run'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
wait_for 'main loop ready' || bad "fifo split: main loop not ready"
printf 'stat' > "$ROOT/run/initctl"
sleep 0.4
if grep -qF "initctl cmd: 'status'" "$LOG"; then
	bad "partial command without newline was executed before completion"
else
	ok "partial command without newline is buffered, not executed early"
fi
printf 'us\n' > "$ROOT/run/initctl"
if wait_for "initctl cmd: 'status'"; then
	ok "split command is executed once the newline arrives"
else
	bad "split command is executed once the newline arrives"
fi
printf 'status\nstatus\n' > "$ROOT/run/initctl"
if wait_log_count "initctl cmd: 'status'" 3; then
	ok "two commands in one write are both executed"
else
	bad "two commands in one write are both executed (count=$(grep -cF "initctl cmd: 'status'" "$LOG" || true))"
fi
printf 'pow' > "$ROOT/run/initctl"
sleep 0.4
if grep -qF "initctl cmd: 'pow'" "$LOG"; then
	bad "partial poweroff command was executed early"
else
	ok "partial poweroff command without newline is not executed early"
fi
printf 'eroff\n' > "$ROOT/run/initctl"
if wait_for "initctl cmd: 'poweroff'" && wait_for 'graceful shutdown'; then
	ok "split poweroff command completes and shuts down gracefully"
else
	bad "split poweroff command completes and shuts down gracefully"
fi
stop_init

printf '\n== F5. many concurrent FIFO writers ==\n'
start_case f-writers
add_applet sleep
INIT_PRE_CMD="mount --bind '$ROOT/run' '$ROOT/run'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
wait_for 'main loop ready' || bad "many writers: main loop not ready"
w=0
writer_pids=""
while [ "$w" -lt 10 ]; do
	( printf 'status\n' > "$ROOT/run/initctl" ) &
	writer_pids="$writer_pids $!"
	w=$((w + 1))
done
for wp in $writer_pids; do
	wait "$wp" 2>/dev/null || true
done
if wait_log_count "initctl cmd: 'status'" 10; then
	ok "10 concurrent FIFO writers: all 10 status commands executed"
else
	bad "10 concurrent FIFO writers: all 10 status commands executed (count=$(grep -cF "initctl cmd: 'status'" "$LOG" || true))"
fi
printf 'poweroff\n' > "$ROOT/run/initctl"
wait_for 'graceful shutdown' || bad "many writers: poweroff after writers failed"
stop_init

printf '\n== F6. very long command line ==\n'
start_case f-longcmd
add_applet sleep
INIT_PRE_CMD="mount --bind '$ROOT/run' '$ROOT/run'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
wait_for 'main loop ready' || bad "long command: main loop not ready"
printf '%0*d\n' 1024 0 > "$ROOT/run/initctl"
if wait_for 'initctl: line exceeds 1023 bytes, discarded'; then
	ok "very long FIFO command line is discarded with a clear log"
else
	bad "very long FIFO command line is discarded with a clear log"
fi
printf 'status\n' > "$ROOT/run/initctl"
if wait_for "initctl cmd: 'status'"; then
	ok "ninit stays responsive after a discarded long command"
else
	bad "ninit stays responsive after a discarded long command"
fi
printf 'poweroff\n' > "$ROOT/run/initctl"
wait_for 'graceful shutdown' || bad "long command: poweroff after discard failed"
stop_init

# =============================================================================
# C. fd leak across restart cycles
# =============================================================================
printf '\n== S1. fd count does not grow across service restart cycles ==\n'
start_case f-fdleak
add_applet sleep
INIT_PRE_CMD="mount --bind '$ROOT/run' '$ROOT/run'; "
printf 'worker:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'main loop ready' && resolve_init_pid; then
	sleep 0.3
	base_fds=$(ls /proc/"$INIT_PID"/fd | wc -l | tr -d ' ')
	i=1
	fd_cycle_ok=1
	while [ "$i" -le 8 ]; do
		printf 'restart worker\n' > "$ROOT/run/initctl"
		if ! wait_log_count "initctl: restarting service 'worker'" "$i"; then
			fd_cycle_ok=0
			break
		fi
		if ! wait_log_count "ninit: started worker (pid" $((i + 1)); then
			fd_cycle_ok=0
			break
		fi
		i=$((i + 1))
	done
	after_fds=$(ls /proc/"$INIT_PID"/fd | wc -l | tr -d ' ')
	if [ "$fd_cycle_ok" -eq 1 ] && [ "$after_fds" -le $((base_fds + 2)) ]; then
		ok "fd count stable across 8 restart cycles (base=$base_fds after=$after_fds)"
	else
		bad "fd count stable across 8 restart cycles (base=$base_fds after=$after_fds ok=$fd_cycle_ok)"
	fi
else
	bad "fd leak: could not start ninit"
fi
printf 'poweroff\n' > "$ROOT/run/initctl"
wait_for 'graceful shutdown' || true
stop_init

# =============================================================================
# D. Replacing the running ninit binary / config while PID 1 is running
# =============================================================================
printf '\n== S2. replacing /ninit binary while PID 1 is running keeps control responsive ==\n'
start_case f-binary
add_applet sleep
INIT_PRE_CMD="mount --bind '$ROOT/run' '$ROOT/run'; "
printf 'bg:respawn:/bin/sleep 60\n' > "$ROOT/etc/init.conf"
run_init
if wait_for 'main loop ready' && resolve_init_pid; then
	old_inode=$(stat -c '%i' "$ROOT/ninit")
	cp "$ROOT/ninit" "$ROOT/ninit.new"
	mv -fT "$ROOT/ninit.new" "$ROOT/ninit"
	new_inode=$(stat -c '%i' "$ROOT/ninit")
	if kill -0 "$INIT_PID" 2>/dev/null && [ "$old_inode" != "$new_inode" ]; then
		ok "old PID 1 keeps running from the old inode after /ninit was replaced"
	else
		bad "old PID 1 keeps running from the old inode after /ninit was replaced (old=$old_inode new=$new_inode)"
	fi
	printf 'status\n' > "$ROOT/run/initctl"
	if wait_for "initctl cmd: 'status'"; then
		ok "control FIFO stays responsive after binary replacement"
	else
		bad "control FIFO stays responsive after binary replacement"
	fi
	# A broken config written after boot must not affect the running PID 1;
	# it is only read on the next boot/reboot.
	printf 'this is not a valid config\n' > "$ROOT/etc/init.conf"
	if kill -0 "$INIT_PID" 2>/dev/null; then
		ok "running ninit ignores config changes on disk until reboot"
	else
		bad "running ninit ignores config changes on disk until reboot"
	fi
	printf 'poweroff\n' > "$ROOT/run/initctl"
	if wait_for 'graceful shutdown'; then
		ok "shutdown still works after binary/config replacement"
	else
		bad "shutdown still works after binary/config replacement"
	fi
else
	bad "binary replacement: could not start ninit"
fi
stop_init

printf '\nHardening suite failures: %d\n' "$fail_count"
[ "$fail_count" -eq 0 ]
