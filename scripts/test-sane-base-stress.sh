#!/usr/bin/env bash
# scripts/test-sane-base-stress.sh
#
# Resource stress tests for sane-base generations (test.txt "Tekanan resource"):
#   - disk full during download / extraction / commit / DB write / journal
#     snapshot, then free space and resume (or fail cleanly) without a
#     corrupted root
#   - inode exhaustion with many small files
#   - large package with thousands of files, upgrade and removal
#   - large dependency graphs: deep chain, wide graph, diamond, resolver
#     backtracking
#   - large signed repository index with many entries and constraints
set -u

SANE_BASE_SUITE_NAME="Sane-base stress suite"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

SERVER_PID=""
cleanup_stress() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    sb_cleanup
}
trap cleanup_stress EXIT

section() { printf '\n---- %s ----\n' "$1"; }

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
else
    SUDO=""
fi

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
# 1. Disk full during upgrade (tmpfs size sweep)
# -----------------------------------------------------------------------------
section "1. Disk full during upgrade (tmpfs size sweep)"
mnt="$SB_TMP/diskfull"
mkdir -p "$mnt"
mount_tmpfs() { # size_kb [extra_opts]
    local size_kb="$1" opts="${2:-}"
    $SUDO umount "$mnt" 2>/dev/null || true
    if [ -n "$opts" ]; then
        $SUDO mount -t tmpfs -o "size=${size_kb}k,mode=0755,$opts" tmpfs "$mnt" || return 1
    else
        $SUDO mount -t tmpfs -o "size=${size_kb}k,mode=0755" tmpfs "$mnt" || return 1
    fi
    $SUDO chown "$(id -u):$(id -g)" "$mnt" 2>/dev/null || true
    return 0
}
remount_tmpfs() { # size_kb
    $SUDO mount -o "remount,size=${1}k" "$mnt" 2>/dev/null
}
umount_tmpfs() {
    $SUDO umount "$mnt" 2>/dev/null || true
}
tmpfs_used_kb() {
    df -k "$mnt" | awk 'NR==2 { print $3 }'
}

can_mount="yes"
mount_tmpfs 65536 || can_mount="no"
if [ "$can_mount" != "yes" ]; then
    sb_bad "tmpfs mount for disk-full tests" "sudo mount failed (SUDO='$SUDO')"
