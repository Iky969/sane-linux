#!/bin/sh
# Configuration + initctl IPC test: locks in three reliability fixes.
#
#   1a. topological `:requires=` order is correct for a diamond shape (a needs b,c ;
#       b needs c -> order c, b, a).
#   1b. a dense configuration of exactly 64 services (root needs all of s2..s64,
#       s63 needs two siblings) completes without a stack overflow.
#       Old regression: services still "pending" on the stack were pushed again and
#       again, so stack_top passed MAX_SERVICES -> stack-buffer-overflow in
#       sort_services() (proven with AddressSanitizer on the old version).
#   2.  a missing dependency (web:requires=db) -> "FATAL: Dependency ... not
#       found" + SUPERVISED rescue shell, NOT a half-finished boot. PID 1 stays
#       alive and the shell is its child (T15).
#   3a. two commands in one write to /run/initctl (poweroff + reboot):
#       only the first line is executed.
#   3b. an unknown command on the first line (status + poweroff): the command on
#       the second line is NOT lost without a trace (old parsing regression).
#   4a. an unreadable config -> a real SUPERVISED rescue shell (old regression:
#       only logged, then init "successfully" booted with zero services).
#       Same for a config that parses but registers zero services (T16).
#   4b. a dependency cycle -> rescue shell, and that shell inherits an EMPTY
#       signal mask so SIGINT (Ctrl+C) works (old regression: PID 1's ppoll mask
#       leaked into the emergency shell).
#   4c. the rescue shell exits (exit/Ctrl-D/EOF) -> PID 1 SURVIVES, records the
#       exit and respawns the shell. Any execl-based rescue dies here and the
#       kernel panics with "Attempted to kill init!" (T15).
#
# Pemakaian:
#   sudo sh ./scripts/test-config.sh      # or: make test
#
# Variabel lingkungan:
#   BIN=./ninit              binary under test
#   BUSYBOX=/bin/busybox     static busybox (apt-get install busybox-static)
#   READY_TIMEOUT=10         max seconds to wait for ninit to be ready/reactive
#
# Note: same as scripts/smoke-test.sh, this script deliberately does NOT use
# `unshare --mount-proc=<dir>` (some kernels reject mount propagation changes
# with EINVAL). Scenarios that need a LIVE rescue shell to inspect (2, 4a, 4b)
# provide a fifo stdin held open by `sleep`, because with /dev/null the shell
# hits EOF at once. That immediate-exit path is itself covered: scenario 4c runs
# with /dev/null and asserts PID 1 survives the exit and respawns the shell -
# supervision means an exiting shell can no longer hang or kill CI.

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
			sh -c "umask ${TEST_UMASK:-0022}; mount -t proc proc '$ROOT/proc' && ${INIT_PRE_CMD:-} export NINIT_CGROUP_BASE='$SUITE_CG_BASE' && echo \$\$ > '$cg_target/cgroup.procs' && exec chroot '$ROOT' ${INIT_CMD_PREFIX:-} /ninit ${INIT_ARGS:-}" \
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
printf '== busybox    : %s\n' "$BUSYBOX"

# -------------------------------------------------------------- scenario 1a
printf '\n== 1a. dependency order: diamond shape ==\n'
start_root topo
LOG1="$LOG"
cat > "$ROOT/etc/init.conf" <<'EOCFG'
# diamond shape -> two services need the same service (not a cycle)
a:once:echo svc-a:requires=b,c
b:once:echo svc-b:requires=c
c:once:echo svc-c
EOCFG

run_init
if ! wait_for 'ninit: started a (pid'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not finish running the diamond services within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "cgroup base path overridden ($SUITE_CG_BASE)" "cgroup: base path overridden: $SUITE_CG_BASE"
check "event loop running ('main loop ready')" 'main loop ready'
check "dependency-ordered service ran ('started a')" 'ninit: started a (pid'
check "service without dependencies runs first ('started c')" 'ninit: started c (pid'
check_absent "diamond not misjudged as a cycle" 'CYCLE DETECTED'

# Spawn order must follow the topological order: c -> b -> a.
order=$(sed -n 's/.*ninit: started \([abc]\) (pid.*/\1/p' "$LOG" | tr -d '\n')
if [ "$order" = "cba" ]; then
	ok "topological order correct: c -> b -> a (got: $order)"
else
	bad "topological order wrong (expected cba, got: '$order')"
fi

# A once service must really finish (exit status) before its dependency runs
seq_c_exit=$(grep -nE 'ninit: c \(pid [0-9]+\) exit status=0x0' "$LOG" | head -n 1 | cut -d: -f1 || true)
seq_b_start=$(grep -nE 'ninit: started b \(pid' "$LOG" | head -n 1 | cut -d: -f1 || true)
seq_b_exit=$(grep -nE 'ninit: b \(pid [0-9]+\) exit status=0x0' "$LOG" | head -n 1 | cut -d: -f1 || true)
seq_a_start=$(grep -nE 'ninit: started a \(pid' "$LOG" | head -n 1 | cut -d: -f1 || true)

if [ -n "$seq_c_exit" ] && [ -n "$seq_b_start" ] && [ "$seq_c_exit" -lt "$seq_b_start" ] && \
   [ -n "$seq_b_exit" ] && [ -n "$seq_a_start" ] && [ "$seq_b_exit" -lt "$seq_a_start" ]; then
	ok "once service finishes before its dependency runs (c exit -> b start -> b exit -> a start)"
else
	bad "once service did not wait for completion before the dependency ran (c_exit=$seq_c_exit b_start=$seq_b_start b_exit=$seq_b_exit a_start=$seq_a_start)"
fi

# -------------------------------------------------------------- scenario 1b
printf '\n== 1b. dense configuration of 64 services (stack overflow regression) ==\n'
start_root dense
LOG2="$LOG"
{
	printf '# root needs all of s2..s64 (63 dependencies) and s63 needs two siblings\n'
	printf 'root:once:::requires='
	i=2; sep=""
	while [ "$i" -le 64 ]; do
		printf '%s%s' "$sep" "s$i"
		sep=","
		i=$((i + 1))
	done
	printf '\n'
	printf 's63:once:::requires=s62,s61\n'
	i=2
	while [ "$i" -le 64 ]; do
		if [ "$i" -ne 63 ]; then printf 's%d:once::\n' "$i"; fi
		i=$((i + 1))
	done
} > "$ROOT/etc/init.conf"

run_init
if ! wait_for 'ninit: started root (pid'; then
	sed 's/^/  | /' "$LOG" | grep -vE 'started s[0-9]+ \(pid'
	fail "ninit did not finish spawning the dense configuration within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

dense_started=$(grep -cE 'ninit: started (s[0-9]+|root) \(pid' "$LOG" || true)
if [ "$dense_started" -eq 64 ]; then
	ok "dense configuration: 64/64 services ran without a stack overflow"
else
	bad "dense configuration: only $dense_started/64 services ran"
fi
check "cgroup base path overridden ($SUITE_CG_BASE)" "cgroup: base path overridden: $SUITE_CG_BASE"
check "event loop running ('main loop ready')" 'main loop ready'
check_absent "no FATAL (stack overflow/cycle) on a valid configuration" 'FATAL'

# --------------------------------------------------------------- scenario 2
printf '\n== 2. missing dependency -> supervised rescue shell ==\n'
start_root missing
LOG3="$LOG"
printf 'web:once:echo web:requires=db\n' > "$ROOT/etc/init.conf"

# A held-open stdin keeps the emergency shell alive long enough to inspect it.
# (With /dev/null the shell hits EOF instantly and is respawned - that path is
# scenario 4c.)
mkfifo "$ROOT/rescue.stdin"
sleep 15 > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"

run_init
if ! wait_for 'rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "ninit did not report rescue mode for the missing dependency"
fi

check "missing dependency reported as FATAL" "FATAL: Dependency 'db' for 'web' not found"
check "init enters rescue mode (shell)" 'Entering rescue mode (shell)'
check_absent "boot not continued (no 'main loop ready')" 'main loop ready'
check_absent "problematic service not run" 'ninit: started web'

# T15: PID 1 supervises the shell instead of being replaced by it.
assert_supervised_rescue "2"

INIT_STDIN=/dev/null
kill "$HOLDER" 2>/dev/null || true
HOLDER=""
stop_init

# --------------------------------------------------------------- scenario 2b
# Boot-failure rescue contract (sane.md): the live reliability:once line uses
# `:on_fail=rescue`, so a failed `recover` cancels its boot chain (network,
# firstboot, getty never run) AND transitions PID 1 into the real supervised
# rescue shell so the administrator has accessible recovery without login.
printf '\n== 2b. failed reliability recover -> chain cancelled + supervised rescue ==\n'
start_root reliability-fail
LOG2B="$LOG"
mkdir -p "$ROOT/usr/bin"
cat > "$ROOT/usr/bin/sane-reliability" <<'EOSVC'
#!/bin/sh
printf 'stub recover: forced failure\n' >&2
exit 1
EOSVC
chmod 0755 "$ROOT/usr/bin/sane-reliability"
REL_LINE=$(grep -h '^reliability:once:' "$REPO_ROOT/scripts/build-rootfs.sh" | head -n 1)
[ -n "$REL_LINE" ] || fail "2b: cannot read the reliability:once line from build-rootfs.sh"
{
	printf '%s\n' "$REL_LINE"
	printf 'network:once:echo NETWORK_STARTED:requires=reliability\n'
	printf 'getty:once:echo GETTY_STARTED:requires=network\n'
} > "$ROOT/etc/init.conf"

mkfifo "$ROOT/rescue.stdin"
sleep 15 > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"
run_init
if ! wait_for 'Entering rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "2b: failed reliability recover did not enter supervised rescue mode"
fi
check "2b: wrapper logs the boot-enters-rescue message" \
	'reliability: recover failed; boot enters rescue'
check "2b: root once service is FAILED" 'reliability: state RUNNING -> FAILED'
check "2b: root exited nonzero" 'exit status=0x100'
check_absent "2b: dependent network never started" 'NETWORK_STARTED'
check_absent "2b: transitive getty never started" 'GETTY_STARTED'
check "2b: on_fail=rescue fatal reason logged" "FATAL: service 'reliability' failed (on_fail=rescue)"
check "2b: init enters rescue mode (shell)" 'Entering rescue mode (shell)'
assert_supervised_rescue "2b"
INIT_STDIN=/dev/null
kill "$HOLDER" 2>/dev/null || true
HOLDER=""
stop_init

# --------------------------------------------------------------- scenario 2c
# Opt-in scoping & timeout trigger for :on_fail=rescue:
#   - Normal failing once services without :on_fail=rescue cancel their own
#     dependents while staying in main loop (never hijacking boot into rescue).
#   - A once timeout with :on_fail=rescue DOES enter supervised rescue and stops
#     unrelated active services cleanly first.
printf '\n== 2c. once failure without on_fail=rescue vs timeout with on_fail=rescue ==\n'
start_root optin-norescue
LOG2C_NO="$LOG"
printf 'plainfail:once:exit 2\ndep:once:echo SHOULD_NOT_RUN:requires=plainfail\n' > "$ROOT/etc/init.conf"
run_init
if ! wait_for 'cancelled: dependency'; then
	sed 's/^/  | /' "$LOG"
	bad "2c-norescue: plain failure did not cancel dependent"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init
check "2c-norescue: dependent cancelled" "service 'dep' cancelled: dependency 'plainfail' failed"
check_absent "2c-norescue: without on_fail=rescue stays out of rescue mode" 'Entering rescue mode'

start_root timeout-rescue
LOG2C_TO="$LOG"
ln -s /bin/sh "$ROOT/bin/sleep"
{
	printf 'bg:respawn:/bin/sleep 30\n'
	printf 'reltimeout:once:/bin/sleep 20:on_fail=rescue:timeout=1\n'
	printf 'getty:once:echo GETTY_TO_STARTED:requires=reltimeout\n'
} > "$ROOT/etc/init.conf"
mkfifo "$ROOT/rescue.stdin"
sleep 15 > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"
run_init
if ! wait_for 'Entering rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "2c-timeout: timed-out on_fail=rescue service did not enter rescue mode"
fi
check "2c-timeout: service timed out and marked FAILED" 'reltimeout: once service exceeded 1 seconds timeout, marked failed'
check "2c-timeout: unrelated active service stopped cleanly before rescue" 'bg: state RUNNING -> STOPPING'
check_absent "2c-timeout: dependent getty cancelled" 'GETTY_TO_STARTED'
check "2c-timeout: on_fail=rescue fatal reason logged" "FATAL: service 'reltimeout' failed (on_fail=rescue)"
assert_supervised_rescue "2c-timeout"
INIT_STDIN=/dev/null
kill "$HOLDER" 2>/dev/null || true
HOLDER=""
stop_init

