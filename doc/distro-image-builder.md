# S.A.N.E Distro Image Builder & Limine Boot Architecture

*[English](distro-image-builder.md)*

> **Scope:** this document covers the persistent raw GPT image, Limine
> BIOS/UEFI boot and offline installer. For the earlier rootfs assembly and
> direct `-kernel`/`-initrd` QEMU stage, see [distro-builder.md](distro-builder.md).

This document specifies the technical architecture, storage layout, bootloader configuration, and automated headless verification for the S.A.N.E Linux raw GPT disk image (`sane.img`), constructed via `scripts/make-image.sh` and verified via `scripts/test-image-boot.sh`.

---

## 1. Architectural Overview

S.A.N.E Linux disk images deliver a production-ready, bootable operating system appliance contained in a single 512 MB raw image. Unlike ephemeral direct-kernel boots (`-kernel` and `-initrd`), the disk image represents a true bare-metal or hypervisor boot pipeline utilizing the Limine bootloader (BIOS + UEFI), a 3-partition GUID Partition Table (GPT), an early initramfs with `switch_root` root pivoting, and the `ninit` userspace init daemon running as PID 1 on persistent storage.

```mermaid
flowchart TD
    subgraph Storage ["Raw Disk Image (sane.img - 512 MB GPT)"]
        MBR["Protective MBR + GPT Header"]
        P3["Partition 3: BIOS Boot (1007 KiB raw, ef02)\n- Embedded Limine BIOS stage 2 payload"]
        P1["Partition 1: ESP / Boot (64 MB FAT32, ef00)\n- limine-bios.sys, limine.conf\n- /EFI/BOOT/BOOTX64.EFI, BOOTIA32.EFI\n- bzImage, initramfs.cpio.gz"]
        P2["Partition 2: Root Filesystem (447 MB ext4, 8300)\n- Packages installed via SPM\n- /bin/busybox, /sbin/ninit\n- /etc/init.conf, /etc/fstab"]
    end

    subgraph BootStage ["Boot Pipeline Flow"]
        BIOS["Host BIOS / QEMU Firmware"] --> MBR
        MBR --> LIMINE["Limine Bootloader v7+"]
        LIMINE -->|Reads limine.cfg| KERNEL["Linux Kernel (bzImage) + initramfs loaded into RAM"]
        KERNEL --> INITRAMFS["Initramfs /init (PID 1) executes"]
        INITRAMFS -->|Mounts proc, sysfs, devtmpfs| SCAN["Discover rootfs partition (/dev/vda2)"]
        SCAN -->|Mount /dev/vda2 to /newroot| MOVE["mount --move /run, /dev, /sys, /proc to /newroot"]
        MOVE --> SWITCH["exec switch_root /newroot /sbin/init"]
        SWITCH --> NINIT["ninit (PID 1) on ext4 rootfs"]
        NINIT --> READY["Parse /etc/init.conf -> Spawn Services -> Event Loop Ready"]
    end

    MBR -.-> BIOS
    P1 -.-> LIMINE
    P2 -.-> SCAN
```

---

## 2. Storage & Partition Layout (3-Partition GPT Layout)

The disk image is formatted with a standard GUID Partition Table (GPT) to support modern UEFI and legacy BIOS compatibility.

### 2.1 Partition Table Scheme

| Partition | Start Sector | End Sector | Size | Partition Type | Type GUID | Label | Filesystem | Mountpoint | Role / Description |
|---|---|---|---|---|---|---|---|---|---|
| **1 (ESP / Boot)** | `2048` | `133119` | 64 MB | EFI System (`ef00`) | `C12A7328-F81F-11D2-BA4B-00A0C93EC93B` | `SANE_BOOT` | FAT32 (`vfat`) | `/boot` | Standard UEFI boot partition containing `BOOTX64.EFI`, `BOOTIA32.EFI`, Limine configuration (`limine.conf`, `limine.cfg`), kernel `bzImage`, and `initramfs.cpio.gz`. |
| **2 (Rootfs)** | `133120` | `1048542` | 447 MiB | Linux Filesystem (`8300`) | `0FC63DAF-8483-4772-8E79-3D69D8477DE4` | `sane_root` | ext4 | `/` | Persistent root filesystem hosting all installed base packages, configuration files (`/etc/fstab`, `/etc/init.conf`), and `/sbin/init` (`ninit`). |
| **3 (BIOS Boot)** | `34` | `2047` | 1007 KiB | BIOS Boot (`ef02`) | `21686148-6449-6E6F-744E-656564454649` | `bios_boot` | None (Raw) | None | Dedicated unformatted raw partition located in the GPT gap (sectors 34–2047) used by Limine (`limine bios-install`) to embed its stage 2 bootloader payload for legacy BIOS booting. |

