#!/bin/sh
# scripts/test-reliability.sh -- Phase C reliability regression suite.
# Runs without root against a temporary target rootfs. No host state is touched.
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TOOL="$REPO_ROOT/scripts/sane-reliability"

PASS=0
FAIL=0
T=

pass() { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n' "$1" >&2; }

check() { desc=$1; shift; if "$@"; then pass "$desc"; else fail "$desc"; fi; }
expect_ok() { desc=$1; shift; if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi; }
expect_fail() { desc=$1; shift; if "$@" >/dev/null 2>&1; then fail "$desc"; else pass "$desc"; fi; }

base() {
	[ -n "$T" ] && rm -rf -- "$T"
	T=$(mktemp -d)
	mkdir -p "$T/etc" "$T/var/lib/spm/installed/demo" "$T/var/log"
	printf 'network:once:/bin/true\n' > "$T/etc/init.conf"
	printf '1.0.0\n' > "$T/var/lib/spm/installed/demo/version"
	chmod 0644 "$T/etc/init.conf"
}

cleanup() { [ -n "$T" ] && rm -rf -- "$T"; }
trap cleanup EXIT HUP INT TERM

run() { sh "$TOOL" --root "$T" "$@"; }

base

# --- init ------------------------------------------------------------------
expect_ok "init creates the reliability state" run init
check "snapshot dir exists" test -d "$T/var/lib/sane/reliability/snapshots"
check "staging dir exists" test -d "$T/var/lib/sane/reliability/staging"
check "log dir exists" test -d "$T/var/log/sane"
check "journal starts idle" sh -c "grep -q '^state=idle$' '$T/var/lib/sane/reliability/journal'"
expect_ok "init is idempotent" run init

# --- snapshot / list / verify ----------------------------------------------
expect_ok "snapshot with a valid tag" run snapshot baseline
check "snapshot dir created" test -d "$T/var/lib/sane/reliability/snapshots/baseline"
check "snapshot keeps manifest" test -f "$T/var/lib/sane/reliability/snapshots/baseline/manifest.sha256"
check "snapshot keeps meta" test -f "$T/var/lib/sane/reliability/snapshots/baseline/meta"
check "snapshot copies /etc/init.conf" sh -c \
	"cmp -s '$T/etc/init.conf' '$T/var/lib/sane/reliability/snapshots/baseline/etc/init.conf'"
check "snapshot copies spm DB" sh -c \
	"cmp -s '$T/var/lib/spm/installed/demo/version' '$T/var/lib/sane/reliability/snapshots/baseline/var/lib/spm/installed/demo/version'"
expect_ok "verify accepts an intact snapshot" run verify baseline
expect_fail "invalid tag rejected" run snapshot ../escape
# Give the traversal target a real snapshot: otherwise verify would fail with
# "no such snapshot" and never exercise the tag-grammar guard.
mkdir -p "$T/var/lib/sane/reliability"
cp -a "$T/var/lib/sane/reliability/snapshots/baseline" "$T/var/lib/sane/reliability/escape"
expect_fail "verify rejects an invalid tag" run verify ../escape
expect_fail "duplicate tag rejected" run snapshot baseline
expect_ok "force replaces an existing tag" run snapshot baseline --force

base
run init
run snapshot baseline
expect_ok "list prints the snapshot tag" sh -c "run() { sh '$TOOL' --root '$T' \"\$@\"; }; run list | grep -q baseline"
printf 'corrupted\n' > "$T/var/lib/sane/reliability/snapshots/baseline/etc/init.conf"
expect_fail "verify rejects a corrupted snapshot" run verify baseline

base
run init
expect_fail "verify unknown snapshot rejected" run verify missing

# --- rollback ---------------------------------------------------------------
base
run init
run snapshot golden
printf 'network:once:/bin/false\n' > "$T/etc/init.conf"
chmod 0600 "$T/etc/init.conf"
expect_ok "rollback restores a file" run rollback golden
check "rollback restored content" sh -c \
	"grep -q '^network:once:/bin/true$' '$T/etc/init.conf'"
check "rollback restored mode" test "$(stat -c %a "$T/etc/init.conf")" = 644
check "rollback journal records state" sh -c \
	"grep -q '^state=rolled-back$' '$T/var/lib/sane/reliability/journal'"
check "rollback made a safety snapshot" sh -c \
	"ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-rollback-* >/dev/null 2>&1"
expect_fail "rollback to unknown tag rejected" run rollback missing

base
run init
run snapshot broken
printf 'bad\n' > "$T/var/lib/sane/reliability/snapshots/broken/etc/init.conf"
expect_fail "rollback rejects a corrupted snapshot" run rollback broken

# --- upgrade / recover ------------------------------------------------------
base
run init
mkdir -p "$T/payload/etc"
printf 'network:once:/bin/sleep 5\n' > "$T/payload/etc/init.conf"
expect_fail "upgrade rejects payload without manifest" run upgrade "$T/payload"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_ok "upgrade with a valid payload" run upgrade "$T/payload"
check "upgrade committed the new file" sh -c \
	"grep -q '/bin/sleep 5' '$T/etc/init.conf'"
check "upgrade created a pre-upgrade snapshot" sh -c \
	"ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-upgrade-* >/dev/null 2>&1"
check "upgrade journal records done" sh -c \
	"grep -q '^state=done$' '$T/var/lib/sane/reliability/journal'"
expect_ok "recover is a no-op after a successful upgrade" run recover

base
run init
run snapshot before
printf 'network:once:/bin/false\n' > "$T/etc/init.conf"
printf 'state=in-progress\nsnapshot=before\n' > "$T/var/lib/sane/reliability/journal"
expect_ok "recover restores the recorded snapshot" run recover
check "recover restored content" sh -c \
	"grep -q '/bin/true' '$T/etc/init.conf'"
check "recover journal records recovered" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal'"

base
run init
run snapshot broken2
printf 'bad\n' > "$T/var/lib/sane/reliability/snapshots/broken2/etc/init.conf"
printf 'state=in-progress\nsnapshot=broken2\n' > "$T/var/lib/sane/reliability/journal"
expect_fail "recover rejects a corrupted snapshot" run recover

# --- network recovery -------------------------------------------------------
setup_net_recovery() {
	base
	run init
	mkdir -p "$T/bin"
	printf 'nameserver 1.1.1.1\n' > "$T/etc/resolv.conf.default"
	printf 'nameserver 192.0.2.1\n' > "$T/etc/resolv.conf"
	chmod 0600 "$T/etc/resolv.conf.default"
	: > "$T/net-recover.calls"
	cat > "$T/bin/sane-net" <<EOF
#!/bin/sh
printf 'sane-net %s SANE_ROOT=%s\n' "\$*" "\${SANE_ROOT:-}" >> '$T/net-recover.calls'
[ "\${SANE_ROOT:-}" = '$T' ] || exit 92
grep -q '^state=net-in-progress\$' '$T/var/lib/sane/reliability/journal' || exit 90
grep -q "^net-iface=\${2:-}\$" '$T/var/lib/sane/reliability/journal' || exit 93
: > '$T/network-saw-net-in-progress'
grep -q '^nameserver 1.1.1.1\$' '$T/etc/resolv.conf' || exit 91
case "\${1:-}" in
  reconnect) [ "\${NET_RECONNECT_FAIL:-0}" != 1 ] || exit 42 ;;
  check) [ "\${NET_CHECK_FAIL:-0}" != 1 ] || exit 43 ;;
  *) exit 44 ;;
esac
exit 0
EOF
	chmod 0755 "$T/bin/sane-net"
}

run_net_recover() {
	env PATH="$T/bin:$PATH" sh "$TOOL" --root "$T" net-recover "$@"
}

run_net_recover_fail() {
	env PATH="$T/bin:$PATH" NET_RECONNECT_FAIL=1 \
		sh "$TOOL" --root "$T" net-recover "$@"
}

run_net_recover_check_fail() {
	env PATH="$T/bin:$PATH" NET_CHECK_FAIL=1 \
		sh "$TOOL" --root "$T" net-recover "$@"
}

run_recover_with_net_stub() {
	env PATH="$T/bin:$PATH" sh "$TOOL" --root "$T" recover
}

setup_net_recovery
expect_ok "net-recover succeeds with default eth0" run_net_recover
check "net-recover restores the default resolver" sh -c \
	"cmp -s '$T/etc/resolv.conf' '$T/etc/resolv.conf.default'"
check "net-recover installs resolver with mode 0644" \
	test "$(stat -c %a "$T/etc/resolv.conf")" = 644
check "net-recover leaves journal recovered with interface" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "net-recover records net-in-progress before network calls" \
	test -f "$T/network-saw-net-in-progress"
check "net-recover reconnects then checks with target SANE_ROOT" sh -c \
	"sed -n '1p' '$T/net-recover.calls' | grep -qx 'sane-net reconnect eth0 SANE_ROOT=$T' && sed -n '2p' '$T/net-recover.calls' | grep -qx 'sane-net check eth0 SANE_ROOT=$T' && test \"\$(wc -l < '$T/net-recover.calls')\" -eq 2"
check "net-recover logs successful recovery" sh -c \
	"grep -q ' INFO .*recover' '$T/var/log/sane/reliability.log'"

setup_net_recovery
expect_ok "net-recover accepts an explicit interface" run_net_recover --iface wlan1
check "net-recover forwards the explicit interface to both calls" sh -c \
	"grep -qx 'sane-net reconnect wlan1 SANE_ROOT=$T' '$T/net-recover.calls' && grep -qx 'sane-net check wlan1 SANE_ROOT=$T' '$T/net-recover.calls'"
check "net-recover preserves explicit interface in recovered journal" \
	grep -q '^net-iface=wlan1$' "$T/var/lib/sane/reliability/journal"

setup_net_recovery
printf 'state=in-progress\n' > "$T/var/lib/sane/reliability/journal"
expect_ok "recover migrates a tagless legacy journal to eth0" \
	run_recover_with_net_stub
check "legacy migration records recovered default interface" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal' && ! grep -q '^snapshot=' '$T/var/lib/sane/reliability/journal'"
check "legacy migration logs a WARN and uses default network calls" sh -c \
	"grep -q ' WARN .*legacy.*eth0' '$T/var/log/sane/reliability.log' && grep -qx 'sane-net reconnect eth0 SANE_ROOT=$T' '$T/net-recover.calls' && grep -qx 'sane-net check eth0 SANE_ROOT=$T' '$T/net-recover.calls'"
check "legacy empty net-iface logs the explicit defaulting WARN" \
	grep -q ' WARN legacy journal missing net-iface, defaulting to eth0' "$T/var/log/sane/reliability.log"
check "legacy migration never creates a snapshot" \
	sh -c "test -z \"\$(ls -A '$T/var/lib/sane/reliability/snapshots')\""

setup_net_recovery
printf 'state=in-progress\nnet-iface=wlan7\n' > "$T/var/lib/sane/reliability/journal"
expect_ok "recover honors a legacy recorded interface" run_recover_with_net_stub
check "legacy interface migration finishes recovered" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=wlan7$' '$T/var/lib/sane/reliability/journal'"
check "legacy interface migration reconnects and checks recorded iface" sh -c \
	"grep -qx 'sane-net reconnect wlan7 SANE_ROOT=$T' '$T/net-recover.calls' && grep -qx 'sane-net check wlan7 SANE_ROOT=$T' '$T/net-recover.calls'"
check "legacy recorded interface does not log the defaulting WARN" \
	sh -c "! grep -q 'legacy journal missing net-iface' '$T/var/log/sane/reliability.log'"

setup_net_recovery
expect_fail "net-recover fails closed when reconnect fails" run_net_recover_fail
check "failed reconnect leaves network journal and interface" sh -c \
	"grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "failed reconnect still restores the default resolver" sh -c \
	"cmp -s '$T/etc/resolv.conf' '$T/etc/resolv.conf.default'"
check "failed reconnect logs an ERROR and skips check" sh -c \
	"grep -q ' ERROR .*reconnect.*eth0' '$T/var/log/sane/reliability.log' && ! grep -q '^sane-net check ' '$T/net-recover.calls'"
expect_ok "recover retries interrupted reconnect without a snapshot" \
	run_recover_with_net_stub
check "recover finishes reconnect retry with recovered interface" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "recover reruns reconnect and then check" sh -c \
	"test \"\$(grep -c '^sane-net reconnect eth0 SANE_ROOT=$T$' '$T/net-recover.calls')\" -eq 2 && test \"\$(grep -c '^sane-net check eth0 SANE_ROOT=$T$' '$T/net-recover.calls')\" -eq 1"

setup_net_recovery
expect_fail "net-recover fails closed when check fails" \
	run_net_recover_check_fail --iface wlan9
check "failed check leaves network journal with retry interface" sh -c \
	"grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=wlan9$' '$T/var/lib/sane/reliability/journal'"
check "failed check logs ERROR without marking recovered" sh -c \
	"grep -q ' ERROR .*check.*wlan9' '$T/var/log/sane/reliability.log' && ! grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal'"
expect_ok "recover retries the recorded interface after check failure" \
	run_recover_with_net_stub
check "recover after check failure records recovered interface" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=wlan9$' '$T/var/lib/sane/reliability/journal'"
check "recover after check failure repeats reconnect and check" sh -c \
	"test \"\$(grep -c '^sane-net reconnect wlan9 SANE_ROOT=$T$' '$T/net-recover.calls')\" -eq 2 && test \"\$(grep -c '^sane-net check wlan9 SANE_ROOT=$T$' '$T/net-recover.calls')\" -eq 2"
check "interrupted network recovery has no snapshot tag" \
	sh -c "! grep -q '^snapshot=' '$T/var/lib/sane/reliability/journal'"

setup_net_recovery
rm -f "$T/etc/resolv.conf.default"
expect_fail "net-recover rejects a missing default resolver" run_net_recover
check "missing resolver leaves current resolver unchanged" sh -c \
	"grep -q '^nameserver 192.0.2.1$' '$T/etc/resolv.conf'"
check "missing resolver leaves network journal and interface" sh -c \
	"grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "missing resolver logs an ERROR and skips network calls" sh -c \
	"grep -q ' ERROR ' '$T/var/log/sane/reliability.log' && test ! -s '$T/net-recover.calls'"

setup_net_recovery
expect_fail "net-recover rejects an unsafe interface" run_net_recover --iface bad/iface
check "invalid interface has no recovery side effects" sh -c \
	"grep -q '^state=idle$' '$T/var/lib/sane/reliability/journal' && test ! -s '$T/net-recover.calls'"
expect_fail "net-recover rejects unknown options" run_net_recover --force
printf 'state=net-in-progress\n' > "$T/var/lib/sane/reliability/journal"
expect_fail "recover rejects a missing network interface" \
	run_recover_with_net_stub
check "missing network interface stays safe and unrecovered" sh -c \
	"test ! -s '$T/net-recover.calls' && grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal'"
printf 'state=net-in-progress\nnet-iface=bad/iface\n' > "$T/var/lib/sane/reliability/journal"
expect_fail "recover rejects an invalid recorded network interface" \
	run_recover_with_net_stub
check "invalid recovery interface has no network calls" test ! -s "$T/net-recover.calls"