# --------------------------------------------------------------- scenario 2d
# Fork-retry exhaustion (MAX_SPAWN_RETRY) on a service with :on_fail=rescue:
#   - pids.max=2 with 1 external slot holder leaves 1 slot for PID 1 ninit, so
#     fork() deterministically hits EAGAIN across MAX_SPAWN_RETRY (3) retries.
#   - Service transitions STARTING -> FAILED, cancels dependents, and triggers
#     check_rescue_on_fail() into supervised rescue. Releasing the slot holder
#     then lets the supervised rescue shell spawn under PID 1.
printf '\n== 2d. fork-retry exhaustion (MAX_SPAWN_RETRY) with :on_fail=rescue ==\n'
LOG2D=""
STARVE_CG="/sys/fs/cgroup/ninit-cfg-starve-$$-$(date +%s%N 2>/dev/null || date +%s)"
pids_starve_ok=0
if [ -r /sys/fs/cgroup/cgroup.controllers ] \
   && $SUDO grep -qw pids /sys/fs/cgroup/cgroup.controllers 2>/dev/null \
   && $SUDO mkdir "$STARVE_CG" 2>/dev/null; then
	STARVE_CG_DEV_INO=$($SUDO stat -c '%d:%i' "$STARVE_CG" 2>/dev/null || true)
	if [ -e "$STARVE_CG/pids.max" ] && printf '1\n' | $SUDO tee "$STARVE_CG/pids.max" >/dev/null 2>&1; then
		pids_starve_ok=1
	fi
fi

if [ "$pids_starve_ok" -ne 1 ]; then
	printf '  [SKIP]   2d skipped: cgroup v2 + pids controller unavailable\n'
	clean_suite_cgroup "${STARVE_CG:-}" "${STARVE_CG_DEV_INO:-}" || true
	STARVE_CG=""
	STARVE_CG_DEV_INO=""
else
	start_root fork-rescue
	LOG2D="$LOG"
	cp "$BUSYBOX" "$ROOT/bin/echo"
	chmod 0777 "$ROOT/var"
	cat > "$ROOT/etc/init.conf" <<'EOCFG'
forkfail:once:exit 0:on_fail=rescue
dep:once:/bin/echo DEP_RAN > /var/dep.txt:requires=forkfail
EOCFG
	mkfifo "$ROOT/rescue.stdin"
	sleep 15 > "$ROOT/rescue.stdin" &
	HOLDER=$!
	INIT_STDIN="$ROOT/rescue.stdin"

	INIT_CG_TARGET="$STARVE_CG"
	run_init
	if ! wait_for 'Entering rescue mode'; then
		sed 's/^/  | /' "$LOG"
		bad "2d: fork-retry exhaustion with :on_fail=rescue did not enter rescue mode"
	fi
	# Release pids.max cap so rescue_loop() can spawn the supervised /bin/sh child.
	printf '8\n' | $SUDO tee "$STARVE_CG/pids.max" >/dev/null 2>&1 || true
	wait_for 'rescue shell started' || true

	check "2d: fork EAGAIN exhausted MAX_SPAWN_RETRY (3 retries)" 'fork EAGAIN after 3 retries for forkfail'
	check "2d: fork-failed service reached terminal FAILED state" 'forkfail: state STARTING -> FAILED'
	check "2d: dependent cancelled" "service 'dep' cancelled: dependency 'forkfail' failed"
	check_absent "2d: dependent never started" 'started dep'
	if [ -f "$ROOT/var/dep.txt" ]; then
		bad "2d: dependent ran despite forkfail failure"
	else
		ok "2d: dependent output file not created"
	fi
	check "2d: on_fail=rescue fatal reason logged" "FATAL: service 'forkfail' failed (on_fail=rescue)"
	check "2d: init enters rescue mode (shell)" 'Entering rescue mode (shell)'
	assert_supervised_rescue "2d"

	INIT_STDIN=/dev/null
	kill "$HOLDER" 2>/dev/null || true
	HOLDER=""
	stop_init
	INIT_CG_TARGET=""
	clean_suite_cgroup "${STARVE_CG:-}" "${STARVE_CG_DEV_INO:-}" || true
	STARVE_CG=""
	STARVE_CG_DEV_INO=""
fi

# --------------------------------------------------------------- scenario 2e
# Respawn crash-loop reaching SVC_STATE_FAILED with :on_fail=rescue:
#   - Compiles a fast-crash test binary (-DCRASH_LIMIT=2 -DBACKOFF_MAX=1
#     -DNINIT_TESTING) so crash-loop detection completes in ~3 seconds.
#   - Verifies crash-loop triggers SVC_STATE_FAILED, cancels dependents,
#     stops unrelated active services cleanly, and enters supervised rescue.
printf '\n== 2e. respawn crash-loop SVC_STATE_FAILED with :on_fail=rescue ==\n'
LOG2E=""
if ! command -v gcc >/dev/null 2>&1; then
	printf '  [SKIP]   2e skipped: gcc unavailable for fast CRASH_LIMIT build\n'
else
	BIN_FAST=$(mktemp /tmp/ninit-cfg-fast.XXXXXX)
	HELPERS="$HELPERS $BIN_FAST"
	gcc -static -O2 -Wall -Werror -DCRASH_LIMIT=2 -DBACKOFF_MAX=1 -DNINIT_TESTING \
		"$REPO_ROOT/ninit.c" -o "$BIN_FAST"

	start_root respawn-rescue
	LOG2E="$LOG"
	cp "$BIN_FAST" "$ROOT/ninit"
	cp "$BUSYBOX" "$ROOT/bin/sleep"
	cp "$BUSYBOX" "$ROOT/bin/echo"
	chmod 0777 "$ROOT/var"
	cat > "$ROOT/etc/init.conf" <<'EOCFG'
bg:respawn:/bin/sleep 30
gate:once:/bin/sleep 4
crasher:respawn:exit 1:on_fail=rescue
dep:once:/bin/echo DEP_RAN > /var/dep.txt:requires=gate,crasher
EOCFG
	mkfifo "$ROOT/rescue.stdin"
	sleep 15 > "$ROOT/rescue.stdin" &
	HOLDER=$!
	INIT_STDIN="$ROOT/rescue.stdin"

	run_init
	if ! wait_for 'Entering rescue mode'; then
		sed 's/^/  | /' "$LOG"
		bad "2e: respawn crash-loop with :on_fail=rescue did not enter rescue mode"
	fi
	check "2e: crash-loop detected on respawn service" 'crasher: crash-loop detected'
	check "2e: respawn service transitioned to FAILED" 'crasher: state STOPPED -> FAILED'
	check "2e: dependent cancelled" "service 'dep' cancelled: dependency 'crasher' failed"
	check_absent "2e: dependent never started" 'started dep'
	if [ -f "$ROOT/var/dep.txt" ]; then
		bad "2e: dependent ran despite crasher failure"
	else
		ok "2e: dependent output file not created"
	fi
	check "2e: unrelated active service stopped cleanly before rescue" 'bg: state RUNNING -> STOPPING'
	check "2e: on_fail=rescue fatal reason logged" "FATAL: service 'crasher' failed (on_fail=rescue)"
	check "2e: init enters rescue mode (shell)" 'Entering rescue mode (shell)'
	assert_supervised_rescue "2e"

	INIT_STDIN=/dev/null
	kill "$HOLDER" 2>/dev/null || true
	HOLDER=""
	stop_init
fi

# ninit emits the generic FATAL: Dependency / Entering rescue-mode pair only
# for CONFIG-level dependency errors (checked before any service is spawned),
# not for a once service that exits nonzero. Model the post-recovery service
# that the boot chain cannot reach as an absent dependency so the supervised
# rescue contract of the boot chain is asserted alongside 2b above.
printf '\n== 2b-rescue. unreachable chain dependency -> supervised rescue ==\n'
start_root reliability-rescue
LOG2BR="$LOG"
cat > "$ROOT/etc/init.conf" <<'EOCFG'
reliability:once:/bin/sh -c 'echo stub-recover-failed >&2; exit 1':timeout=0
network:once:echo NETWORK_STARTED:requires=reliability
getty:once:echo GETTY_STARTED:requires=account-recovery
EOCFG
mkfifo "$ROOT/rescue.stdin"
sleep 15 > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"
run_init
if ! wait_for 'rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "2b-rescue: ninit did not report rescue mode"
fi
check "2b-rescue: generic FATAL Dependency reported" \
	"FATAL: Dependency 'account-recovery' for 'getty' not found"
check "2b-rescue: init enters rescue mode (shell)" 'Entering rescue mode (shell)'
check_absent "2b-rescue: boot not continued (no 'main loop ready')" 'main loop ready'
assert_supervised_rescue "2b-rescue"
INIT_STDIN=/dev/null
kill "$HOLDER" 2>/dev/null || true
HOLDER=""
stop_init

# --------------------------------------------------------------- scenario 3
# $1 = test tag, $2 = printf payload the service sends to /run/initctl
#      (e.g. 'poweroff\nreboot\n')
run_cmdtest() {
	start_root "$1"
	cat > "$ROOT/send-cmd.sh" <<EOSVC
#!/bin/sh
sleep 1
printf '$2' > /run/initctl
EOSVC
	chmod 0755 "$ROOT/send-cmd.sh"
	printf 'sender:once:/send-cmd.sh\n' > "$ROOT/etc/init.conf"

	run_init
	init_pid=$(find_init_pid || true)
	INIT_PID="${init_pid:-}"
	if ! wait_for 'graceful shutdown'; then
		sed 's/^/  | /' "$LOG"
		bad "$1: ninit did not react to the command in /run/initctl"
	fi
	stop_init
}

printf '\n== 3a. two commands in one write: poweroff + reboot ==\n'
run_cmdtest ipc 'poweroff\nreboot\n'
LOG4="$LOG"
check "first line executed" "initctl cmd: 'poweroff'"
check_absent "second line not executed (poweroff turns the system off)" "initctl cmd: 'reboot'"
check "shutdown from /run/initctl ran cleanly" 'graceful shutdown'

printf '\n== 3b. unknown command on the first line: status + poweroff ==\n'
run_cmdtest ipc2 'status\npoweroff\n'
LOG5="$LOG"
check "unknown line still logged" "initctl cmd: 'status'"
check "command on the second line NOT lost" "initctl cmd: 'poweroff'"
check "command on the second line really executed" 'graceful shutdown'

# --------------------------------------------------------------- scenario 4a
# parse_config() fails (file missing) MUST enter the rescue shell, not continue
# booting with zero services and then claim "main loop ready".
printf '\n== 4a. unreadable config -> supervised rescue shell ==\n'
start_root badconf
LOG6="$LOG"
# deliberately do not create /etc/init.conf
INIT_ARGS=/etc/init.conf.missing
mkfifo "$ROOT/rescue.stdin"
sleep 15 > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"
run_init
INIT_ARGS=""
if ! wait_for 'rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "an unreadable config did not trigger rescue mode"
fi

check "config failure reported" 'Config failed to read/parse!'
check "init enters rescue mode (shell)" 'Entering rescue mode (shell)'
check_absent "boot not continued (no 'main loop ready')" 'main loop ready'

# T15: PID 1 supervises the shell instead of being replaced by it.
assert_supervised_rescue "4a"

INIT_STDIN=/dev/null
kill "$HOLDER" 2>/dev/null || true
HOLDER=""
stop_init

# --------------------------------------------------------------- scenario 4b
# A dependency cycle => rescue shell. This shell must inherit an EMPTY signal
# mask; otherwise Ctrl+C would never reach the emergency shell. Its stdin is a
# fifo held open by `sleep` so the shell does not immediately hit EOF and we
# have time to read its /proc/<pid>/status.
printf '\n== 4b. dependency cycle -> rescue shell + empty signal mask ==\n'
start_root cycle
LOG7="$LOG"
printf 'a:once:echo svc-a:requires=b\nb:once:echo svc-b:requires=a\n' > "$ROOT/etc/init.conf"
mkfifo "$ROOT/rescue.stdin"
sleep 15 > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"
INIT_ARGS=""
run_init

