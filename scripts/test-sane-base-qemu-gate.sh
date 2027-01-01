#!/usr/bin/env bash
# scripts/test-sane-base-qemu-gate.sh
#
# QEMU gate for sane-base mixed-generation boot (test.txt "QEMU gate"):
#   1. install fixture G1 into a bootable image, boot the guest
#   2. start upgrading to G2, pause mid-plan (after one member), hard power off
#   3. boot in mixed generation, check `spm status`, resume to G2
#   4. boot again, check persistence and smoke-test the fixture executables
#   5. run the root consistency oracle against the guest root from the host
#
# Runs in QEMU with KVM (-enable-kvm -cpu host) when /dev/kvm is available,
# otherwise falls back to TCG (-cpu max) and records the accelerator used.
set -u

SANE_BASE_SUITE_NAME="Sane-base QEMU generation gate"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

section() { printf '\n---- %s ----\n' "$1"; }

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
else
    SUDO=""
fi

QEMU_PID=""
LOOP=""
MNT="$SB_TMP/mnt"
IMG="$SB_TMP/gate.img"
cleanup_gate() {
    if [ -n "$QEMU_PID" ]; then
        kill -KILL "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
        QEMU_PID=""
    fi
    if [ -n "$LOOP" ]; then
        $SUDO umount "$MNT" 2>/dev/null || true
        $SUDO losetup -d "$LOOP" 2>/dev/null || true
        LOOP=""
    fi
    sb_cleanup
}
trap cleanup_gate EXIT

SRC_IMG="${SANE_BASE_IMAGE:-$SANE_BASE_REPO_ROOT/distro/sane.img}"
if [ ! -f "$SRC_IMG" ]; then
    echo "QEMU gate source image not found: $SRC_IMG (set SANE_BASE_IMAGE)" >&2
    exit 1
fi
if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
    echo "qemu-system-x86_64 not installed" >&2
    exit 1
fi

section "1. Prepare bootable image with fixture G1 and G2 paidload"
mkdir -p "$MNT"
cp --sparse=always "$SRC_IMG" "$IMG" || {
    echo "cannot copy boot image" >&2
    exit 1
}

# Build the host helpers if the checkout does not have them yet.
if [ ! -x "$SANE_BASE_REPO_ROOT/packages/spm/x/usr/libexec/spm-fsync" ] || \
   [ ! -x "$SANE_BASE_REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve" ] || \
   [ ! -x "$SANE_BASE_REPO_ROOT/packages/spm/x/usr/bin/spm" ]; then
    bash "$SANE_BASE_REPO_ROOT/packages/spm/build.sh" "$SB_TMP/spm-build-out" \
        > "$SB_TMP/spm-build.log" 2>&1 || {
        echo "cannot build spm helpers: $(tail -5 "$SB_TMP/spm-build.log")" >&2
        exit 1
    }
fi

# The guest uses a test-only instrumented copy (production scripts/spm has no
# crash hooks) so boot 1 can pause deterministically mid-upgrade.
GUEST_SPM="$SB_TMP/spm-guest-instrumented"
python3 "$SANE_BASE_INSTRUMENT" --src "$SANE_BASE_REAL_SPM" --out "$GUEST_SPM" \
    > "$SB_TMP/instrument.log" 2>&1 || {
    echo "cannot generate instrumented guest spm: $(tail -5 "$SB_TMP/instrument.log")" >&2
    exit 1
}

part_line="$($SUDO fdisk -l "$IMG" 2>/dev/null | awk '$1 ~ /2$/ { print $2, $4; exit }')"
part_start="$(printf '%s\n' "$part_line" | awk '{ print $1 }')"
part_sectors="$(printf '%s\n' "$part_line" | awk '{ print $2 }')"
if [ -z "$part_start" ] || [ -z "$part_sectors" ]; then
    echo "cannot detect root partition of $IMG" >&2
    exit 1
fi
ROOT_OFFSET=$((part_start * 512))
ROOT_SIZE=$((part_sectors * 512))

mount_root() {
    LOOP="$($SUDO losetup --offset "$ROOT_OFFSET" --sizelimit "$ROOT_SIZE" --show -f "$IMG")" || return 1
    $SUDO mount "$LOOP" "$MNT" || {
        $SUDO losetup -d "$LOOP" 2>/dev/null || true
        LOOP=""
        return 1
    }
}
umount_root() {
    if [ -n "$LOOP" ]; then
        $SUDO umount "$MNT" 2>/dev/null || true
        $SUDO losetup -d "$LOOP" 2>/dev/null || true
        LOOP=""
    fi
}