# --- Invalid DNS must block recovery (strict stub check) --------------------
setup_invalid_dns_recovery() {
	base
	run init
	mkdir -p "$T/bin"
	printf 'nameserver 1.1.1.1\n' > "$T/etc/resolv.conf.default"
	printf 'nameserver 192.0.2.1\n' > "$T/etc/resolv.conf"
	: > "$T/net-recover.calls"
	cat > "$T/bin/sane-net" <<EOF
#!/bin/sh
printf 'sane-net %s SANE_ROOT=%s\n' "\$*" "\${SANE_ROOT:-}" >> '$T/net-recover.calls'
[ "\${SANE_ROOT:-}" = '$T' ] || exit 92
valid_ip() {
  case "\$1" in
    *:*) return 0 ;;
  esac
  set -- \$(printf '%s' "\$1" | tr '.' ' ')
  [ "\$#" -eq 4 ] || return 1
  for o in "\$@"; do
    case "\$o" in ''|*[!0-9]*) return 1 ;; esac
    [ "\$o" -le 255 ] || return 1
  done
  return 0
}
case "\${1:-}" in
  reconnect) exit 0 ;;
  check)
    [ -f '$T/etc/resolv.conf' ] || exit 1
    found=0
    while IFS= read -r line; do
      case "\$line" in
        'nameserver '*)
          ns=\${line#nameserver }
          found=1
          valid_ip "\$ns" || exit 1
          ;;
      esac
    done < '$T/etc/resolv.conf'
    [ "\$found" -eq 1 ] || exit 1
    exit 0
    ;;
  *) exit 44 ;;
esac
EOF
	chmod 0755 "$T/bin/sane-net"
}

setup_invalid_dns_recovery
printf 'nameserver not-an-ip\n' > "$T/etc/resolv.conf.default"
expect_fail "net-recover blocks recovery on an invalid DNS hostname" run_net_recover
check "invalid DNS hostname leaves net-in-progress journal" sh -c \
	"grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "invalid DNS hostname logs ERROR and never writes recovered" sh -c \
	"grep -q ' ERROR .*check.*eth0' '$T/var/log/sane/reliability.log' && ! grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal'"

setup_invalid_dns_recovery
printf 'nameserver 999.1.1.1\n' > "$T/etc/resolv.conf.default"
expect_fail "net-recover blocks recovery on a malformed IPv4 nameserver" run_net_recover
check "malformed IPv4 leaves net-in-progress journal" sh -c \
	"grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "malformed IPv4 logs ERROR and never writes recovered" sh -c \
	"grep -q ' ERROR .*check.*eth0' '$T/var/log/sane/reliability.log' && ! grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal'"

# --- Real sane-net and udhcpc event integration -----------------------------
# Only ip, udhcpc and sleep are stubs. sane-net and default.script are real.
DHCP_SCRIPT_SOURCE="$REPO_ROOT/packages/busybox/x/usr/share/udhcpc/default.script"
setup_real_net_recovery() {
	base
	run init
	mkdir -p "$T/realbin" "$T/usr/share/udhcpc"
	printf 'nameserver 1.1.1.1\n' > "$T/etc/resolv.conf.default"
	printf 'nameserver 192.0.2.10\n' > "$T/etc/resolv.conf"
	: > "$T/real-network.calls"
	printf 'no\n' > "$T/dhcp-address-present"
	printf 'no\n' > "$T/dhcp-route-present"
	ln -s "$REPO_ROOT/packages/ninit/x/usr/bin/sane-net" "$T/realbin/sane-net"
	ln -s "$DHCP_SCRIPT_SOURCE" "$T/usr/share/udhcpc/default.script"
	cat > "$T/realbin/ip" <<EOF
#!/bin/sh
printf 'ip %s\n' "\$*" >> '$T/real-network.calls'
case "\$*" in
  'link show dev eth0')
    printf '2: eth0: <BROADCAST,MULTICAST,UP> state UP mode DEFAULT\n' ;;
  'link set eth0 up') ;;
  'addr flush dev eth0')
    printf 'no\n' > '$T/dhcp-address-present' ;;
  'addr add 198.51.100.20/24 dev eth0')
    printf 'yes\n' > '$T/dhcp-address-present' ;;
  '-4 addr show dev eth0 scope global')
    [ "\$(cat '$T/dhcp-address-present')" = yes ] || exit 1
    printf '    inet 198.51.100.20/24 brd 198.51.100.255 scope global eth0\n' ;;
  'route add default via 198.51.100.1 dev eth0')
    printf 'yes\n' > '$T/dhcp-route-present' ;;
  'route show default dev eth0')
    [ "\$(cat '$T/dhcp-route-present')" = yes ] || exit 1
    printf 'default via 198.51.100.1 dev eth0\n' ;;
  *) exit 1 ;;
esac
exit 0
EOF
	cat > "$T/realbin/udhcpc" <<EOF
#!/bin/sh
printf 'udhcpc %s\n' "\$*" >> '$T/real-network.calls'
script=
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -s) [ "\$#" -ge 2 ] || exit 31; script=\$2; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "\$script" ] || exit 32
[ "\$script" = '$T/usr/share/udhcpc/default.script' ] || exit 33
[ -f "\$script" ] || exit 34
[ "\${SANE_ROOT:-}" = '$T' ] || exit 35
env SANE_ROOT='$T' interface=eth0 ip=198.51.100.20 mask=24 \
  router=198.51.100.1 dns="\${DHCP_LEASE_DNS:-9.9.9.9 1.0.0.1}" domain=lease.test \
  sh "\$script" bound
EOF
	cat > "$T/realbin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod 0755 "$T/realbin/ip" "$T/realbin/udhcpc" "$T/realbin/sleep"
}

require_root_aware_dhcp() {
	# Fail safely if either real script can still resolve host /etc paths.
	grep -q 'SANE_ROOT' "$REPO_ROOT/packages/ninit/x/usr/bin/sane-net" && \
		grep -Eq 'RESOLV=.*ROOT|RESOLV=.*root' \
			"$REPO_ROOT/packages/ninit/x/usr/bin/sane-net" && \
		grep -q 'SANE_ROOT' "$DHCP_SCRIPT_SOURCE" && \
		grep -Eq 'RESOLV_CONF=.*ROOT|RESOLV_CONF=.*root' "$DHCP_SCRIPT_SOURCE" || {
		printf '%s\n' 'real networking lacks SANE_ROOT resolver support' >&2
		return 1
	}
}

run_real_net_recovery() {
	require_root_aware_dhcp || return 1
	env PATH="$T/realbin:$PATH" sh "$TOOL" --root "$T" net-recover
}

run_real_dhcp_deconfig() {
	require_root_aware_dhcp || return 1
	env PATH="$T/realbin:$PATH" SANE_ROOT="$T" interface=eth0 \
		sh "$T/usr/share/udhcpc/default.script" deconfig
}

setup_real_net_recovery
HOST_RESOLV_BEFORE=$(sha256sum /etc/resolv.conf)
expect_ok "real reconnect invokes default.script for a DHCP lease" \
	run_real_net_recovery
HOST_RESOLV_AFTER_BOUND=$(sha256sum /etc/resolv.conf)
check "real DHCP bound leaves host resolver checksum unchanged" \
	test "$HOST_RESOLV_BEFORE" = "$HOST_RESOLV_AFTER_BOUND"
check "real udhcpc parses and invokes the root-aware event script" \
	grep -q -- "-s $T/usr/share/udhcpc/default.script" "$T/real-network.calls"
check "real DHCP bound writes both lease nameservers" sh -c \
	"grep -q '^nameserver 9.9.9.9$' '$T/etc/resolv.conf' && grep -q '^nameserver 1.0.0.1$' '$T/etc/resolv.conf'"
check "real DHCP bound writes lease domain and removes old resolver" sh -c \
	"grep -q '^domain lease.test$' '$T/etc/resolv.conf' && ! grep -q '192.0.2.10' '$T/etc/resolv.conf'"
check "real event script performs temp-root address and route mutations" sh -c \
	"grep -qx 'ip addr add 198.51.100.20/24 dev eth0' '$T/real-network.calls' && grep -qx 'ip route add default via 198.51.100.1 dev eth0' '$T/real-network.calls'"
check "real post-check requires IPv4 on the requested interface twice" sh -c \
	"test \"\$(grep -cx 'ip -4 addr show dev eth0 scope global' '$T/real-network.calls')\" -ge 2"
check "real post-check uses per-interface default route twice" sh -c \
	"test \"\$(grep -cx 'ip route show default dev eth0' '$T/real-network.calls')\" -ge 2"
check "real integration never uses a bare route query" \
	sh -c "! grep -qx 'ip route show' '$T/real-network.calls'"
check "real integration recovered the expected interface" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
expect_ok "real default.script deconfig succeeds" run_real_dhcp_deconfig
check "real deconfig restores target default resolver" \
	sh -c "cmp -s '$T/etc/resolv.conf' '$T/etc/resolv.conf.default'"
check "real deconfig flushes the leased address in temp state" \
	grep -q '^no$' "$T/dhcp-address-present"
HOST_RESOLV_AFTER_DECONFIG=$(sha256sum /etc/resolv.conf)
check "bound and deconfig leave host resolver checksum unchanged" \
	test "$HOST_RESOLV_BEFORE" = "$HOST_RESOLV_AFTER_DECONFIG"

# Real integration: an invalid DNS lease must not be marked recovered.
# This stays RED until sane-net check validates nameservers as real IP addresses.
run_real_net_recovery_invalid_dns() {
	require_root_aware_dhcp || return 1
	env DHCP_LEASE_DNS='not-an-ip' PATH="$T/realbin:$PATH" \
		sh "$TOOL" --root "$T" net-recover
}

setup_real_net_recovery
printf 'nameserver not-an-ip\n' > "$T/etc/resolv.conf.default"
HOST_RESOLV_BEFORE_INVALID=$(sha256sum /etc/resolv.conf)
expect_fail "real sane-net check rejects an invalid DNS lease" \
	run_real_net_recovery_invalid_dns
check "invalid DNS lease leaves net-in-progress journal" sh -c \
	"grep -q '^state=net-in-progress$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "invalid DNS lease logs ERROR and never writes recovered" sh -c \
	"grep -q ' ERROR ' '$T/var/log/sane/reliability.log' && ! grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal'"
HOST_RESOLV_AFTER_INVALID=$(sha256sum /etc/resolv.conf)
check "invalid DNS integration leaves host resolver checksum unchanged" \
	test "$HOST_RESOLV_BEFORE_INVALID" = "$HOST_RESOLV_AFTER_INVALID"

# --- logging ---------------------------------------------------------------
base
run init
expect_ok "log writes an INFO entry" run log INFO "upgrade started"
check "log line has timestamp and level" sh -c \
	"grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T.* INFO upgrade started$' '$T/var/log/sane/reliability.log'"
expect_fail "log rejects an invalid level" run log VERBOSE "nope"
expect_fail "log rejects an empty message" run log INFO ""

base
run init
dd if=/dev/zero bs=1024 count=64 2>/dev/null | tr '\0' 'x' > "$T/var/log/sane/reliability.log"
expect_ok "log rotates an oversized file" run log INFO "after rotation"
check "rotated log exists" test -f "$T/var/log/sane/reliability.log.1"
check "current log only has the new entry" test "$(wc -l < "$T/var/log/sane/reliability.log")" = 1

# --- backup / restore -------------------------------------------------------
base
run init
run snapshot keepme
expect_ok "backup creates an archive" run backup "$T/backup.tar.gz"
check "archive is non-empty" test -s "$T/backup.tar.gz"
expect_fail "backup refuses to overwrite by default" run backup "$T/backup.tar.gz"
expect_ok "backup --force overwrites" run backup "$T/backup.tar.gz" --force

base
expect_fail "restore rejects a missing archive" run restore "$T/nope.tar.gz"

base
run init
run snapshot keepme
run backup "$T/backup.tar.gz"
T2=$(mktemp -d)
mkdir -p "$T2/etc"
expect_ok "restore into a fresh root" sh -c \
	"sh '$TOOL' --root '$T2' restore '$T/backup.tar.gz'"
check "restore brings back the snapshot" test -d \
	"$T2/var/lib/sane/reliability/snapshots/keepme"
check "restore brings back the log dir" test -d "$T2/var/log/sane"
rm -rf -- "$T2"

