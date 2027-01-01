#!/usr/bin/env bash
# scripts/test-sane-base-network.sh
#
# Concurrency/lock, bad network and clock tests (test.txt "Tekanan resource"):
#   - flock contention: one writer wins; others fail clearly; no lock stealing;
#     missing flock fails closed; killing the holder releases the lock
#   - many concurrent spm invocations leave a consistent root
#   - bad network: DNS failure, TLS failure, truncated object, different object
#     for the same version; partial cache is never treated as valid
#   - clock backwards/forwards for expiry, replay and generation comparison
set -u

SANE_BASE_SUITE_NAME="Sane-base network/lock/clock suite"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

SERVER_PID=""
cleanup_net() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    sb_cleanup
}
trap cleanup_net EXIT

section() { printf '\n---- %s ----\n' "$1"; }

kill_tree() {
    local parent="$1" child
    for child in $(pgrep -P "$parent" 2>/dev/null || true); do
        kill_tree "$child"
    done
    kill -KILL "$parent" 2>/dev/null || true
}

base="$SB_TMP/base-g1"
sb_install_gen "$base" 1 > "$SB_TMP/base.out" 2>&1 || {
    echo "cannot prepare base G1 root" >&2
    exit 1
}
mapfile -t g1_archives < <(sb_gen_archives 1)
mapfile -t g2_archives < <(sb_gen_archives 2)

fresh_g1() {
    rm -rf "$1"
    cp -a "$base" "$1"
}

# -----------------------------------------------------------------------------
# 1. Lock contention, stale lock recovery and concurrent invocations
# -----------------------------------------------------------------------------
section "1. Lock contention and concurrency"
lock_root="$SB_TMP/lock-root"
fresh_g1 "$lock_root"
lock_file="$lock_root/var/lib/spm/spm.lock"
lock_inode_before="$(stat -c '%i' "$lock_file")"
lock_marker="$SB_TMP/lock-marker"
rm -f "$lock_marker"
(
    flock -x 9 || exit 1
    : > "$lock_marker"
    sleep 30
) 9>"$lock_file" &
holder_pid=$!
i=0
while [ ! -f "$lock_marker" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
lock_ok=1
ln_detail=""
for cmd in status list "world list"; do
    rc=0
    # shellcheck disable=SC2086
    sb_spm --root "$lock_root" $cmd > "$SB_TMP/lock-$RANDOM.out" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        lock_ok=0; ln_detail="${ln_detail}'$cmd' succeeded while lock held; "
    fi
done
status_held_rc=0
status_held_out="$(sb_spm --root "$lock_root" status 2>&1)" || status_held_rc=$?
if [ "$status_held_rc" -ne 0 ] && \
   printf '%s\n' "$status_held_out" | grep -q 'another spm process holds it'; then
    :
else
    lock_ok=0
    ln_detail="${ln_detail}status_held_rc=$status_held_rc out=$status_held_out; "
fi
if [ "$lock_ok" -eq 1 ] && [ "$(stat -c '%i' "$lock_file")" = "$lock_inode_before" ]; then
    sb_ok "exclusive lock holder blocks status/list/world and lock inode stays stable"
else
    sb_bad "exclusive lock holder blocks status/list/world and lock inode stays stable" "$ln_detail"
fi
kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
rc=0
sb_spm --root "$lock_root" status > /dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
    sb_ok "releasing the lock holder makes spm usable again"
else
    sb_bad "releasing the lock holder makes spm usable again" "rc=$rc"
fi

# Missing flock in PATH must fail closed (no mkdir/unlocked fallback).
nofock="$SB_TMP/noflock"
mkdir -p "$nofock"
for f in /usr/bin/* /bin/*; do
    bn="${f##*/}"
    [ "$bn" = "flock" ] && continue
    [ -e "$nofock/$bn" ] || ln -s "$f" "$nofock/$bn" 2>/dev/null || true
done
rc=0
nofock_out="$(env SANE_BASE_SPM_PATH_ONLY="$nofock" PATH="$nofock" sh "$SPM_BIN" --root "$lock_root" status 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && \
   printf '%s\n' "$nofock_out" | grep -q 'flock(1) is required'; then
    sb_ok "missing flock(1) fails closed without touching the database"
else
    sb_bad "missing flock(1) fails closed without touching the database" \
        "rc=$rc out=$nofock_out"