if ! wait_for 'rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "a dependency cycle did not trigger rescue mode"
fi
check "cycle reported as FATAL" 'FATAL: CYCLE DETECTED'
check "init enters rescue mode (shell)" 'Entering rescue mode (shell)'
check_absent "boot not continued (no 'main loop ready')" 'main loop ready'

# find_rescue_pid() is defined once in the shared helpers above (T15): it now
# locates the FORKED shell child, never PID 1 itself.
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"

rescue_pid=""
i=0
while [ "$i" -lt 50 ]; do
	rescue_pid=$(find_rescue_pid || true)
	[ -n "$rescue_pid" ] && break
	sleep 0.1
	i=$((i + 1))
done

if [ -z "$rescue_pid" ]; then
	bad "rescue shell not found (cannot check the signal mask)"
else
	sigblk=$(awk '/^SigBlk/ { print $2; exit }' "/proc/$rescue_pid/status" 2>/dev/null || true)
	mask_nonzero=$(printf '%s' "${sigblk:-0}" | sed 's/^0*//')
	if [ -z "$mask_nonzero" ]; then
		ok "rescue shell signal mask empty (SigBlk=0, Ctrl+C works)"
	else
		bad "rescue shell inherited a signal mask (SigBlk=$sigblk) -> Ctrl+C does not arrive"
	fi
	# T15: the shell is PID 1's child, and PID 1 is still alive behind it.
	assert_supervised_rescue "4b"
	$SUDO kill -KILL "$rescue_pid" 2>/dev/null || true
fi

kill "$HOLDER" 2>/dev/null || true
HOLDER=""
INIT_STDIN=/dev/null
stop_init

# -------------------------------------------------------------- scenario 4c
# T15/R2: the emergency shell EXITS (operator `exit`/Ctrl-D, or EOF because
# stdin is /dev/null). PID 1 must survive, record the exit and respawn the
# shell. The old execl() implementation died here - and an exited PID 1 panics
# the kernel ("Attempted to kill init!"), which is the regression this locks in.
printf '\n== 4c. rescue shell exit -> respawn, PID 1 stays alive ==\n'
start_root rescueexit
INIT_STDIN=/dev/null
INIT_ARGS=""
printf 'web:once:echo web:requires=nope\n' > "$ROOT/etc/init.conf"
run_init

if ! wait_for 'rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "4c: ninit did not enter rescue mode"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
check "4c: init enters rescue mode (shell)" 'Entering rescue mode (shell)'
check_absent "4c: boot not continued (no 'main loop ready')" 'main loop ready'

if wait_for 'rescue shell exit status=0x0'; then
	ok "4c: shell exit recorded by PID 1 (rescue shell exit status=0x0)"
else
	bad "4c: PID 1 never recorded the rescue shell exit"
fi

if wait_for 'rescue shell exited; respawning'; then
	ok "4c: shell respawned under supervision (bounded budget)"
else
	bad "4c: no respawn after the shell exited"
fi

if [ -n "${INIT_PID:-}" ] && kill -0 "$INIT_PID" 2>/dev/null; then
	ok "4c: PID 1 (ninit) STILL ALIVE after the shell exited (no panic path)"
else
	bad "4c: PID 1 is gone after the shell exited (kernel panic risk)"
fi
check_absent "4c: no kernel panic message in the ninit log" 'Attempted to kill init'
stop_init

# -------------------------------------------------------------- scenario 4d
# Stable rescue shell (ran >= RESCUE_STABLE_MS) resets the respawn budget.
printf '\n== 4d. stable rescue shell -> budget reset ==\n'
start_root rescuestable
mkfifo "$ROOT/rescue.stdin"
# Hold stdin open for 3 seconds then exit cleanly (RESCUE_STABLE_MS is 2s in NINIT_TESTING)
( sleep 3; echo "exit" ) > "$ROOT/rescue.stdin" &
HOLDER=$!
INIT_STDIN="$ROOT/rescue.stdin"
printf 'web:once:echo web:requires=nope\n' > "$ROOT/etc/init.conf"
run_init

if ! wait_for 'rescue mode'; then
	sed 's/^/  | /' "$LOG"
	bad "4d: ninit did not enter rescue mode"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"

if wait_for 'respawn budget reset'; then
	ok "4d: rescue shell stable run reset the respawn budget"
else
	bad "4d: respawn budget was not reset after stable execution"
fi

kill "$HOLDER" 2>/dev/null || true
HOLDER=""
INIT_STDIN=/dev/null
stop_init

# -------------------------------------------------------------- scenario 5
printf '\n== 5. over-long string rejection (name, command, dependency) ==\n'
start_root trunc
LOG8="$LOG"

long_name=$(printf 'longname_%.0s' $(seq 1 15))
long_cmd=$(printf 'echo hello_%.0s' $(seq 1 48))
long_deps="dep,"$(printf 'd%02d,' $(seq 1 63))
cat > "$ROOT/etc/init.conf" <<EOCFG
dep:once:true
${long_name}:once:${long_cmd}:requires=${long_deps}
EOCFG

run_init
if ! wait_for 'entry rejected'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not log the over-long string rejection within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "over-long name rejected" 'Parse err: service name too long'
check "over-long command rejected" 'Parse err: service command'
check "over-long dependency rejected" 'Parse err: service dependency'
check "healthy service still runs ('started dep')" 'ninit: started dep (pid'
check_absent "over-long service NOT run" 'started longname'

# -------------------------------------------------------------- scenario 6
printf '\n== 6. the 65th service exceeds the MAX_SERVICES limit ==\n'
start_root maxsvc
LOG9="$LOG"

{
	i=1
	while [ "$i" -le 65 ]; do
		printf 'svc%02d:once::\n' "$i"
		i=$((i + 1))
	done
} > "$ROOT/etc/init.conf"

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not finish booting within ${READY_TIMEOUT}s on the 65th-service test"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "warning that the 64-service limit is reached" 'Warning: limit of 64 services reached'
check_absent "65th service not run" 'started svc65'

# -------------------------------------------------------------- scenario 7
printf '\n== 7. the dependency order promised by the README (logd once -> net once) ==\n'
start_root readmedep
LOG10="$LOG"

cat > "$ROOT/etc/init.conf" <<'EOCFG'
logd:once:/bin/sh -c 'sleep 0.3 && echo logd-ready'
net:once:echo net-started:requires=logd
EOCFG

run_init
if ! wait_for 'net-started'; then
	sed 's/^/  | /' "$LOG"
	fail "net did not run within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

seq_logd=$(grep -n '\[service\] logd-ready' "$LOG" | head -n 1 | cut -d: -f1 || true)
seq_net=$(grep -n 'ninit: started net' "$LOG" | head -n 1 | cut -d: -f1 || true)

if [ -n "$seq_logd" ] && [ -n "$seq_net" ] && [ "$seq_logd" -lt "$seq_net" ]; then
	ok "net runs only AFTER logd finishes ('logd-ready' before 'started net')"
else
	bad "README dependency order wrong (logd_ready=$seq_logd net_started=$seq_net)"
fi

# -------------------------------------------------------------- scenario 8
printf '\n== 8. service name validation must not contain / ==\n'
start_root slashname
LOG11="$LOG"

cat > "$ROOT/etc/init.conf" <<'EOCFG'
good_svc:once:true
bad/svc:once:true
EOCFG

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not boot within ${READY_TIMEOUT}s on the slash-name test"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "name-with-slash error logged" 'Parse err: service name'
check_absent "service with a slash not run" 'started bad/svc'

# -------------------------------------------------------------- scenario 9
printf '\n== 9. config line exceeds MAX_LINE rejected whole (SANE-03 audit) ==\n'
start_root longline
LOG11="$LOG"

pad=$(printf 'x%.0s' $(seq 1 1200))
cat > "$ROOT/etc/init.conf" <<EOCFG
ghost:once:echo boo${pad}
realsvc:once:true
EOCFG

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not reach the main loop on the long-line scenario within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "over-long line recorded as rejected" 'exceeds MAX_LINE'
check "service after the long line still registered ('started realsvc')" 'ninit: started realsvc (pid'
check_absent "no ghost service from the line fragment ('started ghost')" 'started ghost'

# ------------------------------------------------------------- scenario 10
printf '\n== 10. fstab option classification: VFS flags vs userspace vs data (SANE-02 audit) ==\n'
start_root fstab
LOG12="$LOG"
mkdir -p "$ROOT/mnt"
cat > "$ROOT/etc/fstab" <<'EOFSTAB'
tmpfs /mnt/a tmpfs ro,nosuid,noatime,size=4M 0 0
tmpfs /mnt/b tmpfs noauto,mode=700 0 0
tmpfs /mnt/c tmpfs _netdev,x-custom,relatime,mode=755 0 0
EOFSTAB
printf 'fstabprobe:once:true\n' > "$ROOT/etc/init.conf"

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not reach the main loop on the fstab scenario within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "fstab a: VFS flags split out, data holds only filesystem options, mount ok" '\[data: size=4M\] ok'
check "fstab b: noauto entry skipped" 'skipped (noauto option)'
check_absent "fstab b: noauto entry NOT mounted" 'mount tmpfs -> /mnt/b'
check "fstab c: userspace option recorded as ignored" 'is userspace-only, ignored'
check "fstab c: mount ok, data holds only mode=755" '\[data: mode=755\] ok'
check_absent "no fstab mount failed" 'fstab: mount .* failed'

# ------------------------------------------------------------- scenario 11
printf '\n== 11. line limit at EOF: exactly MAX_LINE-1 accepted, MAX_LINE rejected ==\n'
start_root eolbound
LOG13="$LOG"

# A comment line is used so that only the LINE limit (MAX_LINE) is tested,
# not the name/cmd/deps field limits, which have their own rejections.
{ printf 'first:once:true\n'; printf '#%s' "$(printf 'x%.0s' $(seq 1 1022))"; } > "$ROOT/etc/init.conf"

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not reach the main loop on the EOF-limit scenario within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "normal service still runs on the EOF-limit scenario" 'ninit: started first (pid'
check_absent "EOF line of exactly MAX_LINE-1 (1023) NOT rejected" 'exceeds MAX_LINE'

start_root eolover
LOG14="$LOG"

{ printf 'first:once:true\n'; printf '#%s' "$(printf 'x%.0s' $(seq 1 1023))"; } > "$ROOT/etc/init.conf"

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not reach the main loop on the EOF+1-limit scenario within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "EOF line of MAX_LINE (1024) rejected even without a newline" 'exceeds MAX_LINE'
check "normal service still runs after the EOF line is rejected" 'ninit: started first (pid'

# ------------------------------------------------------------- scenario 12
printf '\n== 12. fstab: exec/suid/dev, user implications, left-to-right override (PR #2 review) ==\n'
start_root fstabflags
LOG15="$LOG"
mkdir -p "$ROOT/mnt"
cat > "$ROOT/etc/fstab" <<'EOFSTAB'
tmpfs /mnt/e1 tmpfs exec,suid,dev,size=1M 0 0
tmpfs /mnt/e2 tmpfs user,size=1M 0 0
tmpfs /mnt/e3 tmpfs user,exec,size=1M 0 0
tmpfs /mnt/e4 tmpfs ro,rw,size=1M 0 0
EOFSTAB
printf 'dumpro:once:cat /proc/mounts > /var/mounts.txt\n' > "$ROOT/etc/init.conf"

run_init
i=0
while [ "$i" -lt $((READY_TIMEOUT * 5)) ]; do
	[ -s "$ROOT/var/mounts.txt" ] && break
	sleep 0.2
	i=$((i + 1))
done
if [ ! -s "$ROOT/var/mounts.txt" ]; then
	sed 's/^/  | /' "$LOG"
	fail "dumpro did not write /var/mounts.txt within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "fstab e1: exec/suid/dev consumed (not data), mount ok" 'mount tmpfs -> /mnt/e1 (tmpfs) \[data: size=1M\] ok'
check "fstab e2: user recorded as applying its implications" "option 'user' applies noexec,nosuid,nodev"
check_absent "no fstab mount failed" 'fstab: mount .* failed'