# --- security / fail-closed regressions ------------------------------------
# A manifest path must never escape the target root.
base
run init
mkdir -p "$T/payload"
OUT=$(mktemp "$(dirname "$T")/sane-rel-escape.XXXXXX")
name=${OUT##*/}
printf 'pwned\n' > "$T/$name"
printf '%s  ./../%s\n' "$(sha256sum "$T/$name" | cut -d' ' -f1)" "$name" > "$T/payload/manifest.sha256"
printf 'sentinel\n' > "$OUT"
expect_fail "upgrade rejects traversal path in payload manifest" run upgrade "$T/payload"
check "upgrade did not overwrite a file outside the target root" sh -c \
	"grep -q '^sentinel$' '$OUT'"
rm -f "$OUT"

base
run init
run snapshot baseline
OUT=$(mktemp "$(dirname "$T")/sane-rel-escape.XXXXXX")
name=${OUT##*/}
printf 'pwned\n' > "$T/var/lib/sane/reliability/$name"
printf '%s  ./../%s\n' \
	"$(sha256sum "$T/var/lib/sane/reliability/$name" | cut -d' ' -f1)" \
	"$name" > "$T/var/lib/sane/reliability/snapshots/baseline/manifest.sha256"
printf 'sentinel\n' > "$OUT"
expect_fail "verify rejects traversal path in snapshot manifest" run verify baseline
expect_fail "rollback rejects traversal path in snapshot manifest" run rollback baseline
check "rollback did not overwrite a file outside the target root" sh -c \
	"grep -q '^sentinel$' '$OUT'"
rm -f "$OUT"

# NUL-delimited manifest: filenames with spaces must survive.
base
run init
printf 'spaced\n' > "$T/var/lib/spm/installed/demo/has space.txt"
expect_ok "snapshot handles filenames with spaces" run snapshot spaced
expect_ok "verify handles filenames with spaces" run verify spaced

# Archive validation: unsafe members are rejected before extraction.
base
run init
run snapshot keepme
mkdir -p "$T/evil/var/lib/sane/reliability/snapshots" "$T/evil/var/log/sane"
ln -s /etc/passwd "$T/evil/var/lib/sane/reliability/snapshots/absolute"
printf 'log\n' > "$T/evil/var/log/sane/reliability.log"
tar -czf "$T/evil.tar.gz" -C "$T/evil" var
expect_fail "restore rejects an absolute symlink in the archive" run restore "$T/evil.tar.gz"
check "absolute symlink was not installed" test ! -L \
	"$T/var/lib/sane/reliability/snapshots/absolute"
python3 - "$T/traversal.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    data = b'pwned\n'
    info = tarfile.TarInfo('var/lib/sane/reliability/snapshots/../../../escape.txt')
    info.size = len(data)
    tf.addfile(info, io.BytesIO(data))
PY
expect_fail "restore rejects a traversal member in the archive" run restore "$T/traversal.tar.gz"

# --- Restore hardening: journal trust + symlink chain containment -----------
# (a) An archive captured mid-upgrade carries state=in-progress + snapshot=X.
# Restore must force the journal to idle (state only) so the next recover
# cannot roll the freshly restored state back to X.
base
run init
run snapshot archx
printf 'mutated-after-snapshot\n' > "$T/etc/init.conf"
printf 'state=in-progress\nsnapshot=archx\n' > "$T/var/lib/sane/reliability/journal"
run backup "$T/inprogress.tar.gz"
T2=$(mktemp -d)
mkdir -p "$T2/etc"
printf 't2-original\n' > "$T2/etc/init.conf"
expect_ok "restore forces an archived in-progress journal to idle" sh -c \
	"sh '$TOOL' --root '$T2' restore '$T/inprogress.tar.gz'"
check "restored journal is idle without snapshot tag or interface" sh -c \
	"grep -q '^state=idle$' '$T2/var/lib/sane/reliability/journal' && ! grep -q '^snapshot=' '$T2/var/lib/sane/reliability/journal' && ! grep -q '^net-iface=' '$T2/var/lib/sane/reliability/journal'"
check "restore brings the archived snapshot itself" test -d \
	"$T2/var/lib/sane/reliability/snapshots/archx"
expect_ok "recover after restore is a no-op" sh -c \
	"sh '$TOOL' --root '$T2' recover"
check "no-op recover leaves the target file untouched" \
	grep -q '^t2-original$' "$T2/etc/init.conf"
check "no-op recover keeps the journal idle" \
	grep -q '^state=idle$' "$T2/var/lib/sane/reliability/journal"
check "archived snapshot was never applied after restore" sh -c \
	"! grep -q 'recovered from interrupted upgrade' '$T2/var/log/sane/reliability.log' && ! grep -q 'rollback to' '$T2/var/log/sane/reliability.log'"
rm -rf -- "$T2"

# (b) A relative symlink chain that escapes the staging root must be rejected
# with a specific reason, and nothing may be installed over existing state.
base
run init
run snapshot existing
mkdir -p "$T/evil/var/lib/sane/reliability/snapshots" "$T/evil/var/log/sane"
ln -s b "$T/evil/var/a"
ln -s ../../outside "$T/evil/var/b"
printf 'log\n' > "$T/evil/var/log/sane/reliability.log"
tar -czf "$T/evil-chain.tar.gz" -C "$T/evil" var
: > "$T/restore.err"
find "$T" -mindepth 1 ! -name before.list ! -name after.list | LC_ALL=C sort > "$T/before.list"
if sh "$TOOL" --root "$T" restore "$T/evil-chain.tar.gz" 2>"$T/restore.err"; then
	fail "restore rejects an escaping relative symlink chain"
else
	pass "restore rejects an escaping relative symlink chain"
fi
check "escaping chain rejection names the symlink chain reason" \
	grep -q 'unsafe symlink chain in archive' "$T/restore.err"
find "$T" -mindepth 1 ! -name before.list ! -name after.list | LC_ALL=C sort > "$T/after.list"
check "rejected chain restore installed nothing and kept existing state" \
	cmp -s "$T/before.list" "$T/after.list"
check "rejected chain restore left the journal idle" \
	grep -q '^state=idle$' "$T/var/lib/sane/reliability/journal"

# (c) An internal relative chain (including '..' that stays inside the staging
# root after normalization) inside a manifest-verified snapshot must be accepted.
base
mkdir -p "$T/good/var/lib/sane/reliability/snapshots/chain/sub" "$T/good/var/log/sane"
ln -s sub/b "$T/good/var/lib/sane/reliability/snapshots/chain/a"
ln -s ../c "$T/good/var/lib/sane/reliability/snapshots/chain/sub/b"
printf 'internal-payload\n' > "$T/good/var/lib/sane/reliability/snapshots/chain/c"
(cd "$T/good/var/lib/sane/reliability/snapshots/chain" && sha256sum c > manifest.sha256)
printf 'log\n' > "$T/good/var/log/sane/reliability.log"
tar -czf "$T/internal-chain.tar.gz" -C "$T/good" var
T2=$(mktemp -d)
expect_ok "restore accepts an internal relative symlink chain" sh -c \
	"sh '$TOOL' --root '$T2' restore '$T/internal-chain.tar.gz'"
check "internal chain symlinks installed with targets preserved" sh -c \
	"test -L '$T2/var/lib/sane/reliability/snapshots/chain/a' && test -L '$T2/var/lib/sane/reliability/snapshots/chain/sub/b' && [ \"\$(readlink '$T2/var/lib/sane/reliability/snapshots/chain/a')\" = sub/b ] && [ \"\$(readlink '$T2/var/lib/sane/reliability/snapshots/chain/sub/b')\" = ../c ]"
check "internal chain final file installed" \
	grep -q '^internal-payload$' "$T2/var/lib/sane/reliability/snapshots/chain/c"
check "internal chain restore ends with an idle journal" \
	grep -q '^state=idle$' "$T2/var/lib/sane/reliability/journal"
rm -rf -- "$T2"

# Force replacement must not destroy the old snapshot before the new one is in place.
base
run init
run snapshot old
printf 'new\n' > "$T/etc/init.conf"
expect_ok "snapshot --force replaces an existing tag" run snapshot old --force
check "forced snapshot holds the new content" sh -c \
	"grep -q '^new$' '$T/var/lib/sane/reliability/snapshots/old/etc/init.conf'"
check "force leaves no stale backup directories" sh -c \
	"! ls -d '$T/var/lib/sane/reliability/snapshots'/.old.* >/dev/null 2>&1"

# Two safety snapshots in the same second must get distinct tags.
base
run init
run snapshot golden
expect_ok "first rollback succeeds" run rollback golden
expect_ok "second rollback in the same second succeeds" run rollback golden
check "two distinct safety snapshots exist" sh -c \
	"[ \$(ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-rollback-* 2>/dev/null | wc -l) -ge 2 ]"

# --- P1-A: destination symlink containment ---------------------------------
# A payload/rollback destination must never traverse a symlink that resolves
# outside the target root. Internal-root symlinks remain allowed.
base
run init
OUTSIDE=$(mktemp -d)
rm -rf "$T/etc"
ln -s "$OUTSIDE" "$T/etc"
mkdir -p "$T/payload/etc"
printf 'pwned\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_fail "upgrade rejects a top-level etc symlink escaping root" run upgrade "$T/payload"
check "escaping etc symlink wrote nothing outside root" test ! -e "$OUTSIDE/init.conf"
rm -rf "$OUTSIDE"

base
run init
OUTSIDE=$(mktemp -d)
ln -s "$OUTSIDE" "$T/etc/sub"
mkdir -p "$T/payload/etc/sub"
printf 'pwned\n' > "$T/payload/etc/sub/file"
(cd "$T/payload" && sha256sum etc/sub/file > manifest.sha256)
expect_fail "upgrade rejects a nested symlink escaping root" run upgrade "$T/payload"
check "nested symlink escape wrote nothing outside root" test ! -e "$OUTSIDE/file"
rm -rf "$OUTSIDE"

base
run init
OUTSIDE=$(mktemp -d)
ln -s "$OUTSIDE" "$T/usr"
mkdir -p "$T/payload/usr/bin"
printf 'pwned\n' > "$T/payload/usr/bin/prog"
(cd "$T/payload" && sha256sum usr/bin/prog > manifest.sha256)
expect_fail "upgrade rejects a root-component symlink escaping root" run upgrade "$T/payload"
check "root-component symlink escape wrote nothing outside root" test ! -e "$OUTSIDE/bin"
rm -rf "$OUTSIDE"

base
run init
OUTSIDE=$(mktemp -d)
rm -rf "$T/etc"
ln -s "$OUTSIDE" "$T/mid"
ln -s mid "$T/etc"
mkdir -p "$T/payload/etc"
printf 'pwned\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_fail "upgrade rejects a symlink chain escaping root" run upgrade "$T/payload"
check "symlink chain escape wrote nothing outside root" test ! -e "$OUTSIDE/init.conf"
rm -rf "$OUTSIDE"

base
run init
run snapshot golden
OUTSIDE=$(mktemp -d)
rm -rf "$T/etc"
ln -s "$OUTSIDE" "$T/etc"
expect_fail "rollback rejects an escaping destination symlink" run rollback golden
check "rollback escape wrote nothing outside root" test ! -e "$OUTSIDE/init.conf"
rm -rf "$OUTSIDE"

base
run init
mkdir -p "$T/etc-real"
printf 'network:once:/bin/true\n' > "$T/etc-real/init.conf"
rm -rf "$T/etc"
ln -s etc-real "$T/etc"
mkdir -p "$T/payload/etc"
printf 'network:once:/bin/sleep 5\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_ok "upgrade allows an internal-root etc symlink" run upgrade "$T/payload"
check "internal-root symlink upgrade wrote through the link" sh -c \
	"grep -q '/bin/sleep 5' '$T/etc-real/init.conf'"

# --- P1-B: pre-upgrade snapshot completeness / new-files -------------------
pre_upgrade_tag() {
	ls "$T/var/lib/sane/reliability/snapshots" | grep '^auto-pre-upgrade-' | head -n1
}

base
run init
mkdir -p "$T/usr/bin"
printf 'old-prog\n' > "$T/usr/bin/prog"
mkdir -p "$T/payload/usr/bin"
printf 'new-prog\n' > "$T/payload/usr/bin/prog"
(cd "$T/payload" && sha256sum usr/bin/prog > manifest.sha256)
expect_ok "upgrade replaces a file outside STATE_FILES" run upgrade "$T/payload"
check "upgrade installed the new non-state file" grep -q '^new-prog$' "$T/usr/bin/prog"
expect_ok "rollback restores the replaced non-state file" run rollback "$(pre_upgrade_tag)"
check "rollback restored the old non-state content" grep -q '^old-prog$' "$T/usr/bin/prog"

base
run init
mkdir -p "$T/payload/usr/bin"
printf 'brand-new\n' > "$T/payload/usr/bin/newprog"
(cd "$T/payload" && sha256sum usr/bin/newprog > manifest.sha256)
expect_ok "upgrade adds a new file" run upgrade "$T/payload"
check "upgrade created the new file" test -f "$T/usr/bin/newprog"
check "pre-upgrade snapshot records the new file" sh -c \
	"grep -qx 'usr/bin/newprog' '$T/var/lib/sane/reliability/snapshots/$(pre_upgrade_tag)/new-files'"
expect_ok "rollback after adding a new file succeeds" run rollback "$(pre_upgrade_tag)"
check "rollback deleted the newly added file" test ! -e "$T/usr/bin/newprog"

base
run init
mkdir -p "$T/usr/bin"
printf 'old-prog\n' > "$T/usr/bin/prog"
mkdir -p "$T/payload/usr/bin"
printf 'new-prog\n' > "$T/payload/usr/bin/prog"
printf 'new-file\n' > "$T/payload/usr/bin/added"
(cd "$T/payload" && sha256sum usr/bin/prog usr/bin/added > manifest.sha256)
expect_ok "upgrade installs a replacement and a new file" run upgrade "$T/payload"
printf 'state=in-progress\nsnapshot=%s\n' "$(pre_upgrade_tag)" \
	> "$T/var/lib/sane/reliability/journal"
expect_ok "recover rolls back an interrupted upgrade" run recover
check "recover restored the replaced file" grep -q '^old-prog$' "$T/usr/bin/prog"
check "recover deleted the newly added file" test ! -e "$T/usr/bin/added"
check "recover journal records recovered" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal'"

base
run init
mkdir -p "$T/usr/bin"
printf 'old-prog\n' > "$T/usr/bin/prog"
printf 'blocker\n' > "$T/usr/local"
mkdir -p "$T/payload/usr/bin" "$T/payload/usr/local/bin"
printf 'new-prog\n' > "$T/payload/usr/bin/prog"
printf 'late\n' > "$T/payload/usr/local/bin/late"
(cd "$T/payload" && sha256sum usr/bin/prog usr/local/bin/late > manifest.sha256)
expect_fail "upgrade fails mid-transaction and auto-recovers" run upgrade "$T/payload"
check "mid-transaction failure restored the replaced file" grep -q '^old-prog$' "$T/usr/bin/prog"
check "mid-transaction failure left no partial new file" test ! -e "$T/usr/local/bin/late"

# --- P2-3: state lock + crash-window swap self-heal --------------------------
# Mutators serialize on mkdir "$STATE/lock" (pid file, 30s default timeout,
# SANE_RELIABILITY_LOCK_TIMEOUT override for tests). Stale locks (dead pid)
# are stolen atomically; every exit path must release the lock.
base
run init
mkdir -p "$T/var/lib/sane/reliability/lock"
sleep 300 &
HOLDER_PID=$!
printf '%s\n' "$HOLDER_PID" > "$T/var/lib/sane/reliability/lock/pid"
LOCK_START=$(date +%s)
if env SANE_RELIABILITY_LOCK_TIMEOUT=1 sh "$TOOL" --root "$T" snapshot contended 2>"$T/lock.err"; then
	fail "concurrent writer fails closed while a live pid holds the lock"
else
	pass "concurrent writer fails closed while a live pid holds the lock"
fi
LOCK_END=$(date +%s)
LOCK_ELAPSED=$((LOCK_END - LOCK_START))
check "lock timeout names the lock in stderr" \
	grep -q 'timed out waiting for reliability lock' "$T/lock.err"
check "lock wait is bounded by the override, not instant or 30s" \
	test "$LOCK_ELAPSED" -ge 1 -a "$LOCK_ELAPSED" -le 4
check "live holder lock is untouched" \
	grep -qx "$HOLDER_PID" "$T/var/lib/sane/reliability/lock/pid"
check "contended snapshot was not created" test ! -d \
	"$T/var/lib/sane/reliability/snapshots/contended"
kill "$HOLDER_PID" 2>/dev/null
wait "$HOLDER_PID" 2>/dev/null
rm -rf -- "$T/var/lib/sane/reliability/lock"
expect_ok "writer retries successfully after the lock is released" run snapshot contended
check "retry created the snapshot" test -d \
	"$T/var/lib/sane/reliability/snapshots/contended"
check "no lock remains after the retry" test ! -e "$T/var/lib/sane/reliability/lock"

base
run init
mkdir -p "$T/var/lib/sane/reliability/lock"
sleep 0 &
STALE_PID=$!
wait "$STALE_PID" 2>/dev/null
printf '%s\n' "$STALE_PID" > "$T/var/lib/sane/reliability/lock/pid"
expect_ok "stale lock with a dead pid is stolen" run snapshot stolen
check "stolen-lock snapshot created" test -d \
	"$T/var/lib/sane/reliability/snapshots/stolen"
check "no lock.stale residue after the steal" sh -c \
	"! ls -d '$T/var/lib/sane/reliability/lock.stale.'* >/dev/null 2>&1"
check "no lock remains after the stale steal" test ! -e "$T/var/lib/sane/reliability/lock"

base
run init
mkdir -p "$T/var/lib/sane/reliability/lock"
printf 'not-a-pid\n' > "$T/var/lib/sane/reliability/lock/pid"
expect_ok "stale lock with a garbage pid is stolen" run snapshot garbage
check "garbage-pid steal created the snapshot" test -d \
	"$T/var/lib/sane/reliability/snapshots/garbage"

base
run init
mkdir -p "$T/var/lib/sane/reliability/lock"
expect_ok "pidless crash lock is stolen after the grace window" run snapshot pidless
check "pidless steal created the snapshot" test -d \
	"$T/var/lib/sane/reliability/snapshots/pidless"
check "no lock remains after the pidless steal" test ! -e "$T/var/lib/sane/reliability/lock"

base
run init
run snapshot keep
mkdir -p "$T/payload/etc"
printf 'x\n' > "$T/payload/etc/init.conf"
printf '%s  ./etc/init.conf\n' \
	"0000000000000000000000000000000000000000000000000000000000000000" \
	> "$T/payload/manifest.sha256"
expect_fail "failed upgrade (integrity) rejects the payload" run upgrade "$T/payload"
check "no lock left after the failed upgrade" test ! -e "$T/var/lib/sane/reliability/lock"
expect_fail "failed rollback (unknown tag) rejects" run rollback missing
check "no lock left after the failed rollback" test ! -e "$T/var/lib/sane/reliability/lock"
expect_fail "failed restore (missing archive) rejects" run restore "$T/nope.tar.gz"
check "no lock left after the failed restore" test ! -e "$T/var/lib/sane/reliability/lock"
expect_fail "failed snapshot (invalid tag) rejects" run snapshot ../escape
check "no lock left after the failed snapshot" test ! -e "$T/var/lib/sane/reliability/lock"

# (a) Inject a failure between the two swap renames (mv shim ala spm test 28):
# the install rename fails once; the undo rename passes, old snapshot intact.
base
run init
printf 'original-content\n' > "$T/etc/init.conf"
run snapshot victim
printf 'new-content\n' > "$T/etc/init.conf"
mkdir -p "$T/bin"
REAL_MV=$(command -v mv)
cat > "$T/bin/mv" <<EOF
#!/bin/sh
src=\$1; last=""
for arg in "\$@"; do last=\$arg; done
case "\$src" in
*/.tmp.*)
	case "\$last" in
	"$T/var/lib/sane/reliability/snapshots/"*)
		if [ ! -f "$T/mv-fail.done" ]; then
			: > "$T/mv-fail.done"
			echo "injected mv failure" >&2
			exit 1
		fi ;;
	esac ;;
