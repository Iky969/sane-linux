# Build and Test Guide

*[English](build-and-test.md) | [Bahasa Indonesia](id/build-and-test.md)*

## Building ninit

Prerequisites: `build-essential`, `busybox-static`, `python3`, `shellcheck`, and `openssl`:

```bash
sudo apt-get update && sudo apt-get install build-essential busybox-static python3 shellcheck openssl
make            # -> ./ninit (hardening flags from scripts/ninit-cflags.sh)
```

- The binary must be **static** so it executes without an external dynamic loader in minimal root filesystems.
- `Makefile` takes every compile flag from `scripts/ninit-cflags.sh` (shared with `packages/ninit/build.sh`), including `-Werror`, `-fstack-protector-strong`, `-Wformat=2` and `-D_FORTIFY_SOURCE=2`, so warnings fail the build (`make clean && make`).
- On distributions without a fortify-capable static libc (e.g. Alpine's `musl-gcc`): the hardening probe fails clearly instead of silently dropping `-D_FORTIFY_SOURCE`; use a glibc toolchain for ninit.
- `make clean` removes `./ninit`. Build artifacts are ignored by `.gitignore`.

## Static PIE (experimental, opt-in)

`make static-pie` builds `./ninit-static-pie` with `-static-pie -fPIE`. The
default `make` and `make ninit-test` are unchanged and keep plain `-static`.

- The target probes the toolchain first (`scripts/ninit-cflags.sh
  --check-static-pie`). An unsupported toolchain fails with a clear message; it
  never falls back silently to `-static`.
- A static PIE has a `DYNAMIC` segment (self-relocation) and `DF_1_PIE`, but
  no `PT_INTERP` and no `DT_NEEDED` entry. `packages/ninit/build.sh` and
  `scripts/build-package.sh` accept exactly that shape and still reject an
  ordinary dynamic ELF (`INTERP` or `NEEDED`).
- Compatibility actually tested with gcc 14.2 / glibc 2.41: the target builds,
  `readelf` shows `DYNAMIC` + `FLAGS_1: PIE` with no `INTERP`/`NEEDED`. A QEMU
  boot of the distro rootfs with a minimal `init.conf` and `/sbin/init` =
  `ninit-static-pie` passes every console check (`main loop ready` in about 4 s
  under TCG); with the stock `init.conf` both the static and the static-PIE
  build only reach `main loop ready` and the `console` check waits on
  `firstboot` input. `musl-gcc` 1.2.5 links a static PIE, but the hardening
  probe rejects it because musl accepts `-D_FORTIFY_SOURCE=2` without
  implementing it (same policy as the default build).

## Building the Distro Rootfs

Root build leaves the rootfs root-owned so doas stays 4755 and identity files stay root-owned; only the initramfs.cpio.gz and vmlinuz* output artifacts are handed back to SUDO_USER. Non-root builds finish with an explicit ownership warning (rootfs files stay builder-owned, setuid doas is not effective) and are not deployable until rebuilt as root; clean-distro management of distro/ may need sudo.

## Automated Test Suites

```bash
make lint                              # Python pattern/format linters + ShellCheck gate (13 production scripts)
make lint-shell                        # ShellCheck gate alone (fail-closed on any warning)
make test                              # 13 suites from TEST_SCRIPTS: 8 root-required + 5 unprivileged
sudo -E BIN=./ninit-test sh ./scripts/smoke-test.sh           # 1) PID 1 smoke test (root)
sudo -E BIN=./ninit-test sh ./scripts/test-sigterm.sh         # 2) SIGTERM propagation to services (root)
sudo -E BIN=./ninit-test sh ./scripts/test-config.sh          # 3) Dependency sort + rescue + :on_fail=rescue + initctl (root)
sudo -E BIN=./ninit-test sh ./scripts/test-zombie-reap-500.sh # 4) PID 1 reaps 500 orphaned children -> 0 zombies (root)
sh ./scripts/test-qemu-report.sh                              # 5) run-qemu.sh harness fixture validation (no root)
sudo -E BIN=./ninit-test sh ./scripts/test-spawn-failure.sh   # 6) Spawn failure paths (root)
sudo -E BIN=./ninit-test sh ./scripts/test-cgroup-limits.sh   # 7) Cgroup v2 limits & orphan lifecycle (root)
sudo -E BIN=./ninit-test sh ./scripts/test-respawn-cleanup.sh # 8) Respawn cleanup & grandchild containment (root)
sudo -E BIN=./ninit-test sh ./scripts/test-state-machine.sh   # 9) State machine & telemetry (root)
sh ./scripts/test-accounts.sh                                 # 10) Account lifecycle & policy (no root; sudo checks owners)
sh ./scripts/test-network.sh                                  # 11) Networking: sane-net, DNS/DHCP, TLS (no root)
sh ./scripts/test-network-fault.sh                            # 12) Network fault injection & recovery (no root)
sh ./scripts/test-reliability.sh                              # 13) Snapshots, rollback, upgrades, recovery (no root)
# Separate, not part of make test:
make integration                                              # real QEMU boot: fstab <-> kernel <-> services
make test-lifecycle                                           # 10 QEMU lifecycle scenarios (scripts/qemu_lifecycle.py)
```

ShellCheck gate details: `make lint-shell` runs
`shellcheck -S warning -e SC3043,SC3013` over exactly the 13 production shell
scripts (`build-package.sh`, `build-rootfs.sh`, `make-image.sh`,
`provision-accounts.sh`, `run-qemu.sh`, `sane-account-recovery`, `sane-accounts`,
`sane-firstboot`, `sane-install.sh`, `sane-reliability`, `spm`,
`packages/ninit/x/usr/bin/sane-net`, `packages/ninit/x/usr/bin/sane-ctl`). Test, smoke,
fuzz helpers and Python files are intentionally excluded. `SC3043` (`local`)
and `SC3013` (`-ef`) are documented exclusions: undefined in strict POSIX but
supported by all target shells (dash, ash, BusyBox sh). Info/style severities
are not gated; any warning fails the build.

Boot recovery is fail-closed and accessible: `reliability:once`, `spm-recover:once` (in the image/installer configurations), `recovery:once`, and `firstboot:once` carry `:on_fail=rescue`, so a nonzero exit (or spawn failure/timeout) stops downstream boot services (`firstboot` and `getty` do not start on an unrepaired filesystem) **and** hands control to PID 1's supervised rescue shell alongside config/dependency failures.

### Measured suite counts (final pass)

Measured at branch head with `export PATH=/usr/sbin:/sbin:$PATH`. Privileged
suites use `sudo -n -E` and the strict `ninit-test` binary; the two package
suites run from an isolated checkout because `test-build-package.sh` rebuilds
BusyBox inputs (never run it in the shared checkout).

| Suite | Invocation | Measured result |
|---|---|---|
| Zombie reap (500) | `sudo -E BIN=./ninit-test sh scripts/test-zombie-reap-500.sh` | 11 `[ OK ]`, 0 `[FAIL]` (`zombies_at_1s=0`, `I2 PASS`) |
| PID 1 smoke test | `sudo -E BIN=./ninit-test sh scripts/smoke-test.sh` | 7 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| SIGTERM propagation | `sudo -E BIN=./ninit-test sh scripts/test-sigterm.sh` | 22 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Config / initctl | `sudo -E BIN=./ninit-test sh scripts/test-config.sh` | 262 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| QEMU report harness | `sh scripts/test-qemu-report.sh` | 21 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Spawn failure paths | `sudo -E BIN=./ninit-test sh scripts/test-spawn-failure.sh` | 37 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Cgroup v2 limits | `sudo -E BIN=./ninit-test sh scripts/test-cgroup-limits.sh` | 91 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Respawn cleanup | `sudo -E BIN=./ninit-test sh scripts/test-respawn-cleanup.sh` | 15 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| State machine | `sudo -E BIN=./ninit-test sh scripts/test-state-machine.sh` | 47 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Accounts (unprivileged) | `sh scripts/test-accounts.sh` | 438 passed, 0 failed |
| Accounts (root) | `sudo -n -E sh scripts/test-accounts.sh` | 440 passed, 0 failed |
| Reliability | `sh scripts/test-reliability.sh` | 815 passed, 0 failed |
| SPM | `bash scripts/test-spm.sh` | 48 passed, 0 failed |
| Build package | `bash scripts/test-build-package.sh` (isolated checkout) | 17 passed, 0 failed |
| Build rootfs | `sh scripts/test-build-rootfs.sh` (isolated checkout) | 52 passed, 0 failed |
| Networking | `sh scripts/test-network.sh` | 101 passed, 0 failed |
| Network faults | `sh scripts/test-network-fault.sh` | 153 passed, 0 failed |

CI runs the full 13-suite `make test` battery (running `test-accounts.sh` under `sudo -E` so root ownership checks execute).

### Sane-base adversarial harness (issue #124)

A clean checkout has no prebuilt payloads and no built `distro/packages`
snapshot, so the SPM/sane-base suites need explicit setup (CI runs these same
steps, not oral setup):

```bash
make prebuilt                   # fetch/verify prebuilt package payloads
make packages                   # build the local distro/packages snapshot
make test-pkg                   # test-build-package.sh requires prebuilt payloads
make test-sane-base              # test-sane-base.sh requires distro/packages
bash scripts/test-sane-base-harness.sh       # all 7 adversarial suites (host userland)
bash scripts/test-sane-base-sane-userland.sh # all 7 suites with spm in Sane BusyBox userland
```

`make sane-base-test-setup` (or `bash scripts/test-sane-base-setup.sh`) runs the
prebuilt fetch, the `distro/packages` build and the instrumented-hook clean check.
`scripts/test-sane-base-qemu-gate.sh` additionally needs a bootable image
(`make image`) and QEMU/KVM (`SANE_BASE_IMAGE=/path/to/sane.img`).

Crash hooks (`SPM_TEST_CRASH_AT` / `SPM_TEST_CRASH_MODE`) are **not** present in
production `scripts/spm`. The suite generates a test-only instrumented copy in
its temporary directory with `scripts/test-sane-base-instrument.py`; the
production file is checked clean (`--check-clean`) and the environment variables
are verified inert on it.

The `test-sane-base-sane-userland.sh` runner executes `spm` with Sane's own
BusyBox ash and BusyBox applets (stat, cp, mv, find, tar, xz, sha256sum, flock,
mktemp, ...), not the host Debian shell/coreutils. The Python oracle and fixture
builder still run on the host.

### 1. PID 1 Smoke Test (`scripts/smoke-test.sh`)

Test execution workflow:
1. Creates a temporary rootfs (`mktemp -d`), copies the test binary to `<root>/ninit`, copies static BusyBox to `<root>/bin/sh`, and writes `/etc/init.conf` containing `shell:respawn:/bin/sh`.
2. Launches `ninit` as **PID 1** in isolated PID and mount namespaces:

   ```bash
   unshare --pid --fork --kill-child=SIGKILL --mount --propagation private \
       sh -c 'mount -t proc proc <root>/proc && exec chroot <root> /ninit'
   ```

3. Waits for initialization milestones (banner + `main loop ready`).
4. Sends `SIGTERM` to the namespace's PID 1 from the host, measuring shutdown latency.
5. Inspects logs and exits with non-zero status if assertions fail.

Assertions verified:

| Assertion | Significance |
|---|---|
| Startup banner `ninit start (PID 1)` | Init starts cleanly as real PID 1 |
| `main loop ready` | Configuration parsed, services spawned, event loop active |
| `started shell` | Declared service started |
| `graceful shutdown` | `SIGTERM` handled and orderly shutdown path initiated |
| No respawn after shutdown | Guard prevents respawn storms after shutdown begins |
| Latency `SIGTERM → exit < 5000 ms` | Loop not blocked by `sleep()`; overridable via `LATENCY_LIMIT_MS` |

The script invokes `sudo` if unprivileged, cleans up mounts and directories via `trap`, and prints complete logs on failure.

### 2. Service SIGTERM Propagation (`scripts/test-sigterm.sh`)

Guards against child processes inheriting the parent PID 1 **signal mask** (`main()` blocks `SIGTERM`/`SIGCHLD`/`SIGINT`/`SIGUSR1`/`SIGUSR2` for `ppoll`). If this mask is not cleared in the child, services never receive `SIGTERM`: traps do not execute, the 5-second grace window expires, and services are killed via `SIGKILL`.

The script prepares a test service in `/sigterm-service.sh`:

```sh
#!/bin/sh
trap 'echo "Received SIGTERM, bye!"; exit 0' TERM
echo "sigterm-service: running, waiting for SIGTERM (pid $$)"
while true; do sleep 1; done
```

With `/etc/init.conf` configured as `sigterm-test:once:/sigterm-service.sh`, measuring elapsed time until the `exit status` line is logged.

| Assertion | Significance |
|---|---|
| `waiting for SIGTERM` | Test service successfully spawned |
| `SIGTERM` bit (`0x4000`) absent from `SigBlk` | PID 1 signal mask was cleared in child |
| `Received SIGTERM, bye!` | Service trap executes → signal successfully delivered |
| `exit status=0x0` and no `0x9` | Service exited cleanly on its own rather than killed via `SIGKILL` |
| Ack < 4000 ms (grace period 5000 ms) | Shutdown does not rely on `SIGKILL` fallback |

Example passing log output:

```
  | [2026-01-01 00:00:00] ninit: started sigterm-test (pid 3)
  | [2026-01-01 00:00:00] [service] sigterm-service: waiting for SIGTERM (pid 3)
  | [2026-01-01 00:00:00] ninit: main loop ready
  | [2026-01-01 00:00:05] ninit: graceful shutdown (cmd=1126301404)
  | [2026-01-01 00:00:06] ninit: sigterm-test (pid 3) exit status=0x0
  | [2026-01-01 00:00:06] [service] Received SIGTERM, bye!
```

### 3. Configuration & IPC Tests (`scripts/test-config.sh`)

Validates dependency resolution, error handling, `:on_fail=rescue`, and `/run/initctl` streaming across isolated rootfs runs:

| Section | Target Behavior |
|---|---|
| 1a | Diamond dependencies (`a:requires=b,c` + `b:requires=c`) run ordered as `c → b → a` without false cycle alerts |
| 1b | Dense 64-service configuration (`root` requires `s2..s64`) runs 64/64 services without stack overflow |
| 2 | Missing dependency (`web:once:echo web:requires=db`) → `FATAL: Dependency 'db' for 'web' not found` + supervised rescue shell; `main loop ready` never logged |
| 2d | Fork-retry exhaustion (`pids.max=1`, `:on_fail=rescue`) → `SVC_STATE_FAILED` cancels dependents and enters supervised rescue shell |
| 2e | Respawn crash-loop reaching `SVC_STATE_FAILED` with `:on_fail=rescue` → cancels dependents, stops active services, and enters supervised rescue shell |
| 3a | `printf 'poweroff\nreboot\n' > /run/initctl` executes only the first command (`reboot` never executes) |
| 3b | `printf 'status\npoweroff\n' > /run/initctl` logs `initctl cmd: 'status'` and executes `poweroff` on line 2 |
| 4a | Unreadable config (and 0-service valid config) → supervised rescue shell; `main loop ready` never logged |
| 4b | Circular dependency (`a:requires=b` + `b:requires=a`) → `FATAL: CYCLE DETECTED` + rescue shell with `SigBlk=0` (Ctrl+C works) |
| 4c | Rescue shell exits (`exit`/`EOF`) → PID 1 stays alive, reaps child, and respawns shell within budget |

**Why Section 1b matters**: The legacy `sort_services()` marked nodes when expanded rather than pushed, allowing pending nodes to be pushed repeatedly. On 64-service configurations, `stack_top` overflowed past 64, causing stack-buffer-overflows under AddressSanitizer:

```
==1731==ERROR: AddressSanitizer: stack-buffer-overflow ...
WRITE of size 4 ... in sort_services ninit-old.c:250
    [672, 928) 'stack' (line 228) <== Memory access at offset 928 overflows this variable
```

The current implementation marks `temp_visited[...] = 1` **before** pushing to `stack[]` and guards with `stack_top >= MAX_SERVICES`, guaranteeing each service enters the stack at most once.

### Why not `unshare --mount-proc=<dir>`?

On certain kernels (including container and VPS environments), util-linux attempts propagation changes that the kernel rejects with:

```
unshare: cannot change <dir>/proc filesystem propagation: Invalid argument
```

The `--mount --propagation private` + manual `mount -t proc` approach accomplishes identical isolation (private mount and PID namespaces) while maintaining broad portability.

### 4. Harness Verification (`scripts/test-qemu-report.sh`)

Validates the test harness itself: `run-qemu.sh` in automated mode must detect crashing console services. Because `started console` is logged at `fork()` time before `exec()` succeeds, `console:respawn:/bin/does-not-exist` causes repeated spawn loops while legacy checks falsely passed.

Executed with `REPORT_ONLY=1` against log fixtures without requiring root or QEMU:

| Scenario | Fixture Description | Expected Result |
|---|---|---|
| 1 | Healthy boot (duplicate lines from `/dev/kmsg` + stderr) | PASS; single unique PID check deduplicates lines |
| 2 | Crashing console + respawn loop | FAIL triggered by liveness assertions (unique PID, exit status, respawn delayed) |
| 3 | Single console exit | FAIL triggered by `exit status` check |
| 4 | Kernel panic | FAIL triggered by `absent Kernel panic` |
| 5 | Missing `started console` | FAIL triggered by unique PID count == 0 |
| 6 | Missing `main loop ready` | FAIL triggered by empty `ready_ms` |
| 7 | Healthy console with another service (`web`) delayed | PASS; `web: respawn delayed` does not fail the harness (scoped check) |

Liveness assertions in `report()`: unique PID count on `started console (pid N)` must be exactly 1; `console (pid N) exit status` and `console: respawn delayed` must be absent. Respawn checks are strictly scoped to the `console` service name.

### 5. Spawn Failure Paths (`scripts/test-spawn-failure.sh`)

Verifies error handling when process spawning fails:

1. `respawn_services()` respects dependency graphs: services cancelled due to failed `once` dependencies are never respawned.
2. `once` services encountering `fork()` failure retry up to limits (`MAX_SPAWN_RETRY=3`) before transitioning to `SVC_STATE_FAILED`, preventing indefinite hangs in `SVC_STATE_STOPPED`.

| Scenario | Configuration | Expected Outcome |
|---|---|---|
| 1 | `boot:once` exits 3 + `app:respawn:requires=boot` | `app` is cancelled and `started app` never appears |
| 2 | `ping:once` (SIGCHLD trigger) + `slow:once` sleeps 4s + `app:respawn:requires=slow` | `SLOW-DONE` precedes `APP-START` in `/var/order` |
| 3 | `boot:once` + `app:respawn:requires=boot`, `fork()` forced to return EAGAIN | `boot` transitions to `FAILED` after 3 attempts, `app` cancelled, `main loop ready` still reached |

Scenario 3 deterministically forces `fork()` EAGAIN via cgroup v2 `pids.max=1`. If cgroups or PID controller delegation is absent, the scenario is skipped with `[ -- ]`.

### 6. Cgroup v2 Limits, Semantic Validation & Lifecycle (`scripts/test-cgroup-limits.sh`)

Comprehensive test suite verifying memory limits (OOM), process limits (fork EAGAIN), CPU quotas, sysfs leaf value inspection, option ordering, parser validation (valid vs. malformed values), nested/container subtree tolerance, PR #9 interaction, and orphan lifecycle cleanup via `cgroup_kill_service`.

Git file permissions & host hygiene:
- `scripts/test-cgroup-limits.sh` maintains git file mode `100755` (`chmod +x`).
- Includes a robust `cleanup()` trap that unmounts namespaces (`umount -R`), cleans temporary directories, sweeps test cgroup leaves via `cgroup.kill` and `rmdir`, and leaves host cgroups clean.

| Scenario | Configuration | Expected Outcome |
|---|---|---|
| 1 | `mem_test:once:/bin/mem_hog:memory_max=16M` | Deterministic kernel OOM killer trigger (`SIGKILL`, exit status `0x9`); leaf cgroup cleaned up |
| 2 | `pids_test:once:/bin/fork_test:pids_max=5` | Process fork loop deterministically rejected with `EAGAIN` (`EAGAIN_CONFIRMED count=4`); cgroup cleaned up |
| 3 | `leak:respawn:/bin/sh /bin/leak.sh` | Orphan child processes (`sleep 300 &`) swept by `cgroup_kill_service` during `RESPAWN_DELAY` before next generation |
| 4 | `limits_audit:once:...:pids_max=20:cpu_max=50000 100000:memory_max=32M` | Limit values directly validated against sysfs files (`33554432` bytes on `memory.max`, `50000 100000` on `cpu.max`, `20` on `pids.max`) |
| 5 | `valid_svc:once:...:memory_max=64M:cpu_max=50000 100000:pids_max=25` + malformed options (`64MB`, `-100M`, `corrupted!@#`, `invalid 100000`, `50000  100000`, `50000`, `-5`, `invalid`, `0`) | Malformed values rejected with warnings (`invalid ..., limit ignored`), valid limits applied to `valid_svc`, stable event loop |
| 6 | `svc_nested:once:...:pids_max=10` on read-only subtree control | Write failure tolerated with log `(nested/container tolerant)`, service spawned successfully (`NESTED_OK`), clean shutdown |
| 7 | `boot_pr9:once:exit 0` + `app_dep:respawn:exit 0:requires=boot_pr9` in `pids.max=1` cgroup | Fork EAGAIN retried up to `MAX_SPAWN_RETRY` (3x) without busy-loop, then marked `FAILED`; dependent `app_dep` cancelled deterministically |
| 8 | `orphan_maker:once:/bin/sh /bin/once_fork.sh` (spawns `sleep 300 &`) + `checker:once:...:requires=orphan_maker` | Upon exit, `cgroup_kill_service` cleans up orphans before `rmdir` without `EBUSY`; `checker` confirms `LINGERING_ONCE_ORPHANS=0` |

### 7. Cross-Layer Integration Test (`scripts/test-integration.sh`)

Validates interactions across the filesystem, kernel, and init layers during a real QEMU boot:

1. Injects a test `fstab` (data option `size=1m`, octal escaped mountpoint `/mnt/a\040b`, duplicate mountpoint) + test `init.conf` with `mountproof:once:` reading `/proc/mounts` from inside the guest.
2. Builds the rootfs and executes a single QEMU boot via `run-qemu.sh`.
3. Asserts cross-layer behavior:

| Assertion | Significance |
|---|---|
| `fstab: mount ... [data: size=1m] ok` | Data options forwarded directly to kernel `mount()` |
| `fstab: mount tmpfs -> /mnt/a b ... ok` | Octal escape decoding functions against real kernel |
| `skipped (duplicate mountpoint` | Duplicate entries skipped rather than stacked |
| `INTEGRATION-MOUNT-VISIBLE` | Mounts visible from guest service perspective |
| Console line order | All `fstab:` activity completes before services start |
| `report()` PASS | Test fstab boot satisfies all standard harness checks |

Note on `BUSYBOX_MODE`: the suite defaults to `auto` (matching `build-rootfs.sh`), so the rootfs is compiled from source and provides the `flock` applet required by `spm`. The `prebuilt` mode is only usable when the prebuilt BusyBox provides `flock`; Ubuntu's `busybox-static` does not, so that path fails closed. CI runs the integration step with `BUSYBOX_MODE=source`.

Note on TCG CPU model: Automated mode employs `-cpu max` in the absence of `/dev/kvm`. Default QEMU `qemu64` CPUs lack modern instruction sets, causing immediate SIGILL on modern toolchains (e.g. Ubuntu x86-64-v3).

## Manual Testing in chroot

```bash
# 1. Setup temporary rootfs
mkdir -p /tmp/myrootfs/{proc,sys,dev,run,tmp,etc,var/log,bin}
cp ninit /tmp/myrootfs/
cp /bin/busybox /tmp/myrootfs/bin/sh
printf 'shell:respawn:/bin/sh\n' > /tmp/myrootfs/etc/init.conf

# 2. Launch as PID 1 in isolated namespaces
sudo timeout -k 5 8 unshare --pid --fork --kill-child=SIGKILL --mount --propagation private \
    sh -c 'mount -t proc proc /tmp/myrootfs/proc && exec chroot /tmp/myrootfs /ninit'
```

Full init logs are recorded in `/tmp/myrootfs/var/log/ninit.log`.

## CI Workflow (`.github/workflows/ci.yml`)

Runs on `ubuntu-latest` with SHA-pinned actions across five jobs:
- `security-scan`: Scans git history for secret leaks using Gitleaks (`gitleaks-action`).
- `build-and-smoke-test`: Installs dependencies (`build-essential`, `busybox-static`, `python3`, `shellcheck`, `openssl`, …) → `make` (shared hardening flags from `scripts/ninit-cflags.sh`) → verifies static binary via `readelf` (asserts no `INTERP`) → `make lint` (pattern/format linters + `lint-shell` gate across 13 production scripts) → builds `./ninit-test` → runs all 13 `make test` suites (8 privileged via `sudo -E BIN=./ninit-test`, plus `sudo -E sh ./scripts/test-accounts.sh` for root owner checks, and the 4 other unprivileged suites) → checks zero `/sys/fs/cgroup/ninit*` cgroup leaks → fuzz harness.
- `rootfs-distro`: Validates distro builder and QEMU boot paths: installs dependencies → builds `ninit` and `ninit-test` → `sudo sh ./scripts/build-rootfs.sh` → boots QEMU (`sudo SECS=20 sh ./scripts/run-qemu.sh`, with pinned SHA-256 verification for Alpine `vmlinuz-virt`) → runs cross-layer integration boot (`sudo env BUSYBOX_MODE=source SECS=40 sh ./scripts/test-integration.sh`) → panic-path regression (`BIN=./ninit-test`).
- `boot-lifecycle`: Builds a source rootfs (BusyBox with the `flock` applet), builds the disk image, and runs the 10 QEMU lifecycle scenarios (`make test-lifecycle`), failing explicitly under `CI=true` if prerequisites or the image are missing instead of skipping.
- `clawrza-packages`: Builds the three self-hosting recipe packages and installs them with `spm` into a temporary root, verifying payload checksums.

## Troubleshooting

| Symptom | Cause & Solution |
|---|---|
| `unshare: cannot change ... filesystem propagation: Invalid argument` | Kernel rejects propagation changes; use `--mount --propagation private` as shown above. |
| Test process requires `SIGKILL` (exit 137) | `shutdown_all()` observes a 5-second grace window; set `timeout -k` > 5 seconds, or send `SIGUSR1`/`SIGUSR2` for force paths. |
| Exit code 124 from `timeout` | Expected: process stopped cleanly after receiving `SIGTERM`. |
| `ninit must be run as PID 1` | Invoked outside PID 1 context; execute with `unshare --pid --fork`. |
| `cgroup: mkdir ... failed: Permission denied` | Unprivileged execution or existing host cgroup conflict. Logged as a warning; init continues in fail-open mode. |
| Service fails to spawn, `execl` fails | `/bin/sh` missing from rootfs; install static BusyBox as `/bin/sh`. |
| Service output absent | `/run` must be mounted as `tmpfs` (automated via `setup_pseudo_fs()`) and services must write to stdout/stderr. |
| Service killed with `exit status=0x9` | Service did not handle `SIGTERM`: inherited signal mask was not cleared or service ignores `SIGTERM`. Verify with `test-sigterm.sh`. |
| `collect2: cannot find -lc` | Static libc missing; install `libc6-dev` / `libc-dev`. ninit requires a fortify-capable libc, so `musl-gcc` is rejected by the hardening probe. |
| Fstab logs appear only on console | Expected architectural ordering: `mount_fstab()` executes before `/var/log/ninit.log` is opened. |
| `FATAL: Dependency '<x>' for '<y>' not found` | `:requires=` references an undeclared service. Correct `/etc/init.conf` and reboot. |
| `FATAL: CYCLE DETECTED at <x> -> <y>` | Circular dependency graph. Break cyclic `:requires=` dependencies. |
| `FATAL: Stack overflow in topological sort!` | Guard in `sort_services()`. If observed on < 64 services, report as a bug. |