else
    rm -rf "$mnt/root"
    cp -a "$base" "$mnt/root" || sb_bad "copy G1 root to tmpfs" "cp failed"
    used_kb="$(tmpfs_used_kb)"
    # Used tmpfs space is reported in 1K blocks; add small deltas so the sweep
    # crosses ENOSPC during staging/backup/commit/DB phases and eventually fits.
    any_fail=0
    any_success=0
    sweep_ok=1
    sweep_detail=""
    for delta in 0 4 16 64 128 256 512 1024 2048; do
        remount_tmpfs 65536 || { sweep_ok=0; sweep_detail="${sweep_detail}remount64 failed; "; break; }
        rm -rf "$mnt/root"
        cp -a "$base" "$mnt/root" || { sweep_ok=0; sweep_detail="${sweep_detail}copy failed; "; break; }
        used_kb="$(tmpfs_used_kb)"
        target_kb=$((used_kb + delta))
        remount_tmpfs "$target_kb" || { sweep_ok=0; sweep_detail="${sweep_detail}remount $target_kb failed; "; break; }
        rc=0
        sb_spm --root "$mnt/root" upgrade "${g2_archives[@]}" \
            > "$SB_TMP/dfsweep-$delta.out" 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            any_success=1
        else
            any_fail=1
        fi
        # Free space again, then recover + resume/retry must converge.
        remount_tmpfs 65536 || { sweep_ok=0; sweep_detail="${sweep_detail}remount free failed; "; break; }
        rec_rc=0
        sb_spm --root "$mnt/root" recover > "$SB_TMP/dfsweep-$delta.recover" 2>&1 || rec_rc=$?
        if [ "$rec_rc" -ne 0 ]; then
            sweep_ok=0
            sweep_detail="${sweep_detail}delta=$delta recover rc=$rec_rc $(tail -2 "$SB_TMP/dfsweep-$delta.recover" | tr '\n' ' '); "
            break
        fi
        if [ -f "$mnt/root/var/lib/spm/plan/state" ]; then
            res=0
            sb_spm --root "$mnt/root" upgrade --resume > "$SB_TMP/dfsweep-$delta.resume" 2>&1 || res=$?
        else
            res=0
            sb_spm --root "$mnt/root" upgrade "${g2_archives[@]}" > "$SB_TMP/dfsweep-$delta.resume" 2>&1 || res=$?
        fi
        if [ "$res" -ne 0 ]; then
            sweep_ok=0
            sweep_detail="${sweep_detail}delta=$delta resume/retry rc=$res $(tail -2 "$SB_TMP/dfsweep-$delta.resume" | tr '\n' ' '); "
            break
        fi
        orc=0
        orc_out="$(sb_oracle "$mnt/root" --expect-generation 2 --expect-world sane-base \
            --expect-plan none --check-host-tmp "$SB_HOST_TMP" 2>&1)" || orc=$?
        if [ "$orc" -ne 0 ]; then
            sweep_ok=0
            sweep_detail="${sweep_detail}delta=$delta oracle rc=$orc $(printf '%s\n' "$orc_out" | tail -3 | tr '\n' ' '); "
            break
        fi
    done
    if [ "$sweep_ok" -eq 1 ] && [ "$any_fail" -eq 1 ] && [ "$any_success" -eq 1 ]; then
        sb_ok "disk-full sweep: ENOSPC failures plus successful fit, every case recovers and converges with oracle passing"
    else
        sb_bad "disk-full sweep: ENOSPC failures plus successful fit, every case recovers and converges with oracle passing" \
            "ok=$sweep_ok any_fail=$any_fail any_success=$any_success $sweep_detail"
    fi
    umount_tmpfs
fi