esac
exec "$REAL_MV" "\$@"
EOF
chmod 0755 "$T/bin/mv"
if env PATH="$T/bin:$PATH" sh "$TOOL" --root "$T" snapshot victim --force >"$T/mv.out" 2>&1; then
	fail "forced snapshot fails closed when the install rename fails"
else
	pass "forced snapshot fails closed when the install rename fails"
fi
check "mv fault injection actually fired (not vacuous)" test -f "$T/mv-fail.done"
check "old snapshot intact after the failed install rename" \
	grep -q '^original-content$' "$T/var/lib/sane/reliability/snapshots/victim/etc/init.conf"
check "no .old aside left after the undo rename" sh -c \
	"! ls -d '$T/var/lib/sane/reliability/snapshots/.old.'* >/dev/null 2>&1"
check "no lock left after the failed forced snapshot" test ! -e "$T/var/lib/sane/reliability/lock"

# (a2) Both install and undo renames fail: the deterministic .old.<tag> aside
# survives the crash window and the next lock-holding mutator heals it.
base
run init
printf 'original-content\n' > "$T/etc/init.conf"
run snapshot victim
printf 'new-content\n' > "$T/etc/init.conf"
mkdir -p "$T/bin"
REAL_MV=$(command -v mv)
cat > "$T/bin/mv" <<EOF
#!/bin/sh
last=""
for arg in "\$@"; do last=\$arg; done
case "\$last" in
"$T/var/lib/sane/reliability/snapshots/victim")
	echo "injected mv failure" >&2
	exit 1 ;;
esac
exec "$REAL_MV" "\$@"
EOF
chmod 0755 "$T/bin/mv"
expect_fail "forced snapshot dies when install and undo renames both fail" \
	env PATH="$T/bin:$PATH" sh "$TOOL" --root "$T" snapshot victim --force
check "crash window left the deterministic aside" test -d \
	"$T/var/lib/sane/reliability/snapshots/.old.victim"
check "crash window lost the live tag" test ! -d \
	"$T/var/lib/sane/reliability/snapshots/victim"
check "no lock left after the crash-window failure" test ! -e "$T/var/lib/sane/reliability/lock"
expect_ok "recover heals the interrupted swap (boot path)" run recover
check "heal restored the old snapshot content" \
	grep -q '^original-content$' "$T/var/lib/sane/reliability/snapshots/victim/etc/init.conf"
check "heal removed the aside" test ! -e \
	"$T/var/lib/sane/reliability/snapshots/.old.victim"

# (b) Manual crash state: .old.T present, T missing, orphan .tmp.* staging.
base
run init
run snapshot golden
mkdir -p "$T/var/lib/sane/reliability/snapshots/.tmp.orphan"
printf 'junk\n' > "$T/var/lib/sane/reliability/snapshots/.tmp.orphan/junk"
mv "$T/var/lib/sane/reliability/snapshots/golden" \
	"$T/var/lib/sane/reliability/snapshots/.old.golden"
expect_ok "recover heals a manual crash state" run recover
check "heal restored the missing tag from the aside" \
	grep -q '^network:once:/bin/true$' "$T/var/lib/sane/reliability/snapshots/golden/etc/init.conf"
check "heal removed the orphan staging dir" test ! -e \
	"$T/var/lib/sane/reliability/snapshots/.tmp.orphan"

# Redundant aside (install completed before the crash): heal discards it.
base
run init
run snapshot golden2
mkdir -p "$T/var/lib/sane/reliability/snapshots/.old.golden2"
printf 'stale-aside\n' > "$T/var/lib/sane/reliability/snapshots/.old.golden2/marker"
expect_ok "mutator discards a redundant aside when the tag exists" run snapshot trigger
check "redundant aside removed" test ! -e \
	"$T/var/lib/sane/reliability/snapshots/.old.golden2"
check "live tag untouched by the discard" test -d \
	"$T/var/lib/sane/reliability/snapshots/golden2"

# Every command takes the lock (round 1 F5-lock): list heals the crash aside
# exactly like a mutator, and releases the lock again on exit.
base
run init
run snapshot golden3
mv "$T/var/lib/sane/reliability/snapshots/golden3" \
	"$T/var/lib/sane/reliability/snapshots/.old.golden3"
expect_ok "list runs while a crash aside exists" run list
check "list heals the aside (every command takes the lock)" test ! -d \
	"$T/var/lib/sane/reliability/snapshots/.old.golden3"
check "list restored the tag via heal" test -d \
	"$T/var/lib/sane/reliability/snapshots/golden3"
check "list leaves no lock after exit" test ! -e "$T/var/lib/sane/reliability/lock"
expect_ok "snapshot still succeeds after list healed" run snapshot healtrigger
check "mutator heal kept golden3 restored" test -d \
	"$T/var/lib/sane/reliability/snapshots/golden3"

# Addendum: nested mutator path (recover -> cmd_net_recover) must not
# self-deadlock on the lock; it finishes well under the short override.
setup_net_recovery
printf 'state=net-in-progress\nnet-iface=eth0\n' > "$T/var/lib/sane/reliability/journal"
NEST_START=$(date +%s)
if env PATH="$T/bin:$PATH" SANE_RELIABILITY_LOCK_TIMEOUT=2 sh "$TOOL" --root "$T" recover >"$T/nested.out" 2>&1; then
	pass "nested recover under a short lock timeout avoids self-deadlock"
else
	fail "nested recover under a short lock timeout avoids self-deadlock"
fi
NEST_END=$(date +%s)
NEST_ELAPSED=$((NEST_END - NEST_START))
check "nested recover finished under the lock timeout" test "$NEST_ELAPSED" -lt 2
check "nested recover completed the network journal" sh -c \
	"grep -q '^state=recovered$' '$T/var/lib/sane/reliability/journal' && grep -q '^net-iface=eth0$' '$T/var/lib/sane/reliability/journal'"
check "nested recover left no lock" test ! -e "$T/var/lib/sane/reliability/lock"
check "nested path really ran reconnect and check" sh -c \
	"grep -qx 'sane-net reconnect eth0 SANE_ROOT=$T' '$T/net-recover.calls' && grep -qx 'sane-net check eth0 SANE_ROOT=$T' '$T/net-recover.calls'"

# --- P3a: upgrade self-state protection (D7) ---------------------------------
# Payload targets under var/lib/sane/reliability/ and usr/bin/sane-reliability
# are rejected with zero writes; internal snapshot extra-list stays unblocked.
base
run init
mkdir -p "$T/payload/etc" "$T/payload/var/lib/sane/reliability"
printf 'network:once:/bin/sleep 5\n' > "$T/payload/etc/init.conf"
printf 'pwned-journal\n' > "$T/payload/var/lib/sane/reliability/journal"
(cd "$T/payload" && sha256sum etc/init.conf var/lib/sane/reliability/journal > manifest.sha256)
if sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/self.err"; then
	fail "upgrade rejects payload targeting the reliability journal"
else
	pass "upgrade rejects payload targeting the reliability journal"
fi
check "self-state rejection names the protected path" \
	grep -q 'payload targets protected reliability state: var/lib/sane/reliability/journal' "$T/self.err"
check "self-state rejection wrote nothing (zero-write)" sh -c \
	"grep -q '^network:once:/bin/true$' '$T/etc/init.conf' && grep -q '^state=idle$' '$T/var/lib/sane/reliability/journal' && ! ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-upgrade-* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"

base
run init
mkdir -p "$T/usr/bin" "$T/payload/usr/bin"
printf 'original-tool\n' > "$T/usr/bin/sane-reliability"
printf 'evil-tool\n' > "$T/payload/usr/bin/sane-reliability"
(cd "$T/payload" && sha256sum usr/bin/sane-reliability > manifest.sha256)
if sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/self2.err"; then
	fail "upgrade rejects self-overwrite of usr/bin/sane-reliability"
else
	pass "upgrade rejects self-overwrite of usr/bin/sane-reliability"
fi
check "self-overwrite rejection names the protected tool path" \
	grep -q 'payload targets protected reliability state: usr/bin/sane-reliability' "$T/self2.err"
check "self-overwrite wrote nothing" sh -c \
	"grep -q '^original-tool$' '$T/usr/bin/sane-reliability' && test ! -e '$T/var/lib/sane/reliability/lock'"

base
run init
mkdir -p "$T/payload/etc"
printf 'network:once:/bin/sleep 5\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_ok "normal upgrade outside protected paths still works (D7)" run upgrade "$T/payload"
check "normal upgrade committed the payload" grep -q '/bin/sleep 5' "$T/etc/init.conf"
check "normal upgrade kept the extra-list snapshot mechanism" sh -c \
	"ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-upgrade-* >/dev/null 2>&1"

base
run init
mkdir -p "$T/payload/var/lib/sane/reliability-other"
printf 'sibling\n' > "$T/payload/var/lib/sane/reliability-other/file"
(cd "$T/payload" && sha256sum var/lib/sane/reliability-other/file > manifest.sha256)
expect_ok "upgrade allows a sibling prefix outside the protected dir" run upgrade "$T/payload"
check "sibling-prefix payload installed" \
	grep -q '^sibling$' "$T/var/lib/sane/reliability-other/file"

# --- Final P2: reject non-canonical relative paths ---------------------------
# Deleting the dot-component or empty-component checks in valid_rel_path must
# make these cases fail: the kernel would otherwise resolve a different lexical
# spelling onto protected reliability state or the running tool.
noncanonical_upgrade_case() {
	nuc_spell=$1
	base
	run init
	mkdir -p "$T/usr/bin"
	printf 'original-tool\n' > "$T/usr/bin/sane-reliability"
	mkdir -p "$T/payload/$(dirname "$nuc_spell")"
	printf 'pwned\n' > "$T/payload/$nuc_spell"
	(cd "$T/payload" && sha256sum "$nuc_spell" > manifest.sha256)
	if sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/noncanonical.err"; then
		fail "upgrade rejects non-canonical protected target: $nuc_spell"
	else
		pass "upgrade rejects non-canonical protected target: $nuc_spell"
	fi
	check "non-canonical rejection names unsafe manifest path: $nuc_spell" \
		grep -q 'unsafe manifest path' "$T/noncanonical.err"
	check "non-canonical rejection leaves journal idle: $nuc_spell" \
		grep -q '^state=idle$' "$T/var/lib/sane/reliability/journal"
	check "non-canonical rejection leaves target config unchanged: $nuc_spell" \
		grep -q '^network:once:/bin/true$' "$T/etc/init.conf"
	check "non-canonical rejection creates no pre-upgrade snapshot: $nuc_spell" sh -c \
		"! ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-upgrade-* >/dev/null 2>&1"
	check "non-canonical rejection leaves tool bytes intact: $nuc_spell" \
		grep -q '^original-tool$' "$T/usr/bin/sane-reliability"
	check "non-canonical rejection leaves no lock: $nuc_spell" \
		test ! -e "$T/var/lib/sane/reliability/lock"
}

noncanonical_upgrade_case 'var/./lib/sane/reliability/journal'
noncanonical_upgrade_case 'var//lib/sane/reliability/journal'
noncanonical_upgrade_case 'usr/./bin/sane-reliability'
noncanonical_upgrade_case 'usr/bin//sane-reliability'
noncanonical_upgrade_case 'var/./lib/sane/reliability/snapshots/evil'
check "non-canonical snapshot target was not planted" \
	test ! -e "$T/var/lib/sane/reliability/snapshots/evil"

# A second leading './' survives the single call-site strip and must be caught.
noncanonical_upgrade_case '././foo'
check "doubly-prefixed dot path did not install its payload" test ! -e "$T/foo"

# A trailing dot component cannot be a regular upgrade payload file. Exercise
# the same validator through the new-files rollback consumer instead, and
# require its specific validation reason so an unrelated rm failure cannot pass.
base
run init
run snapshot trailing-dot
printf 'foo/.\n' > "$T/var/lib/sane/reliability/snapshots/trailing-dot/new-files"
if sh "$TOOL" --root "$T" rollback trailing-dot 2>"$T/trailing-dot.err"; then
	fail "rollback rejects a trailing dot component in new-files"
else
	pass "rollback rejects a trailing dot component in new-files"
fi
check "trailing dot rejection names the new-file validation reason" \
	grep -q 'unsafe new-file path: foo/\.' "$T/trailing-dot.err"

# Dotfiles are not dot components: both a root dotfile and a nested dotfile
# remain valid, alongside an ordinary etc/init.conf upgrade.
base
run init
mkdir -p "$T/payload/etc"
printf 'root-dotfile\n' > "$T/payload/.hidden"
printf 'nested-dotfile\n' > "$T/payload/etc/.hidden"
printf 'network:once:/bin/sleep 5\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum .hidden etc/.hidden etc/init.conf > manifest.sha256)
expect_ok "upgrade accepts dotfiles and a normal config payload" run upgrade "$T/payload"
check "root dotfile payload installed" grep -q '^root-dotfile$' "$T/.hidden"
check "nested dotfile payload installed" grep -q '^nested-dotfile$' "$T/etc/.hidden"
check "normal config payload still committed" grep -q '/bin/sleep 5' "$T/etc/init.conf"

canonical_self_state_case() {
	css_spell=$1
	base
	run init
	mkdir -p "$T/usr/bin"
	printf 'original-tool\n' > "$T/usr/bin/sane-reliability"
	mkdir -p "$T/payload/$(dirname "$css_spell")"
	printf 'pwned\n' > "$T/payload/$css_spell"
	(cd "$T/payload" && sha256sum "$css_spell" > manifest.sha256)
	if sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/canonical-self.err"; then
		fail "canonical protected target remains rejected: $css_spell"
	else
		pass "canonical protected target remains rejected: $css_spell"
	fi
	check "canonical target keeps self-state reason: $css_spell" \
		grep -q 'payload targets protected reliability state' "$T/canonical-self.err"
	check "canonical target is not rejected as merely unsafe: $css_spell" \
		sh -c "! grep -q 'unsafe manifest path' '$T/canonical-self.err'"
	check "canonical self-state rejection remains zero-write: $css_spell" sh -c \
		"grep -q '^state=idle$' '$T/var/lib/sane/reliability/journal' && grep -q '^original-tool$' '$T/usr/bin/sane-reliability' && ! ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-upgrade-* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"
}

canonical_self_state_case 'var/lib/sane/reliability/journal'
canonical_self_state_case 'usr/bin/sane-reliability'

# --- P3b: ROOT canonicalization (D4) -----------------------------------------
# --root resolves to the canonical physical dir (cd -P + pwd); fresh roots
# (including dangling symlink roots) still work for init.
base
CANON=$(mktemp -d "$T/canon.XXXXXX")
ln -s "$CANON" "$T/rootlink"
expect_ok "init resolves a symlinked root to the canonical dir" sh -c \
	"sh '$TOOL' --root '$T/rootlink' init"
