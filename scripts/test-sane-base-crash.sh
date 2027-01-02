#!/usr/bin/env bash
# scripts/test-sane-base-crash.sh
#
# Crash / power-loss matrix for sane-base generation upgrades (test.txt
# "Crash dan power loss matrix"): inject failures at every phase boundary
# with SIGINT, SIGTERM and SIGKILL, then recover + resume and run the root
# consistency oracle. Covers:
#   - plan persisted (after plan journal written)
#   - before/after staging extraction
#   - mid file commit of first / middle / last member
#   - installed record written, providers updated, DB switched
#   - commit marker / commit sentinel
#   - after first / middle / last member
#   - right before the target sane-base record is written
#   - after the sane-base record is durable but before plan cleanup
#   - plan phase transitions and final cleanup
#   - repository download: before download, mid download (dropped connection),
#     after download before verification (tampered object), and signals
#     delivered during a slow download
#   - mid-extraction SIGKILL with a large package (real partial staging tree)
#   - regression: rollback after a newly created/replaced symlink was committed
set -u

SANE_BASE_SUITE_NAME="Sane-base crash matrix"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

SERVER_PID=""
cleanup_crash() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    sb_cleanup
}
trap cleanup_crash EXIT

section() { printf '\n---- %s ----\n' "$1"; }