# Evidence from the guest's /proc/mounts: the flags REALLY in effect, not
# merely a mount() that did not error.
mount_opts() { awk -v m="$1" '$2 == m { print $4 }' "$ROOT/var/mounts.txt"; }
has_opt() { case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

e1_opts=$(mount_opts /mnt/e1)
if ! has_opt noexec "$e1_opts" && ! has_opt nosuid "$e1_opts" && ! has_opt nodev "$e1_opts"; then
	ok "fstab e1: /proc/mounts without noexec/nosuid/nodev ($e1_opts)"
else
	bad "fstab e1: opts contain an unwanted negator ($e1_opts)"
fi

e2_opts=$(mount_opts /mnt/e2)
if has_opt noexec "$e2_opts" && has_opt nosuid "$e2_opts" && has_opt nodev "$e2_opts"; then
	ok "fstab e2: /proc/mounts proves user -> noexec,nosuid,nodev ($e2_opts)"
else
	bad "fstab e2: user implications not in effect (opts: '$e2_opts')"
fi

e3_opts=$(mount_opts /mnt/e3)
if has_opt nosuid "$e3_opts" && has_opt nodev "$e3_opts" && ! has_opt noexec "$e3_opts"; then
	ok "fstab e3: user,exec -> exec cancels only noexec ($e3_opts)"
else
	bad "fstab e3: user,exec override wrong (opts: '$e3_opts')"
fi

e4_opts=$(mount_opts /mnt/e4)
if has_opt rw "$e4_opts" && ! has_opt ro "$e4_opts"; then
	ok "fstab e4: ro,rw -> ends up rw ($e4_opts)"
else
	bad "fstab e4: ro,rw override wrong (opts: '$e4_opts')"
fi

# ------------------------------------------------------------- scenario 13
printf '\n== 13. fstab: recursive mkdir, bind rejected, skip before mkdir (follow-up PR) ==\n'
start_root fstabdeep
LOG16="$LOG"
# /mnt is created as a control parent; what is tested is the level BELOW it,
# which is not created from outside (scenarios 10/12 always prepare the path).
mkdir -p "$ROOT/mnt" "$ROOT/var/realdir"
touch "$ROOT/mnt/blocked" "$ROOT/var/afile"
ln -s /var/realdir "$ROOT/mnt/linkdir"
ln -s /var/afile "$ROOT/mnt/filelink"
ln -s /var/missing "$ROOT/mnt/dangle"
cat > "$ROOT/etc/fstab" <<'EOFSTAB'
tmpfs /mnt/deep/nested tmpfs size=1M 0 0
tmpfs /mnt/trail/ tmpfs size=1M 0 0
tmpfs /mnt/noauto-dir tmpfs noauto,size=1M 0 0
/src /mnt/bind-dir none bind 0 0
/src2 /mnt/nobind-dir none bind,noauto 0 0
tmpfs /mnt/filelink/x tmpfs size=1M 0 0
tmpfs /mnt/blocked/x tmpfs size=1M 0 0
tmpfs /mnt/./evil tmpfs size=1M 0 0
tmpfs /mnt/ghostdir/../evil tmpfs size=1M 0 0
tmpfs /mnt/dangle/x tmpfs size=1M 0 0
tmpfs /mnt/linkdir/deep tmpfs size=1M 0 0
tmpfs /mnt/after tmpfs size=1M 0 0
EOFSTAB
printf 'dumpro:once:cat /proc/mounts > /var/mounts.txt\n' > "$ROOT/etc/init.conf"

# Strict umask in the guest: the mountpoint created by mkdir_p must STAY 0755
# thanks to an explicit chmod, not 0700 inherited from the umask.
TEST_UMASK=077
run_init
i=0
while [ "$i" -lt $((READY_TIMEOUT * 5)) ]; do
	[ -s "$ROOT/var/mounts.txt" ] && break
	sleep 0.2
	i=$((i + 1))
done
if [ ! -s "$ROOT/var/mounts.txt" ]; then
	sed 's/^/  | /' "$LOG"
	fail "dumpro did not write /var/mounts.txt on scenario 13 within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init
TEST_UMASK=""

check "fstab f1: nested mountpoint created recursively, mount ok" 'mount tmpfs -> /mnt/deep/nested (tmpfs) \[data: size=1M\] ok'
check "fstab f2: trailing slash handled, mount ok" 'mount tmpfs -> /mnt/trail/ (tmpfs) \[data: size=1M\] ok'
check "fstab f3: noauto entry skipped" 'tmpfs -> /mnt/noauto-dir skipped (noauto option)'
check "fstab f4: bind entry explicitly rejected" '/src -> /mnt/bind-dir skipped (bind/rbind not supported)'
check_absent "fstab f4: bind NOT mounted" 'mount /src -> /mnt/bind-dir'
check "fstab f4b: bind+noauto -> the first reason (noauto) is recorded" '/src2 -> /mnt/nobind-dir skipped (noauto option)'
check_absent "fstab f4b: bind+noauto NOT recorded as bind" 'nobind-dir skipped (bind'
check "fstab f5: symlink-to-file component clearly rejected" "component '/mnt/filelink' of mountpoint '/mnt/filelink/x' is not a directory"
check "fstab f6: plain file component clearly rejected" "component '/mnt/blocked' of mountpoint '/mnt/blocked/x' is not a directory"
check "fstab f7: '.' component rejected" "contains component '.', rejected"
check "fstab f7b: '..' component rejected by the pre-scan" "contains component '..', rejected"
check "fstab f7c: dangling symlink clearly rejected" "stat '/mnt/dangle' failed"
check "fstab f8: symlink-to-directory followed, mount ok" 'mount tmpfs -> /mnt/linkdir/deep (tmpfs) \[data: size=1M\] ok'

# Host-side evidence: directories really created / not created.
if [ -d "$ROOT/mnt/deep/nested" ]; then ok "host: /mnt/deep/nested really created"; else bad "host: /mnt/deep/nested not created"; fi
if [ "$(stat -c %a "$ROOT/mnt/deep")" = "755" ] && [ "$(stat -c %a "$ROOT/mnt/deep/nested")" = "755" ]; then ok "host: mountpoint stays 0755 despite guest umask 077 (explicit chmod)"; else bad "host: mountpoint mode is not 0755 (deep=$(stat -c %a "$ROOT/mnt/deep" 2>/dev/null), nested=$(stat -c %a "$ROOT/mnt/deep/nested" 2>/dev/null))"; fi
if [ ! -e "$ROOT/mnt/noauto-dir" ]; then ok "host: noauto entry leaves no ghost directory"; else bad "host: noauto entry leaves a ghost directory"; fi
if [ ! -e "$ROOT/mnt/bind-dir" ]; then ok "host: bind entry leaves no ghost directory"; else bad "host: bind entry leaves a ghost directory"; fi
if [ ! -e "$ROOT/mnt/nobind-dir" ]; then ok "host: bind+noauto entry leaves no ghost directory"; else bad "host: bind+noauto entry leaves a ghost directory"; fi
if [ ! -e "$ROOT/mnt/ghostdir" ]; then ok "host: '..' pre-scan leaves no ghost parent directory"; else bad "host: '..' pre-scan leaves a ghost parent directory"; fi
if [ -d "$ROOT/var/realdir/deep" ]; then ok "host: mkdir through a symlink creates the directory at the real target"; else bad "host: directory at the symlink target not created"; fi
if [ ! -e "$ROOT/mnt/evil" ]; then ok "host: path with '.' NOT created"; else bad "host: path with '.' created"; fi

# Guest /proc/mounts evidence: what is mounted and the per-entry failure isolation.
if [ -n "$(mount_opts /mnt/deep/nested)" ]; then ok "guest: /mnt/deep/nested mounted"; else bad "guest: /mnt/deep/nested not mounted"; fi
if [ -n "$(mount_opts /mnt/trail)" ]; then ok "guest: /mnt/trail mounted (without slash)"; else bad "guest: /mnt/trail not mounted"; fi
if [ -n "$(mount_opts /mnt/after)" ]; then ok "guest: the entry after the failing one is still mounted (per-entry isolation)"; else bad "guest: the entry after the failing one is NOT mounted"; fi
if [ -z "$(mount_opts /mnt/bind-dir)" ]; then ok "guest: /mnt/bind-dir not mounted"; else bad "guest: /mnt/bind-dir mounted"; fi
if [ -z "$(mount_opts /mnt/blocked/x)" ]; then ok "guest: /mnt/blocked/x not mounted"; else bad "guest: /mnt/blocked/x mounted"; fi

# ------------------------------------------------------------- scenario 14
printf '\n== 14. fstab: octal escape decoded + duplicate mountpoint skipped (PR3-C1/C2) ==\n'
start_root fstabesc
LOG17="$LOG"
mkdir -p "$ROOT/mnt"
cat > "$ROOT/etc/fstab" <<'EOFSTAB'
tmpfs /mnt/spa\040ce tmpfs size=1M 0 0
tmpfs /mnt/dup tmpfs nosuid,size=1M 0 0
tmpfs /mnt/dup tmpfs size=2M 0 0
tmpfs /mnt/\056\056/evil tmpfs size=1M 0 0
tmpfs /mnt/plain tmpfs size=1M 0 0
EOFSTAB
printf 'dumpro:once:cat /proc/mounts > /var/mounts.txt\n' > "$ROOT/etc/init.conf"

run_init
i=0
while [ "$i" -lt $((READY_TIMEOUT * 5)) ]; do
	[ -s "$ROOT/var/mounts.txt" ] && break
	sleep 0.2
	i=$((i + 1))
done
if [ ! -s "$ROOT/var/mounts.txt" ]; then
	sed 's/^/  | /' "$LOG"
	fail "dumpro did not write /var/mounts.txt on scenario 14 within ${READY_TIMEOUT}s"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "fstab g1: octal escape decoded, mount to a path with a space ok" 'mount tmpfs -> /mnt/spa ce (tmpfs) \[data: size=1M\] ok'
check_absent "fstab g1: no mount to the literal backslash name" 'mount tmpfs -> /mnt/spa\\040ce'
check "fstab g2: duplicate entry skipped with a record" 'tmpfs -> /mnt/dup skipped (duplicate mountpoint'
check "fstab g3: escape decoded to '..' then rejected by the pre-scan" "contains component '..', rejected"
check "fstab g4: the normal entry after it is still processed" 'mount tmpfs -> /mnt/plain (tmpfs) \[data: size=1M\] ok'

# Host-side evidence: directories really created / not created.
if [ -d "$ROOT/mnt/spa ce" ]; then ok "host: directory 'spa ce' (real space) really created"; else bad "host: directory 'spa ce' not created"; fi
if [ ! -e "$ROOT/mnt/spa\040ce" ]; then ok "host: no directory literally named 'spa\\040ce'"; else bad "host: a directory literally named with a backslash exists"; fi
if [ ! -e "$ROOT/mnt/evil" ]; then ok "host: the '..' escape does NOT smuggle the path through"; else bad "host: the '..' escape smuggles the path through"; fi

# Guest /proc/mounts evidence: duplicates do not stack, the first entry's
# protection is not overridden, and the space path is recorded (the kernel
# writes spaces as \040 in /proc/mounts).
if [ "$(grep -c ' /mnt/dup ' "$ROOT/var/mounts.txt")" = "1" ]; then ok "guest: /mnt/dup mounted EXACTLY once"; else bad "guest: /mnt/dup mounted other than once"; fi
dup_opts=$(mount_opts /mnt/dup)
if has_opt nosuid "$dup_opts"; then ok "guest: the first entry's protection (nosuid) is NOT overridden by the duplicate ($dup_opts)"; else bad "guest: the first entry's nosuid is lost (opts: '$dup_opts')"; fi
if grep -qF ' /mnt/spa\040ce ' "$ROOT/var/mounts.txt"; then ok "guest: the mount path with a space is recorded in /proc/mounts"; else bad "guest: the mount path with a space is not recorded"; fi

# ------------------------------------------------------------- scenario 15
printf '\n== 15. privilege dropping (:user= and :group=) (FEAT-62) ==\n'
start_root privdrop
LOG18="$LOG"
mkdir -p "$ROOT/bin" "$ROOT/var" "$ROOT/usr/bin"
chmod 0777 "$ROOT/var"
chmod 1777 "$ROOT/tmp"
for a in id cat sleep echo; do
	cp "$BUSYBOX" "$ROOT/bin/$a"
	chmod 0755 "$ROOT/bin/$a"
done
chmod 0755 "$ROOT/bin/sh"

cat > "$ROOT/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
daemon:x:1:1:daemon:/usr/sbin:/bin/sh
nobody:x:65534:65534:nobody:/nonexistent:/bin/false
numericuser:x:1234:5678:Numeric UID test:/nonexistent:/bin/false
emptyuser::1000:1000::/home/emptyuser:/bin/sh
bad_empty_uid:x::1001::/home:/bin/sh
bad_nonnum_uid:x:abc:1001::/home:/bin/sh
EOF

cat > "$ROOT/etc/group" <<'EOF'
root:x:0:
daemon:x:1:
nogroup:x:65534:
numericgrp:x:5678:
customgrp:x:5000:
emptygrp::2000:
bad_empty_gid:x::
bad_nonnum_gid:x:xyz:
EOF

cat > "$ROOT/etc/init.conf" <<'EOF'
u_name:once:/bin/sh -c "/bin/id -u > /var/u_name.txt && /bin/id -g > /var/g_name.txt":user=nobody:group=nogroup
u_uid:once:/bin/sh -c "/bin/id -u > /var/u_uid.txt && /bin/id -g > /var/g_uid.txt":user=1234:group=5678
u_cust:once:/bin/sh -c "/bin/id -u > /var/u_cust.txt && /bin/id -g > /var/g_cust.txt":user=daemon:group=customgrp
u_empty:once:/bin/sh -c "/bin/id -u > /var/u_empty.txt && /bin/id -g > /var/g_empty.txt":user=emptyuser:group=emptygrp
bad_user:once:/bin/sh -c "echo FAIL > /var/bad_user.txt":user=nonexistentuser999
bad_grp:once:/bin/sh -c "echo FAIL > /var/bad_grp.txt":user=nobody:group=nonexistentgrp999
bad_empty_u:once:/bin/sh -c "echo FAIL > /var/bad_empty_u.txt":user=bad_empty_uid
bad_nonnum_u:once:/bin/sh -c "echo FAIL > /var/bad_nonnum_u.txt":user=bad_nonnum_uid
bad_empty_g:once:/bin/sh -c "echo FAIL > /var/bad_empty_g.txt":user=nobody:group=bad_empty_gid
bad_nonnum_g:once:/bin/sh -c "echo FAIL > /var/bad_nonnum_g.txt":user=nobody:group=bad_nonnum_gid
stopper:once:/bin/sh -c "/bin/sleep 1 && echo poweroff > /run/initctl":requires=u_name,u_uid,u_cust,u_empty
EOF

run_init
wait_for 'graceful shutdown' || true
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

if [ -f "$ROOT/var/u_name.txt" ] && [ "$(cat "$ROOT/var/u_name.txt")" = "65534" ]; then
	ok "u_name dropped to user nobody (UID 65534)"
else
	bad "u_name failed to drop to user nobody"
fi

if [ -f "$ROOT/var/g_name.txt" ] && [ "$(cat "$ROOT/var/g_name.txt")" = "65534" ]; then
	ok "u_name dropped to group nogroup (GID 65534)"
else
	bad "u_name failed to drop to group nogroup"
fi

if [ -f "$ROOT/var/u_uid.txt" ] && [ "$(cat "$ROOT/var/u_uid.txt")" = "1234" ]; then
	ok "u_uid dropped to numeric UID 1234"
else
	bad "u_uid failed to drop to numeric UID 1234"
fi

if [ -f "$ROOT/var/g_uid.txt" ] && [ "$(cat "$ROOT/var/g_uid.txt")" = "5678" ]; then
	ok "u_uid dropped to numeric GID 5678"
else
	bad "u_uid failed to drop to numeric GID 5678"
fi

if [ -f "$ROOT/var/u_cust.txt" ] && [ "$(cat "$ROOT/var/u_cust.txt")" = "1" ]; then
	ok "u_cust dropped to user daemon (UID 1)"
else
	bad "u_cust failed to drop to user daemon"
fi

if [ -f "$ROOT/var/g_cust.txt" ] && [ "$(cat "$ROOT/var/g_cust.txt")" = "5000" ]; then
	ok "u_cust dropped to group customgrp (GID 5000)"
else
	bad "u_cust failed to drop to group customgrp"
fi

if [ -f "$ROOT/var/u_empty.txt" ] && [ "$(cat "$ROOT/var/u_empty.txt")" = "1000" ]; then
	ok "u_empty dropped to user emptyuser (UID 1000) with empty password/gecos field"
else
	bad "u_empty failed to drop to user emptyuser (expected UID 1000)"
fi

if [ -f "$ROOT/var/g_empty.txt" ] && [ "$(cat "$ROOT/var/g_empty.txt")" = "2000" ]; then
	ok "u_empty dropped to group emptygrp (GID 2000) with empty password field"
else
	bad "u_empty failed to drop to group emptygrp (expected GID 2000)"
fi

if [ ! -f "$ROOT/var/bad_user.txt" ]; then
	ok "service with invalid user rejected fail-closed"
else
	bad "service with invalid user was executed"
fi

if [ ! -f "$ROOT/var/bad_grp.txt" ]; then
	ok "service with invalid group rejected fail-closed"
else
	bad "service with invalid group was executed"
fi

if [ ! -f "$ROOT/var/bad_empty_u.txt" ]; then
	ok "service with empty UID in passwd rejected fail-closed"
else
	bad "service with empty UID in passwd was executed"
fi

if [ ! -f "$ROOT/var/bad_nonnum_u.txt" ]; then
	ok "service with non-numeric UID in passwd rejected fail-closed"
else
	bad "service with non-numeric UID in passwd was executed"
fi

if [ ! -f "$ROOT/var/bad_empty_g.txt" ]; then
	ok "service with empty GID in group rejected fail-closed"
else
	bad "service with empty GID in group was executed"
fi

if [ ! -f "$ROOT/var/bad_nonnum_g.txt" ]; then
	ok "service with non-numeric GID in group rejected fail-closed"
else
	bad "service with non-numeric GID in group was executed"
fi

check "invalid user rejected log recorded" "Parse err: user 'nonexistentuser999' on service 'bad_user' could not be resolved, entry rejected"
check "invalid group rejected log recorded" "Parse err: group 'nonexistentgrp999' on service 'bad_grp' could not be resolved, entry rejected"
check "empty UID rejected log recorded" "Parse err: user 'bad_empty_uid' on service 'bad_empty_u' could not be resolved, entry rejected"
check "non-numeric UID rejected log recorded" "Parse err: user 'bad_nonnum_uid' on service 'bad_nonnum_u' could not be resolved, entry rejected"
check "empty GID rejected log recorded" "Parse err: group 'bad_empty_gid' on service 'bad_empty_g' could not be resolved, entry rejected"
check "non-numeric GID rejected log recorded" "Parse err: group 'bad_nonnum_gid' on service 'bad_nonnum_g' could not be resolved, entry rejected"

# ------------------------------------------------------------- scenario 16
printf '\n== 16. sane-ctl CLI & service lifecycle control (FEAT-63) ==\n'
start_root sanectl
LOG19="$LOG"
mkdir -p "$ROOT/bin" "$ROOT/var" "$ROOT/usr/bin"
for a in id cat sleep echo; do
	cp "$BUSYBOX" "$ROOT/bin/$a"
done
cp "$REPO_ROOT/packages/ninit/x/usr/bin/sane-ctl" "$ROOT/usr/bin/sane-ctl"
chmod 0755 "$ROOT/usr/bin/sane-ctl"

cat > "$ROOT/test_ctl.sh" <<'EOFCTL'
#!/bin/sh
set -e
st1=$(/usr/bin/sane-ctl status worker)
echo "ST1=$st1" > /var/ctl.txt

/usr/bin/sane-ctl stop worker
i=0
while [ "$i" -lt 30 ]; do
	st=$(/usr/bin/sane-ctl status worker 2>/dev/null || true)
	[ "$st" = "STOPPED" ] && break
	sleep 0.1
	i=$((i + 1))
done
st2=$(/usr/bin/sane-ctl status worker)
echo "ST2=$st2" >> /var/ctl.txt

/usr/bin/sane-ctl start worker
i=0
while [ "$i" -lt 30 ]; do
	st=$(/usr/bin/sane-ctl status worker 2>/dev/null || true)
	[ "$st" = "RUNNING" ] && break
	sleep 0.1
	i=$((i + 1))
done
st3=$(/usr/bin/sane-ctl status worker)
echo "ST3=$st3" >> /var/ctl.txt

/usr/bin/sane-ctl restart worker
i=0
while [ "$i" -lt 30 ]; do
	st=$(/usr/bin/sane-ctl status worker 2>/dev/null || true)
	[ "$st" = "RUNNING" ] && break
	sleep 0.1
	i=$((i + 1))
done
st4=$(/usr/bin/sane-ctl status worker)
echo "ST4=$st4" >> /var/ctl.txt

/usr/bin/sane-ctl status > /var/all.txt
/usr/bin/sane-ctl poweroff
EOFCTL
chmod 0755 "$ROOT/test_ctl.sh"

cat > "$ROOT/etc/init.conf" <<'EOF'
worker:respawn:/bin/sleep 60
tester:once:/bin/sh /test_ctl.sh:requires=worker
EOF

run_init
wait_for 'graceful shutdown' || true
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

if [ -f "$ROOT/var/ctl.txt" ]; then
	if grep -q 'ST1=RUNNING' "$ROOT/var/ctl.txt"; then
		ok "sane-ctl status worker = RUNNING initially"
	else
		bad "sane-ctl status worker initially not RUNNING"
	fi
	if grep -q 'ST2=STOPPED' "$ROOT/var/ctl.txt"; then
		ok "sane-ctl stop worker -> STOPPED"
	else
		bad "sane-ctl stop worker did not transition to STOPPED"
	fi
	if grep -q 'ST3=RUNNING' "$ROOT/var/ctl.txt"; then
		ok "sane-ctl start worker -> RUNNING"
	else
		bad "sane-ctl start worker did not transition to RUNNING"
	fi
	if grep -q 'ST4=RUNNING' "$ROOT/var/ctl.txt"; then
		ok "sane-ctl restart worker -> RUNNING"
	else
		bad "sane-ctl restart worker did not transition to RUNNING"
	fi
else
	bad "test_ctl.sh did not generate /var/ctl.txt"
fi

if [ -f "$ROOT/var/all.txt" ] && grep -q 'worker' "$ROOT/var/all.txt"; then
	ok "sane-ctl status lists all services"
else
	bad "sane-ctl status failed to list services"
fi

check "initctl cmd stop logged" "initctl cmd: 'stop worker'"
check "initctl cmd start logged" "initctl cmd: 'start worker'"
check "initctl cmd restart logged" "initctl cmd: 'restart worker'"
check "initctl cmd poweroff logged" "initctl cmd: 'poweroff'"

# ------------------------------------------------------------- scenario 17
printf '\n== 17. sane-net & udhcpc default.script verification (FEAT-64) ==\n'
start_root sanenet
LOG20="$LOG"
mkdir -p "$ROOT/bin" "$ROOT/var" "$ROOT/usr/bin" "$ROOT/usr/share/udhcpc" "$ROOT/etc"
for a in id cat sleep echo ip; do
	cp "$BUSYBOX" "$ROOT/bin/$a"
done
cp "$REPO_ROOT/packages/ninit/x/usr/bin/sane-net" "$ROOT/usr/bin/sane-net"
chmod 0755 "$ROOT/usr/bin/sane-net"
cp "$REPO_ROOT/packages/busybox/x/usr/share/udhcpc/default.script" "$ROOT/usr/share/udhcpc/default.script"
chmod 0755 "$ROOT/usr/share/udhcpc/default.script"

cat > "$ROOT/test_net.sh" <<'EOFNET'
#!/bin/sh
set -e
/usr/bin/sane-net static lo 127.0.0.99/32 127.0.0.1 8.8.8.8
if grep -q 'nameserver 8.8.8.8' /etc/resolv.conf; then
	echo "NET_DNS=OK" > /var/net.txt
fi

interface=lo ip=127.0.0.100 subnet=32 router=127.0.0.1 dns="1.1.1.1 8.8.4.4" \
	/usr/share/udhcpc/default.script bound
if grep -q 'nameserver 1.1.1.1' /etc/resolv.conf && grep -q 'nameserver 8.8.4.4' /etc/resolv.conf; then
	echo "DHCP_DNS=OK" >> /var/net.txt
fi
echo poweroff > /run/initctl
EOFNET
chmod 0755 "$ROOT/test_net.sh"

cat > "$ROOT/etc/init.conf" <<'EOF'
nettest:once:/bin/sh /test_net.sh
EOF

TEST_UNSHARE_OPTS="-n"
run_init
wait_for 'graceful shutdown' || true
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init
TEST_UNSHARE_OPTS=""

if [ -f "$ROOT/var/net.txt" ] && grep -q 'NET_DNS=OK' "$ROOT/var/net.txt"; then
	ok "sane-net static configured interface and DNS in /etc/resolv.conf"
else
	bad "sane-net static failed"
fi

if [ -f "$ROOT/var/net.txt" ] && grep -q 'DHCP_DNS=OK' "$ROOT/var/net.txt"; then
	ok "udhcpc default.script bound event applied DNS to /etc/resolv.conf"
else
	bad "udhcpc default.script failed"
fi

# ------------------------------------------------------------- scenario 18
printf '\n== 18. CRLF init.conf line ending (X4) ==\n'
start_root crlfconf
LOG21="$LOG"
# A trailing CR must be stripped with the newline; otherwise it becomes part
# of the redirect target and the marker lands in a CR-suffixed file.
printf 'crlfserv:once:/bin/sh -c "echo CRLF_RAN > /var/crlf.marker"\r\n' \
	> "$ROOT/etc/init.conf"

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not reach the main loop on the CRLF init.conf scenario"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "CRLF service starts" 'ninit: started crlfserv (pid'
if [ -f "$ROOT/var/crlf.marker" ] && grep -q '^CRLF_RAN$' "$ROOT/var/crlf.marker"; then
	ok "CRLF service wrote its marker to the exact (CR-free) path"
else
	bad "CRLF service marker missing at the exact path (CR leaked into the command)"
fi
check_absent "CRLF service did not exit 127" 'exit status=0x7f'
started_crlf=$(grep -c 'ninit: started crlfserv (pid' "$LOG" || true)
if [ "$started_crlf" -eq 1 ]; then ok "CRLF once service started exactly once (no crash loop)"; else bad "CRLF once service started $started_crlf times"; fi

# ------------------------------------------------------------- scenario 19
printf '\n== 19. CRLF fstab line ending (X4) ==\n'
start_root crlffstab
LOG22="$LOG"
mkdir -p "$ROOT/mnt"
# A true CRLF line ending: with the four-field form the CR sits in the
# options field, so pre-fix parses "size=1M\r" as mount data and fails;
# post-fix strips it with the newline and mounts normally.
printf 'tmpfs /mnt/crlf tmpfs size=1M\r\n' > "$ROOT/etc/fstab"
printf 'crlfdump:once:cat /proc/mounts > /var/crlf.mounts\n' > "$ROOT/etc/init.conf"

run_init
if ! wait_for 'main loop ready'; then
	sed 's/^/  | /' "$LOG"
	fail "ninit did not reach the main loop on the CRLF fstab scenario"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "CRLF fstab entry mounted at the exact path" 'mount tmpfs -> /mnt/crlf (tmpfs) \[data: size=1M\] ok'
if [ -f "$ROOT/var/crlf.mounts" ] && grep -q ' /mnt/crlf ' "$ROOT/var/crlf.mounts"; then
	ok "guest /proc/mounts shows the exact CR-free mountpoint"
else
	bad "guest /proc/mounts missing the exact CR-free mountpoint"
fi
check_absent "CRLF fstab entry caused no mount failure" 'fstab: mount .* failed'

# ------------------------------------------------------------- scenario 20
printf '\n== 20. unknown mode rejected fail-closed (F3) ==\n'
start_root badmode
LOG23="$LOG"
cat > "$ROOT/etc/init.conf" <<'EOCFG'
typo:respawne:echo MODE_RAN > /var/mode.marker
dependent:once:echo DEP_RAN > /var/dep.marker:requires=typo
EOCFG

run_init
wait_for 'main loop ready' || wait_for 'rescue mode' || true
# Pre-fix starts the dependent only after the typo service exits; give its
# marker a bounded window so the negative assertion is not timing-dependent.
i=0
while [ "$i" -lt 30 ] && [ ! -f "$ROOT/var/dep.marker" ] && ! grep -q 'rescue mode' "$LOG"; do
	sleep 0.1
	i=$((i + 1))
done
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "unknown mode parse err with rejection reason" "Parse err: unknown mode 'respawne' for 'typo', entry rejected"
check_absent "rejected typo service never started" 'ninit: started typo'
check "dependent follows the missing-dependency path" "FATAL: Dependency 'typo' for 'dependent' not found"
if [ -f "$ROOT/var/mode.marker" ]; then bad "unknown-mode service ran anyway"; else ok "unknown-mode service never ran"; fi
if [ -f "$ROOT/var/dep.marker" ]; then bad "dependent of a rejected service ran"; else ok "dependent of a rejected service never ran"; fi

# ------------------------------------------------------------- scenario 21
printf '\n== 21. group-only option rejected; paired user+group still works (X7) ==\n'
start_root grouponly
LOG24="$LOG"
cp "$BUSYBOX" "$ROOT/bin/id"
chmod 0777 "$ROOT/var"
cat > "$ROOT/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
nobody:x:65534:65534:nobody:/nonexistent:/bin/false
EOF
cat > "$ROOT/etc/group" <<'EOF'
root:x:0:
nogroup:x:65534:
EOF
cat > "$ROOT/etc/init.conf" <<'EOF'
grponly:once:/bin/sh -c "echo GROUPONLY_RAN > /var/grponly.marker":group=nogroup
paired:once:/bin/sh -c "/bin/id -u > /var/paired.uid && /bin/id -g > /var/paired.gid":user=nobody:group=nogroup
stopper:once:/bin/sh -c "/bin/sleep 1 && echo poweroff > /run/initctl":requires=paired
EOF

run_init
wait_for 'graceful shutdown' || true
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "group-only parse err with rejection reason" "Parse err: group option on service 'grponly' requires user option, entry rejected"
check_absent "group-only service never started (no uid 0 fail-open)" 'ninit: started grponly'
if [ -f "$ROOT/var/grponly.marker" ]; then bad "group-only service ran as uid 0"; else ok "group-only service did not run"; fi
check "paired user+group service still starts" 'ninit: started paired'
if [ -f "$ROOT/var/paired.uid" ] && [ "$(cat "$ROOT/var/paired.uid")" = 65534 ] && \
   [ -f "$ROOT/var/paired.gid" ] && [ "$(cat "$ROOT/var/paired.gid")" = 65534 ]; then
	ok "paired user=nobody:group=nogroup still drops uid/gid to 65534"
else
	bad "paired user+group service failed privilege drop"
fi

# --------------------------------------------------------------- scenario 22
# Isolated uid-1000 access check on guest /run/initctl (F3 audit): proves
# non-root cannot control PID 1 over /run/initctl without touching host state.
printf '\n== 22. isolated uid-1000 /run/initctl rejection & PID 1 responsiveness ==\n'
start_root initctl-uid1000
LOG25="$LOG"
cp "$BUSYBOX" "$ROOT/bin/id"
cp "$BUSYBOX" "$ROOT/bin/sleep"
cp "$BUSYBOX" "$ROOT/bin/stat"
chmod 0777 "$ROOT/var"
cat > "$ROOT/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
testuser:x:1000:1000:Test User:/nonexistent:/bin/false
EOF
cat > "$ROOT/etc/group" <<'EOF'
root:x:0:
testuser:x:1000:
EOF
cat > "$ROOT/etc/init.conf" <<'EOF'
unpriv1000:once:/bin/sh -c '/bin/id -u > /var/unpriv.uid; { if printf "status\n" > /run/initctl; then echo UNPRIV_WROTE > /var/initctl.res; else echo UNPRIV_DENIED > /var/initctl.res; fi; } 2>/var/initctl.err':user=testuser:group=testuser
stopper:once:/bin/sh -c '/bin/sleep 1; /bin/stat -c "%a:%u:%g" /run/initctl > /var/initctl.stat; printf "poweroff\n" > /run/initctl':requires=unpriv1000
EOF

run_init
wait_for 'graceful shutdown' || true
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

if [ -f "$ROOT/var/unpriv.uid" ] && [ "$(cat "$ROOT/var/unpriv.uid")" = 1000 ]; then
	ok "isolated unpriv1000 service ran as uid 1000"
else
	bad "isolated unpriv1000 service did not run as uid 1000"
fi
if [ -f "$ROOT/var/initctl.res" ] && [ "$(cat "$ROOT/var/initctl.res")" = "UNPRIV_DENIED" ]; then
	ok "uid 1000 write to guest /run/initctl rejected"
else
	bad "uid 1000 write to guest /run/initctl was not rejected"
fi
if [ -f "$ROOT/var/initctl.err" ] && grep -qi 'permission denied' "$ROOT/var/initctl.err"; then
	ok "uid 1000 /run/initctl write failed with permission denied"
else
	bad "uid 1000 /run/initctl stderr did not report permission denied"
fi
if [ -f "$ROOT/var/initctl.stat" ] && [ "$(cat "$ROOT/var/initctl.stat")" = "600:0:0" ]; then
	ok "guest /run/initctl has mode 600 and owner 0:0"
else
	bad "guest /run/initctl permission/ownership mismatch: '$(cat "$ROOT/var/initctl.stat" 2>/dev/null || printf missing)'"
fi
check_absent "rejected uid 1000 write did not trigger initctl command log" "initctl cmd: 'status'"
check "guest PID 1 stayed responsive to authorized root poweroff" "initctl cmd: 'poweroff'"
check "guest PID 1 executed graceful shutdown after uid 1000 rejection" 'graceful shutdown'

# --------------------------------------------------------------- scenario 23
# Cross-parser snippet & quote-tag parity (F4 audit):
#   1. spm validate-source accepts 'par_ok:once:/bin/echo "hello world" status=ok:on_fail=fail'
#      and rejects 'once:/bin/echo "hello :user=root"'.
#   2. ninit keeps quoted ':user=root' inside <cmd> intact instead of splitting
#      a privilege drop mid-quote, while un-named 'once:/bin/echo ...' is rejected.
printf '\n== 23. spm <-> ninit snippet & quote-tag parser parity ==\n'
start_root parity
LOG26="$LOG"
cp "$BUSYBOX" "$ROOT/bin/echo"
cp "$BUSYBOX" "$ROOT/bin/sleep"
chmod 0777 "$ROOT/var"

PAR_SRC=$(mktemp -d /tmp/ninit-spm-parity.XXXXXX)
ROOTS="$ROOTS $PAR_SRC"
mkdir -p "$PAR_SRC/.META" "$PAR_SRC/x/usr/share/ninit/services"
cat > "$PAR_SRC/.META/package" <<'EOF'
name=parity-pkg
version=1.0.0
release=1
arch=x86_64
description=snippet parity check
base=false
EOF
printf 'par_ok:once:/bin/echo "hello world" status=ok:on_fail=fail\n' \
	> "$PAR_SRC/x/usr/share/ninit/services/par_ok.service"
if sh "$REPO_ROOT/scripts/spm" validate-source "$PAR_SRC" >/dev/null 2>&1; then
	ok "spm validate-source accepted clean snippet with :on_fail=fail"
else
	bad "spm validate-source rejected valid snippet with :on_fail=fail"
fi

cat > "$PAR_SRC/x/usr/share/ninit/services/par_ok.service" <<'EOF'
once:/bin/echo "hello :user=root"
EOF
if sh "$REPO_ROOT/scripts/spm" validate-source "$PAR_SRC" >/dev/null 2>&1; then
	bad "spm validate-source accepted missing-name/quoted-colon snippet"
else
	ok "spm validate-source rejected missing-name/quoted-colon snippet"
fi

cat > "$ROOT/etc/init.conf" <<'EOF'
par_ok:once:/bin/echo "hello world" status=ok:on_fail=fail
quotecolon:once:/bin/sh -c '/bin/echo "hello :user=root" > /var/qcolon.out'
once:/bin/echo "hello :user=root"
stopper:once:/bin/sh -c '/bin/sleep 1 && echo poweroff > /run/initctl':requires=par_ok,quotecolon
EOF

run_init
wait_for 'graceful shutdown' || true
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

check "ninit started spm-validated service with :on_fail=fail" 'ninit: started par_ok'
check "ninit preserved quoted ':user=root' instead of parsing inside quotes" 'ninit: started quotecolon'
check_absent "ninit did not split fake :user=root inside quotes" "unknown user 'root\"'"
if [ -f "$ROOT/var/qcolon.out" ] && grep -q 'hello :user=root' "$ROOT/var/qcolon.out"; then
	ok "quotecolon command received literal 'hello :user=root'"
else
	bad "quotecolon output lost or corrupted"
fi
check "ninit rejected un-named 'once:/bin/echo ...' snippet" "Parse err: unknown mode '/bin/echo \"hello ' for 'once', entry rejected"

# ------------------------------------------------------------- scenario 24
# PID 1 hardening P1 (2026-12-08):
#   - The service child gets an EXPLICIT environment (execle), not PID 1's.
#     HOME/USER follow the target account of :user=, PATH is fixed, and
#     dangerous variables (LD_PRELOAD, ENV, BASH_ENV, ...) never leak.
#   - A privilege-dropping service sets PR_SET_NO_NEW_PRIVS, so exec of a
#     setuid-root helper cannot regain root. NNP is scoped to a real identity
#     change (uid or gid nonzero): `:user=root` alone behaves like no `:user=`.
#     The control run (chroot --userspec, no ninit) proves the helper really is
#     setuid-effective.
#   - /bin/sh -c semantics are unchanged (shell variable, redirect, pipe).
printf '\n== 24. PID 1 hardening: explicit child envp + no_new_privs ==\n'
# The setuid control below needs a filesystem that honors the setuid bit.
# /tmp is mounted nosuid on some hosts, so this scenario uses /var/tmp.
TEST_ROOT_BASE=/var/tmp
start_root hardening
TEST_ROOT_BASE=""
LOG27="$LOG"
mkdir -p "$ROOT/bin" "$ROOT/var" "$ROOT/home/svcuser"
chmod 0777 "$ROOT/var"
$SUDO chown 2000:2000 "$ROOT/home/svcuser"
for a in env cat grep sleep echo; do
	cp "$BUSYBOX" "$ROOT/bin/$a"
	chmod 0755 "$ROOT/bin/$a"
done
chmod 0755 "$ROOT/bin/sh"

# alias deliberately shares uid 2000 and comes first: USER/LOGNAME/HOME must
# still describe svcuser, the account selected by :user=svcuser. The very long
# GECOS pushes the home field past a 1KB fgets buffer.
LONG_GECOS=$(awk 'BEGIN { for (i = 0; i < 1200; i++) printf "g" }')
# Two 128-character names sharing their first 127 characters, distinct UIDs:
# a truncating identity buffer would collapse them and mix up HOME/USER.
LONG_A=$(awk 'BEGIN { for (i = 0; i < 127; i++) printf "a"; printf "x" }')
LONG_B=$(awk 'BEGIN { for (i = 0; i < 127; i++) printf "a"; printf "y" }')
cat > "$ROOT/etc/passwd" <<EOF
root:x:0:0:root:/root:/bin/sh
alias:x:2000:2000:Shared uid alias:/home/alias:/bin/sh
svcuser:x:2000:2000:$LONG_GECOS:/home/svcuser:/bin/sh
$LONG_A:x:2001:2001::/home/longa:/bin/sh
$LONG_B:x:2002:2002::/home/longb:/bin/sh
EOF
cat > "$ROOT/etc/group" <<'EOF'
root:x:0:
svcuser:x:2000:
EOF

HARDENING_PROBE=0
if command -v gcc >/dev/null 2>&1; then
	cat > "$ROOT/setuid-probe.c" <<'EOPROBE'
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv)
{
	const char *out;
	if (argc != 2) return 2;
	if (strcmp(argv[1], "control") == 0) out = "/var/control.out";
	else if (strcmp(argv[1], "service") == 0) out = "/var/nnp.out";
	else return 2;
	int fd = open(out, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) return 2;
	dprintf(fd, "ruid=%ld euid=%ld rgid=%ld egid=%ld\n",
		(long)getuid(), (long)geteuid(), (long)getgid(), (long)getegid());
	close(fd);
	return 0;
}
EOPROBE
	if gcc -static -O2 -Wall -Wextra -Werror "$ROOT/setuid-probe.c" -o "$ROOT/setuid-probe"; then
		# The helper is deliberately owned by an unprivileged account: the
		# test root is traversable, so a root-owned setuid helper would let a
		# local host user act as root during the suite window.
		$SUDO chown 65534:65534 "$ROOT/setuid-probe"
		$SUDO chmod 4755 "$ROOT/setuid-probe"
		HARDENING_PROBE=1
	fi