### 2.2 Partition 1: ESP / Boot Partition
- **Filesystem**: FAT32 (`mkfs.vfat -F 32 -n SANE_BOOT`).
- **Contents**:
  - `limine-bios.sys`: Limine BIOS stage 2 payload.
  - `limine.conf` / `limine.cfg`: Bootloader menu and kernel launch configuration.
  - `EFI/BOOT/BOOTX64.EFI`: 64-bit standard UEFI bootloader binary.
  - `EFI/BOOT/BOOTIA32.EFI`: 32-bit standard UEFI bootloader binary.
  - `EFI/BOOT/limine.conf`: UEFI bootloader configuration mirror.
  - `bzImage`: Linux kernel binary (Alpine virt kernel or host kernel).
  - `initramfs.cpio.gz`: Early userspace archive containing BusyBox applets and `/init`.

### 2.3 Partition 2: Persistent Root Filesystem
- **Filesystem**: ext4 (`mkfs.ext4 -F -L sane_root`).
- **Contents**:
  - Installed packages come from the exact sane-base generation closure resolved from the local snapshot by `spm snapshot-archives <packages-dir>` and applied through the persisted planner (`spm --root <target> upgrade <closure archives>`). The closure currently includes `sane-base` (true `type=meta` commit marker), `kernel`, `ninit`, `limine-static`, `disk-tools`, `musl`, `busybox`, `spm`, `doas`, `curl`, `ca-certificates`, `wpa-supplicant`, and the transitive `libressl`; the manifest is the source of truth (`packages/sane-base/sane-base.manifest`). `/var/lib/spm/world` contains only `sane-base`.
  - Configuration files:
    - `/etc/fstab`: Documentation-only table. The root filesystem is mounted by the initramfs through `root=PARTUUID=...`, so there is deliberately no active `/` entry (ninit mounts pseudo-filesystems itself and detaches recorded entries on shutdown).
    - `/etc/hostname`: Host identity (`S.A.N.E`).
    - `/etc/init.conf`: Service definitions for `reliability`, `spm-recover`, `recovery`, `firstboot`, `boot-success`, `network`, `tty1` and `console` (the same definitions are written by `scripts/make-image.sh` and `scripts/sane-install.sh`; `boot-success` writes `/run/sane-boot-success`, which together with a changed boot ID clears `var/lib/spm/reboot-required`; both builders verify `spm check-helper` — including host `flock(1)` usability, the durability helper (`spm-fsync`) and the dependency resolver helper (`spm-resolve`) — before their destructive disk/image steps).

### 2.4 Partition 3: BIOS Boot Partition (`bios_boot`)
- **Partition Type**: BIOS Boot Partition (`ef02`, GUID `21686148-6449-6E6F-744E-656564454649`).
- **Location**: Sectors 34 to 2047 (1007 KiB).
- **Filesystem**: None (Raw disk sectors).
- **Role for Limine Stage 2**:
  On BIOS systems booting from GPT disks, the MBR only provides 446 bytes of executable code in the master boot record (stage 1). Because the GPT specification reserves sector 1 for the primary GPT header and sectors 2 through 33 for the partition entries, bootloader code cannot be blindly written immediately after sector 0 without destroying partition table data. The BIOS Boot Partition provides a safe, standardized unformatted disk area specifically designated for bootloader stage 2 code.
  During image assembly, `scripts/make-image.sh` allocates Partition 3 across sectors 34–2047 with type `ef02`. When `limine bios-install distro/sane.img` runs, Limine automatically detects this partition and embeds its stage 2 payload into it. On legacy BIOS boots, stage 1 in the protective MBR loads stage 2 from Partition 3, which then initializes disk access to read the FAT32 ESP partition (`boot():/`).

---

## 3. Limine BIOS Bootloader Configuration

S.A.N.E adopts Limine as its standard bootloader due to its minimalist design, zero external runtime dependencies, native Linux boot protocol compliance, and dual BIOS/UEFI support.

### 3.1 Limine Configuration (`/boot/limine.conf`)