# Kill a process and every descendant (the lock fd is inherited by children,
# so leaving a grandchild alive keeps the target lock held).
kill_tree() {
    local parent="$1" child
    for child in $(pgrep -P "$parent" 2>/dev/null || true); do
        kill_tree "$child"
    done
    kill -KILL "$parent" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# 1. Local upgrade G1 -> G2 crash matrix (SIGINT / SIGTERM / SIGKILL)
# -----------------------------------------------------------------------------
section "1. Plan/apply crash matrix (G1 -> G2)"
base="$SB_TMP/base-g1"
if ! sb_install_gen "$base" 1 > "$SB_TMP/base.out" 2>&1; then
    echo "cannot prepare base G1 root: $(tail -5 "$SB_TMP/base.out")" >&2
    exit 1
fi
touch "$base/.spm-test-root"
mapfile -t g2_archives < <(sb_gen_archives 2)
sb_oracle_check "oracle passes on base G1 root before crashes" \
    "$base" --expect-generation 1 --expect-world sane-base --expect-plan none

# Production scripts/spm must not contain crash hooks: the instrumented copy
# lives only in the suite temp dir. Also prove the environment variables are
# inert when the production script is used.
if python3 "$SANE_BASE_INSTRUMENT" --check-clean --src "$SANE_BASE_REAL_SPM" > "$SB_TMP/clean-check.out" 2>&1; then
    sb_ok "production scripts/spm contains no SPM_TEST_CRASH hooks"
else
    sb_bad "production scripts/spm contains no SPM_TEST_CRASH hooks" "$(cat "$SB_TMP/clean-check.out")"
fi
prod_inert="$SB_TMP/prod-inert"
rm -rf "$prod_inert"
cp -a "$base" "$prod_inert"
inert_rc=0
env SPM_TEST_CRASH_AT=apply-file-libx-1 SPM_TEST_CRASH_MODE=kill \
    sh "$SANE_BASE_REAL_SPM" --root "$prod_inert" upgrade "${g2_archives[@]}" \
    > "$SB_TMP/prod-inert.out" 2>&1 || inert_rc=$?
inert_orc=0
inert_oracle="$(sb_oracle "$prod_inert" --expect-generation 2 --expect-world sane-base --expect-plan none 2>&1)" || inert_orc=$?
if [ "$inert_rc" -eq 0 ] && [ "$inert_orc" -eq 0 ] && \
   [ -z "$(find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    sb_ok "SPM_TEST_CRASH_* environment variables are inert on production scripts/spm"
else
    sb_bad "SPM_TEST_CRASH_* environment variables are inert on production scripts/spm" \
        "rc=$inert_rc orc=$inert_orc out=$(tail -3 "$SB_TMP/prod-inert.out" | tr '\n' ' ') oracle=$(printf '%s\n' "$inert_oracle" | tail -2 | tr '\n' ' ')"
fi

# id|hook|expected installed sane-base version after the crash
crash_points=(
    "plan-persisted|upgrade-planned|1-1"
    "extract-pre|apply-pre-extract|1-1"
    "extract-post|apply-post-extract|1-1"
    "file-first-member|apply-file-added-1|1-1"
    "file-middle-member|apply-file-libx-1|1-1"
    "file-last-member|apply-file-core-a-1|1-1"
    "installed-record|post-installed-record|1-1"
    "providers|post-providers|1-1"
    "post-db|post-db|1-1"
    "commit-marker|commit-marker|1-1"
    "commit-sentinel|commit-sentinel|1-1"
    "after-first-member|upgrade-after-added|1-1"
    "after-middle-member|upgrade-after-libx|1-1"
    "after-last-member|upgrade-after-core-a|1-1"
    "before-sane-base|upgrade-before-sane-base|1-1"
    "after-sane-base|upgrade-after-sane-base|2-1"
    "phase-applying|upgrade-phase-applying|1-1"
    "phase-sane-base-recorded|upgrade-phase-sane-base-recorded|2-1"
    "phase-done|upgrade-phase-done|2-1"
    "after-plan-cleanup|upgrade-after-plan-cleanup|2-1"
)

for entry in "${crash_points[@]}"; do
    id="${entry%%|*}"
    rest="${entry#*|}"
    hook="${rest%%|*}"
    sane_after="${rest#*|}"
    for mode in int term kill; do
        case "$mode" in
            int) signame="SIGINT" ;;
            term) signame="SIGTERM" ;;
            kill) signame="SIGKILL" ;;
        esac
        root="$SB_TMP/crash-$id-$mode"
        outbase="$SB_TMP/crash-$id-$mode"
        rm -rf "$root"
        cp -a "$base" "$root"
        find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

        rc=0
        env SPM_TEST_CRASH_AT="$hook" SPM_TEST_CRASH_MODE="$mode" \
            sh "$SPM_CRASH_BIN" --root "$root" upgrade "${g2_archives[@]}" \
            > "$outbase.stdout" 2> "$outbase.stderr" || rc=$?

        detail=""
        if [ "$mode" = "kill" ]; then
            [ "$rc" -eq 137 ] || detail="${detail}crash rc=$rc expected 137; "
        else
            [ "$rc" -eq 1 ] || detail="${detail}crash rc=$rc expected 1; "
        fi
        if [ "$hook" = "upgrade-after-plan-cleanup" ]; then
            [ ! -e "$root/var/lib/spm/plan" ] || detail="${detail}plan dir still present after crash; "
        else
            [ -f "$root/var/lib/spm/plan/state" ] || detail="${detail}plan state missing after crash; "
        fi
        got_sane="$(cat "$root/var/lib/spm/installed/sane-base/version" 2>/dev/null || true)"
        [ "$got_sane" = "$sane_after" ] || \
            detail="${detail}sane-base=$got_sane expected=$sane_after; "
        fp=""
        if [ -f "$root/var/lib/spm/plan/state" ]; then
            if ! grep -q '^target_sane_base=2-1$' "$root/var/lib/spm/plan/state" || \
               ! grep -q '^target_sane_generation=2$' "$root/var/lib/spm/plan/state"; then
                detail="${detail}plan target changed after crash; "
            fi
            fp="$(sb_plan_fingerprint "$root")"
        fi
        # Before the sane-base record is written, no target member may have
        # replaced the old sane-base record; the old generation stays recorded.
        case "$id" in
            plan-persisted|extract-pre|extract-post)
                [ ! -d "$root/var/lib/spm/installed/added" ] || \
                    detail="${detail}added installed before plan apply; "
                [ "$(cat "$root/var/lib/spm/installed/core-a/version" 2>/dev/null)" = "1-1" ] || \
                    detail="${detail}core-a changed before plan apply; "
                ;;
        esac
        case "$id" in
            after-sane-base|phase-sane-base-recorded|phase-done|after-plan-cleanup)
                [ "$(cat "$root/var/lib/spm/installed/core-a/version" 2>/dev/null)" = "2-1" ] || \
                    detail="${detail}core-a not at target after sane-base record; "
                [ "$(cat "$root/var/lib/spm/installed/libx/version" 2>/dev/null)" = "2-1" ] || \
                    detail="${detail}libx not at target after sane-base record; "
                [ "$(cat "$root/var/lib/spm/installed/config/version" 2>/dev/null)" = "2-1" ] || \
                    detail="${detail}config not at target after sane-base record; "
                ;;
        esac

        rec_rc=0
        sh "$SPM_BIN" --root "$root" recover > "$outbase.recover" 2>&1 || rec_rc=$?
        [ "$rec_rc" -eq 0 ] || detail="${detail}recover rc=$rec_rc: $(tail -2 "$outbase.recover" | tr '\n' ' '); "
        if [ -n "$fp" ]; then
            fp2="$(sb_plan_fingerprint "$root")"
            [ "$fp2" = "$fp" ] || detail="${detail}plan fingerprint changed after recover; "
        fi

        res_rc=0
        sh "$SPM_BIN" --root "$root" upgrade --resume \
            > "$outbase.resume" 2> "$outbase.resume.err" || res_rc=$?
        [ "$res_rc" -eq 0 ] || \
            detail="${detail}resume rc=$res_rc: $(tail -2 "$outbase.resume" | tr '\n' ' ')$(tail -2 "$outbase.resume.err" | tr '\n' ' '); "
        if [ "$hook" = "upgrade-after-plan-cleanup" ]; then
            grep -q 'No pending upgrade plan to resume' "$outbase.resume" || \
                detail="${detail}expected no-pending-plan resume message; "
        fi

        orc=0
        oracle_out="$(sb_oracle "$root" --expect-generation 2 --expect-world sane-base \
            --expect-plan none 2>&1)" || orc=$?
        [ "$orc" -eq 0 ] || \
            detail="${detail}oracle rc=$orc: $(printf '%s\n' "$oracle_out" | tail -4 | tr '\n' ' '); "

        if [ "$mode" = "kill" ]; then
            find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
        else
            host_left="$(ls -A "$SB_HOST_TMP" 2>/dev/null | tr '\n' ' ')"
            [ -z "$host_left" ] || detail="${detail}host temp leftovers: $host_left; "
        fi

        if [ -z "$detail" ]; then
            sb_ok "crash at $id with $signame: recover + resume converge to G2 and oracle passes"
        else
            sb_bad "crash at $id with $signame: recover + resume converge to G2 and oracle passes" "$detail"
        fi
    done