fi

if [ "$HARDENING_PROBE" -ne 1 ]; then
	printf '  [SKIP]   24 skipped: gcc unavailable for the setuid probe\n'
else
	# Control: as uid 2000, without ninit, the setuid helper really gains
	# euid 65534 (nobody). The helper never has root privileges.
	$SUDO chroot --userspec=2000:2000 "$ROOT" /setuid-probe control 2>/dev/null || true
	if [ -f "$ROOT/var/control.out" ] && grep -q 'ruid=2000 euid=65534 ' "$ROOT/var/control.out"; then
		ok "24: control setuid helper gains euid 65534 when run as uid 2000 without ninit"
		CONTROL_SETUID=1
	else
		bad "24: control setuid helper did not gain euid 65534 (nosuid mount?) - NNP assertion is inconclusive"
		CONTROL_SETUID=0
	fi

	sed "s/__LONGIDENT__/$LONG_B/" > "$ROOT/etc/init.conf" <<'EOCFG'
nnp:once:/setuid-probe service:user=svcuser:group=svcuser
envdrop:once:/bin/sh -c "/bin/env > /var/env-drop.out":user=svcuser:group=svcuser
envroot:once:/bin/sh -c "/bin/env > /var/env-root.out"
nnpstate:once:/bin/sh -c "grep '^NoNewPrivs:' /proc/self/status > /var/nnp-drop.out":user=svcuser:group=svcuser
nnpstateroot:once:/bin/sh -c "grep '^NoNewPrivs:' /proc/self/status > /var/nnp-root.out"
nnpstaterootuser:once:/bin/sh -c "grep '^NoNewPrivs:' /proc/self/status > /var/nnp-rootuser.out":user=root
nnpstategroup:once:/bin/sh -c "grep '^NoNewPrivs:' /proc/self/status > /var/nnp-group.out":user=root:group=svcuser
longident:once:/bin/sh -c "/bin/env > /var/longident.out":user=__LONGIDENT__
shellsem:once:/bin/sh -c 'X=ok; echo "$X" > /var/shell.out && printf "a b\n" | /bin/cat >> /var/shell.out'
stopper:once:/bin/sh -c "/bin/sleep 1 && echo poweroff > /run/initctl":requires=nnp,envdrop,envroot,nnpstate,nnpstateroot,nnpstaterootuser,nnpstategroup,longident,shellsem
EOCFG

	# PID 1 itself starts with a hostile environment: the child must not see it.
	INIT_CMD_PREFIX="/bin/env LD_PRELOAD=/tmp/ninit-evil.so ENV=/tmp/ninit-evil BASH_ENV=/tmp/ninit-evil SANE_TEST_INHERITED=leak HOME=/tmp/evil-home USER=evil-user LOGNAME=evil-user TERM=bad/term"
	run_init
	INIT_CMD_PREFIX=""
	wait_for 'graceful shutdown' || true
	init_pid=$(find_init_pid || true)
	INIT_PID="${init_pid:-}"
	stop_init

	if [ -f "$ROOT/var/nnp.out" ] && grep -q 'ruid=2000 euid=2000 ' "$ROOT/var/nnp.out"; then
		ok "24: setuid exec under :user=svcuser keeps euid 2000 (NNP effective)"
	else
		bad "24: setuid exec under :user=svcuser changed euid: '$(cat "$ROOT/var/nnp.out" 2>/dev/null || printf missing)'"
	fi
	if [ "$CONTROL_SETUID" -eq 1 ] && [ -f "$ROOT/var/nnp.out" ] && grep -q 'euid=65534' "$ROOT/var/nnp.out"; then
		bad "24: dropped service regained euid 65534 through the setuid helper"
	elif [ "$CONTROL_SETUID" -eq 1 ]; then
		ok "24: dropped service did not regain euid 65534 through the setuid helper"
	fi

	if [ -f "$ROOT/var/nnp-drop.out" ] && grep -Eq '^NoNewPrivs:[[:space:]]+1$' "$ROOT/var/nnp-drop.out"; then
		ok "24: NoNewPrivs=1 for the privilege-dropping service"
	else
		bad "24: NoNewPrivs not set for the privilege-dropping service: '$(cat "$ROOT/var/nnp-drop.out" 2>/dev/null || printf missing)'"
	fi
	if [ -f "$ROOT/var/nnp-root.out" ] && grep -Eq '^NoNewPrivs:[[:space:]]+0$' "$ROOT/var/nnp-root.out"; then
		ok "24: NoNewPrivs stays 0 for a service that does not drop privileges"
	else
		bad "24: NoNewPrivs leaked to a non-dropping service: '$(cat "$ROOT/var/nnp-root.out" 2>/dev/null || printf missing)'"
	fi
	if [ -f "$ROOT/var/nnp-rootuser.out" ] && grep -Eq '^NoNewPrivs:[[:space:]]+0$' "$ROOT/var/nnp-rootuser.out"; then
		ok "24: NoNewPrivs stays 0 for :user=root (explicit root is not a drop)"
	else
		bad "24: NoNewPrivs set for :user=root: '$(cat "$ROOT/var/nnp-rootuser.out" 2>/dev/null || printf missing)'"
	fi
	if [ -f "$ROOT/var/nnp-group.out" ] && grep -Eq '^NoNewPrivs:[[:space:]]+1$' "$ROOT/var/nnp-group.out"; then
		ok "24: NoNewPrivs=1 for :user=root with a :group= drop"
	else
		bad "24: NoNewPrivs not set for :user=root:group=svcuser: '$(cat "$ROOT/var/nnp-group.out" 2>/dev/null || printf missing)'"
	fi
	if [ -f "$ROOT/var/longident.out" ] && grep -qx "HOME=/home/longb" "$ROOT/var/longident.out" \
		&& grep -qx "USER=$LONG_B" "$ROOT/var/longident.out"; then
		ok "24: 128-char account names preserved (shared 127-char prefix, distinct UIDs)"
	else
		bad "24: long account name truncated or mixed up: '$(grep -E '^(HOME|USER)=' "$ROOT/var/longident.out" 2>/dev/null | cut -c1-40 | tr '\n' ' ' || printf missing)'"
	fi

	check_service_env() {
		tag=$1 file=$2 home=$3 user=$4
		if [ ! -f "$file" ]; then
			bad "24: $tag environment dump missing"
			return
		fi
		for want in "PATH=/usr/sbin:/usr/bin:/sbin:/bin" "HOME=$home" "USER=$user" "LOGNAME=$user" "TERM=linux"; do
			if grep -qx "$want" "$file"; then
				ok "24: $tag env has $want"
			else
				bad "24: $tag env missing $want"
			fi
		done
		if grep -Eq '^(LD_PRELOAD|LD_AUDIT|LD_LIBRARY_PATH|ENV|BASH_ENV|BASHOPTS|SHELLOPTS|CDPATH|IFS|PYTHONPATH|SANE_TEST_INHERITED)=' "$file"; then
			bad "24: $tag inherited a dangerous variable: $(grep -E '^(LD_PRELOAD|LD_AUDIT|LD_LIBRARY_PATH|ENV|BASH_ENV|BASHOPTS|SHELLOPTS|CDPATH|IFS|PYTHONPATH|SANE_TEST_INHERITED)=' "$file" | tr '\n' ' ')"
		else
			ok "24: $tag env has no inherited dangerous variable"
		fi
	}
	check_service_env "dropped" "$ROOT/var/env-drop.out" "/home/svcuser" "svcuser"
	check_service_env "root" "$ROOT/var/env-root.out" "/root" "root"

	if [ -f "$ROOT/var/shell.out" ] && grep -qx 'ok' "$ROOT/var/shell.out" && grep -qx 'a b' "$ROOT/var/shell.out"; then
		ok "24: /bin/sh -c still expands variables, redirects and pipes"
	else
		bad "24: /bin/sh -c behaviour changed: '$(cat "$ROOT/var/shell.out" 2>/dev/null || printf missing)'"
	fi