check "state created in the canonical target" test -d \
	"$CANON/var/lib/sane/reliability/snapshots"
check "init reports the canonical state path" sh -c \
	"sh '$TOOL' -v --root '$T/rootlink' init | grep -q 'reliability state initialised in $CANON/var/lib/sane/reliability'"
expect_ok "mutator works through the symlinked root" sh -c \
	"sh '$TOOL' --root '$T/rootlink' snapshot canon"
check "snapshot landed in the canonical target" test -d \
	"$CANON/var/lib/sane/reliability/snapshots/canon"

base
ln -s "$T/fresh-target" "$T/dangling"
expect_ok "init accepts a dangling symlink root (D4)" sh -c \
	"sh '$TOOL' --root '$T/dangling' init"
check "state created at the canonical target of the dangling root" test -d \
	"$T/fresh-target/var/lib/sane/reliability/snapshots"
check "dangling root symlink preserved" test -L "$T/dangling"
check "dangling root init reports the canonical path" sh -c \
	"sh '$TOOL' -v --root '$T/dangling' init | grep -q 'reliability state initialised in $T/fresh-target/var/lib/sane/reliability'"

base
mkdir -p "$T/real-ancestor"
ln -s "$T/real-ancestor" "$T/ancestor-link"
expect_ok "init accepts a fresh leaf under a symlinked ancestor" sh -c \
	"sh '$TOOL' --root '$T/ancestor-link/newroot' init"
check "state created at the canonical fresh leaf" test -d \
	"$T/real-ancestor/newroot/var/lib/sane/reliability/snapshots"
check "fresh leaf init reports the canonical path" sh -c \
	"sh '$TOOL' -v --root '$T/ancestor-link/newroot' init | grep -q 'reliability state initialised in $T/real-ancestor/newroot/var/lib/sane/reliability'"
expect_fail "relative --root still rejected" sh -c \
	"sh '$TOOL' --root relative-dir init"

# --- Round 1 X5: tag grammar rejects '.' and '..' ----------------------------
# '.' and '..' always fail inside do_snapshot (the swap renames cannot move a
# dot directory); reject them up front with the invalid-tag reason. '.hidden'
# stays legal. Reason assertions matter: the pre-fix code also fails these
# commands, but with the wrong error ('snapshot already exists').
base
run init
if sh "$TOOL" --root "$T" snapshot . 2>"$T/dot.err"; then
	fail "snapshot rejects the dot tag"
else
	pass "snapshot rejects the dot tag"
fi
check "dot tag rejection names the invalid-tag reason" \
	grep -q 'invalid snapshot tag' "$T/dot.err"
if sh "$TOOL" --root "$T" snapshot .. 2>"$T/dotdot.err"; then
	fail "snapshot rejects the dot-dot tag"
else
	pass "snapshot rejects the dot-dot tag"
fi
check "dot-dot tag rejection names the invalid-tag reason" \
	grep -q 'invalid snapshot tag' "$T/dotdot.err"
if sh "$TOOL" --root "$T" snapshot . --force 2>"$T/dotforce.err"; then
	fail "forced snapshot rejects the dot tag"
else
	pass "forced snapshot rejects the dot tag"
fi
check "forced dot rejection names the invalid-tag reason" \
	grep -q 'invalid snapshot tag' "$T/dotforce.err"
check "dot/dot-dot rejection left no staging residue" sh -c \
	"! ls -d '$T/var/lib/sane/reliability/snapshots'/.tmp.* >/dev/null 2>&1 && ! ls -d '$T/var/lib/sane/reliability/snapshots'/.old.* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"
expect_ok "hidden dotfile tag remains legal" run snapshot .hidden
check "hidden tag snapshot created" test -d \
	"$T/var/lib/sane/reliability/snapshots/.hidden"

# --- Round 1 X10: list shows user dot-tags, hides only internal dot-dirs -----
base
run init
run snapshot .hidden
mkdir -p "$T/var/lib/sane/reliability/snapshots/.tmp.junk" \
	"$T/var/lib/sane/reliability/snapshots/.old.junk"
sh "$TOOL" --root "$T" list > "$T/list.out"
check "list shows a user dot-tag snapshot" grep -q '^\.hidden' "$T/list.out"
check "list hides internal .tmp staging dirs" sh -c \
	"! grep -q '\.tmp' '$T/list.out'"
check "list hides internal .old aside dirs" sh -c \
	"! grep -q '\.old' '$T/list.out'"

# --- Round 1 F1: one grammar for manifest writer and verifier ----------------
# GNU sha256sum escapes backslash/newline names with a leading backslash;
# valid_rel_path rejects backslash, so such a snapshot could never verify.
# The writer must refuse the snapshot cleanly (no residue, state untouched).
base
run init
printf 'backslash-name\n' > "$T/var/lib/spm/installed/demo/back\\slash"
if sh "$TOOL" --root "$T" snapshot badbs 2>"$T/bs.err"; then
	fail "snapshot rejects a backslash filename in the spm DB"
else
	pass "snapshot rejects a backslash filename in the spm DB"
fi
check "backslash rejection names the manifest grammar reason" \
	grep -q 'manifest grammar' "$T/bs.err"
check "backslash rejection left no snapshot residue" sh -c \
	"test ! -e '$T/var/lib/sane/reliability/snapshots/badbs' && ! ls -d '$T/var/lib/sane/reliability/snapshots'/.tmp.* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"
check "backslash rejection left the journal idle" \
	grep -q '^state=idle$' "$T/var/lib/sane/reliability/journal"
rm -f "$T/var/lib/spm/installed/demo/back\\slash"
expect_ok "mutator still works after the rejected snapshot" run snapshot afterbs

base
run init
nlname=$(printf 'new\nline')
printf 'newline-name\n' > "$T/var/lib/spm/installed/demo/$nlname"
if sh "$TOOL" --root "$T" snapshot badnl 2>"$T/nl.err"; then
	fail "snapshot rejects a newline filename in the spm DB"
else
	pass "snapshot rejects a newline filename in the spm DB"
fi
check "newline rejection names the manifest grammar reason" \
	grep -q 'manifest grammar' "$T/nl.err"
check "newline rejection left no snapshot residue" sh -c \
	"test ! -e '$T/var/lib/sane/reliability/snapshots/badnl' && ! ls -d '$T/var/lib/sane/reliability/snapshots'/.tmp.* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"

# Legal-but-unusual names (spaces) must roundtrip snapshot -> verify -> rollback.
base
run init
printf 'spaced-content\n' > "$T/var/lib/spm/installed/demo/has space.txt"
expect_ok "spaced-name snapshot created" run snapshot spacedrt
expect_ok "spaced-name snapshot verifies" run verify spacedrt
printf 'mutated\n' > "$T/var/lib/spm/installed/demo/has space.txt"
expect_ok "spaced-name rollback succeeds" run rollback spacedrt
check "spaced-name rollback restored the content" \
	grep -q '^spaced-content$' "$T/var/lib/spm/installed/demo/has space.txt"

# --- Round 1 P2: snapshots preserve symlink type and target ------------------
base
run init
printf 'real-host\n' > "$T/etc/hostname.real"
ln -s hostname.real "$T/etc/hostname"
ln -s version "$T/var/lib/spm/installed/demo/version.link"
mkdir -p "$T/usr/bin"
printf 'old-prog\n' > "$T/usr/bin/prog.real"
ln -s prog.real "$T/usr/bin/prog"
expect_ok "snapshot with symlinks succeeds" run snapshot sym
check "snapshot records the symlinks metadata file" \
	test -f "$T/var/lib/sane/reliability/snapshots/sym/symlinks"
check "symlinks metadata records the etc state symlink" sh -c \
	"grep -qx 'etc/hostname' '$T/var/lib/sane/reliability/snapshots/sym/symlinks' && grep -qx 'hostname.real' '$T/var/lib/sane/reliability/snapshots/sym/symlinks'"
check "symlinks metadata records the spm DB symlink" sh -c \
	"grep -qx 'var/lib/spm/installed/demo/version.link' '$T/var/lib/sane/reliability/snapshots/sym/symlinks'"
check "snapshot did not dereference the etc symlink into a regular copy" \
	test ! -e "$T/var/lib/sane/reliability/snapshots/sym/etc/hostname"
expect_ok "verify accepts a snapshot with symlinks metadata" run verify sym
# Upgrade replaces all three symlinks with regular files.
mkdir -p "$T/payload/etc" "$T/payload/var/lib/spm/installed/demo" "$T/payload/usr/bin"
printf 'new-host\n' > "$T/payload/etc/hostname"
printf 'new-db-link\n' > "$T/payload/var/lib/spm/installed/demo/version.link"
printf 'new-prog\n' > "$T/payload/usr/bin/prog"
(cd "$T/payload" && sha256sum etc/hostname var/lib/spm/installed/demo/version.link usr/bin/prog > manifest.sha256)
expect_ok "upgrade replaces symlink targets with regular files" run upgrade "$T/payload"
check "upgrade turned the etc symlink into a regular file" sh -c \
	"test -f '$T/etc/hostname' && test ! -L '$T/etc/hostname'"
# The pre-upgrade snapshot covers STATE_FILES, the spm DB and every payload
# target (extra-list), so rolling it back must recreate all three symlinks.
expect_ok "rollback restores the symlink state" run rollback "$(pre_upgrade_tag)"
check "rollback recreated the etc symlink" test -L "$T/etc/hostname"
check "rollback preserved the etc symlink target" \
	test "$(readlink "$T/etc/hostname")" = hostname.real
check "rollback restored the etc symlink target content" \
	grep -q '^real-host$' "$T/etc/hostname"
check "rollback recreated the spm DB symlink" test -L \
	"$T/var/lib/spm/installed/demo/version.link"
check "rollback preserved the spm DB symlink target" \
	test "$(readlink "$T/var/lib/spm/installed/demo/version.link")" = version
check "rollback recreated the payload-target symlink" test -L "$T/usr/bin/prog"
check "rollback preserved the payload-target symlink target" \
	test "$(readlink "$T/usr/bin/prog")" = prog.real
check "rollback restored the payload symlink target content" \
	grep -q '^old-prog$' "$T/usr/bin/prog"

# A dangling state symlink is recorded and recreated verbatim.
base
run init
ln -s absent-target "$T/etc/fstab"
expect_ok "snapshot records a dangling state symlink" run snapshot dangling
rm -f "$T/etc/fstab"
printf 'regular-now\n' > "$T/etc/fstab"
expect_ok "rollback over a replaced dangling symlink succeeds" run rollback dangling
check "rollback recreated the dangling symlink" test -L "$T/etc/fstab"
check "rollback preserved the dangling target" \
	test "$(readlink "$T/etc/fstab")" = absent-target

# An absolute target inside ROOT is preserved verbatim.
base
run init
printf 'real-host\n' > "$T/etc/hostname.real"
ln -s "$T/etc/hostname.real" "$T/etc/hostname"
expect_ok "snapshot with an absolute internal symlink target" run snapshot absym
rm -f "$T/etc/hostname"
printf 'regular-now\n' > "$T/etc/hostname"
expect_ok "rollback recreates the absolute internal symlink" run rollback absym
check "absolute internal target preserved verbatim" \
	test "$(readlink "$T/etc/hostname")" = "$T/etc/hostname.real"

# Crafted symlinks metadata with an escaping target must be rejected
# fail-closed (manifest regenerated so integrity passes and the target
# check is the deciding gate).
base
run init
run snapshot craftsym
printf 'host-regular\n' > "$T/etc/hostname"
printf 'etc/hostname\n/etc/passwd\n' \
	> "$T/var/lib/sane/reliability/snapshots/craftsym/symlinks"
(cd "$T/var/lib/sane/reliability/snapshots/craftsym" && \
	find . -type f ! -name manifest.sha256 -print0 | \
	LC_ALL=C sort -z | xargs -0 -r sha256sum > manifest.sha256)
if sh "$TOOL" --root "$T" rollback craftsym 2>"$T/craftabs.err"; then
	fail "rollback rejects an absolute symlink target escaping root"
else
	pass "rollback rejects an absolute symlink target escaping root"
fi
check "absolute escaping target names the symlink target reason" \
	grep -q 'symlink target escapes root' "$T/craftabs.err"
check "absolute escaping target left the destination untouched" sh -c \
	"test -f '$T/etc/hostname' && test ! -L '$T/etc/hostname' && grep -q '^host-regular$' '$T/etc/hostname'"

base
run init
run snapshot craftrel
printf 'host-regular\n' > "$T/etc/hostname"
printf 'etc/hostname\n../../outside\n' \
	> "$T/var/lib/sane/reliability/snapshots/craftrel/symlinks"
(cd "$T/var/lib/sane/reliability/snapshots/craftrel" && \
	find . -type f ! -name manifest.sha256 -print0 | \
	LC_ALL=C sort -z | xargs -0 -r sha256sum > manifest.sha256)
if sh "$TOOL" --root "$T" rollback craftrel 2>"$T/craftrel.err"; then
	fail "rollback rejects a relative symlink target escaping root"
else
	pass "rollback rejects a relative symlink target escaping root"
fi
check "relative escaping target names the symlink target reason" \
	grep -q 'symlink target escapes root' "$T/craftrel.err"
check "relative escaping target created no symlink" sh -c \
	"test -f '$T/etc/hostname' && test ! -L '$T/etc/hostname' && grep -q '^host-regular$' '$T/etc/hostname'"

# --- Round 1 F4: verify-at-use closes the payload TOCTOU window --------------
# (a) The payload-swap fault hook mutates one payload file after the
# pre-check; the apply loop must re-hash, abort and recover exactly.
base
run init
printf 'pre-upgrade-bytes\n' > "$T/etc/init.conf"
cp "$T/etc/init.conf" "$T/pre-upgrade.copy"
mkdir -p "$T/payload/etc" "$T/payload/usr/bin"
printf 'new-init\n' > "$T/payload/etc/init.conf"
printf 'new-prog\n' > "$T/payload/usr/bin/prog"
(cd "$T/payload" && sha256sum etc/init.conf usr/bin/prog > manifest.sha256)
if env SANE_RELIABILITY_FAULT=payload-swap sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/swap.err"; then
	fail "verify-at-use aborts an upgrade whose payload changed after pre-check"
else
	pass "verify-at-use aborts an upgrade whose payload changed after pre-check"
fi
check "payload-swap abort names the changed payload file" \
	grep -q 'payload changed during upgrade' "$T/swap.err"
check "payload-swap abort rolled back to exact pre-upgrade bytes" \
	cmp -s "$T/etc/init.conf" "$T/pre-upgrade.copy"
check "payload-swap abort left the journal recovered" \
	grep -q '^state=recovered$' "$T/var/lib/sane/reliability/journal"
check "payload-swap abort installed no payload file" test ! -e "$T/usr/bin/prog"
check "payload-swap abort left no lock residue" sh -c \
	"test ! -e '$T/var/lib/sane/reliability/lock' && ! ls -d '$T/var/lib/sane/reliability/lock.stale.'* >/dev/null 2>&1"
check "payload-swap abort left no staging temp files" sh -c \
	"! ls '$T/var/lib/sane/reliability/staging'/.upgrade* >/dev/null 2>&1 && ! ls '$T/etc/.sane-rel.'* '$T/usr/bin/.sane-rel.'* >/dev/null 2>&1"
check "payload-swap hook really fired (not vacuous)" \
	grep -q 'fault injection: payload-swap' "$T/swap.err"

