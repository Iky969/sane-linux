#!/usr/bin/env bash
# scripts/test-installer.sh -- Test Harness for S.A.N.E Offline Installer (INST-50/INST-51)
#
# Validates:
#   1. Safety guards (fail-closed rejection on partitions, mounted targets, non-block devices)
#   2. Offline end-to-end installation into raw disk image via sane-install.sh
#   3. Partition layout (GPT ef00 ESP, 8300 rootfs, ef02 bios_boot gap)
#   4. ESP bootloader artifacts (bzImage, initramfs, limine-bios.sys, BOOTX64.EFI, limine.conf)
#   5. Root filesystem integrity (/etc/fstab, /etc/init.conf, SPM database)
#   6. Headless QEMU boot test of installed disk (BIOS + UEFI dual-boot verification)
#
# Usage:
#   sudo bash scripts/test-installer.sh [--quick] [--timeout <sec>]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
DISTRO_DIR="${DISTRO_DIR:-$REPO_ROOT/distro}"
PACKAGES_DIR="${PACKAGES_DIR:-$DISTRO_DIR/packages}"
INSTALLER_BIN="${INSTALLER_BIN_OVERRIDE:-$REPO_ROOT/scripts/sane-install.sh}"

TIMEOUT_SECS=30
QUICK_MODE=0
OVMF_PATH="${OVMF_PATH:-}"

TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

while [ $# -gt 0 ]; do
    case "$1" in
        --quick)
            QUICK_MODE=1
            shift
            ;;
        --timeout)
            TIMEOUT_SECS="$2"
            shift 2
            ;;
        --ovmf)
            OVMF_PATH="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

die()  { TESTS_FAILED=$((TESTS_FAILED + 1)); printf '\033[31m[FAIL]\033[0m %s\n' "$1" >&2; exit 1; }
pass() { TESTS_PASSED=$((TESTS_PASSED + 1)); printf '\033[32m[PASS]\033[0m %s\n' "$1"; }
skip() { TESTS_SKIPPED=$((TESTS_SKIPPED + 1)); printf '\033[33m[SKIP]\033[0m %s\n' "$1"; }
info() { printf '       %s\n' "$1"; }

[ -x "$INSTALLER_BIN" ] || die "Installer script not executable: $INSTALLER_BIN"

# Check root privilege
if [ "$(id -u)" -ne 0 ]; then
    die "test-installer.sh requires root privileges to manage loop devices and partitions"
fi