fi

# --------------------------------------------------------------- scenario 25
# Config files are validated through the ALREADY OPEN fd (fstat), before any
# parsing: regular file, expected owner, not group/world writable. The path is
# never re-checked after open, so a concurrent replacement cannot swap it.
printf '\n== 25. config file validation by fd: regular, owned, not group/world-writable ==\n'

# Helper: run ninit on a bad config and require supervised rescue + reason.
run_cfg_reject() {
	tag=$1
	pattern=$2
	run_init
	if wait_for 'rescue mode'; then
		ok "$tag: rescue mode entered"
	else
		bad "$tag: rescue mode NOT entered"
	fi
	check "$tag: rejection reason logged" "$pattern"
	check_absent "$tag: boot did not continue" 'main loop ready'
	init_pid=$(find_init_pid || true)
	INIT_PID="${init_pid:-}"
	stop_init
}

start_root cfgstat-valid
printf 'ok:once:true\n' > "$ROOT/etc/init.conf"
# ninit runs as root under $SUDO: the valid fixture must be root-owned 0644
# even when the suite itself is started by a non-root user.
$SUDO chown 0:0 "$ROOT/etc/init.conf"
$SUDO chmod 0644 "$ROOT/etc/init.conf"
run_init
if wait_for 'main loop ready'; then
	ok "25a valid root-owned 0644 config accepted"
