#!/usr/bin/env bash
# scripts/test-sane-base-rollback.sh
#
# Rollback under pressure (test.txt "Rollback di bawah tekanan"):
#   - rollback after a complete G2 upgrade, with user-modified config
#   - rollback command after a crash mid-upgrade must resume the saved target
#     first (never silently retarget the active plan), then rollback
#   - rollback with extra user packages, world members, added/removed members
#   - rollback blocked by a non-base package depending on a G2-only member
#   - 20 G1 <-> G2 cycles without leaking DB size, inodes or temp files
#   - local snapshot hash proof and snapshot immutability
#   - old repo index rejected by replay protection; a legitimate rollback
#     repository index must arrive with a new epoch/generation
set -u

SANE_BASE_SUITE_NAME="Sane-base rollback suite"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

SERVER_PID=""
cleanup_rb() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    sb_cleanup
}
trap cleanup_rb EXIT

section() { printf '\n---- %s ----\n' "$1"; }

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
# 1. Rollback after a completed G2 upgrade (with user-modified config)
# -----------------------------------------------------------------------------
section "1. Rollback after completed G2 upgrade"
root="$SB_TMP/rb-config"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" upgrade "${g2_archives[@]}" > "$SB_TMP/rb-config-g2.out" 2>&1 || rc=$?
[ "$rc" -eq 0 ] || sb_bad "prepare G2 root for rollback" "rc=$rc $(tail -3 "$SB_TMP/rb-config-g2.out")"
printf 'user-custom-config\n' > "$root/etc/sane/config.conf"
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/rb-config.out" 2> "$SB_TMP/rb-config.err" || rc=$?
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$root/etc/sane/config.conf")" = "sane-config=1" ] && \
   [ "$("$root/usr/bin/core-a")" = "core-a 1-1" ]; then
    sb_ok "rollback after a complete G2 upgrade restores G1 payload (user-modified config is replaced)"
else
    sb_bad "rollback after a complete G2 upgrade restores G1 payload (user-modified config is replaced)" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rb-config.out") err=$(cat "$SB_TMP/rb-config.err")"
fi
sb_oracle_check "oracle passes after rollback with previously modified config" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
report_cfg="$(sb_spm --root "$root" world report 2>&1 || true)"
if printf '%s\n' "$report_cfg" | awk '/^Orphan candidates:/ { f = 1; next } f' | sed '/^  none$/d' | sed '/^$/d' | grep -qx '  added'; then
    sb_ok "world report lists the retained G2-only member after rollback"
else
    sb_bad "world report lists the retained G2-only member after rollback" "$report_cfg"
fi

# -----------------------------------------------------------------------------
# 2. Rollback after a crash mid-upgrade
# -----------------------------------------------------------------------------
section "2. Rollback after a crash mid-upgrade"
root="$SB_TMP/rb-after-crash"
fresh_g1 "$root"
touch "$root/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=upgrade-after-libx SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$root" upgrade "${g2_archives[@]}" > "$SB_TMP/rb-crash.out" 2>&1 || rc=$?
# A SIGKILLed process cannot clean its host temp files; discard them so later
# host-temp assertions only cover the commands they run.
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
if [ "$rc" -eq 137 ] && [ -f "$root/var/lib/spm/plan/state" ] && \
   grep -q '^target_sane_base=2-1$' "$root/var/lib/spm/plan/state" && \
   [ "$(cat "$root/var/lib/spm/installed/libx/version")" = "2-1" ] && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ]; then
    sb_ok "crash mid-upgrade leaves an active G2 plan with old sane-base recorded"
else
    sb_bad "crash mid-upgrade leaves an active G2 plan with old sane-base recorded" \
        "rc=$rc state=$(cat "$root/var/lib/spm/plan/state" 2>/dev/null | tr '\n' ' ')"
fi
sb_oracle_check "oracle accepts the mixed-generation state while the plan is active" \
    "$root" --expect-generation 2 --expect-world sane-base --expect-plan active
fp_before="$(sb_plan_fingerprint "$root")"
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/rb-crash-resume.out" 2> "$SB_TMP/rb-crash-resume.err" || rc=$?
if [ "$rc" -eq 0 ] && \
   grep -q 'Unfinished upgrade plan detected' "$SB_TMP/rb-crash-resume.err" && \
   grep -q 'resuming the saved target' "$SB_TMP/rb-crash-resume.err" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "2-1" ] && \
   [ "$(cat "$root/var/lib/spm/installed/core-a/version")" = "2-1" ] && \
   [ ! -d "$root/var/lib/spm/plan" ]; then
    sb_ok "rollback command during an unfinished plan resumes the saved G2 target instead of retargeting it"
else
    sb_bad "rollback command during an unfinished plan resumes the saved G2 target instead of retargeting it" \
        "rc=$rc fp=$fp_before now=$(sb_plan_fingerprint "$root") err=$(cat "$SB_TMP/rb-crash-resume.err" | tail -3) out=$(tail -5 "$SB_TMP/rb-crash-resume.out")"