fi

# Eight concurrent explicit installs: every invocation must either succeed or
# fail clearly on the lock; no interleaving corruption. Then retry failures.
conc_dir="$SB_TMP/conc"
mkdir -p "$conc_dir"
conc_archives=()
for i in $(seq 0 7); do
    n="$(printf 'conc%d' "$i")"
    out="$conc_dir/$n-1.0-1-x86_64.spm.tar.xz"
    python3 "$SANE_BASE_HARNESS" build-payload-package --out "$out" \
        --name "$n" --version 1.0 --release 1 --files 0 >/dev/null 2>&1 || \
        sb_bad "build $n" "failed"
    conc_archives+=("$out")
done
conc_root="$SB_TMP/conc-root"
fresh_g1 "$conc_root"
conc_pids=()
for i in $(seq 0 7); do
    sb_spm --root "$conc_root" install "${conc_archives[$i]}" \
        > "$conc_dir/out-$i.log" 2>&1 &
    conc_pids+=("$!")
done
conc_bad=0
conc_bad_detail=""
conc_success=0
for i in $(seq 0 7); do
    rc=0
    wait "${conc_pids[$i]}" || rc=$?
    n="$(printf 'conc%d' "$i")"
    if [ "$rc" -eq 0 ]; then
        conc_success=$((conc_success + 1))
        [ -d "$conc_root/var/lib/spm/installed/$n" ] || {
            conc_bad=1; conc_bad_detail="${conc_bad_detail}$n succeeded but not installed; "; }
    else
        if ! grep -q 'another spm process holds it' "$conc_dir/out-$i.log"; then
            conc_bad=1
            conc_bad_detail="${conc_bad_detail}$n failed without lock message: $(tail -2 "$conc_dir/out-$i.log" | tr '\n' ' '); "
        fi
        [ -d "$conc_root/var/lib/spm/installed/$n" ] && {
            conc_bad=1; conc_bad_detail="${conc_bad_detail}$n failed but installed; "; }
    fi
done
if [ "$conc_bad" -eq 0 ] && [ "$conc_success" -ge 1 ] && \
   [ -z "$(find "$conc_root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    sb_ok "8 concurrent installs: $conc_success succeeded, the rest failed clearly on the lock, no staging left"
else
    sb_bad "8 concurrent installs: $conc_success succeeded, the rest failed clearly on the lock, no staging left" \
        "$conc_bad_detail"
fi
for i in $(seq 0 7); do
    n="$(printf 'conc%d' "$i")"
    if [ ! -d "$conc_root/var/lib/spm/installed/$n" ]; then
        rc=0
        sb_spm --root "$conc_root" install "${conc_archives[$i]}" \
            > "$conc_dir/retry-$i.log" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || {
            conc_bad=1
            conc_bad_detail="${conc_bad_detail}retry $n rc=$rc; "
        }
    fi
done
conc_world="sane-base"
for i in $(seq 0 7); do conc_world="${conc_world},$(printf 'conc%d' "$i")"; done
sb_oracle_check "oracle passes after concurrent installs and retries" \
    "$conc_root" --expect-generation 1 --expect-world "$conc_world" --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"

# Kill a real lock holder mid-transaction: the OS releases the flock, the next
# command succeeds and recovery cleans the partial staging tree.
kill_root="$SB_TMP/lock-kill-root"
fresh_g1 "$kill_root"
real_tar="$(command -v tar)"
slowbin="$SB_TMP/slowbin"
mkdir -p "$slowbin"
cat > "$slowbin/tar" <<EOF
#!/bin/sh
if [ "\${SPM_TEST_SLOW_TAR:-0}" = "1" ]; then
    extracting=0
    matches=0
    for a in "\$@"; do
        [ "\$a" = "-xf" ] && extracting=1
        case "\$a" in *"\${SPM_TEST_SLOW_TAR_MATCH:-}"*) [ -n "\${SPM_TEST_SLOW_TAR_MATCH:-}" ] && matches=1 ;; esac
    done
    if [ "\$extracting" = 1 ] && [ "\$matches" = 1 ]; then
        "$real_tar" "\$@" ./.META/package ./.META/files ./.META/depends ./.META/sha256 \
            ./x/usr/bin/lockpkg >/dev/null 2>&1
        : > "\$SPM_TEST_SLOW_TAR_MARKER"
        exec sleep 60
    fi