mount_root || {
    echo "cannot mount root partition (offset=$ROOT_OFFSET size=$ROOT_SIZE)" >&2
    exit 1
}
$SUDO rm -rf "$MNT/var/lib/spm" || {
    echo "cannot reset spm database in image" >&2
    exit 1
}
mapfile -t g1_archives < <(sb_gen_archives 1)
rc=0
$SUDO env TMPDIR="$SB_HOST_TMP" sh "$SPM_BIN" --root "$MNT" upgrade "${g1_archives[@]}" \
    > "$SB_TMP/gate-host-install.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$MNT/var/lib/spm/installed/sane-base/version" 2>/dev/null)" = "1-1" ]; then
    sb_ok "host installs fixture G1 into the bootable image"
else
    sb_bad "host installs fixture G1 into the bootable image" \
        "rc=$rc out=$(tail -5 "$SB_TMP/gate-host-install.out")"
fi
$SUDO install -m 0755 "$GUEST_SPM" "$MNT/usr/bin/spm" || \
    sb_bad "install spm into image" "failed"
$SUDO install -m 0755 "$SANE_BASE_REPO_ROOT/packages/spm/x/usr/libexec/spm-fsync" "$MNT/usr/libexec/spm-fsync" || \
    sb_bad "install spm-fsync into image" "failed"
$SUDO install -m 0755 "$SANE_BASE_REPO_ROOT/packages/spm/x/usr/libexec/spm-resolve" "$MNT/usr/libexec/spm-resolve" || \
    sb_bad "install spm-resolve into image" "failed"
$SUDO mkdir -p "$MNT/opt/sane-fixture/gen1" "$MNT/opt/sane-fixture/gen2" || \
    sb_bad "create fixture dir in image" "failed"