fi
sb_oracle_check "oracle passes after resuming the crashed plan to G2" \
    "$root" --expect-generation 2 --expect-world sane-base --expect-plan none
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/rb-crash-rb.out" 2> "$SB_TMP/rb-crash-rb.err" || rc=$?
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ "$("$root/usr/bin/core-a")" = "core-a 1-1" ]; then
    sb_ok "explicit rollback after the resumed crash succeeds"
else
    sb_bad "explicit rollback after the resumed crash succeeds" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rb-crash-rb.out") err=$(cat "$SB_TMP/rb-crash-rb.err")"
fi
sb_oracle_check "oracle passes after rollback following the resumed crash" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"

# -----------------------------------------------------------------------------
# 3. Rollback with added/removed members, world entries and dependencies
# -----------------------------------------------------------------------------
section "3. Rollback with world entries and extra packages"
root="$SB_TMP/rb-world"
fresh_g1 "$root"
sb_spm --root "$root" upgrade "${g2_archives[@]}" >/dev/null 2>&1 || \
    sb_bad "prepare rb-world G2" "failed"
sb_spm --root "$root" install "$SB_FIXTURE/extra/user-libx-1-1-x86_64.spm.tar.xz" \
    >/dev/null 2>&1 || sb_bad "install user-libx" "failed"
sb_spm --root "$root" install "$SB_FIXTURE/extra/user-removed-1-1-x86_64.spm.tar.xz" \
    >/dev/null 2>&1 || sb_bad "install user-removed" "failed"
sb_spm --root "$root" world add added >/dev/null 2>&1 || sb_bad "world add added" "failed"
sb_spm --root "$root" world add core-a >/dev/null 2>&1 || sb_bad "world add core-a" "failed"
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/rb-world.out" 2> "$SB_TMP/rb-world.err" || rc=$?
world_now="$(LC_ALL=C sort "$root/var/lib/spm/world" | tr '\n' ',')"
if [ "$rc" -eq 0 ] && \
   grep -q "Existing explicit world entry 'core-a' is a sane-base closure member; preserving it" "$SB_TMP/rb-world.err" && \
   [ "$world_now" = "added,core-a,sane-base,user-libx,user-removed," ] && \
   [ "$("$root/usr/bin/user-libx")" = "user-libx 1-1" ] && \
   [ "$("$root/usr/bin/user-removed")" = "user-removed 1-1" ]; then
    sb_ok "rollback preserves world entries and user packages depending on members"
else
    sb_bad "rollback preserves world entries and user packages depending on members" \
        "rc=$rc world=$world_now err=$(cat "$SB_TMP/rb-world.err") out=$(tail -5 "$SB_TMP/rb-world.out")"
fi
sb_oracle_check "oracle passes after rollback with world entries and user packages" \
    "$root" --expect-generation 1 --expect-plan none \
    --expect-world added,core-a,sane-base,user-libx,user-removed \
    --check-host-tmp "$SB_HOST_TMP"

# Remove an orphan G2-only member removed-later, then roll back to G1: the
# rollback must reinstall it at its G1 pin.
root="$SB_TMP/rb-readd"
fresh_g1 "$root"
sb_spm --root "$root" upgrade "${g2_archives[@]}" >/dev/null 2>&1 || \
    sb_bad "prepare rb-readd G2" "failed"
rc=0
sb_spm --root "$root" remove removed-later > "$SB_TMP/rb-readd-rm.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$root/usr/bin/removed-later" ] && \
   [ ! -d "$root/var/lib/spm/installed/removed-later" ]; then
    sb_ok "orphan-candidate removed-later can be removed at G2"
else
    sb_bad "orphan-candidate removed-later can be removed at G2" \
        "rc=$rc out=$(cat "$SB_TMP/rb-readd-rm.out")"
fi
sb_oracle_check "oracle passes after removing removed-later at G2" \
    "$root" --expect-generation 2 --expect-world sane-base --expect-plan none
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/rb-readd.out" 2> "$SB_TMP/rb-readd.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$("$root/usr/bin/removed-later")" = "removed-later 1-1" ] && \
   [ "$(cat "$root/var/lib/spm/installed/removed-later/version")" = "1-1" ]; then
    sb_ok "rollback reinstalls a removed generation member at its G1 pin"
else
    sb_bad "rollback reinstalls a removed generation member at its G1 pin" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rb-readd.out") err=$(cat "$SB_TMP/rb-readd.err")"