# -----------------------------------------------------------------------------
# 2. Disk full during repository download (tiny TMPDIR tmpfs)
# -----------------------------------------------------------------------------
section "2. Disk full during download"
sb_setup_minisign "$SB_TMP/minisign-bin"
minisign -G -W -p "$SB_TMP/test.pub" -s "$SB_TMP/test.key" >/dev/null 2>&1 || {
    echo "cannot generate throwaway minisign key" >&2
    exit 1
}
PUBLISH="$SANE_BASE_REPO_ROOT/scripts/publish-repo.sh"
FETCH="$SANE_BASE_REPO_ROOT/scripts/fetch-repo.sh"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen2" --out "$SB_TMP/repo-g2" \
    --manifest "$SB_FIXTURE/manifests/gen2.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/stress-pub.out" 2>&1 || {
    echo "publish G2 failed: $(tail -3 "$SB_TMP/stress-pub.out")" >&2
    exit 1
}
WWW="$SB_TMP/www-g2"
rm -rf "$WWW"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$WWW/packages/"
cp "$SB_TMP/repo-g2/index.json" "$WWW/index.json"
cp "$SB_TMP/repo-g2/index.json.sig" "$WWW/index.json.sig"
STRESS_PORT_FILE="$SB_TMP/stress-server.port"
rm -f "$STRESS_PORT_FILE"
python3 - "$WWW" "$STRESS_PORT_FILE" <<'PYEOF' &
import http.server, sys, socketserver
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
while [ ! -s "$STRESS_PORT_FILE" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
STRESS_PORT="$(cat "$STRESS_PORT_FILE" 2>/dev/null || true)"
STRESS_URL="http://127.0.0.1:$STRESS_PORT"

if [ "$can_mount" = "yes" ]; then
    dl_mnt="$SB_TMP/dlfull"
    mkdir -p "$dl_mnt"
    $SUDO umount "$dl_mnt" 2>/dev/null || true
    $SUDO mount -t tmpfs -o size=16k,mode=0755 tmpfs "$dl_mnt" || \
        sb_bad "mount tiny tmpfs for download" "mount failed"
    $SUDO chown "$(id -u):$(id -g)" "$dl_mnt" 2>/dev/null || true
    dl_dest="$SB_TMP/dl-dest"
    rm -rf "$dl_dest"
    rc=0
    env TMPDIR="$dl_mnt" SPM_REPO_STATE_DIR="$SB_TMP/state-dlfull" \
        sh "$FETCH" -r "$STRESS_URL" -k "$SB_TMP/test.pub" --insecure \
        -d "$dl_dest" sane-base > "$SB_TMP/dlfull.out" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] && \
       { [ ! -d "$dl_dest" ] || [ -z "$(ls -A "$dl_dest" 2>/dev/null)" ]; }; then
        sb_ok "download hitting ENOSPC fails cleanly and exposes no partial files"
    else
        sb_bad "download hitting ENOSPC fails cleanly and exposes no partial files" \
            "rc=$rc dest=[$(ls -A "$dl_dest" 2>/dev/null | tr '\n' ' ')] out=$(tail -4 "$SB_TMP/dlfull.out" | tr '\n' ' ')"
    fi
    $SUDO mount -o remount,size=64m "$dl_mnt" || sb_bad "enlarge download tmpfs" "remount failed"
    rc=0
    env TMPDIR="$dl_mnt" SPM_REPO_STATE_DIR="$SB_TMP/state-dlfull" \
        sh "$FETCH" -r "$STRESS_URL" -k "$SB_TMP/test.pub" --insecure \
        -d "$dl_dest" sane-base > "$SB_TMP/dlfull2.out" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] && [ "$(ls "$dl_dest" 2>/dev/null | wc -l | tr -d ' ')" -eq 6 ]; then
        sb_ok "retry after freeing download space succeeds and verifies all 6 archives"
    else
        sb_bad "retry after freeing download space succeeds and verifies all 6 archives" \
            "rc=$rc dest=$(ls -A "$dl_dest" 2>/dev/null | tr '\n' ' ') out=$(tail -4 "$SB_TMP/dlfull2.out" | tr '\n' ' ')"
    fi
    $SUDO umount "$dl_mnt" 2>/dev/null || true
    sb_oracle_check "oracle passes after disk-full download retry (root untouched)" \
        "$base" --expect-generation 1 --expect-world sane-base --expect-plan none
else
    sb_bad "disk full during download" "tmpfs unavailable"
fi