done

# Compound crash: crash, recover, crash again during resume, recover, resume.
compound="$SB_TMP/crash-compound"
rm -rf "$compound"
cp -a "$base" "$compound"
rc1=0
env SPM_TEST_CRASH_AT="apply-file-libx-1" SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$compound" upgrade "${g2_archives[@]}" > "$SB_TMP/compound1.out" 2>&1 || rc1=$?
rc2=0
sb_spm --root "$compound" recover > "$SB_TMP/compound1.rec" 2>&1 || rc2=$?
rc3=0
env SPM_TEST_CRASH_AT="upgrade-after-core-a" SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$compound" upgrade --resume > "$SB_TMP/compound2.out" 2>&1 || rc3=$?
rc4=0
sb_spm --root "$compound" recover > "$SB_TMP/compound2.rec" 2>&1 || rc4=$?
rc5=0
sb_spm --root "$compound" upgrade --resume > "$SB_TMP/compound3.out" 2>&1 || rc5=$?
rc6=0
compound_oracle="$(sb_oracle "$compound" --expect-generation 2 --expect-world sane-base --expect-plan none 2>&1)" || rc6=$?
if [ "$rc1" -eq 137 ] && [ "$rc2" -eq 0 ] && [ "$rc3" -eq 137 ] && \
   [ "$rc4" -eq 0 ] && [ "$rc5" -eq 0 ] && [ "$rc6" -eq 0 ]; then
    sb_ok "repeated crash during resume converges to the saved G2 target (oracle passes)"
else
    sb_bad "repeated crash during resume converges to the saved G2 target (oracle passes)" \
        "rcs=$rc1,$rc2,$rc3,$rc4,$rc5,$rc6 oracle=$(printf '%s\n' "$compound_oracle" | tail -4 | tr '\n' ' ')"
fi
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