fi
sb_oracle_check "oracle passes after rollback reinstalled removed-later" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# -----------------------------------------------------------------------------
# 4. Rollback blocked by a non-base package requiring a G2-only member version
# -----------------------------------------------------------------------------
section "4. Rollback blocked by a G2-dependent user package"
user_core="$SB_TMP/user-core-a-1.0-1-x86_64.spm.tar.xz"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$user_core" \
    --name user-core-a --version 1.0 --release 1 --files 0 --depends 'core-a>=2-1' \
    > /dev/null 2>&1 || sb_bad "build user-core-a fixture" "failed"
root="$SB_TMP/rb-block"
fresh_g1 "$root"
sb_spm --root "$root" upgrade "${g2_archives[@]}" >/dev/null 2>&1 || \
    sb_bad "prepare rb-block G2" "failed"
sb_spm --root "$root" install "$user_core" >/dev/null 2>&1 || \
    sb_bad "install user-core-a" "failed"
core_a_sha_before="$(sha256sum "$root/usr/bin/core-a" | cut -d' ' -f1)"
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/rb-block.out" 2> "$SB_TMP/rb-block.err" || rc=$?
if [ "$rc" -ne 0 ] && \
   cat "$SB_TMP/rb-block.out" "$SB_TMP/rb-block.err" | grep -q 'Contradictory dependency constraints' && \
   cat "$SB_TMP/rb-block.out" "$SB_TMP/rb-block.err" | grep -q 'does not resolve against the installed system' && \
   [ "$(cat "$root/var/lib/spm/installed/core-a/version")" = "2-1" ] && \
   [ "$(sha256sum "$root/usr/bin/core-a" | cut -d' ' -f1)" = "$core_a_sha_before" ] && \
   [ ! -d "$root/var/lib/spm/plan" ]; then
    sb_ok "rollback that would break a user package constraint is refused without changing the root"
else
    sb_bad "rollback that would break a user package constraint is refused without changing the root" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rb-block.out") err=$(cat "$SB_TMP/rb-block.err")"
fi
sb_oracle_check "oracle passes after refused rollback" \
    "$root" --expect-generation 2 --expect-world sane-base,user-core-a --expect-plan none
sb_spm --root "$root" remove user-core-a >/dev/null 2>&1 || \
    sb_bad "remove user-core-a" "failed"
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
    > /dev/null 2> "$SB_TMP/rb-block2.err" || rc=$?
if [ "$rc" -eq 0 ]; then
    sb_ok "rollback succeeds after the blocking user package is removed"
else
    sb_bad "rollback succeeds after the blocking user package is removed" \
        "rc=$rc err=$(cat "$SB_TMP/rb-block2.err")"
fi
sb_oracle_check "oracle passes after rollback once the blocking package is gone" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# -----------------------------------------------------------------------------
# 5. 20 cycles G1 -> G2 -> G1 without leaking state
# -----------------------------------------------------------------------------
section "5. Repeated G1 <-> G2 cycles"
cycles="${SANE_BASE_CYCLES:-20}"
root="$SB_TMP/rb-cycles"
fresh_g1 "$root"
lock_inode_before="$(stat -c '%i' "$root/var/lib/spm/spm.lock")"
even_size=""; even_inodes=""; odd_size=""; odd_inodes=""
cycle_detail=""
cycles_ok=1
for i in $(seq 1 "$cycles"); do
    rc=0
    if [ $((i % 2)) -eq 1 ]; then
        sb_spm --root "$root" upgrade "${g2_archives[@]}" \
            > "$SB_TMP/cycle-$i.out" 2> "$SB_TMP/cycle-$i.err" || rc=$?
        expect_gen=2
    else
        sb_spm --root "$root" --allow-downgrade upgrade "${g1_archives[@]}" \
            > "$SB_TMP/cycle-$i.out" 2> "$SB_TMP/cycle-$i.err" || rc=$?
        expect_gen=1
    fi
    if [ "$rc" -ne 0 ]; then
        cycles_ok=0; cycle_detail="${cycle_detail}cycle $i rc=$rc $(tail -2 "$SB_TMP/cycle-$i.out" | tr '\n' ' '); "
        break
    fi
    staging_n="$(ls -A "$root/var/lib/spm/staging" 2>/dev/null | wc -l | tr -d ' ')"
    host_n="$(ls -A "$SB_HOST_TMP" 2>/dev/null | wc -l | tr -d ' ')"
    tmp_n="$(find "$root/var/lib/spm" -name '.plan.new.*' -o -name '.world.tmp.*' \
        -o -name '.reboot-required.*' -o -name '.state.tmp.*' 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$staging_n" -ne 0 ] || [ "$host_n" -ne 0 ] || [ "$tmp_n" -ne 0 ]; then
        cycles_ok=0
        cycle_detail="${cycle_detail}cycle $i leftover staging=$staging_n host=$host_n db_tmp=$tmp_n; "
        break
    fi
    size="$(du -sb "$root/var/lib/spm" | cut -f1)"
    inodes="$(find "$root" -xdev 2>/dev/null | wc -l | tr -d ' ')"
    if [ $((i % 2)) -eq 1 ]; then
        if [ -z "$odd_size" ]; then odd_size="$size"; odd_inodes="$inodes"; fi
        [ "$size" = "$odd_size" ] || { cycles_ok=0; cycle_detail="${cycle_detail}cycle $i db size $size != $odd_size; "; }
        [ "$inodes" = "$odd_inodes" ] || { cycles_ok=0; cycle_detail="${cycle_detail}cycle $i inodes $inodes != $odd_inodes; "; }
    else
        if [ -z "$even_size" ]; then even_size="$size"; even_inodes="$inodes"; fi
        [ "$size" = "$even_size" ] || { cycles_ok=0; cycle_detail="${cycle_detail}cycle $i db size $size != $even_size; "; }
        [ "$inodes" = "$even_inodes" ] || { cycles_ok=0; cycle_detail="${cycle_detail}cycle $i inodes $inodes != $even_inodes; "; }
    fi
    orc=0
    oracle_out="$(sb_oracle "$root" --expect-generation "$expect_gen" \
        --expect-world sane-base --expect-plan none 2>&1)" || orc=$?
    if [ "$orc" -ne 0 ]; then
        cycles_ok=0
        cycle_detail="${cycle_detail}cycle $i oracle rc=$orc $(printf '%s\n' "$oracle_out" | tail -3 | tr '\n' ' '); "
        break
    fi