# Ensure packages exist
if ! ls "$PACKAGES_DIR"/*.spm.tar.xz >/dev/null 2>&1; then
    printf 'Building base packages...\n'
    "$REPO_ROOT/packages/build-all.sh" "$PACKAGES_DIR"
fi

# Per-run scratch directory: a fixed /tmp path would let two concurrent runs
# (or a crashed earlier run and its stale image) corrupt each other.
TEST_DIR="$(mktemp -d /tmp/sane-test-installer.XXXXXX)"
TEST_IMG="$TEST_DIR/disk.img"
# QEMU console logs live outside TEST_DIR so cleanup cannot delete them:
# the CI job uploads /tmp/sane-installer-*.log as the qemu-installer-logs
# artifact. The run id keeps concurrent runs apart.
INSTALLER_LOG_ID="${TEST_DIR##*.}"
CONSOLE_LOG="/tmp/sane-installer-$INSTALLER_LOG_ID-bios.log"
CONSOLE_LOG_UEFI="/tmp/sane-installer-$INSTALLER_LOG_ID-uefi.log"
LOOP_DEV=""
LOOP_GUARD=""
MNT_GUARD=""
MNT_TMP=""
SYMLINK_GUARD=""

cleanup() {
    set +e
    if [ -n "$SYMLINK_GUARD" ] && [ -L "$SYMLINK_GUARD" ]; then
        rm -f "$SYMLINK_GUARD" 2>/dev/null || true
    fi
    if [ -n "$MNT_TMP" ] && [ -d "$MNT_TMP" ]; then
        if mountpoint -q "$MNT_TMP/boot" 2>/dev/null; then umount "$MNT_TMP/boot" 2>/dev/null || true; fi
        if mountpoint -q "$MNT_TMP/root" 2>/dev/null; then umount "$MNT_TMP/root" 2>/dev/null || true; fi
        rm -rf "$MNT_TMP" 2>/dev/null || true
    fi
    if [ -n "$MNT_GUARD" ] && [ -d "$MNT_GUARD" ]; then
        if mountpoint -q "$MNT_GUARD" 2>/dev/null; then umount "$MNT_GUARD" 2>/dev/null || true; fi
        rm -rf "$MNT_GUARD" 2>/dev/null || true
    fi
    if [ -n "$LOOP_GUARD" ] && [ -b "$LOOP_GUARD" ]; then
        losetup -d "$LOOP_GUARD" 2>/dev/null || true
    fi
    if [ -n "$LOOP_DEV" ] && [ -b "$LOOP_DEV" ]; then
        losetup -d "$LOOP_DEV" 2>/dev/null || true
    fi
    rm -rf "$TEST_DIR" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

printf '=== Phase 5: S.A.N.E Offline Live Installer Test Suite ===\n\n'

# -------------------------------------------------------------
# Test Group 1: Safety Guards & Defensive Validation (Fail-Closed)
# -------------------------------------------------------------
printf '%s\n' "--- Group 1: Safety Guards & Validation ---"

# Test 1.1: Missing target argument
rc=0
"$INSTALLER_BIN" --unattended >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    pass "Guard 1: Missing target argument rejected with non-zero exit code"
else
    die "Guard 1: Installer proceeded without target argument"
fi

# Test 1.2: Non-block device target
rc=0
"$INSTALLER_BIN" --target "/tmp/nonexistent-block-device" --unattended >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    pass "Guard 2: Non-existent or non-block device rejected with non-zero exit code"
else
    die "Guard 2: Installer accepted non-block device"
fi

# Test 1.3: Target is a partition (not a whole disk)
rm -f "$TEST_IMG"
truncate -s 64M "$TEST_IMG"
LOOP_GUARD="$(losetup -Pf --show "$TEST_IMG")"
[ -n "$LOOP_GUARD" ] && [ -b "$LOOP_GUARD" ] || die "Guard 3: Failed to attach loop device"
sgdisk -n 1:2048:0 "$LOOP_GUARD" >/dev/null 2>&1 || die "Guard 3: Failed to partition loop device via sgdisk"
partprobe "$LOOP_GUARD" 2>/dev/null || true
command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=3 2>/dev/null || true

PART_GUARD="${LOOP_GUARD}p1"
for _ in $(seq 1 15); do
    [ -b "$PART_GUARD" ] && break
    sleep 0.2
done
[ -b "$PART_GUARD" ] || die "Guard 3: Partition device $PART_GUARD failed to appear (partition safety guard prerequisite failed)"

rc=0
"$INSTALLER_BIN" --target "$PART_GUARD" --unattended >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    pass "Guard 3: Partition target rejected (must be whole disk)"
else
    die "Guard 3: Installer accepted a partition target ($PART_GUARD)"
fi
SYMLINK_GUARD="/tmp/sane-symlink-part-guard-$$"
ln -sf "$PART_GUARD" "$SYMLINK_GUARD"
rc=0
"$INSTALLER_BIN" --target "$SYMLINK_GUARD" --unattended >/dev/null 2>&1 || rc=$?
rm -f "$SYMLINK_GUARD"
SYMLINK_GUARD=""
if [ "$rc" -ne 0 ]; then
    pass "Guard 3b: Symlink to partition target rejected via canonicalization"
else
    die "Guard 3b: Installer accepted a symlink to partition target ($PART_GUARD)"
fi
losetup -d "$LOOP_GUARD" || die "Guard 3: Failed to detach loop device"
LOOP_GUARD=""
rm -f "$TEST_IMG"

# Test 1.4: Mounted target disk rejection
truncate -s 64M "$TEST_IMG"
LOOP_GUARD="$(losetup -Pf --show "$TEST_IMG")"
[ -n "$LOOP_GUARD" ] && [ -b "$LOOP_GUARD" ] || die "Guard 4: Failed to attach loop device"
sgdisk -n 1:2048:0 "$LOOP_GUARD" >/dev/null 2>&1 || die "Guard 4: Failed to partition loop device via sgdisk"
partprobe "$LOOP_GUARD" 2>/dev/null || true
command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=3 2>/dev/null || true

PART_GUARD="${LOOP_GUARD}p1"
for _ in $(seq 1 15); do
    [ -b "$PART_GUARD" ] && break
    sleep 0.2
done
[ -b "$PART_GUARD" ] || die "Guard 4: Partition device $PART_GUARD failed to appear (partition safety guard prerequisite failed)"

mkfs.ext2 -F "$PART_GUARD" >/dev/null 2>&1 || die "Guard 4: Failed to format test partition $PART_GUARD"
MNT_GUARD="$(mktemp -d /tmp/sane-guard-mnt.XXXXXX)"
mount "$PART_GUARD" "$MNT_GUARD" || die "Guard 4: Failed to mount test partition $PART_GUARD"

rc=0
"$INSTALLER_BIN" --target "$LOOP_GUARD" --unattended >/dev/null 2>&1 || rc=$?
SYMLINK_GUARD="/tmp/sane-symlink-mnt-guard-$$"
ln -sf "$LOOP_GUARD" "$SYMLINK_GUARD"
rc_sym=0
"$INSTALLER_BIN" --target "$SYMLINK_GUARD" --unattended >/dev/null 2>&1 || rc_sym=$?
rm -f "$SYMLINK_GUARD"
SYMLINK_GUARD=""
umount "$MNT_GUARD" || die "Guard 4: Failed to unmount $MNT_GUARD"
rmdir "$MNT_GUARD"
MNT_GUARD=""
if [ "$rc" -ne 0 ] && [ "$rc_sym" -ne 0 ]; then
    pass "Guard 4: Mounted disk/partition target and symlink rejected (fail-closed)"
else
    die "Guard 4: Installer allowed operating on a mounted disk (rc=$rc rc_sym=$rc_sym)"
fi
losetup -d "$LOOP_GUARD" || die "Guard 4: Failed to detach loop device"
LOOP_GUARD=""
rm -f "$TEST_IMG"

# Test 1.5: Undersized target disk (<256MB) rejection in preflight
truncate -s 64M "$TEST_IMG"
LOOP_GUARD="$(losetup -f --show "$TEST_IMG")"
[ -n "$LOOP_GUARD" ] && [ -b "$LOOP_GUARD" ] || die "Guard 5: Failed to attach loop device"
rc=0
"$INSTALLER_BIN" --target "$LOOP_GUARD" --unattended >/dev/null 2>&1 || rc=$?
losetup -d "$LOOP_GUARD" || die "Guard 5: Failed to detach loop device"
LOOP_GUARD=""
rm -f "$TEST_IMG"
if [ "$rc" -ne 0 ]; then
    pass "Guard 5: Undersized target disk (<256MB) rejected during preflight"
else
    die "Guard 5: Installer accepted an undersized target disk (<256MB)"
fi

# Test 1.6: TERM after the installer starts must cancel, not continue formatting
truncate -s 300M "$TEST_IMG"
LOOP_GUARD="$(losetup -Pf --show "$TEST_IMG")"
[ -n "$LOOP_GUARD" ] && [ -b "$LOOP_GUARD" ] || die "Signal guard: Failed to attach loop device"
SIG_BASE="$(basename "$LOOP_GUARD")"
SIG_LOG="$TEST_IMG.installer-signal.log"
: > "$SIG_LOG"
"$INSTALLER_BIN" \
    --target "$LOOP_GUARD" \
    --packages-dir "$PACKAGES_DIR" \
    --unattended \
    --no-reboot > "$SIG_LOG" 2>&1 &
SIG_PID=$!

banner_seen=0
for _ in $(seq 1 200); do
    if grep -q 'S.A.N.E Linux Offline Installer' "$SIG_LOG" 2>/dev/null; then
        banner_seen=1
        break
    fi
    kill -0 "$SIG_PID" 2>/dev/null || break
    sleep 0.05
done
if [ "$banner_seen" -ne 1 ]; then
    kill -KILL "$SIG_PID" 2>/dev/null || true
    wait "$SIG_PID" 2>/dev/null || true
    die "Signal guard: installer did not reach its cancellation trap"
fi

term_sent=0
if kill -TERM "$SIG_PID" 2>/dev/null; then
    term_sent=1
fi
exited=0
for _ in $(seq 1 100); do
    if ! kill -0 "$SIG_PID" 2>/dev/null; then
        exited=1
        break
    fi
    sleep 0.1
done
if [ "$term_sent" -ne 1 ] || [ "$exited" -ne 1 ]; then
    kill -KILL "$SIG_PID" 2>/dev/null || true
    wait "$SIG_PID" 2>/dev/null || true
    die "Signal guard: TERM was not delivered or installer did not exit promptly"
fi
set +e
wait "$SIG_PID"
sig_rc=$?
set -e
if [ "$sig_rc" -ne 130 ]; then
    die "Signal guard: installer exited $sig_rc after TERM (expected 130)"
fi

partition_created=0
for _ in $(seq 1 20); do
    if [ -e "/sys/block/$SIG_BASE/${SIG_BASE}p1" ]; then
        partition_created=1
        break
    fi
    sleep 0.1
done
rm -f "$SIG_LOG"
losetup -d "$LOOP_GUARD" || true
LOOP_GUARD=""
rm -f "$TEST_IMG"
if [ "$partition_created" -ne 0 ]; then
    die "Signal guard: installer continued partitioning after TERM"
fi
pass "Signal guard: TERM after trap cleanup exits without partitioning"

# -------------------------------------------------------------
# Test Group 2: End-to-End Installation on Raw Disk
# -------------------------------------------------------------
printf '\n%s\n' "--- Group 2: End-to-End Installation Execution ---"

truncate -s 512M "$TEST_IMG"
LOOP_DEV="$(losetup -Pf --show "$TEST_IMG")"
[ -b "$LOOP_DEV" ] || die "Failed to attach loop device"

info "Attached test disk: $LOOP_DEV ($TEST_IMG)"

TEST_PARTUUID="12345678-1234-4321-8765-123456789abc"
rc=0
"$INSTALLER_BIN" \
    --target "$LOOP_DEV" \
    --packages-dir "$PACKAGES_DIR" \
    --partuuid "$TEST_PARTUUID" \
    --unattended \
    --no-reboot || rc=$?

if [ "$rc" -ne 0 ]; then
    die "sane-install.sh returned non-zero exit code: $rc"
fi
pass "sane-install.sh executed successfully to completion (exit 0)"

# -------------------------------------------------------------
# Test Group 3: Post-Install Layout & Filesystem Assertions
# -------------------------------------------------------------
printf '\n%s\n' "--- Group 3: Partition Layout & Filesystem Verification ---"

# 3.1 Partition table check
part_output="$(sgdisk -p "$LOOP_DEV")"
if echo "$part_output" | grep -q "EF00" && \
   echo "$part_output" | grep -q "8300" && \
   echo "$part_output" | grep -q "EF02"; then
    pass "Partition layout verified: Partition 1 (ef00 ESP), Partition 2 (8300 rootfs), Partition 3 (ef02 bios_boot)"
else
    die "Partition layout mismatch:\n$part_output"
fi

PART1="${LOOP_DEV}p1"
PART2="${LOOP_DEV}p2"

MNT_TMP="$(mktemp -d /tmp/sane-assert-mnt.XXXXXX)"
mkdir -p "$MNT_TMP/boot" "$MNT_TMP/root"

mount "$PART1" "$MNT_TMP/boot"
mount "$PART2" "$MNT_TMP/root"

# 3.2 ESP partition checks
[ -f "$MNT_TMP/boot/bzImage" ] || die "ESP missing bzImage"
[ -f "$MNT_TMP/boot/initramfs.cpio.gz" ] || die "ESP missing initramfs.cpio.gz"
[ -f "$MNT_TMP/boot/limine-bios.sys" ] || die "ESP missing limine-bios.sys"
[ -f "$MNT_TMP/boot/EFI/BOOT/BOOTX64.EFI" ] || die "ESP missing EFI/BOOT/BOOTX64.EFI"
[ -f "$MNT_TMP/boot/limine.conf" ] || die "ESP missing limine.conf"
pass "ESP bootloader files verified (bzImage, initramfs.cpio.gz, limine-bios.sys, BOOTX64.EFI, limine.conf)"

# 3.3 Root filesystem checks
[ -x "$MNT_TMP/root/bin/busybox" ] || die "Rootfs missing /bin/busybox"
[ -x "$MNT_TMP/root/sbin/init" ] || die "Rootfs missing /sbin/init (ninit)"
[ -f "$MNT_TMP/root/etc/fstab" ] || die "Rootfs missing /etc/fstab"
[ -f "$MNT_TMP/root/etc/init.conf" ] || die "Rootfs missing /etc/init.conf"
[ -d "$MNT_TMP/root/var/lib/spm" ] || die "Rootfs missing /var/lib/spm database"

# Check fstab contents (must not contain hardcoded /dev/vda, /dev/loop, or active '/')
if grep -q "PARTUUID=$TEST_PARTUUID" "$MNT_TMP/root/etc/fstab" && \
   ! grep -qE '/dev/(vda|loop)' "$MNT_TMP/root/etc/fstab" && \
   ! grep -Eq '^[^#[:space:]]+[[:space:]]+/[[:space:]]' "$MNT_TMP/root/etc/fstab"; then
    pass "Rootfs /etc/fstab references custom PARTUUID without hardcoded devices or active '/' mount"
else
    die "Rootfs /etc/fstab invalid: $(cat "$MNT_TMP/root/etc/fstab")"
fi

# Check limine.conf contents
if grep -q "root=PARTUUID=$TEST_PARTUUID" "$MNT_TMP/boot/limine.conf"; then
    pass "Limine bootloader config uses custom root=PARTUUID=$TEST_PARTUUID parameter"
else
    die "Limine bootloader config missing custom root=PARTUUID=$TEST_PARTUUID parameter"
fi

# Check init.conf contents
if grep -E -q "console:respawn:cttyhack (/bin/sh -i|/sbin/getty)" "$MNT_TMP/root/etc/init.conf" && \
   ! grep -q "^firstboot:.*exec /bin/sh -i" "$MNT_TMP/root/etc/init.conf" && \
   grep -qF "spm-recover:once:/usr/bin/spm recover:requires=reliability:on_fail=rescue:timeout=0" "$MNT_TMP/root/etc/init.conf" && \
   grep -qF "recovery:once:/bin/sh -c 'exec </dev/console >/dev/console 2>&1; /usr/bin/sane-account-recovery':requires=spm-recover:on_fail=rescue:timeout=0" "$MNT_TMP/root/etc/init.conf" && \
   grep -qF "boot-success:once:/bin/sh -c 'mkdir -p /run; printf boot-success > /run/sane-boot-success; /usr/bin/spm status >/dev/null 2>&1 || true':requires=firstboot:on_fail=none:timeout=10" "$MNT_TMP/root/etc/init.conf" && \
   grep -Eq "^network:respawn:.*sane-net dhcp -f eth0.*:requires=firstboot$" "$MNT_TMP/root/etc/init.conf"; then
    pass "Rootfs /etc/init.conf configured cleanly (spm-recover gate, firstboot on_fail=rescue, supervised network)"
else
    die "Rootfs /etc/init.conf failed wiring check"
fi

# Check SPM database records: sane-base generation closure, world root-only,
# and the installed package manager executing inside the target rootfs.
spm_installed="$(ls "$MNT_TMP/root/var/lib/spm/installed/" 2>/dev/null || true)"
if echo "$spm_installed" | grep -q "^sane-base$" && \
   echo "$spm_installed" | grep -q "^ninit$" && \
   echo "$spm_installed" | grep -q "^busybox$" && \
   grep -qx 'type=meta' "$MNT_TMP/root/var/lib/spm/installed/sane-base/package"; then
    pass "SPM database verified (sane-base type=meta and generation closure registered)"
else
    die "SPM database missing sane-base generation packages: $spm_installed"
fi
if [ "$(cat "$MNT_TMP/root/var/lib/spm/world" 2>/dev/null)" = "sane-base" ]; then
    pass "Installed world contains only sane-base"
else
    die "Installed world is not root-only: $(cat "$MNT_TMP/root/var/lib/spm/world" 2>/dev/null)"
fi
[ -x "$MNT_TMP/root/usr/bin/spm" ] || die "Rootfs missing /usr/bin/spm"
spm_out="$(chroot "$MNT_TMP/root" /usr/bin/spm --version 2>&1 || true)"
if echo "$spm_out" | grep -q "^spm 1\."; then
    pass "Installed spm executes cleanly inside target rootfs"
else
    die "Installed spm failed inside target rootfs: $spm_out"
fi

umount "$MNT_TMP/boot"
umount "$MNT_TMP/root"
rm -rf "$MNT_TMP"
MNT_TMP=""

losetup -d "$LOOP_DEV"
LOOP_DEV=""

# -------------------------------------------------------------
# Test Group 4: QEMU Boot Verification of Installed Disk Image
# -------------------------------------------------------------
printf '\n%s\n' "--- Group 4: Headless QEMU Boot Verification (INST-51) ---"

if [ "$QUICK_MODE" -eq 1 ]; then
    skip "QEMU BIOS boot test skipped (--quick mode requested)"
    skip "QEMU UEFI boot test skipped (--quick mode requested)"
else
    command -v qemu-system-x86_64 >/dev/null 2>&1 || die "qemu-system-x86_64 required for INST-51 boot test"

    # The host toolchain emits x86-64-v3/AVX instructions in the static busybox
    # used by the initramfs. QEMU's default qemu64 CPU lacks AVX, so PID 1 dies
    # with SIGILL and the boot test reports a misleading "switch_root missing".
    # Match run-qemu.sh and test-image-boot.sh: use the host CPU with KVM, or
    # -cpu max under TCG.
    ACCEL_ARGS=()
    if [ -w /dev/kvm ] 2>/dev/null; then
        ACCEL_ARGS+=(-enable-kvm -cpu host)
    else
        ACCEL_ARGS+=(-cpu max)
    fi

    verify_qemu_boot() {
        local mode="$1"
        local log_file="$2"
        shift 2

        : > "$log_file"
        info "Booting installed disk image in QEMU via Limine $mode..."
        timeout -k 2 "${TIMEOUT_SECS}s" \
            qemu-system-x86_64 \
            "$@" \
            -drive "file=$TEST_IMG,format=raw,if=virtio" \
            -m 256M \
            -serial "file:$log_file" \
            -display none \
            -no-reboot \
            "${ACCEL_ARGS[@]}" >/dev/null 2>&1 &
        local qpid=$!

        local deadline=$(( $(date +%s) + TIMEOUT_SECS ))
        local switch_root_ok=0
        local ninit_ok=0
        local service_ok=0

        while [ "$(date +%s)" -lt "$deadline" ]; do
            if [ -s "$log_file" ]; then
                if grep -qi "switch_root" "$log_file"; then
                    switch_root_ok=1
                fi
                if grep -qiE "main loop ready|ninit.*ready" "$log_file"; then
                    ninit_ok=1
                fi
                if grep -qiE "started firstboot|started boot-success|=== S\.A\.N\.E Linux first boot ===|started console|started sane-hello|Hello from S.A.N.E Linux" "$log_file"; then
                    service_ok=1
                fi
                if [ "$switch_root_ok" -eq 1 ] && [ "$ninit_ok" -eq 1 ] && [ "$service_ok" -eq 1 ]; then
                    break
                fi
            fi
            if ! kill -0 "$qpid" 2>/dev/null; then
                break
            fi
            sleep 0.2
        done

        kill -TERM "$qpid" 2>/dev/null || true
        wait "$qpid" 2>/dev/null || true

        if [ "$switch_root_ok" -eq 1 ]; then
            pass "QEMU $mode boot: switch_root pivoted cleanly from initramfs to ext4 rootfs"
        else
            die "QEMU $mode boot failed: switch_root marker missing in console log"
        fi

        if [ "$ninit_ok" -eq 1 ]; then
            pass "QEMU $mode boot: ninit PID 1 started and reached 'main loop ready'"
        else
            die "QEMU $mode boot failed: ninit PID 1 ready marker missing in console log"
        fi

        if [ "$service_ok" -eq 1 ]; then
            pass "QEMU $mode boot: early userspace services / firstboot started cleanly"
        else
            die "QEMU $mode boot failed: no firstboot/console service marker in console log"
        fi

        if grep -qiE "on_fail=rescue|crash-loop.*console" "$log_file"; then
            die "QEMU $mode boot entered rescue or console crash-loop unexpectedly"
        fi

        if grep -qiE "kernel panic|attempted to kill init" "$log_file"; then
            die "QEMU $mode boot detected kernel panic in console log"
        fi
        pass "QEMU $mode boot: Zero kernel panics ($mode test PASS)"
    }

    verify_qemu_boot "BIOS" "$CONSOLE_LOG"

    # 4.2 UEFI Boot Verification if OVMF firmware available
    OVMF_BIN=""
    if [ -n "$OVMF_PATH" ] && [ -f "$OVMF_PATH" ]; then
        OVMF_BIN="$OVMF_PATH"
    else
        for cand in \
            /usr/share/ovmf/OVMF.fd \
            /usr/share/OVMF/OVMF.fd \
            /usr/share/qemu/OVMF.fd \
            /usr/share/edk2-ovmf/x64/OVMF.fd \
            /usr/share/edk2/ovmf/OVMF.fd; do
            if [ -f "$cand" ]; then
                OVMF_BIN="$cand"
                break
            fi
        done
    fi

    if [ -n "$OVMF_BIN" ]; then
        info "Using OVMF UEFI firmware: $OVMF_BIN"
        verify_qemu_boot "UEFI" "$CONSOLE_LOG_UEFI" -bios "$OVMF_BIN"
    else
        skip "QEMU UEFI boot: OVMF firmware not detected on host (UEFI test SKIP)"
    fi
fi

printf '\n=======================================================\n'
printf 'Installer Test Summary: %d passed, %d failed, %d skipped\n' "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
printf '=======================================================\n'
if [ "$TESTS_FAILED" -gt 0 ]; then
    exit 1
fi
exit 0