# -----------------------------------------------------------------------------
# 2. Repository download crash / failure matrix
# -----------------------------------------------------------------------------
section "2. Repository download failures (before / mid / after download)"
cat > "$SB_TMP/repo_server.py" <<'PYEOF'
#!/usr/bin/env python3
import argparse, http.server, os, socketserver, time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--mode", default="ok")  # ok | truncate | corrupt | slow
    ap.add_argument("--marker", default="")
    ap.add_argument("--slow-seconds", type=float, default=5.0)
    ap.add_argument("--truncate-bytes", type=int, default=1024)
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
                    self.wfile.write(data[:args.truncate_bytes])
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
                if mode == "slow":
                    if args.marker:
                        with open(args.marker, "w") as mf:
                            mf.write(path + "\n")
                    self.wfile.write(data[:64])
                    self.wfile.flush()
                    time.sleep(args.slow_seconds)
                    self.wfile.write(data[64:])
                    self.wfile.flush()
                else:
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
REPO_OUT="$SB_TMP/repo-out"
PUBLISH="$SANE_BASE_REPO_ROOT/scripts/publish-repo.sh"
FETCH="$SANE_BASE_REPO_ROOT/scripts/fetch-repo.sh"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen1" --out "$REPO_OUT" \
    --manifest "$SB_FIXTURE/manifests/gen1.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/pub1.out" 2>&1 || {
    echo "publish G1 failed: $(tail -5 "$SB_TMP/pub1.out")" >&2
    exit 1
}
cp "$REPO_OUT/index.json" "$SB_TMP/index-gen1.json"
cp "$REPO_OUT/index.json.sig" "$SB_TMP/index-gen1.json.sig"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen2" --out "$REPO_OUT" \
    --manifest "$SB_FIXTURE/manifests/gen2.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/pub2.out" 2>&1 || {
    echo "publish G2 failed: $(tail -5 "$SB_TMP/pub2.out")" >&2
    exit 1
}
cp "$REPO_OUT/index.json" "$SB_TMP/index-gen2.json"
cp "$REPO_OUT/index.json.sig" "$SB_TMP/index-gen2.json.sig"

WWW_G1="$SB_TMP/www-g1"
WWW_G2="$SB_TMP/www-g2"
for d in "$WWW_G1" "$WWW_G2"; do
    rm -rf "$d"; mkdir -p "$d/packages"