fi
exec "$real_tar" "\$@"
EOF
chmod +x "$slowbin/tar"
lockpkg="$SB_TMP/lockpkg-1.0-1-x86_64.spm.tar.xz"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$lockpkg" \
    --name lockpkg --version 1.0 --release 1 --files 0 >/dev/null 2>&1 || \
    sb_bad "build lockpkg" "failed"
slow_marker="$SB_TMP/lock-slow.marker"
rm -f "$slow_marker"
env SANE_BASE_SPM_PATH_PREFIX="$slowbin" PATH="$slowbin:$PATH" SPM_TEST_SLOW_TAR=1 \
    SPM_TEST_SLOW_TAR_MATCH="archive.spm" \
    SPM_TEST_SLOW_TAR_MARKER="$slow_marker" \
    sh "$SPM_BIN" --root "$kill_root" install "$lockpkg" \
    > "$SB_TMP/lock-kill.out" 2>&1 &
holder_pid=$!
i=0
while [ ! -f "$slow_marker" ] && [ "$i" -lt 600 ]; do i=$((i + 1)); sleep 0.05; done
rc=0
contend_out="$(sb_spm --root "$kill_root" status 2>&1)" || rc=$?
kill_tree "$holder_pid"
wait "$holder_pid" 2>/dev/null || true
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
rc2=0
sb_spm --root "$kill_root" status > "$SB_TMP/lock-kill-status.out" 2>&1 || rc2=$?
rc3=0
sb_spm --root "$kill_root" recover > "$SB_TMP/lock-kill-recover.out" 2>&1 || rc3=$?
if [ -f "$slow_marker" ] && [ "$rc" -ne 0 ] && \
   printf '%s\n' "$contend_out" | grep -q 'another spm process holds it' && \
   [ "$rc2" -eq 0 ] && [ "$rc3" -eq 0 ] && \
   [ -z "$(find "$kill_root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    sb_ok "SIGKILL of a real lock holder releases the lock and recovery cleans staging (no stale lock)"
else
    sb_bad "SIGKILL of a real lock holder releases the lock and recovery cleans staging (no stale lock)" \
        "marker=$([ -f "$slow_marker" ] && echo yes || echo no) contend_rc=$rc contend=$contend_out status_rc=$rc2 recover_rc=$rc3"
fi
sb_oracle_check "oracle passes after the killed lock holder is recovered" \
    "$kill_root" --expect-generation 1 --expect-world sane-base --expect-plan none

# -----------------------------------------------------------------------------
# 2. Bad network
# -----------------------------------------------------------------------------
section "2. Bad network"
cat > "$SB_TMP/repo_server.py" <<'PYEOF'
import argparse, http.server, os, socketserver, time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--mode", default="ok")  # ok | truncate | corrupt
    args = ap.parse_args()
    root = os.path.abspath(args.root)

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, fmt, *a):
            pass

        def do_GET(self):
            path = self.path.split("?", 1)[0].lstrip("/")
            if not path or ".." in path.split("/"):
                self.send_error(404)
                return
            fp = os.path.join(root, path)
            if not os.path.isfile(fp):
                self.send_error(404)
                return
            with open(fp, "rb") as f:
                data = f.read()
            is_pkg = path.endswith(".spm.tar.xz")
            mode = args.mode if is_pkg else "ok"
            if mode == "corrupt" and data:
                data = bytes([data[0] ^ 0xff]) + data[1:]
            if mode == "truncate":
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                try:
                    self.wfile.write(data[:512])
                    self.wfile.flush()
                except Exception:
                    pass
                self.close_connection = True
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except Exception:
                pass

    class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
        allow_reuse_address = True
        daemon_threads = True

    srv = Server(("127.0.0.1", 0), Handler)
    with open(args.port_file, "w") as f:
        f.write(str(srv.server_address[1]) + "\n")
    srv.serve_forever()


if __name__ == "__main__":
    main()
PYEOF