```ini
timeout: 0
serial: yes

/S.A.N.E Linux
    protocol: linux
    kernel_path: boot():/bzImage
    module_path: boot():/initramfs.cpio.gz
    cmdline: console=tty0 console=ttyS0 root=PARTUUID=<partition-uuid> rootfstype=ext4 rw quiet panic=-1
```

- **`protocol: linux`**: Launches the kernel using the standard 64-bit Linux boot protocol.
- **`kernel_path: boot():/bzImage`**: References the kernel binary on the boot partition (`boot():`).
- **`module_path: boot():/initramfs.cpio.gz`**: Loads the initramfs into RAM alongside the kernel.
- **`cmdline` parameters**:
  - `console=tty0 console=ttyS0`: Multiplexes kernel and init output to the virtual VGA console and the first serial port (ttyS0) for headless logging.
  - `root=PARTUUID=<partition-uuid>`: Selects the root filesystem by GPT partition UUID instead of a kernel-assigned device name. `scripts/make-image.sh` uses a fixed default (`44444444-4444-4444-8888-888888888888`), while `scripts/sane-install.sh` generates a random UUID unless `--partuuid` is given.
  - `rootfstype=ext4`: Explicit filesystem type to avoid heuristic autodetection latency.
  - `rw`: Mounts root read-write upon switch.
  - `panic=-1`: Instructs the kernel to halt/power down immediately on panic without reboot delay.

### 3.2 BIOS MBR/GPT Stage 1 Installation

Limine is embedded into the disk image's protective MBR and GPT partition boundary sectors:

```bash
limine bios-install distro/sane.img
```

This ensures that legacy BIOS systems and virtual machine hypervisors (such as QEMU SeaBIOS) can read the partition table and transfer control to `limine-bios.sys`.

---

## 4. Initramfs Architecture & `switch_root` Handoff

The transition from RAM-based initramfs to persistent storage is performed atomically using `switch_root`.

### 4.1 Initramfs Sequence (`/init`)

The minimal initramfs `/init` executes as PID 1 immediately after kernel decompression:

```sh
#!/bin/sh
# /init -- S.A.N.E minimal initramfs entrypoint
set -eu

# 1. Mount essential early pseudo-filesystems (fail closed to a shell)
mkdir -p /proc /sys /dev /run /newroot
mount -t proc proc /proc || { echo "ERROR: failed to mount /proc"; exec /bin/sh; }
mount -t sysfs sysfs /sys || { echo "ERROR: failed to mount /sys"; exec /bin/sh; }
mount -t devtmpfs devtmpfs /dev || { echo "ERROR: failed to mount /dev"; exec /bin/sh; }
mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /run || { echo "ERROR: failed to mount /run"; exec /bin/sh; }

# 2. Load the storage/filesystem modules shipped in /lib/modules
for mod in crc32c_generic crc32c-intel libcrc32c crc16 mbcache jbd2 ext4 virtio_blk nls_cp437 nls_iso8859-1 nls_utf8 fat vfat; do
    if [ -f "/lib/modules/${mod}.ko" ]; then
        insmod "/lib/modules/${mod}.ko" 2>/dev/null || true
    fi
done

# 3. Parse the kernel command line for root=
ROOT_DEV="/dev/vda2"
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        root=*) ROOT_DEV="${arg#root=}" ;;
    esac
done

# 4. Resolve PARTUUID=/UUID=/LABEL= or a plain device path while waiting for
#    the device (up to ~5s). The full resolver reads /sys/class/block/*/uevent,
#    falls back to inspecting the GPT entries on each disk with dd+hexdump,
#    and finally uses findfs; it is shared with scripts/sane-install.sh.
RESOLVED_DEV=""
# ... (resolution loop; see scripts/make-image.sh) ...
[ -n "$RESOLVED_DEV" ] && [ -b "$RESOLVED_DEV" ] || {
    echo "ERROR: Root device $ROOT_DEV not found after timeout!"
    exec /bin/sh
}
ROOT_DEV="$RESOLVED_DEV"

# 5. Mount target root filesystem
mount -t ext4 -o rw "$ROOT_DEV" /newroot || { echo "ERROR: failed to mount root device $ROOT_DEV"; exec /bin/sh; }

# 6. Move pseudo-filesystems into newroot so ninit keeps /run, /dev, /sys, /proc
mount --move /run /newroot/run || { echo "ERROR: failed to move /run"; exec /bin/sh; }
mount --move /dev /newroot/dev || { echo "ERROR: failed to move /dev"; exec /bin/sh; }
mount --move /sys /newroot/sys || { echo "ERROR: failed to move /sys"; exec /bin/sh; }
mount --move /proc /newroot/proc || { echo "ERROR: failed to move /proc"; exec /bin/sh; }

# 7. Execute switch_root handoff to ninit
echo "switch_root: pivoting to $ROOT_DEV"
exec switch_root /newroot /sbin/init || { echo "ERROR: switch_root failed"; exec /bin/sh; }
```