for f in "$SB_FIXTURE/gen1"/*.spm.tar.xz; do
    [ -f "$f" ] || continue
    $SUDO cp "$f" "$MNT/opt/sane-fixture/gen1/" || sb_bad "copy G1 archive" "$f"
done
for f in "$SB_FIXTURE/gen2"/*.spm.tar.xz; do
    [ -f "$f" ] || continue
    $SUDO cp "$f" "$MNT/opt/sane-fixture/gen2/" || sb_bad "copy G2 archive" "$f"
done
$SUDO touch "$MNT/.spm-test-root" || sb_bad "create test root marker" "failed"

$SUDO tee "$MNT/opt/sane-fixture/gate.sh" >/dev/null <<'GATE'
#!/bin/sh
exec </dev/console >/dev/console 2>&1
PHASE="$(cat /opt/sane-fixture/phase 2>/dev/null)"
echo "GATE: phase=$PHASE"
case "$PHASE" in
  boot1)
    echo "GATE: smoke G1: $(/usr/bin/core-a 2>&1)"
    echo "GATE: starting G2 upgrade with pause hook"
    SPM_TEST_CRASH_AT=upgrade-after-libx SPM_TEST_CRASH_MODE=pause \
        /usr/bin/spm upgrade /opt/sane-fixture/gen2/*.spm.tar.xz
    echo "GATE: upgrade returned rc=$?"
    ;;
  boot2)
    echo "GATE: mixed generation status start"
    /usr/bin/spm status
    echo "GATE_STATUS_END"
    echo "GATE: smoke mixed: $(/usr/bin/core-a 2>&1) / $(/usr/bin/libx 2>&1) / $(/usr/bin/added 2>&1)"
    echo "GATE: resuming saved target"
    /usr/bin/spm upgrade --resume
    echo "GATE: resume rc=$?"
    echo "GATE: smoke resumed: $(/usr/bin/core-a 2>&1) / $(/usr/bin/added 2>&1)"
    echo "GATE: boot2 done"
    ;;
  boot3)
    echo "GATE: status boot3 start"
    /usr/bin/spm status
    echo "GATE_STATUS_END"
    echo "GATE: smoke boot3: $(/usr/bin/core-a 2>&1) / $(/usr/bin/added 2>&1) / $(/usr/bin/removed-later 2>&1)"
    echo "GATE: boot3 done"
    ;;
  boot4)
    echo "GATE: clean shutdown start"
    echo "GATE: smoke boot4: $(/usr/bin/core-a 2>&1)"
    echo "poweroff" > /run/initctl
    echo "GATE: poweroff sent"
    ;;
esac
echo "GATE_PHASE_DONE phase=$PHASE"
sleep 300
GATE
$SUDO chmod 0755 "$MNT/opt/sane-fixture/gate.sh" || \
    sb_bad "install gate.sh" "failed"
# Drop the prior boot-success helper service so only the gate uses spm at boot
# (two concurrent spm invocations would race on the exclusive lock).
$SUDO sed -i '/^boot-success:/d' "$MNT/etc/init.conf" || true
if ! $SUDO grep -q '^gate:once:' "$MNT/etc/init.conf"; then
    printf 'gate:once:/bin/sh /opt/sane-fixture/gate.sh:requires=firstboot:on_fail=none:timeout=0\n' | \
        $SUDO tee -a "$MNT/etc/init.conf" >/dev/null || sb_bad "add gate service" "failed"
fi
$SUDO chmod 0644 "$MNT/etc/init.conf" || true

set_phase() {
    printf '%s\n' "$1" | $SUDO tee "$MNT/opt/sane-fixture/phase" >/dev/null
}
set_phase boot1
umount_root
if [ -z "$LOOP" ]; then
    sb_ok "image prepared and unmounted cleanly"
else
    sb_bad "image prepared and unmounted cleanly" "loop still attached"
fi

# -----------------------------------------------------------------------------
# 2. QEMU boots
# -----------------------------------------------------------------------------
section "2. QEMU boots (boot1 -> hard poweroff mid-upgrade -> boot2 mixed -> boot3)"
if [ -w /dev/kvm ]; then
    ACCEL_ARGS=(-enable-kvm -cpu host)
    ACCEL_DESC="-enable-kvm -cpu host"
else
    ACCEL_ARGS=(-cpu max)
    ACCEL_DESC="-cpu max (TCG, no /dev/kvm)"
fi
printf 'QEMU accelerator: %s\n' "$ACCEL_DESC"

run_boot() {
    local phase="$1" wait_pattern="$2" timeout_s="$3"
    local logfile="$SB_TMP/gate-$phase.log"
    : > "$logfile"
    qemu-system-x86_64 -name "sane-gate-$phase" -m 512 -smp 2 -no-reboot \
        -display none -drive "file=$IMG,format=raw,if=virtio" \
        -serial "file:$logfile" "${ACCEL_ARGS[@]}" \
        > "$SB_TMP/qemu-$phase.out" 2>&1 &
    QEMU_PID=$!
    local deadline=$((SECONDS + timeout_s))
    local found=0
    while [ "$SECONDS" -lt "$deadline" ]; do
        if [ -f "$logfile" ] && grep -qF -- "$wait_pattern" "$logfile" 2>/dev/null; then
            found=1
            break
        fi
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            break
        fi
        sleep 0.2
    done
    # Hard power off: SIGKILL QEMU, no guest shutdown, no flushes.
    kill -KILL "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    [ "$found" -eq 1 ]
}

# Boot 1: G1 boots, upgrade pauses after libx, then hard poweroff.
if run_boot boot1 'SPM_TEST_CRASH pause at upgrade-after-libx' 300; then
    sb_ok "boot 1 reached the paused mid-upgrade state before hard poweroff"
else
    sb_bad "boot 1 reached the paused mid-upgrade state before hard poweroff" \
        "$(tail -20 "$SB_TMP/gate-boot1.log" 2>/dev/null | tr '\n' ' ')"
fi
if grep -qF 'GATE: smoke G1: core-a 1-1' "$SB_TMP/gate-boot1.log" 2>/dev/null; then
    sb_ok "boot 1 smoke test reports G1 core-a 1-1"
else
    sb_bad "boot 1 smoke test reports G1 core-a 1-1" \
        "$(grep -a 'GATE' "$SB_TMP/gate-boot1.log" 2>/dev/null | tail -5 | tr '\n' ' ')"
fi

# Inspect the image after the hard poweroff: valid mixed-generation plan.
# The mounted image is root-owned, so the oracle (and its `spm status` check)
# runs as root; the host repo-tree helpers are found by root's spm.
gate_oracle_check() {
    local label="$1"
    shift
    local out rc=0
    out="$($SUDO env PATH="$PATH" TMPDIR="$SB_HOST_TMP" \
        python3 "$SANE_BASE_HARNESS" oracle \
        --root "$MNT" --spec "$SB_SPEC" \
        --resolve-helper "$SPM_RESOLVE_HELPER" \
        --fsync-helper "$SPM_FSYNC_HELPER" \
        --spm "$SPM_BIN" --check-status "$@" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        sb_ok "$label"
    else
        sb_bad "$label" "$(printf '%s\n' "$out" | tail -n 20)"
    fi
}
mount_root || sb_bad "mount image after hard poweroff" "failed"
gate_oracle_check "oracle accepts mixed generation after hard poweroff (plan active, sane-base 1-1)" \
    --expect-generation 2 --expect-world sane-base --expect-plan active
if [ "$(sed -n 's/^target_sane_base=//p' "$MNT/var/lib/spm/plan/state" 2>/dev/null)" = "2-1" ] && \
   [ "$(cat "$MNT/var/lib/spm/installed/sane-base/version" 2>/dev/null)" = "1-1" ] && \
   [ "$(cat "$MNT/var/lib/spm/installed/libx/version" 2>/dev/null)" = "2-1" ] && \
   [ "$(cat "$MNT/var/lib/spm/installed/core-a/version" 2>/dev/null)" = "1-1" ]; then
    sb_ok "power loss kept the target plan (2-1), old sane-base record and partial member upgrade"
else
    sb_bad "power loss kept the target plan (2-1), old sane-base record and partial member upgrade" \
        "state=$(cat "$MNT/var/lib/spm/plan/state" 2>/dev/null | tr '\n' ' ')"
fi
set_phase boot2
umount_root

# Boot 2: mixed generation boots, status reports MIXED GENERATION, resume to G2.
if run_boot boot2 'GATE_PHASE_DONE phase=boot2' 300; then
    sb_ok "boot 2 reached the end of the mixed-generation resume phase"
else
    sb_bad "boot 2 reached the end of the mixed-generation resume phase" \
        "$(tail -20 "$SB_TMP/gate-boot2.log" 2>/dev/null | tr '\n' ' ')"
fi
log2="$SB_TMP/gate-boot2.log"
if grep -qF 'Sane-base: 1-1 (generation 1)' "$log2" && \
   grep -qF 'State: MIXED GENERATION' "$log2"; then
    sb_ok "boot 2 in mixed generation reports sane-base 1-1 and State: MIXED GENERATION"
else
    sb_bad "boot 2 in mixed generation reports sane-base 1-1 and State: MIXED GENERATION" \
        "$(grep -a 'GATE\|Sane-base\|Upgrade\|State:\|MIXED' "$log2" | tail -12 | tr '\n' ' ')"
fi
if grep -qF 'Upgrade plan finalized: sane-base 1-1 -> 2-1' "$log2" && \
   grep -qF 'GATE: resume rc=0' "$log2" && \
   grep -qF 'GATE: smoke resumed: core-a 2-1 / added 1-1' "$log2"; then
    sb_ok "boot 2 resumes the saved target to G2 and smoke tests report G2"
else
    sb_bad "boot 2 resumes the saved target to G2 and smoke tests report G2" \
        "$(grep -a 'GATE\|finalized\|rc=' "$log2" | tail -12 | tr '\n' ' ')"
fi

mount_root || sb_bad "mount image after boot 2" "failed"
set_phase boot3
umount_root

# Boot 3: boot again, persistence and smoke tests.
if run_boot boot3 'GATE_PHASE_DONE phase=boot3' 300; then
    sb_ok "boot 3 reached the end of the post-resume boot"
else
    sb_bad "boot 3 reached the end of the post-resume boot" \
        "$(tail -20 "$SB_TMP/gate-boot3.log" 2>/dev/null | tr '\n' ' ')"
fi
log3="$SB_TMP/gate-boot3.log"
if grep -qF 'Sane-base: 2-1 (generation 2)' "$log3" && \
   grep -qF 'Upgrade plan: none' "$log3" && \
   grep -qF 'GATE: smoke boot3: core-a 2-1 / added 1-1 / removed-later 1-1' "$log3"; then
    sb_ok "boot 3 after hard poweroff persists G2, no plan, and smoke tests report G2"
else
    sb_bad "boot 3 after hard poweroff persists G2, no plan, and smoke tests report G2" \
        "$(grep -a 'GATE\|Sane-base\|Upgrade\|State:' "$log3" | tail -12 | tr '\n' ' ')"
fi

# Host-side oracle on the guest root after boot 3.
mount_root || sb_bad "mount image after boot 3" "failed"
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
gate_oracle_check "oracle passes on the guest root after boot 3 (G2, world sane-base, no plan)" \
    --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
if [ "$(cat "$MNT/var/lib/spm/world" 2>/dev/null)" = "sane-base" ] && \
   [ "$(cat "$MNT/var/lib/spm/installed/sane-base/version" 2>/dev/null)" = "2-1" ] && \
   [ ! -e "$MNT/var/lib/spm/plan" ] && \
   [ -z "$(find "$MNT/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    sb_ok "guest root after boot 3: world=sane-base, sane-base=2-1, no plan, empty staging"
else
    sb_bad "guest root after boot 3: world=sane-base, sane-base=2-1, no plan, empty staging" \
        "world=$(cat "$MNT/var/lib/spm/world" 2>/dev/null | tr '\n' ' ') sb=$(cat "$MNT/var/lib/spm/installed/sane-base/version" 2>/dev/null)"
fi
umount_root

# Boot 4: clean shutdown through ninit's /run/initctl poweroff must make QEMU
# exit by itself (no SIGKILL from the host).
mount_root || sb_bad "mount image before boot 4" "failed"
set_phase boot4
umount_root
log4="$SB_TMP/gate-boot4.log"
: > "$log4"
qemu-system-x86_64 -name "sane-gate-boot4" -m 512 -smp 2 -no-reboot \
    -display none -drive "file=$IMG,format=raw,if=virtio" \
    -serial "file:$log4" "${ACCEL_ARGS[@]}" \
    > "$SB_TMP/qemu-boot4.out" 2>&1 &
QEMU_PID=$!
deadline=$((SECONDS + 180))
clean_exited=0
while [ "$SECONDS" -lt "$deadline" ]; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        clean_exited=1
        break
    fi
    sleep 0.2
done
if [ "$clean_exited" -eq 0 ]; then
    kill -KILL "$QEMU_PID" 2>/dev/null || true
fi
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""
if [ "$clean_exited" -eq 1 ] && \
   grep -qF 'GATE: smoke boot4: core-a 2-1' "$log4" 2>/dev/null && \
   grep -qF "initctl cmd: 'poweroff'" "$log4" 2>/dev/null && \
   grep -qF 'ninit: graceful shutdown' "$log4" 2>/dev/null && \
   grep -qF 'shutdown: / remounted read-only' "$log4" 2>/dev/null && \
   grep -qF 'reboot: Power down' "$log4" 2>/dev/null; then
    sb_ok "boot 4 clean poweroff via initctl remounts read-only and makes QEMU exit gracefully"
else
    sb_bad "boot 4 clean poweroff via initctl remounts read-only and makes QEMU exit gracefully" \
        "exited=$clean_exited tail=$(tail -8 "$log4" 2>/dev/null | tr '\n' ' ')"
fi

# Archive the raw console logs as evidence.
archive_dir="$SANE_BASE_REPO_ROOT/doc/archives"
if [ -d "$archive_dir" ]; then
    stamp="${SANE_BASE_ARCHIVE_STAMP:-$(date -u +%Y-%m-%d)}"
    for phase in boot1 boot2 boot3 boot4; do
        cp "$SB_TMP/gate-$phase.log" "$archive_dir/${stamp}-sane-base-qemu-gate-${phase}.log" 2>/dev/null || true
    done
    {
        printf '# Sane-base QEMU generation gate report\n\n'
        printf -- '- Date (UTC): %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf -- '- Host: %s\n' "$(uname -srm)"
        printf -- '- Accelerator: `%s`\n' "$ACCEL_DESC"
        printf -- '- Source image: `%s`\n' "$SRC_IMG"
        printf -- '- QEMU command shape: `qemu-system-x86_64 -m 512 -smp 2 -no-reboot -display none -drive file=<img>,format=raw,if=virtio -serial file:<log> %s`\n' "$ACCEL_DESC"
        printf -- '- Result: %d passed, %d failed\n' "$sb_passed" "$sb_failed"
        printf '\nConsole logs:\n'
        for phase in boot1 boot2 boot3 boot4; do
            printf -- '- [`%s`](./%s-sane-base-qemu-gate-%s.log)\n' "$phase" "$stamp" "$phase"
        done
    } > "$archive_dir/${stamp}-sane-base-qemu-gate-report.md"
fi

sb_summary