done
cp "$SB_FIXTURE/gen1"/*.spm.tar.xz "$WWW_G1/packages/"
cp "$SB_TMP/index-gen1.json" "$WWW_G1/index.json"
cp "$SB_TMP/index-gen1.json.sig" "$WWW_G1/index.json.sig"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$WWW_G2/packages/"
cp "$SB_TMP/index-gen2.json" "$WWW_G2/index.json"
cp "$SB_TMP/index-gen2.json.sig" "$WWW_G2/index.json.sig"

sb_make_spm_wrapper "$SB_TMP/bin"
REPO_PATH="$SB_TMP/bin:$PATH"

start_repo_server() {
    local root="$1" mode="$2" marker="${3:-}"
    local pf="$SB_TMP/server.port"
    rm -f "$pf"
    python3 "$SB_TMP/repo_server.py" --root "$root" --mode "$mode" \
        --marker "$marker" --port-file "$pf" > "$SB_TMP/server.log" 2>&1 &
    SERVER_PID=$!
    local i=0
    while [ ! -s "$pf" ] && [ "$i" -lt 100 ]; do
        i=$((i + 1)); sleep 0.05
    done
    REPO_PORT="$(cat "$pf" 2>/dev/null || true)"
    [ -n "$REPO_PORT" ]
}

stop_repo_server() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
        SERVER_PID=""
    fi
}

run_fetch() {
    local root="$1" url="$2" state="$3"
    shift 3
    env SANE_BASE_TARGET_ROOT="$root" PATH="$REPO_PATH" \
        SPM_REPO_STATE_DIR="$state" \
        sh "$FETCH" -r "$url" -k "$SB_TMP/test.pub" --insecure "$@"
}

# D1: before download (no server reachable)
dead_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
d1="$SB_TMP/dl-before"
rm -rf "$d1"; cp -a "$base" "$d1"
rc=0
run_fetch "$d1" "http://127.0.0.1:$dead_port" "$SB_TMP/state-before" --install sane-base \
    > "$SB_TMP/dl-before.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'cannot reach any repository mirror' "$SB_TMP/dl-before.out" && \
   [ "$(cat "$d1/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$d1/var/lib/spm/plan" ]; then
    sb_ok "fetch fails cleanly before download when the mirror is unreachable"
else
    sb_bad "fetch fails cleanly before download when the mirror is unreachable" \
        "rc=$rc out=$(tail -5 "$SB_TMP/dl-before.out")"
fi
sb_oracle_check "oracle passes after failed before-download fetch" \
    "$d1" --expect-generation 1 --expect-world sane-base --expect-plan none
start_repo_server "$WWW_G2" ok || sb_bad "start repo server" "failed"
rc=0
run_fetch "$d1" "http://127.0.0.1:$REPO_PORT" "$SB_TMP/state-before" --install sane-base \
    > "$SB_TMP/dl-before-ok.out" 2>&1 || rc=$?
stop_repo_server
if [ "$rc" -eq 0 ] && [ "$(cat "$d1/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "retry after mirror becomes reachable installs G2"
else
    sb_bad "retry after mirror becomes reachable installs G2" \
        "rc=$rc out=$(tail -8 "$SB_TMP/dl-before-ok.out")"
fi
sb_oracle_check "oracle passes after retrying fetch to G2" \
    "$d1" --expect-generation 2 --expect-world sane-base --expect-plan none

# D2: mid download (connection drops, truncated object)
d2="$SB_TMP/dl-mid"
rm -rf "$d2"; cp -a "$base" "$d2"
start_repo_server "$WWW_G2" truncate || sb_bad "start truncating repo server" "failed"
rc=0
run_fetch "$d2" "http://127.0.0.1:$REPO_PORT" "$SB_TMP/state-mid" --install sane-base \
    > "$SB_TMP/dl-mid.out" 2>&1 || rc=$?
stop_repo_server
state_key_file="$(ls "$SB_TMP/state-mid"/*.state 2>/dev/null | head -n1 || true)"
if [ "$rc" -ne 0 ] && grep -q 'cannot download' "$SB_TMP/dl-mid.out" && \
   [ "$(cat "$d2/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$d2/var/lib/spm/installed/added" ] && [ ! -d "$d2/var/lib/spm/plan" ] && \
   [ -n "$state_key_file" ] && grep -q '^epoch=2$' "$state_key_file" && \
   grep -q '^generation=2$' "$state_key_file"; then
    sb_ok "dropped connection mid download fails cleanly without touching the root"
else
    sb_bad "dropped connection mid download fails cleanly without touching the root" \
        "rc=$rc out=$(tail -5 "$SB_TMP/dl-mid.out") state=$(cat "$state_key_file" 2>/dev/null | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after interrupted mid-download fetch" \
    "$d2" --expect-generation 1 --expect-world sane-base --expect-plan none
start_repo_server "$WWW_G2" ok || sb_bad "start repo server after truncation" "failed"
rc=0
run_fetch "$d2" "http://127.0.0.1:$REPO_PORT" "$SB_TMP/state-mid" --install sane-base \
    > "$SB_TMP/dl-mid-ok.out" 2>&1 || rc=$?
stop_repo_server
if [ "$rc" -eq 0 ] && [ "$(cat "$d2/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "retry after mid-download failure succeeds with the same signed index"
else
    sb_bad "retry after mid-download failure succeeds with the same signed index" \
        "rc=$rc out=$(tail -8 "$SB_TMP/dl-mid-ok.out")"
fi
sb_oracle_check "oracle passes after mid-download retry to G2" \
    "$d2" --expect-generation 2 --expect-world sane-base --expect-plan none

# D3: after download, before verification (tampered object bytes)
d3="$SB_TMP/dl-tamper"
rm -rf "$d3"; cp -a "$base" "$d3"
start_repo_server "$WWW_G2" corrupt || sb_bad "start corrupting repo server" "failed"
rc=0
run_fetch "$d3" "http://127.0.0.1:$REPO_PORT" "$SB_TMP/state-tamper" --install sane-base \
    > "$SB_TMP/dl-tamper.out" 2>&1 || rc=$?
stop_repo_server
if [ "$rc" -ne 0 ] && grep -q 'SHA-256 mismatch' "$SB_TMP/dl-tamper.out" && \
   [ "$(cat "$d3/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$d3/var/lib/spm/installed/added" ] && [ ! -d "$d3/var/lib/spm/plan" ]; then
    sb_ok "tampered object after download is rejected by verification before install"
else
    sb_bad "tampered object after download is rejected by verification before install" \
        "rc=$rc out=$(tail -5 "$SB_TMP/dl-tamper.out")"
fi
sb_oracle_check "oracle passes after rejected tampered download" \
    "$d3" --expect-generation 1 --expect-world sane-base --expect-plan none
start_repo_server "$WWW_G2" ok || sb_bad "start repo server after tamper" "failed"
rc=0
run_fetch "$d3" "http://127.0.0.1:$REPO_PORT" "$SB_TMP/state-tamper" --install sane-base \
    > "$SB_TMP/dl-tamper-ok.out" 2>&1 || rc=$?
stop_repo_server
if [ "$rc" -eq 0 ] && [ "$(cat "$d3/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "retry after tampered download succeeds with the same signed index"
else
    sb_bad "retry after tampered download succeeds with the same signed index" \
        "rc=$rc out=$(tail -8 "$SB_TMP/dl-tamper-ok.out")"
fi
sb_oracle_check "oracle passes after tampered-download retry to G2" \
    "$d3" --expect-generation 2 --expect-world sane-base --expect-plan none

# D4: signal delivered during a slow download
for mode in int term kill; do
    case "$mode" in
        int) signame="SIGINT" ;;
        term) signame="SIGTERM" ;;
        kill) signame="SIGKILL" ;;
    esac
    d4="$SB_TMP/dl-signal-$mode"
    rm -rf "$d4"; cp -a "$base" "$d4"
    find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    marker="$SB_TMP/slow-marker-$mode"
    rm -f "$marker"
    start_repo_server "$WWW_G2" slow "$marker" || sb_bad "start slow repo server" "failed"
    # Start fetch as the leader of its own process group with default signal
    # dispositions (set -m): a background job of a non-interactive shell would
    # inherit SIGINT ignored and ignore our kill.
    (
        set -m
        env SANE_BASE_TARGET_ROOT="$d4" PATH="$REPO_PATH" \
            SPM_REPO_STATE_DIR="$SB_TMP/state-signal-$mode" \
            sh "$FETCH" -r "http://127.0.0.1:$REPO_PORT" -k "$SB_TMP/test.pub" --insecure --install sane-base \
            > "$SB_TMP/dl-signal-$mode.out" 2>&1 &
        printf '%s\n' "$!" > "$SB_TMP/dl-signal-$mode.pid"
        rc=0
        wait "$!" || rc=$?
        printf '%s\n' "$rc" > "$SB_TMP/dl-signal-$mode.rc"
    ) &
    launcher=$!
    i=0
    while [ ! -f "$marker" ] && [ "$i" -lt 200 ]; do
        i=$((i + 1)); sleep 0.05
    done
    fetch_pid="$(cat "$SB_TMP/dl-signal-$mode.pid" 2>/dev/null || true)"
    if [ -n "$fetch_pid" ]; then
        if [ "$mode" = "int" ]; then
            kill -INT -"$fetch_pid" 2>/dev/null || true
        elif [ "$mode" = "term" ]; then
            kill -TERM -"$fetch_pid" 2>/dev/null || true
        else
            kill -KILL -"$fetch_pid" 2>/dev/null || true
        fi
    fi
    wait "$launcher" 2>/dev/null || true
    rc="$(cat "$SB_TMP/dl-signal-$mode.rc" 2>/dev/null || echo 1)"
    stop_repo_server
    st="$SB_TMP/state-signal-$mode"
    state_file="$(ls "$st"/*.state 2>/dev/null | head -n1 || true)"
    detail=""
    [ -f "$marker" ] || detail="${detail}download did not start; "
    [ "$rc" -ne 0 ] || detail="${detail}fetch succeeded despite signal; "
    [ "$(cat "$d4/var/lib/spm/installed/sane-base/version")" = "1-1" ] || \
        detail="${detail}sane-base changed; "
    [ ! -d "$d4/var/lib/spm/plan" ] || detail="${detail}plan created; "
    [ -n "$state_file" ] && grep -q '^generation=2$' "$state_file" || \
        detail="${detail}replay state not recorded; "
    if [ -z "$detail" ]; then
        sb_ok "fetch signalled with $signame during download leaves the root untouched"
    else
        sb_bad "fetch signalled with $signame during download leaves the root untouched" "$detail"
    fi
    sb_oracle_check "oracle passes after $signame during download" \
        "$d4" --expect-generation 1 --expect-world sane-base --expect-plan none
    find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    start_repo_server "$WWW_G2" ok || sb_bad "start repo server after signal" "failed"
    rc=0
    run_fetch "$d4" "http://127.0.0.1:$REPO_PORT" "$SB_TMP/state-signal-$mode" --install sane-base \
        > "$SB_TMP/dl-signal-$mode-ok.out" 2>&1 || rc=$?
    stop_repo_server
    if [ "$rc" -eq 0 ] && [ "$(cat "$d4/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
        sb_ok "retry after $signame during download installs G2"
    else
        sb_bad "retry after $signame during download installs G2" \
            "rc=$rc out=$(tail -8 "$SB_TMP/dl-signal-$mode-ok.out")"
    fi
    sb_oracle_check "oracle passes after retry following $signame during download" \
        "$d4" --expect-generation 2 --expect-world sane-base --expect-plan none
done

# -----------------------------------------------------------------------------
# 3. Mid-extraction SIGKILL with a large package
# -----------------------------------------------------------------------------
section "3. Mid-extraction SIGKILL and symlink rollback regressions"
bigpkg="$SB_TMP/bigpkg-1.0-1-x86_64.spm.tar.xz"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$bigpkg" \
    --name bigpkg --version 1.0 --release 1 --files 200 --file-size 64 \
    > "$SB_TMP/bigpkg.build" 2>&1 || sb_bad "build bigpkg fixture" "$(cat "$SB_TMP/bigpkg.build")"
midext="$SB_TMP/mid-extract"
rm -rf "$midext"; cp -a "$base" "$midext"
# A tar wrapper that performs only a partial payload extraction of bigpkg and
# then blocks, so the test can SIGKILL spm while the staging tree is incomplete.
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
            ./x/usr/share/bigpkg/files/f00000.dat ./x/usr/share/bigpkg/files/f00001.dat \
            ./x/usr/share/bigpkg/files/f00002.dat >/dev/null 2>&1
        : > "\$SPM_TEST_SLOW_TAR_MARKER"
        exec sleep 60
    fi
fi
exec "$real_tar" "\$@"
EOF
chmod +x "$slowbin/tar"
slow_marker="$SB_TMP/slow-tar.marker"
rm -f "$slow_marker"
env SANE_BASE_SPM_PATH_PREFIX="$slowbin" PATH="$slowbin:$PATH" SPM_TEST_SLOW_TAR=1 \
    SPM_TEST_SLOW_TAR_MATCH="archive.spm" \
    SPM_TEST_SLOW_TAR_MARKER="$slow_marker" \
    sh "$SPM_BIN" --root "$midext" install "$bigpkg" \
    > "$SB_TMP/midext.out" 2> "$SB_TMP/midext.err" &
midext_pid=$!
i=0
while [ ! -f "$slow_marker" ] && [ "$i" -lt 600 ]; do
    i=$((i + 1)); sleep 0.05
done
kill_tree "$midext_pid"
wait "$midext_pid" 2>/dev/null || true
partial_staging="$(find "$midext/var/lib/spm/staging" -mindepth 1 -maxdepth 1 2>/dev/null | head -n1 || true)"
partial_file=""
if [ -n "$partial_staging" ]; then
    partial_file="$(find "$partial_staging/x" -type f 2>/dev/null | head -n1 || true)"
fi
rc=0
sh "$SPM_BIN" --root "$midext" recover > "$SB_TMP/midext.rec" 2>&1 || rc=$?
if [ -f "$slow_marker" ] && [ -n "$partial_staging" ] && [ -n "$partial_file" ] && [ "$rc" -eq 0 ] && \
   [ -z "$(find "$midext/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ] && \
   [ ! -d "$midext/var/lib/spm/installed/bigpkg" ] && \
   [ "$(cat "$midext/var/lib/spm/installed/sane-base/version")" = "1-1" ]; then
    sb_ok "SIGKILL during staging extraction leaves a partial tree that recovery cleans"
else
    sb_bad "SIGKILL during staging extraction leaves a partial tree that recovery cleans" \
        "marker=$([ -f "$slow_marker" ] && echo yes || echo no) partial=[$partial_staging] file=[$partial_file] recover_rc=$rc staging=[$(find "$midext/var/lib/spm/staging" -mindepth 1 2>/dev/null | head -3 | tr '\n' ' ')] out=$(cat "$SB_TMP/midext.rec" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after mid-extraction SIGKILL and recovery" \
    "$midext" --expect-generation 1 --expect-world sane-base --expect-plan none
rc=0
sh "$SPM_BIN" --root "$midext" install "$bigpkg" > "$SB_TMP/midext2.out" 2> "$SB_TMP/midext2.err" || rc=$?
if [ "$rc" -eq 0 ] && [ -d "$midext/var/lib/spm/installed/bigpkg" ] && \
   [ "$("$midext/usr/bin/bigpkg")" = "bigpkg 1.0-1" ] && \
   [ "$(ls "$midext/usr/share/bigpkg/files" | wc -l | tr -d ' ')" -eq 200 ]; then
    sb_ok "reinstalling the many-file package after the killed extraction succeeds completely"
else
    sb_bad "reinstalling the many-file package after the killed extraction succeeds completely" \
        "rc=$rc err=$(tail -3 "$SB_TMP/midext2.err")"
fi
sb_oracle_check "oracle passes after the large package is installed" \
    "$midext" --expect-generation 1 --expect-world sane-base,bigpkg \
    --expect-plan none

# Regression: rollback after a newly created symlink was moved live.
# SIGKILL at post-files leaves the live symlink; recovery must recognize it and
# roll back instead of reporting an incomplete rollback journal.
sym_root="$SB_TMP/symlink-rollback-created"
rm -rf "$sym_root"; mkdir -p "$sym_root"; touch "$sym_root/.spm-test-root"
rc=0
env SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$sym_root" install "$SB_FIXTURE/gen1/libx-1-1-x86_64.spm.tar.xz" \
    > "$SB_TMP/sym1.out" 2>&1 || rc=$?
rc2=0
sh "$SPM_BIN" --root "$sym_root" recover > "$SB_TMP/sym1.rec" 2>&1 || rc2=$?
if [ "$rc" -eq 137 ] && [ "$rc2" -eq 0 ] && \
   [ -z "$(find "$sym_root/usr" -mindepth 1 2>/dev/null | head -n1)" ] && \
   [ -z "$(find "$sym_root/var/lib/spm/staging" -mindepth 1 2>/dev/null | head -n1)" ] && \
   [ ! -d "$sym_root/var/lib/spm/installed/libx" ]; then
    sb_ok "recovery rolls back a newly committed live symlink without leaving an incomplete journal"
else
    sb_bad "recovery rolls back a newly committed live symlink without leaving an incomplete journal" \
        "crash_rc=$rc recover_rc=$rc2 rec=$(cat "$SB_TMP/sym1.rec" | tr '\n' ' ') leftovers=$(find "$sym_root/usr" -mindepth 1 2>/dev/null | tr '\n' ' ')"
fi

# Regression: rollback after a replaced symlink changed its target.
sym_pkg1="$SB_TMP/symlinkpkg-1.0-1-x86_64.spm.tar.xz"
sym_pkg2="$SB_TMP/symlinkpkg-2.0-1-x86_64.spm.tar.xz"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$sym_pkg1" \
    --name symlinkpkg --version 1.0 --release 1 --files 0 \
    --symlink usr/bin/alias=usr/bin/symlinkpkg >/dev/null 2>&1 || sb_bad "build symlinkpkg v1" "failed"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$sym_pkg2" \
    --name symlinkpkg --version 2.0 --release 1 --files 0 \
    --symlink usr/bin/alias=usr/share/symlinkpkg/files >/dev/null 2>&1 || sb_bad "build symlinkpkg v2" "failed"
sym2_root="$SB_TMP/symlink-rollback-replaced"
rm -rf "$sym2_root"; mkdir -p "$sym2_root"; touch "$sym2_root/.spm-test-root"
sh "$SPM_BIN" --root "$sym2_root" install "$sym_pkg1" > "$SB_TMP/sym2a.out" 2>&1 || \
    sb_bad "install symlinkpkg v1" "$(tail -3 "$SB_TMP/sym2a.out")"
target1="$(readlink "$sym2_root/usr/bin/alias" 2>/dev/null || true)"
rc=0
env SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$sym2_root" install "$sym_pkg2" > "$SB_TMP/sym2b.out" 2>&1 || rc=$?
rc2=0
sh "$SPM_BIN" --root "$sym2_root" recover > "$SB_TMP/sym2.rec" 2>&1 || rc2=$?
target_after="$(readlink "$sym2_root/usr/bin/alias" 2>/dev/null || true)"
if [ "$target1" = "usr/bin/symlinkpkg" ] && [ "$rc" -eq 137 ] && [ "$rc2" -eq 0 ] && \
   [ "$target_after" = "usr/bin/symlinkpkg" ] && \
   [ "$(cat "$sym2_root/var/lib/spm/installed/symlinkpkg/version")" = "1.0-1" ] && \
   [ -z "$(find "$sym2_root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    sb_ok "recovery restores a replaced symlink to its previous target"
else
    sb_bad "recovery restores a replaced symlink to its previous target" \
        "target1=$target1 target_after=$target_after crash_rc=$rc recover_rc=$rc2 rec=$(cat "$SB_TMP/sym2.rec" | tr '\n' ' ')"
fi

sb_summary