else
	bad "25a valid root-owned 0644 config rejected"
	sed 's/^/  | /' "$LOG"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

start_root cfgstat-nonroot
printf 'ok:once:true\n' > "$ROOT/etc/init.conf"
$SUDO chown 12345:12345 "$ROOT/etc/init.conf"
run_cfg_reject "25b non-root-owned" 'owned by uid 12345'

start_root cfgstat-groupw
printf 'ok:once:true\n' > "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
chmod 0664 "$ROOT/etc/init.conf"
run_cfg_reject "25c group-writable" 'group/world-writable'

start_root cfgstat-worldw
printf 'ok:once:true\n' > "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
chmod 0666 "$ROOT/etc/init.conf"
run_cfg_reject "25d world-writable" 'group/world-writable'

start_root cfgstat-nonreg
mv "$ROOT/etc/init.conf" "$ROOT/etc/init.conf.regular" 2>/dev/null || true
mkdir "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
run_cfg_reject "25e non-regular file" 'not a regular file'

start_root fstabstat
mkdir -p "$ROOT/mnt"
printf 'tmpfs /mnt/x tmpfs size=1M 0 0\n' > "$ROOT/etc/fstab"
chmod 0666 "$ROOT/etc/fstab"
$SUDO chown 0:0 "$ROOT/etc/fstab"
printf 'ok:once:true\n' > "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
$SUDO chmod 0644 "$ROOT/etc/init.conf"
run_init
if wait_for 'main loop ready'; then
	ok "25f boot continues when only fstab is rejected"