# (b) Any other fault value (or unset) is a complete no-op.
base
run init
mkdir -p "$T/payload/etc"
printf 'new-init\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_ok "unrelated fault value is a no-op" \
	env SANE_RELIABILITY_FAULT=other-fault sh "$TOOL" --root "$T" upgrade "$T/payload"
check "no-op fault upgrade committed" grep -q '^new-init$' "$T/etc/init.conf"
check "no-op fault upgrade journal done" \
	grep -q '^state=done$' "$T/var/lib/sane/reliability/journal"
expect_ok "unset fault env upgrades normally" run upgrade "$T/payload"

# (c) Bad-hash payload: the pre-check keeps the legacy error contract and
# writes nothing to the target.
base
run init
mkdir -p "$T/payload/etc"
printf 'new-init\n' > "$T/payload/etc/init.conf"
printf '%s  ./etc/init.conf\n' \
	"0000000000000000000000000000000000000000000000000000000000000000" \
	> "$T/payload/manifest.sha256"
if sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/badhash.err"; then
	fail "bad-hash payload rejected at pre-check"
else
	pass "bad-hash payload rejected at pre-check"
fi
check "bad-hash rejection keeps the legacy error contract" \
	grep -q 'payload integrity check failed' "$T/badhash.err"
check "bad-hash rejection wrote nothing to the target" sh -c \
	"grep -q '^network:once:/bin/true$' '$T/etc/init.conf' && grep -q '^state=idle$' '$T/var/lib/sane/reliability/journal' && ! ls -d '$T/var/lib/sane/reliability/snapshots'/auto-pre-upgrade-* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"

# (d) Manifest swap after the pre-check cannot redirect the upgrade: every
# consumer reads the one staged copy. The sha256sum shim swaps the payload
# manifest right after the first -c invocation (the pre-check).
base
run init
mkdir -p "$T/payload/etc" "$T/evil" "$T/bin"
printf 'legit-new\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
printf 'evil-new\n' > "$T/evil/evil.conf"
REAL_SHA=$(command -v sha256sum)
cat > "$T/bin/sha256sum" <<EOF
#!/bin/sh
if [ "\${1:-}" = -c ] && [ ! -f "$T/manifest-swap.done" ]; then
	"$REAL_SHA" "\$@"
	rc=\$?
	printf '%s  ./evil.conf\n' "\$("$REAL_SHA" "$T/evil/evil.conf" | cut -d' ' -f1)" > "$T/payload/manifest.sha256"
	cp "$T/evil/evil.conf" "$T/payload/evil.conf"
	: > "$T/manifest-swap.done"
	exit \$rc
fi
exec "$REAL_SHA" "\$@"
EOF
chmod 0755 "$T/bin/sha256sum"
expect_ok "manifest swap after pre-check cannot redirect the upgrade" \
	env PATH="$T/bin:$PATH" sh "$TOOL" --root "$T" upgrade "$T/payload"
check "manifest swap actually fired (not vacuous)" test -f "$T/manifest-swap.done"
check "staged manifest installed the original payload file" \
	grep -q '^legit-new$' "$T/etc/init.conf"
check "swapped-in evil file was never installed" test ! -e "$T/evil.conf"

# --- Round 1 F5-lock: every command serializes on the state lock -------------
base
run init
run snapshot lockbase
mkdir -p "$T/var/lib/sane/reliability/lock"
sleep 300 &
RL_HOLDER=$!
printf '%s\n' "$RL_HOLDER" > "$T/var/lib/sane/reliability/lock/pid"
contended_read_case() {
	crc_desc=$1; shift
	if env SANE_RELIABILITY_LOCK_TIMEOUT=1 sh "$TOOL" --root "$T" "$@" 2>"$T/readlock.err"; then
		fail "contended $crc_desc fails closed on the state lock"
	else
		pass "contended $crc_desc fails closed on the state lock"
	fi
	check "contended $crc_desc names the lock timeout" \
		grep -q 'timed out waiting for reliability lock' "$T/readlock.err"
}
contended_read_case "init" init
contended_read_case "list" list
contended_read_case "verify" verify lockbase
contended_read_case "log" log INFO contended-message
check "contended log wrote no log entry" sh -c \
	"! grep -q 'contended-message' '$T/var/log/sane/reliability.log'"
check "live holder lock untouched by read commands" \
	grep -qx "$RL_HOLDER" "$T/var/lib/sane/reliability/lock/pid"
kill "$RL_HOLDER" 2>/dev/null
wait "$RL_HOLDER" 2>/dev/null
rm -rf -- "$T/var/lib/sane/reliability/lock"
expect_ok "list succeeds once the lock is released" run list
expect_ok "log succeeds once the lock is released" run log INFO after-release

# Auto-init behavior of list/verify/log is unchanged.
base
expect_ok "list still auto-inits a fresh root" run list
check "list auto-init created the state" test -d \
	"$T/var/lib/sane/reliability/snapshots"
expect_ok "log still auto-inits a fresh root" run log INFO hello
base
expect_fail "verify on a fresh root rejects the unknown tag" run verify missing
check "verify auto-init created the state" test -d \
	"$T/var/lib/sane/reliability/snapshots"

# --- Round 1 F5-backup: lock state never travels through backup/restore ------
# (a) The tool's own backup excludes the lock; restore leaves no residue and
# the next mutator acquires the lock immediately.
base
run init
run snapshot keeplock
run backup "$T/lockbackup.tar.gz"
check "backup archive contains no lock entries" sh -c \
	"! tar -tzf '$T/lockbackup.tar.gz' | grep -q 'var/lib/sane/reliability/lock'"
T2=$(mktemp -d)
mkdir -p "$T2/etc"
expect_ok "restore of a lock-free archive succeeds" sh -c \
	"sh '$TOOL' --root '$T2' restore '$T/lockbackup.tar.gz'"
check "restore left no lock residue" sh -c \
	"test ! -e '$T2/var/lib/sane/reliability/lock' && ! ls -d '$T2/var/lib/sane/reliability/lock.stale.'* >/dev/null 2>&1"
expect_ok "next mutator acquires the lock immediately after restore" \
	env SANE_RELIABILITY_LOCK_TIMEOUT=1 sh "$TOOL" --root "$T2" snapshot nextlock
check "post-restore snapshot created" test -d \
	"$T2/var/lib/sane/reliability/snapshots/nextlock"
rm -rf -- "$T2"

# (b) An old/crafted archive carrying lock/pid with a LIVE pid (plus a
# lock.stale.* residue) is accepted, but its lock entries are stripped:
# the next mutator must not wait on the archived pid.
base
run init
run snapshot craftlock
run backup "$T/craftbase.tar.gz"
mkdir -p "$T/craft"
tar -xzf "$T/craftbase.tar.gz" -C "$T/craft"
sleep 300 &
CRAFT_HOLDER=$!
mkdir -p "$T/craft/var/lib/sane/reliability/lock" \
	"$T/craft/var/lib/sane/reliability/lock.stale.4242"
printf '%s\n' "$CRAFT_HOLDER" > "$T/craft/var/lib/sane/reliability/lock/pid"
printf '%s\n' "$CRAFT_HOLDER" > "$T/craft/var/lib/sane/reliability/lock.stale.4242/pid"
tar -czf "$T/crafted-lock.tar.gz" -C "$T/craft" var
T2=$(mktemp -d)
mkdir -p "$T2/etc"
expect_ok "restore accepts an old archive carrying lock entries" sh -c \
	"sh '$TOOL' --root '$T2' restore '$T/crafted-lock.tar.gz'"
check "restore stripped the archived live-pid lock and stale residue" sh -c \
	"test ! -e '$T2/var/lib/sane/reliability/lock' && ! ls -d '$T2/var/lib/sane/reliability/lock.stale.'* >/dev/null 2>&1"
CL_START=$(date +%s)
expect_ok "mutator after crafted restore does not wait on the archived pid" \
	env SANE_RELIABILITY_LOCK_TIMEOUT=1 sh "$TOOL" --root "$T2" snapshot aftercraft
CL_END=$(date +%s)
check "post-crafted-restore lock acquisition is immediate" \
	test $((CL_END - CL_START)) -le 1
check "crafted restore brought the snapshot itself" test -d \
	"$T2/var/lib/sane/reliability/snapshots/craftlock"
kill "$CRAFT_HOLDER" 2>/dev/null
wait "$CRAFT_HOLDER" 2>/dev/null
rm -rf -- "$T2"

# (c) Contention: restore cannot break through a live lock (existing
# mutator contract, pattern of the P2-3 contention case above).
base
run init
run snapshot keepcont
run backup "$T/contbackup.tar.gz"
mkdir -p "$T/var/lib/sane/reliability/lock"
sleep 300 &
RC_HOLDER=$!
printf '%s\n' "$RC_HOLDER" > "$T/var/lib/sane/reliability/lock/pid"
if env SANE_RELIABILITY_LOCK_TIMEOUT=1 sh "$TOOL" --root "$T" restore "$T/contbackup.tar.gz" 2>"$T/restlock.err"; then
	fail "restore cannot break a live lock"
else
	pass "restore cannot break a live lock"
fi
check "contended restore names the lock timeout" \
	grep -q 'timed out waiting for reliability lock' "$T/restlock.err"
check "contended restore left the live holder lock untouched" \
	grep -qx "$RC_HOLDER" "$T/var/lib/sane/reliability/lock/pid"
kill "$RC_HOLDER" 2>/dev/null
wait "$RC_HOLDER" 2>/dev/null
rm -rf -- "$T/var/lib/sane/reliability/lock"

# --- Round 4 P2-1: internal dot-namespaces are not user snapshot tags --------
# .tmp.* and .old.* are reserved for crash-window staging/asides and must be
# rejected up front, including with --force; '.hidden' stays a legal user tag.
base
run init
for rt_tag in .tmp.foo .old.foo; do
	if sh "$TOOL" --root "$T" snapshot "$rt_tag" 2>"$T/tag.err"; then
		fail "snapshot rejects internal namespace tag: $rt_tag"
	else
		pass "snapshot rejects internal namespace tag: $rt_tag"
	fi
	check "internal namespace tag reason: $rt_tag" \
		grep -q 'invalid snapshot tag' "$T/tag.err"
	if sh "$TOOL" --root "$T" snapshot "$rt_tag" --force 2>"$T/tagforce.err"; then
		fail "forced snapshot rejects internal namespace tag: $rt_tag"
	else
		pass "forced snapshot rejects internal namespace tag: $rt_tag"
	fi
	check "forced internal namespace tag reason: $rt_tag" \
		grep -q 'invalid snapshot tag' "$T/tagforce.err"
done
check "internal namespace rejection left no residue" sh -c \
	"! ls -d '$T/var/lib/sane/reliability/snapshots'/.tmp.* >/dev/null 2>&1 && ! ls -d '$T/var/lib/sane/reliability/snapshots'/.old.* >/dev/null 2>&1 && test ! -e '$T/var/lib/sane/reliability/lock'"

base
run init
expect_ok "hidden tag snapshot remains legal" run snapshot .hidden
expect_ok "hidden tag snapshot verifies" run verify .hidden
printf 'mutated-after-hidden\n' > "$T/etc/init.conf"
expect_ok "hidden tag rollback restores state" run rollback .hidden
check "hidden tag rollback restored content" \
	grep -q '^network:once:/bin/true$' "$T/etc/init.conf"
run list > "$T/hidden-list.out"
check "hidden tag remains listed after rollback" grep -q '^\.hidden' "$T/hidden-list.out"

# --- Round 4 P2-2: late payload swap is caught at the staged-copy hash -------
# The payload-swap-late hook fires after the SOURCE re-hash and before cp, so
# only hashing the private staged copy can detect it.
base
run init
printf 'pre-upgrade-bytes\n' > "$T/etc/init.conf"
cp "$T/etc/init.conf" "$T/pre-upgrade.copy"
mkdir -p "$T/payload/etc" "$T/payload/usr/bin"
printf 'new-init\n' > "$T/payload/etc/init.conf"
printf 'new-prog\n' > "$T/payload/usr/bin/prog"
(cd "$T/payload" && sha256sum etc/init.conf usr/bin/prog > manifest.sha256)
if env SANE_RELIABILITY_FAULT=payload-swap-late sh "$TOOL" --root "$T" upgrade "$T/payload" 2>"$T/late.err"; then
	fail "late payload swap aborts at the staged-copy hash"
else
	pass "late payload swap aborts at the staged-copy hash"
fi
check "late swap names the changed payload file" \
	grep -q 'payload changed during upgrade: etc/init.conf' "$T/late.err"
check "late swap hook really fired (not vacuous)" \
	grep -q 'fault injection: payload-swap-late' "$T/late.err"
check "late swap recovered exact pre-upgrade bytes" \
	cmp -s "$T/etc/init.conf" "$T/pre-upgrade.copy"
check "late swap installed no payload file" test ! -e "$T/usr/bin/prog"
check "late swap journal records recovered" \
	grep -q '^state=recovered$' "$T/var/lib/sane/reliability/journal"
check "late swap left no lock or staging residue" sh -c \
	"test ! -e '$T/var/lib/sane/reliability/lock' && ! ls '$T/var/lib/sane/reliability/staging'/.upgrade* >/dev/null 2>&1 && ! ls '$T/etc/.sane-rel.'* >/dev/null 2>&1 && ! ls '$T/usr/bin/.sane-rel.'* >/dev/null 2>&1"

# --- Round 5: symlink recreation stages a same-parent temp link -------------
# The live destination must survive until the staged symlink is ready to be
# renamed over it; targets beginning with '-' must not be parsed as ln options.
# (a) REAL snapshot round-trip: a dash-prefixed target with a live marker.
base
run init
printf 'DASH_MARKER\n' > "$T/etc/-hostname"
ln -s -- -hostname "$T/etc/hostname"
expect_ok "snapshot with a real dash-prefixed symlink" run snapshot dashreal
expect_ok "verify snapshot with a real dash-prefixed symlink" run verify dashreal
rm -f "$T/etc/hostname"
printf 'regular-placeholder\n' > "$T/etc/hostname"
expect_ok "rollback recreates a real dash-prefixed symlink" run rollback dashreal
check "real dash target symlink created" test -L "$T/etc/hostname"
check "real dash target preserved verbatim" \
	test "$(readlink "$T/etc/hostname")" = -hostname
check "real dash target marker readable through symlink" \
	grep -q '^DASH_MARKER$' "$T/etc/hostname"
check "real dash rollback journal recorded" \
	grep -q '^state=rolled-back$' "$T/var/lib/sane/reliability/journal"

# (b) REAL dangling state symlink with a dash-prefixed absent target.
base
run init
ln -s -- -absent-target "$T/etc/fstab"
expect_ok "snapshot records a real dangling dash symlink" run snapshot danglereal
expect_ok "verify snapshot with a real dangling dash symlink" run verify danglereal
rm -f "$T/etc/fstab"
expect_ok "rollback recreates a real dangling dash symlink" run rollback danglereal
check "real dangling dash symlink created" test -L "$T/etc/fstab"
check "real dangling dash target preserved verbatim" \
	test "$(readlink "$T/etc/fstab")" = -absent-target
check "real dangling rollback journal recorded" \
	grep -q '^state=rolled-back$' "$T/var/lib/sane/reliability/journal"

# (c) REAL normal symlink fixture (STATE_FILES, internal relative target).
base
run init
printf 'NORMAL_MARKER\n' > "$T/etc/normal-target"
ln -s normal-target "$T/etc/hostname"
expect_ok "snapshot with a real normal symlink" run snapshot normalreal
expect_ok "verify snapshot with a real normal symlink" run verify normalreal
rm -f "$T/etc/hostname"
printf 'regular-placeholder\n' > "$T/etc/hostname"
expect_ok "rollback recreates a real normal symlink" run rollback normalreal
check "real normal symlink created" test -L "$T/etc/hostname"
check "real normal symlink target preserved" \
	test "$(readlink "$T/etc/hostname")" = normal-target