# -----------------------------------------------------------------------------
# 3. Inode exhaustion with many small files
# -----------------------------------------------------------------------------
section "3. Inode exhaustion"
if [ "$can_mount" = "yes" ]; then
    bigpkg="$SB_TMP/bigpkg-1.0-1-x86_64.spm.tar.xz"
    python3 "$SANE_BASE_HARNESS" build-payload-package --out "$bigpkg" \
        --name bigpkg --version 1.0 --release 1 --files 2000 --file-size 64 \
        --symlink usr/bin/bigpkg-link=bigpkg > "$SB_TMP/bigpkg.build" 2>&1 || \
        sb_bad "build bigpkg for inode test" "$(cat "$SB_TMP/bigpkg.build")"
    imnt="$SB_TMP/inodefull"
    mkdir -p "$imnt"
    base_inodes="$(find "$base" | wc -l | tr -d ' ')"
    nr_inodes=$((base_inodes + 60))
    $SUDO umount "$imnt" 2>/dev/null || true
    if $SUDO mount -t tmpfs -o "size=64m,nr_inodes=${nr_inodes},mode=0755" tmpfs "$imnt"; then
        $SUDO chown "$(id -u):$(id -g)" "$imnt" 2>/dev/null || true
        cp -a "$base" "$imnt/root" || sb_bad "copy G1 into inode-limited tmpfs" "cp failed"
        rc=0
        sb_spm --root "$imnt/root" install "$bigpkg" \
            > "$SB_TMP/inodefull.out" 2>&1 || rc=$?
        if [ "$rc" -ne 0 ] && \
           grep -qiE 'space left|no space|cannot|failed' "$SB_TMP/inodefull.out" && \
           [ ! -d "$imnt/root/var/lib/spm/installed/bigpkg" ]; then
            sb_ok "inode exhaustion rejects the many-file package without installing it"
        else
            sb_bad "inode exhaustion rejects the many-file package without installing it" \
                "rc=$rc out=$(tail -4 "$SB_TMP/inodefull.out" | tr '\n' ' ')"
        fi
        # Copy the root out while still mounted, remount with enough inodes,
        # then recover and retry.
        rm -rf "$SB_TMP/inode-saved"
        cp -a "$imnt/root" "$SB_TMP/inode-saved" || sb_bad "save root from inode-limited tmpfs" "cp failed"
        $SUDO umount "$imnt" 2>/dev/null || true
        if $SUDO mount -t tmpfs -o "size=128m,nr_inodes=20000,mode=0755" tmpfs "$imnt"; then
            $SUDO chown "$(id -u):$(id -g)" "$imnt" 2>/dev/null || true
            cp -a "$SB_TMP/inode-saved" "$imnt/root" || \
                sb_bad "restore root onto roomy tmpfs" "cp failed"
            rec=0
            sb_spm --root "$imnt/root" recover > "$SB_TMP/inodefull.rec" 2>&1 || rec=$?
            rc2=0
            sb_spm --root "$imnt/root" install "$bigpkg" \
                > "$SB_TMP/inodefull2.out" 2>&1 || rc2=$?
            orc=0
            orc_out="$(sb_oracle "$imnt/root" --expect-generation 1 \
                --expect-world sane-base,bigpkg --expect-plan none 2>&1)" || orc=$?
            if [ "$rec" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$orc" -eq 0 ]; then
                sb_ok "after freeing inodes, recovery + retry installs the package and oracle passes"
            else
                sb_bad "after freeing inodes, recovery + retry installs the package and oracle passes" \
                    "recover=$rec install=$rc2 oracle=$orc out=$(tail -3 "$SB_TMP/inodefull2.out" | tr '\n' ' ') $(printf '%s\n' "$orc_out" | tail -3 | tr '\n' ' ')"
            fi
        else
            sb_bad "mount roomy tmpfs for inode retry" "mount failed"
        fi
        $SUDO umount "$imnt" 2>/dev/null || true
    else
        sb_bad "mount inode-limited tmpfs" "mount failed"
    fi
fi

# -----------------------------------------------------------------------------
# 4. Large package and package with thousands of files
# -----------------------------------------------------------------------------
section "4. Large package with thousands of files"
big1="$SB_TMP/big-1.0-1-x86_64.spm.tar.xz"
big2="$SB_TMP/big-2.0-1-x86_64.spm.tar.xz"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$big1" \
    --name big --version 1.0 --release 1 --files 4000 --file-size 64 \
    --big-size 4194304 --symlink usr/bin/big-link=big >/dev/null 2>&1 || \
    sb_bad "build big 1.0" "failed"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$big2" \
    --name big --version 2.0 --release 1 --files 1500 --file-size 96 \
    --big-size 3145728 --symlink usr/bin/big-link=big >/dev/null 2>&1 || \
    sb_bad "build big 2.0" "failed"
root="$SB_TMP/big-root"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" install "$big1" > "$SB_TMP/big1.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(ls "$root/usr/share/big/files" | wc -l | tr -d ' ')" -eq 4000 ] && \
   [ "$(stat -c '%s' "$root/usr/share/big/big.bin")" -eq 4194304 ] && \
   [ "$("$root/usr/bin/big")" = "big 1.0-1" ] && \
   [ "$("$root/usr/bin/big-link")" = "big 1.0-1" ] && \
   [ "$(grep -c -F "$(printf '\tbig')" "$root/var/lib/spm/providers")" -ge 4001 ]; then
    sb_ok "installing a package with 4000 files, a 4 MiB file and a symlink succeeds"
else
    sb_bad "installing a package with 4000 files, a 4 MiB file and a symlink succeeds" \
        "rc=$rc count=$(ls "$root/usr/share/big/files" 2>/dev/null | wc -l) out=$(tail -3 "$SB_TMP/big1.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after installing the 4000-file package" \
    "$root" --expect-generation 1 --expect-world sane-base,big --expect-plan none
rc=0
sb_spm --root "$root" install "$big2" > "$SB_TMP/big2.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(ls "$root/usr/share/big/files" | wc -l | tr -d ' ')" -eq 1500 ] && \
   [ ! -e "$root/usr/share/big/files/f03999.dat" ] && \
   [ "$(stat -c '%s' "$root/usr/share/big/big.bin")" -eq 3145728 ] && \
   [ "$("$root/usr/bin/big")" = "big 2.0-1" ]; then
    sb_ok "upgrading the large package prunes obsolete files and updates payload"