sb_setup_minisign "$SB_TMP/minisign-bin"
minisign -G -W -p "$SB_TMP/test.pub" -s "$SB_TMP/test.key" >/dev/null 2>&1 || {
    echo "cannot generate throwaway minisign key" >&2
    exit 1
}
PUBLISH="$SANE_BASE_REPO_ROOT/scripts/publish-repo.sh"
FETCH="$SANE_BASE_REPO_ROOT/scripts/fetch-repo.sh"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen2" --out "$SB_TMP/repo-g2" \
    --manifest "$SB_FIXTURE/manifests/gen2.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/net-pub.out" 2>&1 || {
    echo "publish G2 failed: $(tail -3 "$SB_TMP/net-pub.out")" >&2
    exit 1
}
WWW="$SB_TMP/www-g2"
rm -rf "$WWW"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$WWW/packages/"
cp "$SB_TMP/repo-g2/index.json" "$WWW/index.json"
cp "$SB_TMP/repo-g2/index.json.sig" "$WWW/index.json.sig"
sb_make_spm_wrapper "$SB_TMP/bin"

start_net_server() {
    local mode="$1"
    local pf="$SB_TMP/net-server.port"
    rm -f "$pf"
    python3 "$SB_TMP/repo_server.py" --root "$WWW" --mode "$mode" --port-file "$pf" \
        > "$SB_TMP/net-server.log" 2>&1 &
    SERVER_PID=$!
    local i=0
    while [ ! -s "$pf" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
    NET_PORT="$(cat "$pf" 2>/dev/null || true)"
    [ -n "$NET_PORT" ]
}
stop_net_server() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
        SERVER_PID=""
    fi
}

# DNS failure
rm -rf "$SB_TMP/net-dns"
rc=0
env SPM_REPO_STATE_DIR="$SB_TMP/state-dns" \
    sh "$FETCH" -r "http://no-such-host.invalid" -k "$SB_TMP/test.pub" --insecure \
    -d "$SB_TMP/net-dns" sane-base > "$SB_TMP/net-dns.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'cannot reach any repository mirror' "$SB_TMP/net-dns.out" && \
   [ ! -e "$SB_TMP/net-dns" ]; then
    sb_ok "DNS failure fails cleanly and leaves no destination files"
else
    sb_bad "DNS failure fails cleanly and leaves no destination files" \
        "rc=$rc out=$(tail -3 "$SB_TMP/net-dns.out" | tr '\n' ' ')"
fi

# TLS failure: https URL against a plain HTTP server.
start_net_server ok || sb_bad "start http server for TLS test" "failed"
rm -rf "$SB_TMP/net-tls"
rc=0
env SPM_REPO_STATE_DIR="$SB_TMP/state-tls" \
    sh "$FETCH" -r "https://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    -d "$SB_TMP/net-tls" sane-base > "$SB_TMP/net-tls.out" 2>&1 || rc=$?
stop_net_server
if [ "$rc" -ne 0 ] && grep -q 'cannot reach any repository mirror' "$SB_TMP/net-tls.out" && \
   [ ! -e "$SB_TMP/net-tls" ]; then
    sb_ok "TLS handshake failure fails cleanly and leaves no destination files"
else
    sb_bad "TLS handshake failure fails cleanly and leaves no destination files" \
        "rc=$rc out=$(tail -3 "$SB_TMP/net-tls.out" | tr '\n' ' ')"
fi

# Truncated object (connection drop mid-object)
start_net_server truncate || sb_bad "start truncating server" "failed"
rm -rf "$SB_TMP/net-trunc"
rc=0
env SPM_REPO_STATE_DIR="$SB_TMP/state-trunc" \
    sh "$FETCH" -r "http://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    -d "$SB_TMP/net-trunc" sane-base > "$SB_TMP/net-trunc.out" 2>&1 || rc=$?
stop_net_server
if [ "$rc" -ne 0 ] && \
   { [ ! -d "$SB_TMP/net-trunc" ] || [ -z "$(ls -A "$SB_TMP/net-trunc" 2>/dev/null)" ]; } && \
   [ -z "$(ls -A "$SB_HOST_TMP" 2>/dev/null)" ]; then
    sb_ok "truncated object fails cleanly, exposes no partial files and leaves no temp leftovers"
else
    sb_bad "truncated object fails cleanly, exposes no partial files and leaves no temp leftovers" \
        "rc=$rc dest=[$(ls -A "$SB_TMP/net-trunc" 2>/dev/null | tr '\n' ' ')] tmp=[$(ls -A "$SB_HOST_TMP" 2>/dev/null | tr '\n' ' ')] out=$(tail -3 "$SB_TMP/net-trunc.out" | tr '\n' ' ')"