else
	bad "25f boot did not continue without a usable fstab"
fi
check "25f fstab rejection reason logged" '/etc/fstab is group/world-writable'
check_absent "25f rejected fstab entry not mounted" 'mount tmpfs -> /mnt/x'
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

# --------------------------------------------------------------- scenario 26
# Global cap/rotation for /var/log/ninit.log: a service flooding the shared
# log FIFO must not grow the file without bound; the previous generation is
# kept as ninit.log.1.
printf '\n== 26. global log cap and rotation for /var/log/ninit.log ==\n'
start_root logrotate
cp "$BUSYBOX" "$ROOT/bin/yes"
cp "$BUSYBOX" "$ROOT/bin/head"
printf 'flood:once:/bin/sh -c "yes yyyy | head -c 2500000"\n' > "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
$SUDO chmod 0644 "$ROOT/etc/init.conf"
run_init
wait_for 'flood .* exit status=0x0' || true
i=0
while [ "$i" -lt $((READY_TIMEOUT * 10)) ]; do
	if [ -f "$ROOT/var/log/ninit.log.1" ]; then
		s1=$(stat -c %s "$ROOT/var/log/ninit.log" 2>/dev/null || echo 0)
		sleep 0.2
		s2=$(stat -c %s "$ROOT/var/log/ninit.log" 2>/dev/null || echo 0)
		[ "$s1" = "$s2" ] && [ "$s1" -gt 0 ] && break
	fi
	sleep 0.2
	i=$((i + 1))
done
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

cur=$(stat -c %s "$ROOT/var/log/ninit.log" 2>/dev/null || echo 0)
old=$(stat -c %s "$ROOT/var/log/ninit.log.1" 2>/dev/null || echo 0)
if [ "$old" -gt 0 ]; then
	ok "26 rotation kept the previous generation (ninit.log.1 = $old bytes)"
else
	bad "26 rotation did not produce ninit.log.1"
fi
if [ "$cur" -le 1048576 ] && [ "$old" -le 1048576 ]; then
	ok "26 both log generations stayed within the 1 MiB cap (cur=$cur, old=$old)"
else
	bad "26 log generation exceeded the 1 MiB cap (cur=$cur, old=$old)"
fi
if grep -q 'yyyy' "$ROOT/var/log/ninit.log" 2>/dev/null || grep -q 'yyyy' "$ROOT/var/log/ninit.log.1" 2>/dev/null; then
	ok "26 flooded service output was still logged"
else
	bad "26 flooded service output was lost"
fi

# --------------------------------------------------------------- scenario 26b
# A persistently failing rotation must still bound the log. A directory at
# ninit.log.1 makes rename() fail with EISDIR on every attempt: the in-place
# truncate (or dropping the file sink) has to keep the file bounded anyway.
printf '\n== 26b. failed rotation still bounds /var/log/ninit.log ==\n'
start_root logrotatefail
cp "$BUSYBOX" "$ROOT/bin/yes"
cp "$BUSYBOX" "$ROOT/bin/head"
mkdir -p "$ROOT/var/log/ninit.log.1"
printf 'flood:once:/bin/sh -c "yes yyyy | head -c 2500000"\n' > "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
$SUDO chmod 0644 "$ROOT/etc/init.conf"
run_init
if wait_for 'flood .* exit status=0x0'; then
	ok "26b flood completed"
else
	bad "26b flood did not complete"
fi
sleep 1
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init
cur=$(stat -c %s "$ROOT/var/log/ninit.log" 2>/dev/null || echo 0)
if [ "$cur" -gt 0 ] && [ "$cur" -le 1048576 ]; then
	ok "26b log stayed bounded when rotation kept failing ($cur bytes)"
else
	bad "26b log missing or grew unbounded when rotation kept failing ($cur bytes)"
fi
# Both documented recovery outcomes are valid, but one of them must be visible:
# truncate-in-place in the log itself, or the sink being disabled on the console.
if grep -q 'log file truncated in place' "$ROOT/var/log/ninit.log" 2>/dev/null ||
	grep -q 'log rotation keeps failing, file log disabled' "$LOG" 2>/dev/null; then
	ok "26b failed rotation was exercised and recovered (documented outcome)"
else
	bad "26b no evidence that the failed-rotation recovery path ran"
fi

# --------------------------------------------------------------- scenario 27
# A refused log FIFO must not hang service startup. PID 1 rejects the FIFO
# (wrong owner), so the child must skip its blocking writer open and still exec
# (console fallback) instead of waiting forever for a reader.
printf '\n== 27. refused log FIFO does not hang service startup ==\n'
start_root logfifo-bad
# /run is mounted by ninit itself, which would hide a fixture created in the
# underlying directory. Mount the fixture tmpfs inside the private namespace
# first (try_mount skips an already mounted /run) and create the untrusted FIFO
# there, so the refusal path is really exercised.
INIT_PRE_CMD="mount -t tmpfs tmpfs '$ROOT/run' && mkfifo '$ROOT/run/log.fifo' && chown 65534:65534 '$ROOT/run/log.fifo' && "
printf 'ok:once:/bin/sh -c "echo ran > /var/ran.out"\n' > "$ROOT/etc/init.conf"
$SUDO chown 0:0 "$ROOT/etc/init.conf"
$SUDO chmod 0644 "$ROOT/etc/init.conf"
run_init
INIT_PRE_CMD=""
if wait_for 'main loop ready'; then
	ok "27: PID 1 reached the main loop with the log FIFO refused"
else
	bad "27: PID 1 did not reach the main loop"
fi
check "27: log FIFO refusal logged" '/run/log.fifo is not a trusted FIFO'
i=0
while [ "$i" -lt $((READY_TIMEOUT * 10)) ] && [ ! -f "$ROOT/var/ran.out" ]; do
	sleep 0.1
	i=$((i + 1))
done
if [ -f "$ROOT/var/ran.out" ]; then
	ok "27: service still started (child did not block on the refused FIFO)"
else
	bad "27: service never started (child blocked opening the refused FIFO)"
fi
init_pid=$(find_init_pid || true)
INIT_PID="${init_pid:-}"
stop_init

# --------------------------------------------------------------- summary
printf '\n== log 1a (dependency order) ==\n'
sed 's/^/  | /' "$LOG1"
printf '\n== log 1b (dense configuration; 63 service lines s2..s64 hidden) ==\n'
grep -vE "ninit: (started s[0-9]+ \(pid|cgroup: 's[0-9]+'|s[0-9]+ \(pid [0-9]+\) exit)" \
	"$LOG2" | sed 's/^/  | /'
printf '\n== log 2 (missing dependency) ==\n'
sed 's/^/  | /' "$LOG3"
printf '\n== log 2b (failed reliability recover) ==\n'
sed 's/^/  | /' "$LOG2B"
printf '\n== log 2c-timeout (on_fail=rescue timeout) ==\n'
sed 's/^/  | /' "$LOG2C_TO"
if [ -n "${LOG2D:-}" ] && [ -f "$LOG2D" ]; then
	printf '\n== log 2d (fork-retry exhaustion on_fail=rescue) ==\n'
	sed 's/^/  | /' "$LOG2D"
fi
if [ -n "${LOG2E:-}" ] && [ -f "$LOG2E" ]; then
	printf '\n== log 2e (respawn crash-loop on_fail=rescue) ==\n'
	sed 's/^/  | /' "$LOG2E"
fi
printf '\n== log 2b-rescue (unreachable chain dependency) ==\n'
sed 's/^/  | /' "$LOG2BR"
printf '\n== log 3a (/run/initctl: poweroff + reboot) ==\n'
sed 's/^/  | /' "$LOG4"
printf '\n== log 3b (/run/initctl: status + poweroff) ==\n'
sed 's/^/  | /' "$LOG5"
printf '\n== log 4a (unreadable config) ==\n'
sed 's/^/  | /' "$LOG6"
printf '\n== log 4b (dependency cycle) ==\n'
sed 's/^/  | /' "$LOG7"
printf '\n== log 5 (over-long string rejection) ==\n'
sed 's/^/  | /' "$LOG8"
printf '\n== log 6 (the 65th service) ==\n'
sed 's/^/  | /' "$LOG9"
printf '\n== log 7 (README dependency: logd -> net) ==\n'
sed 's/^/  | /' "$LOG10"
printf '\n== log 9 (line exceeds MAX_LINE) ==\n'
sed 's/^/  | /' "$LOG11"
printf '\n== log 10 (fstab option classification) ==\n'
sed 's/^/  | /' "$LOG12"
printf '\n== log 11 (EOF MAX_LINE limit) ==\n'
sed 's/^/  | /' "$LOG13"
printf '\n== log 11b (EOF MAX_LINE+1 limit) ==\n'
sed 's/^/  | /' "$LOG14"
printf '\n== log 12 (fstab: exec/suid/dev + user implications) ==\n'
sed 's/^/  | /' "$LOG15"
printf '\n== log 13 (fstab: recursive mkdir + bind rejected) ==\n'
sed 's/^/  | /' "$LOG16"
printf '\n== log 14 (fstab: octal escape + duplicate) ==\n'
sed 's/^/  | /' "$LOG17"
printf '\n== log 15 (privilege dropping) ==\n'
sed 's/^/  | /' "$LOG18"
printf '\n== log 16 (sane-ctl) ==\n'
sed 's/^/  | /' "$LOG19"
printf '\n== log 17 (sane-net) ==\n'
sed 's/^/  | /' "$LOG20"
printf '\n== log 18 (CRLF init.conf) ==\n'
sed 's/^/  | /' "$LOG21"
printf '\n== log 19 (CRLF fstab) ==\n'
sed 's/^/  | /' "$LOG22"
printf '\n== log 20 (unknown mode) ==\n'
sed 's/^/  | /' "$LOG23"
printf '\n== log 21 (group-only rejection) ==\n'
sed 's/^/  | /' "$LOG24"
printf '\n== log 22 (isolated uid-1000 initctl rejection) ==\n'
sed 's/^/  | /' "$LOG25"
printf '\n== log 23 (spm <-> ninit parity) ==\n'
sed 's/^/  | /' "$LOG26"
printf '\n== log 24 (PID 1 hardening: envp + no_new_privs) ==\n'
sed 's/^/  | /' "$LOG27"

if [ "$fail_count" -eq 0 ]; then
	printf '\nRESULT: PASS (all checks)\n'
else
	printf '\nRESULT: FAIL (%s checks)\n' "$fail_count"
	exit 1
fi