else
    sb_bad "upgrading the large package prunes obsolete files and updates payload" \
        "rc=$rc count=$(ls "$root/usr/share/big/files" 2>/dev/null | wc -l) out=$(tail -3 "$SB_TMP/big2.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after upgrading the 4000-file package" \
    "$root" --expect-generation 1 --expect-world sane-base,big --expect-plan none
rc=0
sb_spm --root "$root" remove big > "$SB_TMP/big-rm.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$root/var/lib/spm/installed/big" ] && \
   [ ! -e "$root/usr/bin/big" ] && [ ! -e "$root/usr/share/big" ]; then
    sb_ok "removing the large package cleans up all 1500 files"
else
    sb_bad "removing the large package cleans up all 1500 files" \
        "rc=$rc out=$(tail -3 "$SB_TMP/big-rm.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after removing the large package" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# -----------------------------------------------------------------------------
# 5. Large dependency graphs
# -----------------------------------------------------------------------------
section "5. Large dependency graphs"
gdir="$SB_TMP/graph"
mkdir -p "$gdir"
build_pkg() { # name version depends
    local name="$1" version="$2" depends="$3"
    local out="$gdir/${name}-${version}-1-x86_64.spm.tar.xz"
    if [ -n "$depends" ]; then
        python3 "$SANE_BASE_HARNESS" build-payload-package --out "$out" \
            --name "$name" --version "$version" --release 1 --files 0 \
            --depends "$depends" >/dev/null 2>&1
    else
        python3 "$SANE_BASE_HARNESS" build-payload-package --out "$out" \
            --name "$name" --version "$version" --release 1 --files 0 \
            >/dev/null 2>&1
    fi
}

# 5a. Deep chain of 40 packages: chain00 -> chain01 -> ... -> chain39
chain_archives=()
for i in $(seq 0 39); do
    n="$(printf 'chain%02d' "$i")"
    if [ "$i" -lt 39 ]; then
        dep="$(printf 'chain%02d' $((i + 1)))>=1.0-1"
        build_pkg "$n" 1.0 "$dep" || sb_bad "build $n" "failed"
    else
        build_pkg "$n" 1.0 "" || sb_bad "build $n" "failed"
    fi
    chain_archives+=("$gdir/${n}-1.0-1-x86_64.spm.tar.xz")
done
root="$SB_TMP/graph-chain"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" install "${chain_archives[@]}" > "$SB_TMP/graph-chain.out" 2>&1 || rc=$?
chain_ok=1
for i in $(seq 0 39); do
    n="$(printf 'chain%02d' "$i")"
    [ "$(cat "$root/var/lib/spm/installed/$n/version" 2>/dev/null)" = "1.0-1" ] || { chain_ok=0; break; }
done
first_dep_ln="$(grep -n "SUCCESS: Installed package 'chain39'" "$SB_TMP/graph-chain.out" | head -n1 | cut -d: -f1)"
last_root_ln="$(grep -n "SUCCESS: Installed package 'chain00'" "$SB_TMP/graph-chain.out" | head -n1 | cut -d: -f1)"
if [ "$rc" -eq 0 ] && [ "$chain_ok" -eq 1 ] && \
   [ -n "$first_dep_ln" ] && [ -n "$last_root_ln" ] && [ "$first_dep_ln" -lt "$last_root_ln" ]; then
    sb_ok "deep dependency chain (40 packages) resolves and installs dependency-first"