fi

# Same version serves a different object (corrupted bytes)
start_net_server corrupt || sb_bad "start corrupting server" "failed"
rm -rf "$SB_TMP/net-corrupt"
rc=0
env SPM_REPO_STATE_DIR="$SB_TMP/state-corrupt" \
    sh "$FETCH" -r "http://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    -d "$SB_TMP/net-corrupt" sane-base > "$SB_TMP/net-corrupt.out" 2>&1 || rc=$?
stop_net_server
if [ "$rc" -ne 0 ] && grep -q 'SHA-256 mismatch' "$SB_TMP/net-corrupt.out" && \
   { [ ! -d "$SB_TMP/net-corrupt" ] || [ -z "$(ls -A "$SB_TMP/net-corrupt" 2>/dev/null)" ]; }; then
    sb_ok "server serving different bytes for the same version is rejected by SHA-256 verification"
else
    sb_bad "server serving different bytes for the same version is rejected by SHA-256 verification" \
        "rc=$rc dest=[$(ls -A "$SB_TMP/net-corrupt" 2>/dev/null | tr '\n' ' ')] out=$(tail -3 "$SB_TMP/net-corrupt.out" | tr '\n' ' ')"
fi

# Good server succeeds after all the failures
start_net_server ok || sb_bad "start good server" "failed"
rm -rf "$SB_TMP/net-good"
rc=0
env SPM_REPO_STATE_DIR="$SB_TMP/state-good" \
    sh "$FETCH" -r "http://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    -d "$SB_TMP/net-good" sane-base > "$SB_TMP/net-good.out" 2>&1 || rc=$?
stop_net_server
good_hash_rc=0
if [ "$rc" -eq 0 ] && [ "$(ls "$SB_TMP/net-good" 2>/dev/null | wc -l | tr -d ' ')" -eq 6 ]; then
    python3 - "$SB_TMP/repo-g2/index.json" "$SB_TMP/net-good" <<'PYEOF' || good_hash_rc=1
import hashlib, json, os, sys
idx = json.load(open(sys.argv[1]))
d = sys.argv[2]
for p in idx["packages"]:
    fp = os.path.join(d, os.path.basename(p["file"]))
    got = hashlib.sha256(open(fp, "rb").read()).hexdigest()
    if got != p["sha256"]:
        sys.exit(1)
PYEOF
fi
if [ "$rc" -eq 0 ] && [ "$good_hash_rc" -eq 0 ]; then
    sb_ok "retry against a good server downloads all 6 archives with matching sha256"
else
    sb_bad "retry against a good server downloads all 6 archives with matching sha256" \
        "rc=$rc hash_rc=$good_hash_rc dest=$(ls -A "$SB_TMP/net-good" 2>/dev/null | tr '\n' ' ') out=$(tail -3 "$SB_TMP/net-good.out" | tr '\n' ' ')"
fi

# -----------------------------------------------------------------------------
# 3. Clock backwards/forwards: expiry, replay, generation comparison
# -----------------------------------------------------------------------------
section "3. Clock backwards/forwards"
real_date="$(command -v date)"
fakebin="$SB_TMP/fakebin"
mkdir -p "$fakebin"
cat > "$fakebin/date" <<EOF
#!/bin/sh
if [ -n "\${FAKE_NOW:-}" ] && [ "\$1" = "-u" ] && [ "\$2" = "+%Y-%m-%dT%H:%M:%SZ" ]; then
    printf '%s\n' "\$FAKE_NOW"
    exit 0
fi
exec "$real_date" "\$@"
EOF
chmod +x "$fakebin/date"

# Expired index (clock far in the future)
root="$SB_TMP/clock-root"
fresh_g1 "$root"
start_net_server ok || sb_bad "start server for clock tests" "failed"
rm -rf "$SB_TMP/state-clock"
rc=0
env PATH="$fakebin:$PATH" FAKE_NOW="2030-01-01T00:00:00Z" \
    SPM_REPO_STATE_DIR="$SB_TMP/state-clock" \
    sh "$FETCH" -r "http://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    --install sane-base > "$SB_TMP/clock-expired.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'repository index expired' "$SB_TMP/clock-expired.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ -z "$(ls -A "$SB_TMP/state-clock" 2>/dev/null)" ]; then
    sb_ok "clock forward past expiry rejects the index before any state change"