done
if [ "$cycles_ok" -eq 1 ] && \
   [ "$(stat -c '%i' "$root/var/lib/spm/spm.lock")" = "$lock_inode_before" ]; then
    sb_ok "$cycles G1<->G2 cycles: oracle passes every cycle, DB size/inodes/temp files stable, lock inode stable"
else
    sb_bad "$cycles G1<->G2 cycles: oracle passes every cycle, DB size/inodes/temp files stable, lock inode stable" \
        "$cycle_detail"
fi

# -----------------------------------------------------------------------------
# 6. Local snapshot hash proof and immutability
# -----------------------------------------------------------------------------
section "6. Local snapshot"
snap="$SB_TMP/snapshot"
mkdir -p "$snap"
cp "$SB_FIXTURE/gen1"/*.spm.tar.xz "$snap/"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$snap/"
default_snap="$(sb_spm snapshot-archives "$snap" 2>&1 || true)"
default_count="$(printf '%s\n' "$default_snap" | sed '/^$/d' | wc -l | tr -d ' ')"
if printf '%s\n' "$default_snap" | tail -n1 | grep -q 'sane-base-2-1-x86_64.spm.tar.xz$' && \
   [ "$default_count" -eq 6 ]; then
    sb_ok "snapshot-archives defaults to the highest generation closure"
else
    sb_bad "snapshot-archives defaults to the highest generation closure" \
        "count=$default_count out=$(printf '%s\n' "$default_snap" | tr '\n' ' ')"
fi
g1_snap="$(sb_spm snapshot-archives --sane-base "$snap/sane-base-1-1-x86_64.spm.tar.xz" "$snap" 2>&1 || true)"
mapfile -t g1_snap_archives <<< "$g1_snap"
snap_hash_ok=1
for f in "${g1_snap_archives[@]}"; do
    [ -f "$f" ] || { snap_hash_ok=0; break; }
done
if [ "${#g1_snap_archives[@]}" -eq 6 ] && [ "$snap_hash_ok" -eq 1 ] && \
   ! printf '%s\n' "$g1_snap" | grep -q 'added-'; then
    sb_ok "snapshot-archives --sane-base selects the exact G1 closure"
else
    sb_bad "snapshot-archives --sane-base selects the exact G1 closure" \
        "count=${#g1_snap_archives[@]} out=$g1_snap"
fi
snap_before="$(cd "$snap" && sha256sum *.spm.tar.xz | LC_ALL=C sort)"
root="$SB_TMP/rb-snapshot"
fresh_g1 "$root"
sb_spm --root "$root" upgrade "${g2_archives[@]}" >/dev/null 2>&1 || sb_bad "snapshot root G2" "failed"
mapfile -t g3_archives < <(sb_gen_archives 3)
sb_spm --root "$root" upgrade "${g3_archives[@]}" >/dev/null 2>&1 || sb_bad "snapshot root G3" "failed"
snap_after="$(cd "$snap" && sha256sum *.spm.tar.xz | LC_ALL=C sort)"
rc=0
sb_spm --root "$root" --allow-downgrade upgrade "${g1_snap_archives[@]}" \
    > "$SB_TMP/rb-snapshot.out" 2> "$SB_TMP/rb-snapshot.err" || rc=$?
if [ "$snap_before" = "$snap_after" ] && [ "$rc" -eq 0 ]; then
    sb_ok "local snapshot hashes stay unchanged across later upgrades and can roll back G3 -> G1"
else
    sb_bad "local snapshot hashes stay unchanged across later upgrades and can roll back G3 -> G1" \
        "rc=$rc err=$(cat "$SB_TMP/rb-snapshot.err") snap_before=$(printf '%s' "$snap_before" | head -1) snap_after=$(printf '%s' "$snap_after" | head -1)"
fi
sb_oracle_check "oracle passes after rollback from a saved local snapshot" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"

# -----------------------------------------------------------------------------
# 7. Repository rollback needs a new epoch/generation
# -----------------------------------------------------------------------------
section "7. Repository replay protection for rollback"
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
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/rb-pub1.out" 2>&1 || {
    echo "publish G1 failed: $(tail -3 "$SB_TMP/rb-pub1.out")" >&2
    exit 1
}
cp "$REPO_OUT/index.json" "$SB_TMP/rb-index1.json"
cp "$REPO_OUT/index.json.sig" "$SB_TMP/rb-index1.json.sig"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen2" --out "$REPO_OUT" \
    --manifest "$SB_FIXTURE/manifests/gen2.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/rb-pub2.out" 2>&1 || {
    echo "publish G2 failed: $(tail -3 "$SB_TMP/rb-pub2.out")" >&2
    exit 1
}
cp "$REPO_OUT/index.json" "$SB_TMP/rb-index2.json"
cp "$REPO_OUT/index.json.sig" "$SB_TMP/rb-index2.json.sig"
# A legitimate newer repository index (new epoch/generation) carrying G2.
REPO_OUT3="$SB_TMP/repo-out3"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen2" --out "$REPO_OUT3" \
    --manifest "$SB_FIXTURE/manifests/gen2.manifest" \
    --epoch 3 --generation 4 \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/rb-pub3.out" 2>&1 || {
    echo "publish G2 as epoch 3 failed: $(tail -3 "$SB_TMP/rb-pub3.out")" >&2
    exit 1
}
cp "$REPO_OUT3/index.json" "$SB_TMP/rb-index3.json"
cp "$REPO_OUT3/index.json.sig" "$SB_TMP/rb-index3.json.sig"
if grep -q '^"epoch":3,$' "$SB_TMP/rb-index3.json" && \
   grep -q '^"generation":4,$' "$SB_TMP/rb-index3.json" && \
   grep -q '^"sane_generation":2,$' "$SB_TMP/rb-index3.json"; then
    sb_ok "newer repository index with new epoch/generation can be published"
else
    sb_bad "newer repository index with new epoch/generation can be published" \
        "$(head -12 "$SB_TMP/rb-index3.json" | tr '\n' ' ')"
fi
WWW="$SB_TMP/rb-www"
rm -rf "$WWW"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$WWW/packages/"
cp "$SB_TMP/rb-index2.json" "$WWW/index.json"
cp "$SB_TMP/rb-index2.json.sig" "$WWW/index.json.sig"
sb_make_spm_wrapper "$SB_TMP/bin"
rb_port_file="$SB_TMP/rb-server.port"
rm -f "$rb_port_file"
python3 - "$WWW" "$rb_port_file" <<'PYEOF' &
import http.server, os, socketserver, sys
root, port_file = sys.argv[1], sys.argv[2]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=root, **kw)
    def log_message(self, fmt, *a):
        pass
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
srv = S(("127.0.0.1", 0), H)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]) + "\n")
srv.serve_forever()
PYEOF
SERVER_PID=$!
i=0
while [ ! -s "$rb_port_file" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
rb_port="$(cat "$rb_port_file" 2>/dev/null || true)"
rb_root="$SB_TMP/rb-repo-root"
fresh_g1 "$rb_root"
rc=0
env SANE_BASE_TARGET_ROOT="$rb_root" PATH="$SB_TMP/bin:$PATH" \
    SPM_REPO_STATE_DIR="$SB_TMP/rb-state" \
    sh "$FETCH" -r "http://127.0.0.1:$rb_port" -k "$SB_TMP/test.pub" --insecure --install sane-base \
    > "$SB_TMP/rb-fetch-g2.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$rb_root/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "fetch installs G2 from the signed epoch 2 / generation 2 index"
else
    sb_bad "fetch installs G2 from the signed epoch 2 / generation 2 index" \
        "rc=$rc out=$(tail -8 "$SB_TMP/rb-fetch-g2.out")"
fi
sb_oracle_check "oracle passes after repo-driven G1 -> G2 upgrade" \
    "$rb_root" --expect-generation 2 --expect-world sane-base --expect-plan none
# Serve the old G1 index (epoch 1 / generation 1): replay protection must reject.
cp "$SB_TMP/rb-index1.json" "$WWW/index.json"
cp "$SB_TMP/rb-index1.json.sig" "$WWW/index.json.sig"
rm -rf "$WWW/packages"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen1"/*.spm.tar.xz "$WWW/packages/"
rc=0
env SANE_BASE_TARGET_ROOT="$rb_root" PATH="$SB_TMP/bin:$PATH" \
    SPM_REPO_STATE_DIR="$SB_TMP/rb-state" \
    sh "$FETCH" -r "http://127.0.0.1:$rb_port" -k "$SB_TMP/test.pub" --insecure --install sane-base \
    > "$SB_TMP/rb-fetch-old.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'possible rollback' "$SB_TMP/rb-fetch-old.out" && \
   [ "$(cat "$rb_root/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "rollback using the old signed index is rejected by replay protection"
else
    sb_bad "rollback using the old signed index is rejected by replay protection" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rb-fetch-old.out")"
fi
sb_oracle_check "oracle passes after replay-protected old index is rejected" \
    "$rb_root" --expect-generation 2 --expect-world sane-base --expect-plan none
# Serve the newer epoch 3 / generation 4 index with sane_generation 2.
cp "$SB_TMP/rb-index3.json" "$WWW/index.json"
cp "$SB_TMP/rb-index3.json.sig" "$WWW/index.json.sig"
rm -rf "$WWW/packages"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$WWW/packages/"
rc=0
env SANE_BASE_TARGET_ROOT="$rb_root" PATH="$SB_TMP/bin:$PATH" \
    SPM_REPO_STATE_DIR="$SB_TMP/rb-state" \
    sh "$FETCH" -r "http://127.0.0.1:$rb_port" -k "$SB_TMP/test.pub" --insecure --install sane-base \
    > "$SB_TMP/rb-fetch-new.out" 2>&1 || rc=$?
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
if [ "$rc" -eq 0 ] && [ "$(cat "$rb_root/var/lib/spm/installed/sane-base/version")" = "2-1" ] && \
   grep -qx 'epoch=3' "$SB_TMP/rb-state"/*.state 2>/dev/null && \
   grep -qx 'generation=4' "$SB_TMP/rb-state"/*.state 2>/dev/null; then
    sb_ok "a newer epoch/generation index is accepted after replay rejection (rollback repo needs new index identity)"
else
    sb_bad "a newer epoch/generation index is accepted after replay rejection (rollback repo needs new index identity)" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rb-fetch-new.out") state=$(cat "$SB_TMP/rb-state"/*.state 2>/dev/null | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after accepting the newer index identity" \
    "$rb_root" --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"

# -----------------------------------------------------------------------------
# 8. Rollback state stays inside the target root, is symlink/permission safe,
#    survives a simulated reboot (host temp wiped) and backups are independent
#    inodes that in-place edits of live files cannot modify.
# -----------------------------------------------------------------------------
section "8. Rollback state safety and backup immutability"

# 8a. Backups are independent copies: modifying the live file in place must not
#     alter the backup; recovery still restores the original generation.
root="$SB_TMP/rb-backup-inode"
fresh_g1 "$root"
touch "$root/.spm-test-root"
rc=0
env SPM_TEST_CRASH_AT=apply-file-libx-1 SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$root" upgrade "${g2_archives[@]}" \
    > "$SB_TMP/rb-bak-crash.out" 2>&1 || rc=$?
backup_file="$(find "$root/var/lib/spm/staging" -path '*/.journal/backup/*' -type f 2>/dev/null | head -n1 || true)"
backup_detail=""
backup_ok=0
if [ "$rc" -eq 137 ] && [ -n "$backup_file" ]; then
    brel="${backup_file#*/.journal/backup/}"
    live_file="$root/$brel"
    if [ -f "$live_file" ] && [ ! -L "$live_file" ]; then
        cp -p "$live_file" "$SB_TMP/rb-live-before"
        bak_inode="$(stat -c '%i' "$backup_file")"
        live_inode="$(stat -c '%i' "$live_file")"
        bak_hash_before="$(sha256sum "$backup_file" | cut -d' ' -f1)"
        live_hash_before="$(sha256sum "$live_file" | cut -d' ' -f1)"
        printf 'IN-PLACE-TAMPER' >> "$live_file"
        live_inode_after="$(stat -c '%i' "$live_file")"
        bak_hash_after="$(sha256sum "$backup_file" | cut -d' ' -f1)"
        live_hash_after="$(sha256sum "$live_file" | cut -d' ' -f1)"
        if [ "$bak_inode" != "$live_inode" ] && \
           [ "$live_inode_after" = "$live_inode" ] && \
           [ "$bak_hash_after" = "$bak_hash_before" ] && \
           [ "$live_hash_after" != "$live_hash_before" ]; then
            # Restore the live bytes (still an in-place write) so recovery's
            # conflict guard accepts the rollback, then prove recovery restores
            # the backup content.
            cat "$SB_TMP/rb-live-before" > "$live_file"
            rec=0
            sb_spm --root "$root" recover > "$SB_TMP/rb-bak-recover.out" 2>&1 || rec=$?
            restored_hash="$(sha256sum "$live_file" 2>/dev/null | cut -d' ' -f1 || true)"
            orc=0
            oracle_out="$(sb_oracle "$root" --expect-generation 2 --expect-world sane-base --expect-plan active 2>&1)" || orc=$?
            if [ "$rec" -eq 0 ] && [ "$restored_hash" = "$bak_hash_before" ] && [ "$orc" -eq 0 ] && \
               [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
               [ -z "$(find "$root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
                backup_ok=1
            else
                backup_detail="rec=$rec restored=$restored_hash want=$bak_hash_before orc=$orc $(printf '%s\n' "$oracle_out" | tail -2 | tr '\n' ' ')"
            fi
        else
            backup_detail="bak_inode=$bak_inode live_inode=$live_inode live_after=$live_inode_after bak_hash=$bak_hash_before/$bak_hash_after live_hash=$live_hash_before/$live_hash_after"
        fi
    else
        backup_detail="live file $live_file missing or symlink (backup=$backup_file)"
    fi
else
    backup_detail="crash rc=$rc backup=[$backup_file] out=$(tail -3 "$SB_TMP/rb-bak-crash.out" | tr '\n' ' ')"
fi
if [ "$backup_ok" -eq 1 ]; then
    sb_ok "in-place live modification leaves the backup inode untouched; recovery restores the original backup content"
else
    sb_bad "in-place live modification leaves the backup inode untouched; recovery restores the original backup content" "$backup_detail"
fi

# 8b. Crash in the middle of rollback, wipe host temp (simulated reboot), then
#     recover from the journal inside the target root.
root="$SB_TMP/rb-reboot"
fresh_g1 "$root"
touch "$root/.spm-test-root"
rc=0
env SPM_TEST_CRASH_AT=apply-file-libx-1 SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$root" upgrade "${g2_archives[@]}" \
    > "$SB_TMP/rb-reboot-crash.out" 2>&1 || rc=$?
journal_found="$(find "$root/var/lib/spm/staging" -maxdepth 3 -name '.journal' -type d 2>/dev/null | head -n1 || true)"
rb_rc=0
if [ "$rc" -eq 137 ] && [ -n "$journal_found" ]; then
    find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    env SPM_TEST_CRASH_AT=rollback-mid SPM_TEST_CRASH_MODE=kill \
        sh "$SPM_CRASH_BIN" --root "$root" recover \
        > "$SB_TMP/rb-reboot-mid.out" 2>&1 || rb_rc=$?
else
    rb_rc=999
fi
# Simulate a power cut/reboot: all host temp state is gone; only the target
# root can carry rollback state forward.
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
journal_after="$(find "$root/var/lib/spm/staging" -maxdepth 3 -name '.journal' -type d 2>/dev/null | head -n1 || true)"
rec=0
sb_spm --root "$root" recover > "$SB_TMP/rb-reboot-recover.out" 2>&1 || rec=$?
orc=0
oracle_out="$(sb_oracle "$root" --expect-generation 2 --expect-world sane-base --expect-plan active --check-host-tmp "$SB_HOST_TMP" 2>&1)" || orc=$?
if [ "$rb_rc" -eq 137 ] && [ -n "$journal_after" ] && [ "$rec" -eq 0 ] && [ "$orc" -eq 0 ] && \
   [ "$(cat "$root/var/lib/spm/installed/libx/version" 2>/dev/null)" = "1-1" ] && \
   [ -z "$(find "$root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    sb_ok "rollback killed mid-restore survives losing host temp (reboot) and replays from target-root journal"
else
    sb_bad "rollback killed mid-restore survives losing host temp (reboot) and replays from target-root journal" \
        "crash=$rc mid_rc=$rb_rc journal_found=[$journal_found] journal_after=[$journal_after] rec=$rec orc=$orc mid=$(tail -3 "$SB_TMP/rb-reboot-mid.out" | tr '\n' ' ') out=$(tail -3 "$SB_TMP/rb-reboot-recover.out" | tr '\n' ' ') oracle=$(printf '%s\n' "$oracle_out" | tail -2 | tr '\n' ' ')"
fi

# 8c. Rollback refuses a symlinked journal and does not write through it.
sym_target="$SB_TMP/rb-sym-target"
mkdir -p "$sym_target"
root="$SB_TMP/rb-sym-journal"
fresh_g1 "$root"
evil_tx="$root/var/lib/spm/staging/tx-evil-1"
mkdir -p "$evil_tx"
ln -s "$sym_target" "$evil_tx/.journal"
rec=0
sb_spm --root "$root" recover > "$SB_TMP/rb-sym.out" 2>&1 || rec=$?
if [ "$rec" -ne 0 ] && \
   grep -q 'rollback refused: journal path is not a real directory' "$SB_TMP/rb-sym.out" && \
   [ -z "$(ls -A "$sym_target" 2>/dev/null)" ] && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ]; then
    sb_ok "rollback refuses a symlinked journal and writes nothing outside the target root"
else
    sb_bad "rollback refuses a symlinked journal and writes nothing outside the target root" \
        "rec=$rec target=[$(ls -A "$sym_target" 2>/dev/null | tr '\n' ' ')] out=$(tail -5 "$SB_TMP/rb-sym.out" | tr '\n' ' ')"
fi

# 8d. Rollback under a truly full target tmpfs (host TMPDIR on a different
#     filesystem) succeeds in-process without any free space in the target.
if sudo -n true 2>/dev/null || [ "$(id -u)" -eq 0 ]; then
    if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo -n"; fi
    ffull="$SB_TMP/rb-full"
    mkdir -p "$ffull"
    $SUDO umount "$ffull" 2>/dev/null || true
    if $SUDO mount -t tmpfs -o size=65536k,mode=0755 tmpfs "$ffull"; then
        $SUDO chown "$(id -u):$(id -g)" "$ffull" 2>/dev/null || true
        real_mktemp="$(command -v mktemp)"
        mkshim="$SB_TMP/mktemp-shim"
        mkdir -p "$mkshim"
        cat > "$mkshim/mktemp" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SB_TMP/mktemp.log"
exec "$real_mktemp" "\$@"
EOF
        chmod +x "$mkshim/mktemp"
        full_ok=0
        full_detail=""
        saw_rollback=0
        for delta in 0 4 8 16 32 64 128 256 512 1024 2048; do
            $SUDO mount -o remount,size=65536k "$ffull" 2>/dev/null || continue
            rm -rf "$ffull/root"
            cp -a "$base" "$ffull/root"
            used_kb="$(df -k "$ffull" | awk 'NR==2 { print $3 }')"
            target_kb=$((used_kb + delta))
            $SUDO mount -o remount,size=${target_kb}k "$ffull" 2>/dev/null || continue
            find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
            : > "$SB_TMP/mktemp.log"
            frc=0
            env SANE_BASE_SPM_PATH_PREFIX="$mkshim" PATH="$mkshim:$PATH" \
                sh "$SPM_BIN" --root "$ffull/root" upgrade "${g2_archives[@]}" \
                > "$SB_TMP/rb-full-$delta.out" 2>&1 || frc=$?
            if [ "$frc" -eq 0 ]; then
                continue
            fi
            if ! grep -q 'unified state rolled back cleanly' "$SB_TMP/rb-full-$delta.out"; then
                full_detail="${full_detail}delta=$delta no-clean-rollback rc=$frc $(tail -2 "$SB_TMP/rb-full-$delta.out" | tr '\n' ' '); "
                continue
            fi
            saw_rollback=1
            host_rollback_lines="$(grep -c 'spm-rollback' "$SB_TMP/mktemp.log" 2>/dev/null || true)"
            staging_left="$(find "$ffull/root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null || true)"
            guard_left="$(find "$ffull/root/var/lib/spm/staging" -name '.rollback-incomplete' -print -quit 2>/dev/null || true)"
            orc=0
            oracle_out="$(sb_oracle "$ffull/root" --expect-generation 2 --expect-world sane-base --expect-plan active 2>&1)" || orc=$?
            core_ver="$("$ffull/root/usr/bin/core-a" 2>&1 || true)"
            sane_ver="$(cat "$ffull/root/var/lib/spm/installed/sane-base/version" 2>/dev/null || true)"
            if [ "$host_rollback_lines" -eq 0 ] && [ -z "$staging_left" ] && \
               [ -z "$guard_left" ] && [ "$orc" -eq 0 ] && [ "$core_ver" = "core-a 1-1" ] && \
               [ "$sane_ver" = "1-1" ]; then
                full_ok=1
                full_detail="delta=$delta rc=$frc"
                break
            fi
            full_detail="${full_detail}delta=$delta rc=$frc host_rb=$host_rollback_lines staging=[$staging_left] guard=[$guard_left] orc=$orc core=[$core_ver] oracle=$(printf '%s\n' "$oracle_out" | tail -2 | tr '\n' ' '); "
        done
        $SUDO mount -o remount,size=65536k "$ffull" 2>/dev/null || true
        $SUDO umount "$ffull" 2>/dev/null || true
        if [ "$full_ok" -eq 1 ] && [ "$saw_rollback" -eq 1 ]; then
            sb_ok "disk-full rollback with host TMPDIR on another filesystem completes inside the full target root without host rollback temp"
        else
            sb_bad "disk-full rollback with host TMPDIR on another filesystem completes inside the full target root without host rollback temp" \
                "saw_rollback=$saw_rollback $full_detail"
        fi
    else
        sb_bad "mount tmpfs for full-disk rollback" "mount failed"
    fi
fi

sb_summary