check "real normal symlink marker readable" \
	grep -q '^NORMAL_MARKER$' "$T/etc/hostname"

# (c2) REAL snapshot round-trip with the live destination already a symlink
# to an internal directory: plain 'mv -f tmp dst' follows it and hides the
# staged link inside the directory instead of replacing the destination.
base
run init
printf 'DIR_MARKER\n' > "$T/etc/plain-target"
ln -s plain-target "$T/etc/hostname"
expect_ok "snapshot with dirlink destination fixture" run snapshot dirlink
expect_ok "verify dirlink snapshot" run verify dirlink
rm -f "$T/etc/hostname"
mkdir -p "$T/etc/hostdir"
ln -s hostdir "$T/etc/hostname"
expect_ok "rollback replaces a dst symlink pointing to an internal dir" \
	run rollback dirlink
check "dirlink destination restored to the snapshot target" \
	test "$(readlink "$T/etc/hostname")" = plain-target
check "no staged link leaked inside the internal dir" sh -c \
	"! ls '$T/etc/hostdir/.sane-rel-ln.'* >/dev/null 2>&1"
check "dirlink rollback journal recorded" \
	grep -q '^state=rolled-back$' "$T/var/lib/sane/reliability/journal"

# (d) Crafted metadata + failing ln shim: the only case where a synthetic
# symlinks file is appropriate, because we must force ln to fail.
base
run init
run snapshot lnsnap
printf 'SENTINEL-DST\n' > "$T/etc/hostname"
printf 'etc/hostname\nsome-target\n' \
	> "$T/var/lib/sane/reliability/snapshots/lnsnap/symlinks"
(cd "$T/var/lib/sane/reliability/snapshots/lnsnap" && \
	find . -type f ! -name manifest.sha256 -print0 | \
	LC_ALL=C sort -z | xargs -0 -r sha256sum > manifest.sha256)
mkdir -p "$T/bin"
cat > "$T/bin/ln" <<EOF
#!/bin/sh
: > "$T/ln-shim-fired"
exit 1
EOF
chmod 0755 "$T/bin/ln"
if env PATH="$T/bin:$PATH" sh "$TOOL" --root "$T" rollback lnsnap 2>"$T/ln.err"; then
	fail "rollback fails closed when symlink staging fails"
else
	pass "rollback fails closed when symlink staging fails"
fi
check "ln shim really fired (not vacuous)" test -f "$T/ln-shim-fired"
check "ln failure names the recreate error" \
	grep -q 'cannot recreate symlink' "$T/ln.err"
check "live destination survived the failed ln" sh -c \
	"test -f '$T/etc/hostname' && test ! -L '$T/etc/hostname' && grep -q '^SENTINEL-DST$' '$T/etc/hostname'"
check "no staged symlink temp left after ln failure" sh -c \
	"! ls '$T/etc/.sane-rel-ln.'* >/dev/null 2>&1"

# --- Round 6 P1-2: internal state / log path containment -------------------
# Before ANY write, mkdir or lock, the tool resolves every self-owned state
# and log path. An existing symlink whose resolution escapes the canonical
# ROOT is rejected with 'internal state path escapes root: <rel>' and writes
# nothing outside; internal symlinks (including multi-hop chains) stay legal.
INTERNAL_CMDS="init list verify log snapshot rollback upgrade recover net-recover backup restore"

# Shared, otherwise-valid fixtures so a containment rejection is meaningful.
IS_WORK=$(mktemp -d)
mkdir -p "$IS_WORK/payload/etc"
printf 'containment-payload\n' > "$IS_WORK/payload/etc/init.conf"
(cd "$IS_WORK/payload" && sha256sum etc/init.conf > manifest.sha256)
IS_GOLD=$(mktemp -d "$IS_WORK/gold.XXXXXX")
mkdir -p "$IS_GOLD/etc"
printf 'network:once:/bin/true\n' > "$IS_GOLD/etc/init.conf"
sh "$TOOL" --root "$IS_GOLD" init >/dev/null 2>&1
sh "$TOOL" --root "$IS_GOLD" snapshot seed >/dev/null 2>&1
sh "$TOOL" --root "$IS_GOLD" backup "$IS_WORK/arch.tar.gz" >/dev/null 2>&1

invoke_internal_cmd() {
	case "$1" in
		init)        sh "$TOOL" --root "$T" init ;;
		list)        sh "$TOOL" --root "$T" list ;;
		verify)      sh "$TOOL" --root "$T" verify seed ;;
		log)         sh "$TOOL" --root "$T" log INFO containment-probe ;;
		snapshot)    sh "$TOOL" --root "$T" snapshot cont-tag ;;
		rollback)    sh "$TOOL" --root "$T" rollback seed ;;
		upgrade)     sh "$TOOL" --root "$T" upgrade "$IS_WORK/payload" ;;
		recover)     sh "$TOOL" --root "$T" recover ;;
		net-recover) sh "$TOOL" --root "$T" net-recover ;;
		backup)      sh "$TOOL" --root "$T" backup "$T/probe.tar.gz" ;;
		restore)     sh "$TOOL" --root "$T" restore "$IS_WORK/arch.tar.gz" ;;
		*) return 99 ;;
	esac
}

internal_symlink_case() {
	isc_rel=$1; isc_cmd=$2
	base
	IS_EXT="$IS_WORK/ext.$(printf '%s' "$isc_rel" | tr '/' '_').$isc_cmd"
	mkdir -p "$IS_EXT"
	case "$isc_rel" in
		var) rm -rf "$T/var"; ln -s "$IS_EXT" "$T/var" ;;
		var/lib) rm -rf "$T/var/lib"; mkdir -p "$T/var"; ln -s "$IS_EXT" "$T/var/lib" ;;
		var/lib/sane) mkdir -p "$T/var/lib"; ln -s "$IS_EXT" "$T/var/lib/sane" ;;
		var/log) rm -rf "$T/var/log"; ln -s "$IS_EXT" "$T/var/log" ;;
		var/log/sane/reliability.log)
			mkdir -p "$T/var/log/sane"; ln -s "$IS_EXT/escaped.log" "$T/var/log/sane/reliability.log" ;;
		var/lib/sane/reliability/lock/pid)
			mkdir -p "$T/var/lib/sane/reliability/lock"
			ln -s "$IS_EXT/escaped.pid" "$T/var/lib/sane/reliability/lock/pid" ;;
	esac
	find "$T" -mindepth 1 ! -name ic.err | LC_ALL=C sort > "$IS_WORK/before.$isc_cmd"
	if invoke_internal_cmd "$isc_cmd" >/dev/null 2>"$T/ic.err"; then isc_rc=0; else isc_rc=$?; fi
	find "$T" -mindepth 1 ! -name ic.err | LC_ALL=C sort > "$IS_WORK/after.$isc_cmd"
	check "P1-2 [$isc_rel/$isc_cmd] rejected with exit 1" \
		test "$isc_rc" -eq 1
	check "P1-2 [$isc_rel/$isc_cmd] names the escaping component" \
		grep -q "internal state path escapes root: $isc_rel" "$T/ic.err"
	check "P1-2 [$isc_rel/$isc_cmd] left the external dir empty (zero-write)" \
		test -z "$(ls -A "$IS_EXT")"
	check "P1-2 [$isc_rel/$isc_cmd] created no lock/state/log in root (pre-write)" \
		cmp -s "$IS_WORK/before.$isc_cmd" "$IS_WORK/after.$isc_cmd"
}

for isc_loc in var var/lib var/lib/sane var/log \
		var/log/sane/reliability.log var/lib/sane/reliability/lock/pid; do
	for isc_cmd in $INTERNAL_CMDS; do
		internal_symlink_case "$isc_loc" "$isc_cmd"
	done
done

# Internal multi-hop symlinks resolving under ROOT are accepted, not over-rejected.
base
rm -rf "$T/var"
mkdir -p "$T/realvar/lib/sanereal" "$T/realvar/log"
ln -s realvar "$T/var"
ln -s sanereal "$T/realvar/lib/sane"
expect_ok "P1-2 accepts internal multi-hop symlinks (init)" run init
check "P1-2 internal multi-hop state landed under canonical root" \
	test -d "$T/realvar/lib/sanereal/reliability/snapshots"
check "P1-2 internal multi-hop log landed under canonical root" \
	test -d "$T/realvar/log/sane"
expect_ok "P1-2 accepts internal multi-hop symlinks (snapshot)" run snapshot mhop
check "P1-2 internal multi-hop snapshot created" \
	test -d "$T/realvar/lib/sanereal/reliability/snapshots/mhop"

# A target whose ANCESTOR is a symlink to outside ROOT must still escape.
base
IS_ANC="$IS_WORK/ancestor"
mkdir -p "$IS_ANC/escape" "$T/var/lib"
ln -s "$IS_ANC" "$T/var/lib/anc"
ln -s anc/escape "$T/var/lib/sane"
if sh "$TOOL" --root "$T" init 2>"$T/anc.err"; then
	fail "P1-2 rejects an ancestor symlink escaping root"
else
	pass "P1-2 rejects an ancestor symlink escaping root"
fi
check "P1-2 ancestor escape names the state component" \
	grep -q 'internal state path escapes root: var/lib/sane' "$T/anc.err"
check "P1-2 ancestor escape left external dir empty" \
	test -z "$(ls -A "$IS_ANC/escape")"

# Symlink loops are rejected at the bounded hop limit (fail closed).
base
mkdir -p "$T/var/lib"
ln -s loopb "$T/var/lib/loopa"
ln -s loopa "$T/var/lib/loopb"
ln -s loopa "$T/var/lib/sane"
if sh "$TOOL" --root "$T" init 2>"$T/loop.err"; then
	fail "P1-2 rejects a symlink loop at the bounded hop limit"
else
	pass "P1-2 rejects a symlink loop at the bounded hop limit"
fi
check "P1-2 loop rejection names the state component" \
	grep -q 'internal state path escapes root: var/lib/sane' "$T/loop.err"

# A canonicalized (symlinked) --root must not regress under the new gate.
base
IS_CANON=$(mktemp -d "$IS_WORK/canon.XXXXXX")
ln -s "$IS_CANON" "$T/rootlink"
expect_ok "P1-2 canonicalized root symlink still accepted" sh -c \
	"sh '$TOOL' --root '$T/rootlink' init"
check "P1-2 canonicalized root state created in the physical target" \
	test -d "$IS_CANON/var/lib/sane/reliability/snapshots"

rm -rf -- "$IS_WORK"

# --- Batch C1: absolute-internal symlink containment ------------------------
# An ABSOLUTE symlink whose target resolves under the canonical ROOT must be
# accepted. Prefixes of an absolute target (e.g. /tmp when ROOT is
# /tmp/fixture/root) are legitimately outside ROOT and are NOT containment-
# checked one by one; only the FINAL resolved path is. Escapes still fail.
CW=$(mktemp -d)

# Absolute internal target at the top-level var component: init/snapshot/list.
base
mkdir -p "$T/realvar"
rm -rf "$T/var"
ln -s "$T/realvar" "$T/var"
expect_ok "C1 absolute internal var symlink accepted (init)" run init
check "C1 absolute internal var state stayed under root" \
	test -d "$T/realvar/lib/sane/reliability/snapshots"
expect_ok "C1 absolute internal var symlink accepted (snapshot)" run snapshot absinternal
check "C1 absolute internal var snapshot created" \
	test -d "$T/realvar/lib/sane/reliability/snapshots/absinternal"
expect_ok "C1 absolute internal var symlink accepted (list)" sh -c \
	"run() { sh '$TOOL' --root '$T' \"\$@\"; }; run list | grep -q absinternal"

# Absolute internal target at var/lib/sane and at the log leaf.
base
mkdir -p "$T/realvar/lib/realsane"
ln -s "$T/realvar/lib/realsane" "$T/var/lib/sane"
expect_ok "C1 absolute internal var/lib/sane accepted" run init
check "C1 state landed at the absolute internal target" \
	test -d "$T/realvar/lib/realsane/reliability/snapshots"

base
mkdir -p "$T/var/log/sane"
ln -s "$T/log-real.log" "$T/var/log/sane/reliability.log"
expect_ok "C1 absolute internal log leaf accepted" run log INFO absinternal
check "C1 log written through the absolute internal symlink" \
	grep -q absinternal "$T/log-real.log"

# Absolute EXTERNAL targets are rejected with the exact reason and zero writes.
for abs_loc in var var/lib/sane var/log/sane/reliability.log; do
	abs_ext="$CW/ext.$(printf '%s' "$abs_loc" | tr '/' '_')"
	mkdir -p "$abs_ext"
	base
	case "$abs_loc" in
		var) rm -rf "$T/var"; ln -s "$abs_ext" "$T/var" ;;
		var/lib/sane) mkdir -p "$T/var/lib"; ln -s "$abs_ext" "$T/var/lib/sane" ;;
		var/log/sane/reliability.log)
			mkdir -p "$T/var/log/sane"
			ln -s "$abs_ext/escaped.log" "$T/var/log/sane/reliability.log" ;;
	esac
	if run init 2>"$T/abs.err"; then
		fail "C1 absolute external $abs_loc rejected"
	else
		pass "C1 absolute external $abs_loc rejected"
	fi
	check "C1 absolute external $abs_loc names the component" \
		grep -q "internal state path escapes root: $abs_loc" "$T/abs.err"
	check "C1 absolute external $abs_loc left external dir empty" \
		test -z "$(ls -A "$abs_ext")"
done

# An absolute target INSIDE ROOT whose ancestor is an escaping symlink is
# still rejected: the no-containment helper resolves the ancestor too.
base
abs_anc="$CW/ancestor"
mkdir -p "$abs_anc/escape" "$T/var/lib"
ln -s "$abs_anc" "$T/var/lib/anc"
ln -s "$T/var/lib/anc/escape" "$T/var/lib/sane"
if run init 2>"$T/anc2.err"; then
	fail "C1 absolute internal target with escaping ancestor rejected"
else
	pass "C1 absolute internal target with escaping ancestor rejected"
fi
check "C1 escaping ancestor names the state component" \
	grep -q 'internal state path escapes root: var/lib/sane' "$T/anc2.err"
check "C1 escaping ancestor left external dir empty" \
	test -z "$(ls -A "$abs_anc/escape")"

# Multi-hop absolute internal chain stays accepted; an absolute symlink loop
# is still rejected at the bounded hop limit.
base
mkdir -p "$T/real1/lib/real2"
rm -rf "$T/var"
ln -s "$T/real1" "$T/var"
ln -s "$T/real1/lib/real2" "$T/real1/lib/sane"
expect_ok "C1 multi-hop absolute internal accepted" run init
check "C1 multi-hop absolute internal state landed" \
	test -d "$T/real1/lib/real2/reliability/snapshots"

base
mkdir -p "$T/var/lib"
ln -s "$T/var/lib/loopb" "$T/var/lib/loopa"
ln -s "$T/var/lib/loopa" "$T/var/lib/loopb"
ln -s "$T/var/lib/loopa" "$T/var/lib/sane"
if run init 2>"$T/loop2.err"; then
	fail "C1 absolute symlink loop rejected at bounded hop limit"
else
	pass "C1 absolute symlink loop rejected at bounded hop limit"
fi
check "C1 absolute loop rejection names the state component" \
	grep -q 'internal state path escapes root: var/lib/sane' "$T/loop2.err"