else
    sb_bad "clock forward past expiry rejects the index before any state change" \
        "rc=$rc out=$(tail -3 "$SB_TMP/clock-expired.out" | tr '\n' ' ') state=$(ls -A "$SB_TMP/state-clock" 2>/dev/null | tr '\n' ' ')"
fi

# Clock backwards (before the index expired) is accepted and installs G2
rm -rf "$SB_TMP/state-clock-back"
rc=0
env SANE_BASE_TARGET_ROOT="$root" PATH="$fakebin:$SB_TMP/bin:$PATH" \
    FAKE_NOW="2020-01-01T00:00:00Z" \
    SPM_REPO_STATE_DIR="$SB_TMP/state-clock-back" \
    sh "$FETCH" -r "http://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    --install sane-base > "$SB_TMP/clock-back.out" 2>&1 || rc=$?
stop_net_server
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "clock backwards (before expiry) still accepts the index and installs G2"
else
    sb_bad "clock backwards (before expiry) still accepts the index and installs G2" \
        "rc=$rc out=$(tail -5 "$SB_TMP/clock-back.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after clock-backwards install" \
    "$root" --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"

# Replay protection does not depend on the clock: old index still rejected
if [ ! -f "$SB_TMP/index1.json" ]; then
    bash "$PUBLISH" --packages "$SB_FIXTURE/gen1" --out "$SB_TMP/repo-g1" \
        --manifest "$SB_FIXTURE/manifests/gen1.manifest" \
        --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/net-pub1.out" 2>&1 || {
        echo "publish G1 failed: $(tail -3 "$SB_TMP/net-pub1.out")" >&2
        exit 1
    }
    cp "$SB_TMP/repo-g1/index.json" "$SB_TMP/index1.json"
    cp "$SB_TMP/repo-g1/index.json.sig" "$SB_TMP/index1.json.sig"
fi
start_net_server ok || sb_bad "start server for replay clock test" "failed"
cp "$SB_TMP/index1.json" "$WWW/index.json"
cp "$SB_TMP/index1.json.sig" "$WWW/index.json.sig"
rc=0
env PATH="$fakebin:$PATH" FAKE_NOW="2020-01-01T00:00:00Z" \
    SPM_REPO_STATE_DIR="$SB_TMP/state-clock-back" \
    sh "$FETCH" -r "http://127.0.0.1:$NET_PORT" -k "$SB_TMP/test.pub" --insecure \
    --install sane-base > "$SB_TMP/clock-replay.out" 2>&1 || rc=$?
stop_net_server
if [ "$rc" -ne 0 ] && grep -q 'possible rollback' "$SB_TMP/clock-replay.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "replay of an older index is still rejected when the clock is set backwards"
else
    sb_bad "replay of an older index is still rejected when the clock is set backwards" \
        "rc=$rc out=$(tail -3 "$SB_TMP/clock-replay.out" | tr '\n' ' ')"
fi

# Generation comparison is clock independent
cmp1="$(env PATH="$fakebin:$PATH" FAKE_NOW="2030-01-01T00:00:00Z" "$SPM_RESOLVE_HELPER" compare 2-1 1-1 2>&1 || true)"
cmp2="$(env PATH="$fakebin:$PATH" FAKE_NOW="2020-01-01T00:00:00Z" "$SPM_RESOLVE_HELPER" compare 1-1 2-1 2>&1 || true)"
if [ "$cmp1" = "1" ] && [ "$cmp2" = "-1" ]; then
    sb_ok "version/generation comparison is unaffected by clock changes"
else
    sb_bad "version/generation comparison is unaffected by clock changes" \
        "2-1 vs 1-1 = '$cmp1' (want 1), 1-1 vs 2-1 = '$cmp2' (want -1)"
fi

# Rollback with the clock far in the future still works (no wall-clock gate)
rc=0
PATH="$fakebin:$PATH" FAKE_NOW="2035-06-01T00:00:00Z" \
    sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/clock-rollback.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ "$("$root/usr/bin/core-a")" = "core-a 1-1" ]; then
    sb_ok "explicit rollback succeeds with the clock far in the future"
else
    sb_bad "explicit rollback succeeds with the clock far in the future" \
        "rc=$rc out=$(tail -3 "$SB_TMP/clock-rollback.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after clock-forward rollback" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

sb_summary