else
    sb_bad "deep dependency chain (40 packages) resolves and installs dependency-first" \
        "rc=$rc chain_ok=$chain_ok first=$first_dep_ln root=$last_root_ln out=$(tail -4 "$SB_TMP/graph-chain.out" | tr '\n' ' ')"
fi
chain_world="sane-base"
for i in $(seq 0 39); do chain_world="${chain_world},$(printf 'chain%02d' "$i")"; done
sb_oracle_check "oracle passes after the deep chain install" \
    "$root" --expect-generation 1 --expect-world "$chain_world" --expect-plan none

# 5b. Wide graph: wroot depends on 30 leaves
wide_archives=()
leaf_names=()
for i in $(seq 0 29); do
    n="$(printf 'w%02d' "$i")"
    build_pkg "$n" 1.0 "" || sb_bad "build $n" "failed"
    wide_archives+=("$gdir/${n}-1.0-1-x86_64.spm.tar.xz")
    leaf_names+=("$n")
done
wide_dep="$(printf '%s>=1.0-1,' "${leaf_names[@]}" | sed 's/,$//')"
build_pkg wroot 1.0 "$wide_dep" || sb_bad "build wroot" "failed"
wide_archives+=("$gdir/wroot-1.0-1-x86_64.spm.tar.xz")
root="$SB_TMP/graph-wide"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" install "${wide_archives[@]}" > "$SB_TMP/graph-wide.out" 2>&1 || rc=$?
wroot_ln="$(grep -n "SUCCESS: Installed package 'wroot'" "$SB_TMP/graph-wide.out" | head -n1 | cut -d: -f1)"
last_leaf_ln="$(grep -n "SUCCESS: Installed package 'w29'" "$SB_TMP/graph-wide.out" | head -n1 | cut -d: -f1)"
if [ "$rc" -eq 0 ] && [ -n "$wroot_ln" ] && [ -n "$last_leaf_ln" ] && \
   [ "$last_leaf_ln" -lt "$wroot_ln" ] && \
   [ "$(cat "$root/var/lib/spm/installed/wroot/version")" = "1.0-1" ]; then
    sb_ok "wide graph (1 root + 30 leaves) resolves and installs leaves before root"
else
    sb_bad "wide graph (1 root + 30 leaves) resolves and installs leaves before root" \
        "rc=$rc wroot_ln=$wroot_ln last_leaf_ln=$last_leaf_ln out=$(tail -4 "$SB_TMP/graph-wide.out" | tr '\n' ' ')"
fi
wide_world="sane-base,wroot"
for i in $(seq 0 29); do wide_world="${wide_world},$(printf 'w%02d' "$i")"; done
sb_oracle_check "oracle passes after the wide graph install" \
    "$root" --expect-generation 1 --expect-world "$wide_world" --expect-plan none

# 5c. Diamond: droot -> dleft, dright; both -> dbase; plus dleaf1/dleaf2
build_pkg dbase 1.0 "" || sb_bad "build dbase" "failed"
build_pkg dleaf1 1.0 "dbase>=1.0-1" || sb_bad "build dleaf1" "failed"
build_pkg dleaf2 1.0 "dbase>=1.0-1" || sb_bad "build dleaf2" "failed"
build_pkg dleft 1.0 "dbase>=1.0-1,dleaf1>=1.0-1" || sb_bad "build dleft" "failed"
build_pkg dright 1.0 "dbase>=1.0-1,dleaf2>=1.0-1" || sb_bad "build dright" "failed"
build_pkg droot 1.0 "dleft>=1.0-1,dright>=1.0-1" || sb_bad "build droot" "failed"
root="$SB_TMP/graph-diamond"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" install \
    "$gdir/dbase-1.0-1-x86_64.spm.tar.xz" \
    "$gdir/dleaf1-1.0-1-x86_64.spm.tar.xz" \
    "$gdir/dleaf2-1.0-1-x86_64.spm.tar.xz" \
    "$gdir/dleft-1.0-1-x86_64.spm.tar.xz" \
    "$gdir/dright-1.0-1-x86_64.spm.tar.xz" \
    "$gdir/droot-1.0-1-x86_64.spm.tar.xz" \
    > "$SB_TMP/graph-diamond.out" 2>&1 || rc=$?