# Relative internal symlinks (the original accepted path) remain accepted.
base
mkdir -p "$T/realvar"
rm -rf "$T/var"
ln -s realvar "$T/var"
expect_ok "C1 relative internal still accepted" run init
check "C1 relative internal state landed" \
	test -d "$T/realvar/lib/sane/reliability/snapshots"

rm -rf -- "$CW"

printf '\n--- P1-8: cmd_restore tar inspection, post-extract tree & snapshot manifest checks ---\n'
base
run init
python3 - "$T/hardlink.tar.gz" <<'PY'
import hashlib, io, sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    data = b'timestamp=2026-11-25T00:00:00Z\n'
    h = hashlib.sha256(data).hexdigest()
    mdata = f'{h}  ./meta\n'.encode()
    for name, payload in [
        ('var/lib/sane/reliability/snapshots/s1/meta', data),
        ('var/lib/sane/reliability/snapshots/s1/manifest.sha256', mdata),
        ('var/log/sane/reliability.log', b'log\n'),
    ]:
        ti = tarfile.TarInfo(name)
        ti.size = len(payload)
        tf.addfile(ti, io.BytesIO(payload))
    hl = tarfile.TarInfo('var/lib/sane/reliability/snapshots/s1/hl')
    hl.type = tarfile.LNKTYPE
    hl.linkname = '/etc/shadow'
    tf.addfile(hl)
PY
expect_fail "P1-8 restore rejects archive with hardlink (GNU tar)" run restore "$T/hardlink.tar.gz"
check "P1-8 hardlink was not restored" test ! -e "$T/var/lib/sane/reliability/snapshots/s1/hl"
if command -v busybox >/dev/null 2>&1; then
	mkdir -p "$T/bbbin"
	ln -sf "$(command -v busybox)" "$T/bbbin/tar"
	expect_fail "P1-8 restore rejects BusyBox hardlink '-... -> target'" \
		env PATH="$T/bbbin:$PATH" sh "$TOOL" --root "$T" restore "$T/hardlink.tar.gz"
else
	printf 'skip - P1-8 BusyBox hardlink variant (busybox not available)\n'
fi

base
run init
python3 - "$T/fifo.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    ti = tarfile.TarInfo('var/lib/sane/reliability/snapshots')
    ti.type = tarfile.DIRTYPE
    ti.mode = 0o755
    tf.addfile(ti)
    fi = tarfile.TarInfo('var/log/sane/pipe')
    fi.type = tarfile.FIFOTYPE
    fi.mode = 0o644
    tf.addfile(fi)
PY
expect_fail "P1-8 restore rejects FIFO in archive" run restore "$T/fifo.tar.gz"
check "P1-8 FIFO was not restored" test ! -e "$T/var/log/sane/pipe"

base
run init
python3 - "$T/dev.tar.gz" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    ti = tarfile.TarInfo('var/lib/sane/reliability/snapshots')
    ti.type = tarfile.DIRTYPE
    ti.mode = 0o755
    tf.addfile(ti)
    di = tarfile.TarInfo('var/log/sane/null')
    di.type = tarfile.CHRTYPE
    di.devmajor = 1
    di.devminor = 3
    di.mode = 0o666
    tf.addfile(di)
PY
expect_fail "P1-8 restore rejects device node in archive" run restore "$T/dev.tar.gz"

base
run init
python3 - "$T/suid.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    ti = tarfile.TarInfo('var/lib/sane/reliability/snapshots')
    ti.type = tarfile.DIRTYPE
    ti.mode = 0o755
    tf.addfile(ti)
    si = tarfile.TarInfo('var/log/sane/suid')
    si.size = 4
    si.mode = 0o4755
    tf.addfile(si, io.BytesIO(b'suid'))
PY
expect_fail "P1-8 restore rejects setuid file in archive" run restore "$T/suid.tar.gz"
check "P1-8 setuid file was not restored" test ! -e "$T/var/log/sane/suid"

base
run init
python3 - "$T/sgid.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    ti = tarfile.TarInfo('var/lib/sane/reliability/snapshots')
    ti.type = tarfile.DIRTYPE
    ti.mode = 0o755
    tf.addfile(ti)
    si = tarfile.TarInfo('var/log/sane/sgid')
    si.size = 4
    si.mode = 0o2755
    tf.addfile(si, io.BytesIO(b'sgid'))
PY
expect_fail "P1-8 restore rejects setgid file in archive" run restore "$T/sgid.tar.gz"

base
run init
mkdir -p "$T/nomanifest/var/lib/sane/reliability/snapshots/unverified/etc" "$T/nomanifest/var/log/sane"
printf 'sneaky\n' > "$T/nomanifest/var/lib/sane/reliability/snapshots/unverified/etc/passwd"
printf 'log\n' > "$T/nomanifest/var/log/sane/reliability.log"
tar -czf "$T/nomanifest.tar.gz" -C "$T/nomanifest" var
expect_fail "P1-8 restore rejects snapshot dir missing manifest.sha256" run restore "$T/nomanifest.tar.gz"
check "P1-8 unverified snapshot dir was not installed" test ! -e "$T/var/lib/sane/reliability/snapshots/unverified"

base
run init
run snapshot good1
run backup "$T/good1.tar.gz"
mkdir -p "$T/extrafile"
tar -xzf "$T/good1.tar.gz" -C "$T/extrafile"
printf 'unlisted\n' > "$T/extrafile/var/lib/sane/reliability/snapshots/good1/sneaky"
tar -czf "$T/extrafile.tar.gz" -C "$T/extrafile" var
T2=$(mktemp -d)
expect_fail "P1-8 restore rejects unmanifested file inside snapshot dir" sh -c \
	"sh '$TOOL' --root '$T2' restore '$T/extrafile.tar.gz'"
check "P1-8 unmanifested snapshot file was not installed" test ! -e "$T2/var/lib/sane/reliability/snapshots/good1/sneaky"
rm -rf -- "$T2"

# Pre-extract symlink + member write escape must be blocked before extraction.
base
run init
OUTSIDE=$(mktemp -d)
python3 - "$T/symwrite.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], 'w:gz') as tf:
    d = tarfile.TarInfo('var/lib/sane/reliability/snapshots')
    d.type = tarfile.DIRTYPE
    d.mode = 0o755
    tf.addfile(d)
    l1 = tarfile.TarInfo('var/lib/sane/reliability/snapshots/a')
    l1.type = tarfile.SYMTYPE
    l1.linkname = 'b/sub'
    tf.addfile(l1)
    l2 = tarfile.TarInfo('var/lib/sane/reliability/snapshots/b')
    l2.type = tarfile.SYMTYPE
    l2.linkname = '../../../../../../outside'
    tf.addfile(l2)
    f = tarfile.TarInfo('var/lib/sane/reliability/snapshots/a/pwned')
    f.size = 5
    tf.addfile(f, io.BytesIO(b'pwned'))
PY
expect_fail "P1-8 restore rejects multi-hop symlink + member escape pre-extract" run restore "$T/symwrite.tar.gz"
rm -rf -- "$OUTSIDE"

printf '\n--- P1-9: multi-hop symlink escape & sti_cand==sti_root ---\n'
base
run init
OUTSIDE=$(mktemp -d)
mkdir -p "$OUTSIDE/sub"
printf 'keep-outside\n' > "$OUTSIDE/sub/pwned"
ln -s "$OUTSIDE" "$T/etc/escape"
ln -s escape/sub "$T/etc/tricky"
mkdir -p "$T/payload/etc/tricky"
printf 'pwned\n' > "$T/payload/etc/tricky/pwned"
(cd "$T/payload" && sha256sum etc/tricky/pwned > manifest.sha256)
expect_fail "P1-9 upgrade rejects multi-hop symlink escape (tricky -> escape/sub)" \
	run upgrade "$T/payload"
check "P1-9 upgrade left external file intact" \
	grep -q '^keep-outside$' "$OUTSIDE/sub/pwned"

base
run init
OUTSIDE=$(mktemp -d)
mkdir -p "$OUTSIDE/sub"
printf 'keep-outside\n' > "$OUTSIDE/sub/pwned"
run snapshot mhop_rb
mkdir -p "$T/var/lib/sane/reliability/snapshots/mhop_rb/etc/tricky"
printf 'pwned\n' > "$T/var/lib/sane/reliability/snapshots/mhop_rb/etc/tricky/pwned"
(cd "$T/var/lib/sane/reliability/snapshots/mhop_rb" && \
	find . -type f ! -name manifest.sha256 -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > manifest.sha256)
ln -s "$OUTSIDE" "$T/etc/escape"
ln -s escape/sub "$T/etc/tricky"
expect_fail "P1-9 rollback rejects multi-hop symlink escape" run rollback mhop_rb
check "P1-9 rollback left external file intact" \
	grep -q '^keep-outside$' "$OUTSIDE/sub/pwned"

base
run init
OUTSIDE=$(mktemp -d)
mkdir -p "$OUTSIDE/sub"
printf 'keep-outside\n' > "$OUTSIDE/sub/pwned"
run snapshot mhop_nf
printf 'etc/tricky/pwned\n' > "$T/var/lib/sane/reliability/snapshots/mhop_nf/new-files"
(cd "$T/var/lib/sane/reliability/snapshots/mhop_nf" && \
	find . -type f ! -name manifest.sha256 -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > manifest.sha256)
ln -s "$OUTSIDE" "$T/etc/escape"
ln -s escape/sub "$T/etc/tricky"
expect_fail "P1-9 new-files deletion rejects multi-hop symlink escape" run rollback mhop_nf
check "P1-9 new-files deletion did not delete external file" test -f "$OUTSIDE/sub/pwned"

base
run init
OUTSIDE=$(mktemp -d)
mkdir -p "$OUTSIDE/sub"
run snapshot mhop_sym
printf 'etc/hostname\n%s\n' "$T/etc/tricky/pwned" \
	> "$T/var/lib/sane/reliability/snapshots/mhop_sym/symlinks"
(cd "$T/var/lib/sane/reliability/snapshots/mhop_sym" && \
	find . -type f ! -name manifest.sha256 -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > manifest.sha256)
ln -s "$OUTSIDE" "$T/etc/escape"
ln -s escape/sub "$T/etc/tricky"
expect_fail "P1-9 symlink_target_inside rejects multi-hop escaping target" run rollback mhop_sym
check "P1-9 symlink_target_inside created no escaping symlink" test ! -L "$T/etc/hostname"
rm -rf -- "$OUTSIDE"

# sti_cand == sti_root must be accepted cleanly (relative '..' and absolute $ROOT)
base
run init
ln -s .. "$T/etc/hostname"
expect_ok "P1-9 snapshot records symlink targeting root (..)" run snapshot rootrel
rm -f "$T/etc/hostname"
printf 'placeholder\n' > "$T/etc/hostname"
expect_ok "P1-9 rollback restores symlink targeting root (..)" run rollback rootrel
check "P1-9 root-targeting symlink preserved '..'" test "$(readlink "$T/etc/hostname")" = ".."

base
run init
ln -s "$T" "$T/etc/hostname"
expect_ok "P1-9 snapshot records symlink targeting absolute root" run snapshot rootabs
rm -f "$T/etc/hostname"
printf 'placeholder\n' > "$T/etc/hostname"
expect_ok "P1-9 rollback restores symlink targeting absolute root" run rollback rootabs
check "P1-9 absolute root-targeting symlink preserved" test "$(readlink "$T/etc/hostname")" = "$T"

printf '\n--- P2#7/#8 & P3#13: mv -fT, net-recover containment, LOCK_OWNED ---\n'
base
run init
mkdir -p "$T/etc/initdir"
rm -f "$T/etc/init.conf"
ln -s initdir "$T/etc/init.conf"
mkdir -p "$T/payload/etc"
printf 'network:once:/bin/sleep 9\n' > "$T/payload/etc/init.conf"
(cd "$T/payload" && sha256sum etc/init.conf > manifest.sha256)
expect_ok "P2#8 upgrade replaces destination symlink-to-dir atomically" run upgrade "$T/payload"
check "P2#8 upgrade replaced symlink with regular file" sh -c \
	"[ -f '$T/etc/init.conf' ] && [ ! -L '$T/etc/init.conf' ]"
check "P2#8 upgrade did not leak temp inside symlinked dir" sh -c \
	"! ls '$T/etc/initdir/.sane-rel.'* >/dev/null 2>&1"

setup_net_recovery
OUTSIDE=$(mktemp -d)
printf 'nameserver 8.8.8.8\n' > "$OUTSIDE/resolv"
rm -f "$T/etc/resolv.conf"
ln -s "$OUTSIDE/resolv" "$T/etc/resolv.conf"
expect_fail "P2#8 net-recover rejects escaping etc/resolv.conf symlink" run_net_recover
check "P2#8 net-recover did not touch external resolv target" \
	grep -q '^nameserver 8\.8\.8\.8$' "$OUTSIDE/resolv"
rm -rf -- "$OUTSIDE"

setup_net_recovery
mkdir -p "$T/etc/resolvdir"
rm -f "$T/etc/resolv.conf"
ln -s resolvdir "$T/etc/resolv.conf"
expect_ok "P2#8 net-recover replaces internal symlink-to-dir atomically" run_net_recover
check "P2#8 net-recover replaced symlink with regular resolv.conf" sh -c \
	"[ -f '$T/etc/resolv.conf' ] && [ ! -L '$T/etc/resolv.conf' ]"
check "P2#8 net-recover leaked nothing inside resolvdir" sh -c \
	"! ls '$T/etc/resolvdir/.sane-net-recover.'* >/dev/null 2>&1"

# PID reuse: exec keeps $$, so lock/pid == $$ on disk with LOCK_OWNED=0 must
# still be treated as stale, run heal_snapshot_swaps, and release lock on exit.
base
run init
run snapshot healme
mv "$T/var/lib/sane/reliability/snapshots/healme" \
	"$T/var/lib/sane/reliability/snapshots/.old.healme"
expect_ok "P2#7 PID reuse steals stale lock, heals swap, and releases lock" \
	sh -c 'mkdir -p "$1/var/lib/sane/reliability/lock" && printf "%s\n" "$$" > "$1/var/lib/sane/reliability/lock/pid" && exec sh "$2" --root "$1" snapshot reused' \
	sh "$T" "$TOOL"
check "P2#7 PID reuse healed interrupted swap" test -d "$T/var/lib/sane/reliability/snapshots/healme"
check "P2#7 PID reuse created new snapshot" test -d "$T/var/lib/sane/reliability/snapshots/reused"
check "P2#7 PID reuse released lock on exit" test ! -e "$T/var/lib/sane/reliability/lock"

# P3#13: dangling abs-symlink root has no '//'; backup refuses dangling symlink;
# upgrade blocks metadata-colliding target new-files.
base
ln -s "$T/fresh-abs-target" "$T/absdangling"
OUT_V=$(sh "$TOOL" -v --root "$T/absdangling" init)
check "P3#13 canonicalize_root emits no doubled slash" sh -c \
	"printf '%s\n' '$OUT_V' | grep -q 'in $T/fresh-abs-target/var/lib/sane/reliability' && ! printf '%s\n' '$OUT_V' | grep -q '//'"

base
run init
run snapshot keepb
ln -s "$T/does-not-exist" "$T/dangling-backup.tar.gz"
expect_fail "P3#13 backup refuses to overwrite dangling symlink without --force" \
	run backup "$T/dangling-backup.tar.gz"

base
run init
mkdir -p "$T/payload"
printf 'collision\n' > "$T/payload/new-files"
(cd "$T/payload" && sha256sum new-files > manifest.sha256)
expect_fail "P3#13 upgrade rejects payload target colliding with snapshot metadata" \
	run upgrade "$T/payload"

printf '\nPhase C reliability tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