### 4.2 State Preservation & `try_mount()` Idempotency

When `/init` moves `/run`, `/dev`, `/sys`, and `/proc` into `/newroot`, these filesystems remain mounted when `ninit` initializes. In `ninit.c`, `try_mount()` inspects `/proc/mounts` and the device ID of target directories:
- If `/run` is already mounted as `tmpfs`, `try_mount()` logs `tmpfs: /run already mounted` and bypasses the `mount(2)` syscall, preventing `EBUSY` errors.
- `/dev` maintains active device nodes, ensuring console descriptors (`/dev/console`, `/dev/kmsg`) remain valid throughout the handoff.

---

## 5. Headless Verification Guide (`scripts/test-image-boot.sh`)

Automated validation verifies that `sane.img` boots completely without human intervention in continuous integration (CI) and headless test environments.

### 5.1 Invocation

```bash
# Run both BIOS and UEFI boot verifications sequentially (default)
bash scripts/test-image-boot.sh
make test-image

# Run BIOS boot verification only
bash scripts/test-image-boot.sh --bios
make test-image-bios

# Run UEFI boot verification only (requires OVMF firmware)
bash scripts/test-image-boot.sh --uefi
make test-image-uefi
```

If `distro/sane.img` does not exist, the test harness automatically calls `sudo bash scripts/make-image.sh` to generate the image.

### 5.2 QEMU Headless Parameters

The test harness runs QEMU in non-interactive headless mode for BIOS and UEFI:

**BIOS Mode:**
```bash
qemu-system-x86_64 \
    -drive file=distro/sane.img,format=raw,if=virtio \
    -m 256M \
    -serial file:distro/qemu-image-console-bios.log \
    -display none \
    -no-reboot
```

**UEFI Mode:**
```bash
qemu-system-x86_64 \
    -bios /usr/share/ovmf/OVMF.fd \
    -drive file=distro/sane.img,format=raw,if=virtio \
    -m 256M \
    -serial file:distro/qemu-image-console-uefi.log \
    -display none \
    -no-reboot
```

- `-bios <path>`: Loads standard OVMF UEFI firmware (auto-detected from host or specified via `--ovmf`).
- `-drive file=distro/sane.img,format=raw,if=virtio`: Attaches the disk image as a virtual block device (`/dev/vda`).
- `-m 256M`: Allocates sufficient memory for guest kernel, initramfs, and OVMF runtime page tables.
- `-serial file:<path>`: Redirects guest serial UART directly to a file descriptor on the host, capturing boot logs synchronously without PTY allocation.
- `-display none`: Disables graphical window creation.
- `-no-reboot`: Exits the emulator if the guest triggers reboot or shutdown.

### 5.3 Assertion Pipeline & Diagnostic Log

The test harness enforces the following deterministic markers within a 15-second bounded loop:

1. **`switch_root` Execution**: Confirms root filesystem pivoting:
   - Matches: `switch_root: pivoting to /dev/vda2` or `switch_root` mount activity.
2. **`ninit` PID 1 Startup**:
   - Matches: `ninit start (PID 1)` and `=== ninit start (PID 1)`.
3. **Event Loop Readiness**:
   - Matches: `main loop ready`.
4. **Service Execution**:
   - Matches: `started console` or `started sane-hello` or `Hello from S.A.N.E Linux!`.
5. **Zero Kernel Panic Assertion**:
   - Matches absence of: `Kernel panic`, `Attempted to kill init!`, `end Kernel panic`.

### 5.4 Exit Status Contract

- **`0` (PASS)**: All boot markers verified successfully within the timeout window. Full console trace and milestone timing recorded.
- **`1` (FAIL)**: Missing milestone, kernel panic detected, or process timeout. The full diagnostic serial log is dumped to stderr for post-mortem debugging.