dbase_count="$(grep -c "SUCCESS: Installed package 'dbase'" "$SB_TMP/graph-diamond.out" || true)"
if [ "$rc" -eq 0 ] && [ "$dbase_count" -eq 1 ] && \
   [ "$(cat "$root/var/lib/spm/installed/dbase/version")" = "1.0-1" ]; then
    sb_ok "diamond dependency graph installs shared dbase once and satisfies both branches"
else
    sb_bad "diamond dependency graph installs shared dbase once and satisfies both branches" \
        "rc=$rc dbase_count=$dbase_count out=$(tail -4 "$SB_TMP/graph-diamond.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after the diamond graph install" \
    "$root" --expect-generation 1 \
    --expect-world sane-base,dbase,dleaf1,dleaf2,dleft,dright,droot --expect-plan none

# 5d. Resolver backtracking across many candidates
python3 - "$SB_TMP/backtrack.in" <<'PYEOF' || sb_bad "generate backtracking resolver input" "failed"
import sys
tab = "\t"
lines = [f"arch{tab}x86_64", f"policy{tab}install"]
# shared lib candidates 1..8; each app has candidates 8..1 where version v
# depends on shared=v-1 for v>=5 (unavailable: shared only has 1..4) and
# shared>=v-1 for v<=4 -> the resolver must backtrack from 8..5 to 4.
for v in range(1, 5):
    lines.append(f"candidate{tab}shared{tab}0{tab}{v}.0{tab}1{tab}x86_64{tab}repo/shared{v}{tab}h{v}{tab}ok")
for a in range(1):
    name = f"app{a:02d}"
    lines.append(f"request{tab}{name}")
    for v in range(8, 0, -1):
        if v >= 5:
            lines.append(f"candidate{tab}{name}{tab}0{tab}{v}.0{tab}1{tab}x86_64{tab}repo/{name}-{v}{tab}h{a}{v}{tab}ok")
            lines.append(f"cdep{tab}{name}{tab}0{tab}{v}.0{tab}1{tab}x86_64{tab}shared={v}.0-1")
        elif v >= 2:
            lines.append(f"candidate{tab}{name}{tab}0{tab}{v}.0{tab}1{tab}x86_64{tab}repo/{name}-{v}{tab}h{a}{v}{tab}ok")
            lines.append(f"cdep{tab}{name}{tab}0{tab}{v}.0{tab}1{tab}x86_64{tab}shared>={v}.0-1")
        else:
            lines.append(f"candidate{tab}{name}{tab}0{tab}{v}.0{tab}1{tab}x86_64{tab}repo/{name}-{v}{tab}h{a}{v}{tab}ok")
with open(sys.argv[1], "w") as f:
    f.write("\n".join(lines) + "\n")
PYEOF
rc=0
"$SPM_RESOLVE_HELPER" resolve < "$SB_TMP/backtrack.in" > "$SB_TMP/backtrack.out" 2> "$SB_TMP/backtrack.err" || rc=$?
selected_shared="$(awk -F'\t' '$2=="shared" {print $4 "-" $5}' "$SB_TMP/backtrack.out" | head -n1)"
selected_app="$(awk -F'\t' '$2=="app00" {print $4 "-" $5}' "$SB_TMP/backtrack.out" | head -n1)"
selected_apps="$(grep -c "$(printf 'install\tapp')" "$SB_TMP/backtrack.out" || true)"
if [ "$rc" -eq 0 ] && [ "$selected_shared" = "4.0-1" ] && \
   [ "$selected_app" = "4.0-1" ] && [ "$selected_apps" -eq 1 ]; then
    sb_ok "resolver backtracks from app00 8.0-1/7.0-1/6.0-1/5.0-1 to 4.0-1 with shared 4.0-1"
else
    sb_bad "resolver backtracks from app00 8.0-1/7.0-1/6.0-1/5.0-1 to 4.0-1 with shared 4.0-1" \
        "rc=$rc shared=$selected_shared app=$selected_app apps=$selected_apps err=$(cat "$SB_TMP/backtrack.err")"
fi

# -----------------------------------------------------------------------------
# 6. Large signed repository index
# -----------------------------------------------------------------------------
section "6. Large signed repository index"
python3 - "$SB_SPEC" "$SB_TMP/bigindex.json" <<'PYEOF' || sb_bad "generate large index" "failed"
import json, sys
spec = json.load(open(sys.argv[1]))
out = sys.argv[2]
gen = spec["generations"]["1"]
members = dict(gen["members"])
members["sane-base"] = gen["sane_base"]
entries = []
for name in sorted(members):
    full = members[name]
    p = spec["packages"][name][full]
    entries.append({
        "name": name, "version": p["version"], "release": p["release"],
        "epoch": p["epoch"], "arch": p["arch"], "base": p["base"],
        "type": p["type"], "depends": ",".join(p["depends"]),
        "sha256": p["archive_sha256"], "file": "packages/" + p["archive"],
    })
# 3000 filler packages with versioned constraints among them.
for i in range(3000):
    name = f"filler{i:04d}"
    dep = f"filler{i-1:04d}>=1-1" if i > 0 and i % 5 == 0 else ""
    entries.append({
        "name": name, "version": "1", "release": "1", "epoch": "0",
        "arch": "x86_64", "base": "false", "type": "package",
        "depends": dep, "sha256": "0" * 64,
        "file": f"packages/{name}-1-1-x86_64.spm.tar.xz",
    })
lines = [
    "{",
    '"schema":2,',
    '"channel":"stable",',
    '"epoch":1,',
    '"generation":1,',
    '"sane_generation":1,',
    '"expires":"2099-01-01T00:00:00Z",',
    '"generated":"2027-01-01T00:00:00Z",',
    '"packages":[',
]
for i, e in enumerate(entries):
    s = "{" + ",".join(f'"{k}":"{v}"' for k, v in e.items()) + "}"
    if i < len(entries) - 1:
        s += ","
    lines.append(s)
lines += ["]", "}"]
with open(out, "w") as f:
    f.write("\n".join(lines) + "\n")
PYEOF
cp "$SB_TMP/bigindex.json" "$WWW/index.json"
minisign -S -s "$SB_TMP/test.key" -p "$SB_TMP/test.pub" \
    -m "$WWW/index.json" -x "$WWW/index.json.sig" >/dev/null 2>&1 || {
    echo "cannot sign large index" >&2
    exit 1
}
rm -rf "$WWW/packages"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen1"/*.spm.tar.xz "$WWW/packages/"
idx_entries="$(grep -c '^{"name":' "$WWW/index.json" || true)"
idx_size="$(stat -c '%s' "$WWW/index.json")"
rc=0
dest_big="$SB_TMP/bigindex-dest"
rm -rf "$dest_big"
env SPM_REPO_STATE_DIR="$SB_TMP/state-bigindex" \
    sh "$FETCH" -r "$STRESS_URL" -k "$SB_TMP/test.pub" --insecure \
    -d "$dest_big" sane-base > "$SB_TMP/bigindex-fetch.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$idx_entries" -eq 3006 ] && \
   [ "$(ls "$dest_big" 2>/dev/null | wc -l | tr -d ' ')" -eq 6 ]; then
    sb_ok "fetch validates a 3006-entry signed index ($idx_size bytes) and downloads the closure"
else
    sb_bad "fetch validates a 3006-entry signed index ($idx_size bytes) and downloads the closure" \
        "rc=$rc entries=$idx_entries out=$(tail -4 "$SB_TMP/bigindex-fetch.out" | tr '\n' ' ')"
fi
sb_oracle_check "oracle passes after the large-index download (root untouched)" \
    "$base" --expect-generation 1 --expect-world sane-base --expect-plan none
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

sb_summary
