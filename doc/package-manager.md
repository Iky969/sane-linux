# S.A.N.E Package Manager (`spm`) Architecture & CLI Reference

*[English](package-manager.md)*

This document defines the formal architecture, flat-file database layout, concurrency locking contracts, security invariants, and CLI command interface for the S.A.N.E Package Manager (`spm`).

---

## 1. Executive Summary & Core Tenets

The S.A.N.E Package Manager (`spm`) is a lightweight, standalone package management system for S.A.N.E Linux. It provides deterministic package lifecycle management, atomic transactions, cryptographic integrity verification, and safe uninstallation for S.A.N.E Linux appliances and distributions. `spm` is POSIX-style `/bin/sh` (uses `local`, supported by dash, ash and BusyBox ash); `build-package.sh` and its test harness use Bash.

### Core Architectural Tenets
1. **Offline-First & Self-Contained**: `spm` operates entirely offline without mandatory network repositories or daemon dependencies. Packages are distributed as local cryptographically verified `.spm.tar.xz` (or `.spm.tar.gz`) containers.
2. **Fail-Closed Atomic Transactions & Unified Rollback**: Every install transaction executes in isolated staging. Checksums, manifest parity, dependencies, path security, and declarative service snippets are verified before a single byte touches the target filesystem. A unified rollback journal snapshots both filesystem replacements and database state (`installed/<pkg>`, `providers`, `rdeps`, `world`). Any fault during file commit or database update triggers a full transactional rollback restoring both the filesystem and database to their exact pre-transaction state.
3. **ETXTBSY Immunity (Atomic `rename(2)` Replacement)**: Files and running daemons are deployed strictly using `mv` (atomic `rename(2)` / dentry replacement), completely avoiding in-place `cp` truncation or write operations that produce Linux `ETXTBSY` ("Text file busy") errors.
4. **Anti-Traversal & Destination Symlink Guard**: Archives and manifests are pre-audited. Relative path traversal (`..`), leading slashes (`/`), double slashes (`//`), invalid characters, escaping symlinks, and existing destination path components resolving outside `TARGET_ROOT` are rejected with immediate failure.
5. **Strict 1:1 Manifest & Checksum Parity**: Every entry in `.META/files` must bidirectionally match `./x/` payload files, preventing unrecorded payload files or ghost entries. Cryptographic verification mandates `.META/sha256` with 64-character hex digests and an exact 1:1 match for every regular file.
6. **Package Upgrade Cleanup of Obsolete Files**: On self-upgrade, obsolete files present in the previous package version but omitted from the new version are safely pruned bottom-up and stripped from `providers`, with automatic backup into the rollback journal for rollback protection.
7. **Safe Bottom-Up Removal (Zero `rm -rf`)**: File deletion traverses in reverse depth order. Directories are pruned exclusively via `rmdir` on empty nodes (`rmdir 2>/dev/null || true`), strictly preventing accidental destruction of shared system directories (`/usr/bin`, `/etc`).
8. **Declarative Service Integration (No Shell Hooks)**: Packages cannot execute arbitrary pre/post-install shell hooks. Daemons integrate solely via declarative single-line `ninit` service snippets placed under `/usr/share/ninit/services/`.

---

## 2. Flat-File Database Layout (`/var/lib/spm/`)

The `spm` database resides at `/var/lib/spm/` (or `<root>/var/lib/spm/` when invoked with `--root <path>`). All database records use human-readable, line-delimited flat files easily inspected and debugged with standard coreutils (`cat`, `grep`, `awk`, `sort`):

```
/var/lib/spm/
├── installed/                          # Per-package installation records
│   ├── busybox/
│   │   ├── package                     # Manifest (name, version, release, arch, base)
│   │   ├── files.list                  # Absolute installed paths (/bin/busybox, /bin/sh)
│   │   ├── sha256                      # SHA-256 digests for regular files
│   │   ├── depends                     # Line-separated dependency declarations
│   │   └── version                     # Upstream version and release (<version>-<release>)
│   └── sane-hello/
│       ├── package
│       ├── files.list
│       ├── sha256
│       ├── depends
│       └── version
├── providers                           # Global reverse index: <absolute_path>\t<pkg-name>
├── rdeps/                              # Reverse dependency tracking: <dependency>\t<dependent>
│   └── busybox                         # Lists packages dependent on busybox (e.g. sane-hello)
├── world                               # Set of explicitly requested packages (sorted, unique)
├── plan/                               # Persisted sane-base upgrade plan (#122)
│   ├── state                           # phase, old/target sane-base, index epoch/generation, reboot flag
│   ├── actions.tsv                     # dependency-first actions, exact versions, hashes, metadata refs
│   ├── target-closure.tsv              # full target closure with exact versions and archive hashes
│   ├── removed.tsv                     # removed-from-generation classification (retained/orphan-candidate)
│   ├── archives/                       # private verified copies of target archives
│   └── meta/                           # staged manifests and effective depends per target member
├── reboot-required                     # Persistent pkg/version/boot-id entries pending reboot
├── staging/                            # Scratch directory for ephemeral staging transactions
└── spm.lock                            # Persistent flock(2) lock target (never unlinked/replaced)
```

### Database Component Specifications

| File / Directory | Format | Invariant / Purpose |
|---|---|---|
| `installed/<name>/package` | `key=value` pairs | Immutable record of the installed package manifest. |
| `installed/<name>/files.list` | Normalized absolute paths | Sorted list of all installed files, symlinks, and directories. |
| `installed/<name>/sha256` | `<hash>  <relpath>` | Checksums recorded at package build time. |
| `installed/<name>/depends` | One canonical constraint per line | Direct dependency constraints declared by this package (authoritative for remove/plan checks). |
| `installed/<name>/version` | `<version>-<release>` | Package release version for fast O(1) query. |
| `providers` | `<path>\t<pkg-name>` | Sorted unique tab-separated reverse path index for conflict detection and `query`. |
| `rdeps/<dep-name>` | `<dep>\t<pkg>` | Reverse dependency lookup index; not authoritative for remove/upgrade decisions. |
| `world` | One package name per line | Canonical set of explicitly installed roots. A fresh sane-base install contains only `sane-base`; existing user entries are preserved, never silently pruned. |
| `plan/` | Persisted plan files | Target/closure/actions/hashes for crash-safe resume and mixed-generation reporting. Removed after finalization. |
| `reboot-required` | `<pkg>\t<full-version>\t<boot-id>` | Pending reboot entries; cleared only after boot ID changes and the boot-success marker exists. |
| `staging/` | Ephemeral scratch directory | Holds `tx-<pkg>-<pid>` trees during verification and commit. Purged upon completion. |
| `spm.lock` | Empty persistent lockfile | Target for `flock(2)` via `flock(1)`; one stable inode, never unlinked or replaced. |

---

## 3. Concurrency & Locking Contract

There is exactly **one** locking mechanism: Linux `flock(2)` (invoked through
the `flock(1)` command) on the persistent lock file
`$TARGET_ROOT/var/lib/spm/spm.lock` (canonicalized target root; for the live
system `/var/lib/spm/spm.lock`). There is **no mkdir-lock fallback** and no
fallback to unlocked operation.

### 3.1 Command lock matrix

| Command | Lock mode | Acquire point | Release point | Recovery / notes |
|---|---|---|---|---|
| `init` | Exclusive (`flock -x`) | `cmd_init` before DB directory/index initialization | `cmd_init` after durable DB layout init (EXIT trap fallback) | `acquire_lock` runs journal recovery after taking the lock |
| `install` | Exclusive (`flock -x`) | `cmd_install` after archive path validation, before DB bootstrap, archive checks and the transaction | `cmd_install` after committed cleanup and the final staging-parent durability barrier (EXIT trap fallback) | Held through recovery scan, helper pin, transaction, cleanup and final barrier |
| `remove` | Exclusive (`flock -x`) | `cmd_remove` after argument/name validation, before DB checks and the transaction | `cmd_remove` after committed cleanup, directory prune barrier and final staging-parent barrier | Same lifetime as install |
| `recover` | Exclusive (`flock -x`) | `cmd_recover` before the recovery scan | `cmd_recover` after recovery and temporary-file cleanup | Reports failures after release; EXIT trap fallback |
| `plan` | Exclusive (`flock -x`) | `cmd_plan` before read-only target preview | End of `cmd_plan` | The preview writes no package DB/plan state itself, but pre-transaction journal recovery is intentionally skipped and pending transactions are refused (`spm recover` must do that). Acquiring the lock on a fresh `--root` creates the lock directory and `spm.lock` file |
| `upgrade` | Exclusive (`flock -x`) | `cmd_upgrade` before plan build/resume/apply | End of `cmd_upgrade` after finalization or resume | Persists/reads `/var/lib/spm/plan/`; applies members then sane-base last |
| `status` | Exclusive (`flock -x`) | `cmd_status` before reboot-state reconciliation and reporting | End of `cmd_status` | May clear resolved `reboot-required`; reports plan/mixed generation, world and orphan candidates |
| `world list/report` | Shared (`flock -s`) | `cmd_world` before DB read | End of `cmd_world` | Read-only; refuses if a transaction is pending |
| `world add/remove` | Exclusive (`flock -x`) | `cmd_world` before world update | End of `cmd_world` | Explicit world edits; refused while an upgrade plan is unfinished |
| `list` | Shared (`flock -s`) | `cmd_list` before pending-transaction check and DB read | End of `cmd_list` | Never runs recovery; refuses if a transaction is pending |
| `info` | Shared (`flock -s`) | `cmd_info` after argument/name validation, before DB read | End of `cmd_info` | Never runs recovery; refuses if a transaction is pending |
| `query` | Shared (`flock -s`) | `cmd_query` after path normalization, before `providers` read | Before every return/error path in `cmd_query` | Reads the target DB, so it is a reader; never runs recovery; refuses if a transaction is pending |
| `validate-source` | None | — | — | Source/archive policy only; does not read the target DB, create the target root, or touch lock state |
| `snapshot-archives` | None | — | — | Read-only selection of the sane-base closure from a local snapshot; does not touch target DB or lock |
| `check-helper` | None | — | — | Host preflight for `flock(1)` usability and the durability helper; takes no `--root` action and creates no target DB/lock state |

`--help`/`--version` also take no lock. The order for a locking subcommand is:
parse arguments → `flock_preflight` (flock exists and can lock a private file)
→ canonicalize target root → acquire the target lock → run automatic recovery
(for exclusive commands) → command work (bootstrap under lock, helper pin,
transaction, cleanup) → release lock. `release_lock` is idempotent; every early
`die` and signal path goes through the `EXIT` trap's `cleanup_all`, which
releases the lock as its final action after any staging/rollback work. A
missing release cannot leak the lock past process exit, and explicit releases
followed by `die` are harmless no-ops in the trap.

### 3.2 One mechanism, fail-closed

- **Availability:** every locking subcommand runs `flock_preflight` before
  creating the target root. If `flock(1)` is missing from `PATH`, not
  executable, or cannot lock a private file, the command exits non-zero before
  any target-root or database mutation. The actual lock acquisition is also
  fail-closed if the filesystem rejects `flock` or the lock file cannot be
  opened.
- **No mkdir fallback:** the old directory/PID lock (`spm.lock.d`), its stale-lock
  takeover and its `LOCK_MODE=dir` branch are removed. A system without
  `flock` cannot mutate or read the DB through `spm`.
- **Contention:** acquisition uses `flock -n`. Writers (and readers) fail fast
  instead of queueing indefinitely. The error names the lock path and states
  that another `spm` process holds the lock:
  `ERROR: Cannot acquire exclusive lock on <path>: another spm process holds it`.
  There is no PID-file authority, no polling loop, and no unbounded queueing.
- **File identity:** the lock file is opened without truncating or replacing it.
  Shared readers open it read-only (`9<`), so a readable but non-writable
  `spm.lock` still allows `list`, `info` and `query`; exclusive writers use
  append mode (`9>>`) and require write access. `release_lock` explicitly
  unlocks with `flock -u` and closes the fd; it never unlinks or renames the
  lock file. The inode stays stable across commands.
- **Crash and power loss:** the lock lives in the kernel for an open file
  description. `SIGKILL`, a crash, or power loss closes all descriptors and
  releases `flock`; no stale lock or manual cleanup is needed. If a synchronous
  mutation child is still running when the parent is killed, it keeps the lock
  until it exits (see §3.4). The persistent file remains for the next process.
  The next exclusive process runs journal recovery after acquiring the lock,
  so interrupted transactions are reconciled before new work starts.

### 3.3 Target root, aliases and bootstrap

- Relative roots, trailing slashes, `..` components and symlinked root paths
  are canonicalized with `cd` + `pwd -P` before deriving `SPM_DB_DIR` and
  `LOCK_FILE`, so every alias opens the same lock inode. Bind mounts of the
  same database also share the same underlying inode and therefore lock each
  other.
- `$TARGET_ROOT/var`, `$TARGET_ROOT/var/lib` and `$TARGET_ROOT/var/lib/spm`
  are checked for symlinks (and non-directory types) before lock creation.
  Symlinked database paths and a symlinked `spm.lock` are rejected, never
  silently followed.
- `mkdir -p "$SPM_DB_DIR"` and creation of the empty lock file are the only
  idempotent bootstrap steps before locking. Index initialization
  (`installed/`, `rdeps/`, `staging/`, `providers`, `world`) happens only
  inside the exclusive holder (`init` / `install`). Concurrent fresh-root
  `init` calls race on `flock`: one wins and the loser fails fast; the layout
  stays complete.

### 3.4 Lock ownership, inheritance and commit check

- The lock is held directly by the main `spm` shell on fd 9. The descriptor is
  **intentionally inherited by synchronous child processes**: if `spm` is
  `SIGKILL`ed while a mutation child (`rm`, `mv`, `spm-fsync`, …) is still
  running, that child keeps the `flock` open until it exits, so a new `spm`
  cannot acquire the lock and recover or overwrite live paths underneath an
  in-flight mutation. Because `release_lock` calls `flock -u` on the shared
  open file description, normal completion unlocks even if a descendant still
  holds a copy of the fd. `spm` never daemonizes a child; any future
  background/daemon child must explicitly close fd 9 before detaching.
- `LOCK_HELD` and `LOCK_MODE` (`exclusive`/`shared`) are explicit globals.
  Acquiring the exclusive lock again in the same process is a reentrant no-op
  (so recursive dependency installs cannot deadlock). A shared lock is never
  upgraded in place to exclusive: `acquire_lock` refuses with an error; a
  command that may mutate must take exclusive from the start (or release,
  reacquire and revalidate all state).
- Before publishing `.committed` (install and remove commit sentinels), `spm`
  verifies that `$LOCK_FILE` still resolves to the exact device/inode held on
  fd 9 (`stat -L` on `/proc/<pid>/fd/9`). If an administrator replaces or
  unlinks the lock file mid-transaction, the transaction aborts with an error
  before the sentinel; the live journal is preserved for `spm recover`.
  Recovery performs the same check before retiring a journal.
- Replacing the `spm` script, BusyBox, or the `flock` executable while a lock is
  held does not create a second lock domain: the old process keeps its open
  file description on the persistent lock file and a new process opening that
  same path is excluded. Package payloads cannot touch `var/lib/spm/`, and the
  lock file is not owned by any package, so self-upgrade and forced
  self-removal preserve it.
- A multi-package operation (such as `spm install <archive>...` resolving a
  closure of several local archives) holds one exclusive lock across every
  package in the plan; it does not release between packages. A partial failure
  keeps already-committed packages consistent and the next run re-resolves and
  converges.

### 3.5 Readers and pending journals

`list`, `info` and `query` take only a shared lock and never invoke recovery.
If any `staging/tx-*` transaction directory is present, they fail with
`unfinished spm transaction` and direct the caller to `spm recover`, producing
no package/DB output. This prevents readers from observing a half-switched DB.

### 3.6 Filesystems, BusyBox and manual lock-file handling

- Supported filesystems: local Linux filesystems that implement `flock(2)`
  and honor directory operations. On a filesystem that rejects `flock`, `spm`
  fails closed rather than running unlocked. Network filesystems must provide
  coherent `flock` semantics to count as supported.
- The base/live/rescue BusyBox configuration keeps `CONFIG_FLOCK=y`;
  `scripts/build-rootfs.sh` forces and verifies it when compiling BusyBox,
  requires the `flock` applet for prebuilt BusyBox inputs too, and links
  `bin/flock`. `scripts/make-image.sh` also refuses to assemble an image from a
  selected BusyBox that lacks `flock`, and both `scripts/make-image.sh` and
  `scripts/sane-install.sh` verify inside the installed root's chroot that its
  own `/bin/busybox` provides the `flock` applet and that both `/bin/flock`
  and the boot service PATH's effective `flock` can lock a privately created
  probe file before completing provisioning.
  `packages/busybox/build.sh` includes `flock` in its applet list. If the
  applet is nevertheless missing at runtime, `spm` fails
  closed with a clear error.
- Never manually delete or replace `spm.lock` while `spm` may be running. The
  lock is tied to the inode, not the pathname: removing/recreating the file
  makes old and new holders lock different inodes and defeats mutual
  exclusion. Use `spm recover` to reconcile an interrupted transaction; do not
  `rm` the lock file or create `spm.lock.d` manually.

---

## 4. CLI Subcommand Reference

`spm` provides a standard UNIX-style command interface. The global option `--root <path>` (or `-r <path>`) allows operating against offline targets, chroot trees, or mounted installation media.

### Synopsis
```bash
spm [OPTIONS] <subcommand> [ARGS...]
```

### Global Options
- `-r, --root <path>`: Direct operations to an alternate root directory `<path>` (default: `/`).
- `-h, --help`: Display usage summary and exit.
- `-v, --version`: Display `spm` version information.

---

### 4.1 `spm init`
Initializes the flat-file database layout under `/var/lib/spm/` if it does not already exist.

```bash
# Initialize host database
spm init

# Initialize offline target rootfs
spm init --root /mnt/target
```

**Actions**:
- Creates `installed/`, `rdeps/`, and `staging/` directories.
- Creates empty `providers` and `world` files if missing; the persistent `spm.lock` file is created for the exclusive `flock(2)` lock and is never removed or replaced.

---

### 4.2 `spm list`
Lists all currently installed packages along with their version, build release, target architecture, and base flag.

```bash
spm list [--root <path>]
```

**Example Output**:
```text
busybox 1.37.0-1 x86_64 base=true
kernel 6.6.134-1 x86_64 base=true
limine-static 12.9.6-1 x86_64 base=true
ninit 1.1.0-1 x86_64 base=true
sane-hello 0.1.0-1 x86_64 base=false
```

---

### 4.3 `spm info <pkg-name>`
Displays detailed metadata, description, and dependencies for an installed package.

```bash
spm info sane-hello [--root <path>]
```

**Example Output**:
```text
Name: sane-hello
Epoch: 0
Version: 0.1.0
Release: 1
Architecture: x86_64
Base: false
Description: Minimal test package for S.A.N.E Linux
Dependencies: busybox
Status: ok
```
`Status` is computed with the same resolver constraint grammar as
install/remove and reflects the queried package's own dependency constraints:
`ok` when they are satisfied by the installed set, or `broken` followed by the
specific problem (for example after a `--force` removal of a dependency). If
another installed package is broken while the queried package is healthy, the
status stays `ok` and a separate warning names the actually broken package(s).

---

### 4.4 `spm query <path>`
Finds which installed package owns a given absolute or relative filesystem path using the `providers` reverse index.

```bash
# Query absolute binary path
spm query /usr/bin/sane-hello

# Query relative path or with offline root
spm query usr/bin/sane-hello --root /mnt/target
```

**Output**:
```text
/usr/bin/sane-hello is provided by sane-hello
```

If the installed dependency state is broken, `spm query` still reports the
provider and exits `0`, but prints a warning to stderr. The warning reports a
database-wide broken state (naming the broken package(s)) unless the queried
package itself is unhealthy, in which case it names that package.

If no package provides the path, `spm` exits with code `1`:
```text
ERROR: No package provides /usr/bin/unknown
```

---

### 4.5 `spm install <archive.spm.tar.xz> [<archive>...]`
Installs one or more local package archives into the target filesystem.
The exclusive lock is acquired and interrupted journals recovered **before**
metadata inspection and dependency resolution. All archives are validated,
then the pure resolver computes one deterministic closure and topological plan
for the whole invocation; packages are applied dependency-first while the
single exclusive lock remains held.

```bash
spm install /distro/packages/sane-hello-0.1.0-1-x86_64.spm.tar.xz [--root <path>]
spm install ./app-1.0-1-x86_64.spm.tar.xz ./lib-1.0-1-x86_64.spm.tar.xz --root <root>
```

**Transaction Stages**:
1. **Archive Security Audit**: Pre-inspects archive member names and symlink targets with `tar -tf` and `tar -tvf` before uncompressing payload. Rejects path traversal (`..`), leading slashes, and escaping symlinks.
2. **Metadata & Dependency Audit**: Each input archive is first copied into the private `0700` plan directory; that private copy is used for inspection, planning, verification and application, so replacing the original path cannot change the bytes being installed.
   Reads `.META/package` and `.META/depends` directly from the private copy and validates them with the shared strict parser (§4.9): canonical dependency constraints, version identity/epoch, name syntax, architecture (`x86_64` or `all`), base flag, and manifest/depends agreement. `.META/package` and `.META/depends` must be regular files; a directory or other non-regular entry is rejected.
   The installed DB (including legacy name-only records) plus the private archive copies are then passed to `spm-resolve`. Missing dependencies, architecture mismatches, contradictory constraints, corrupt candidates, self-dependencies, new cycles and search-limit exhaustion are reported with actionable request-to-dependency chains and distinct categories. Immediately before each apply, the private archive SHA-256 and manifest identity are re-verified so a stale plan cannot commit.
3. **Collision Detection & Destination Symlink Guard**:
   - Inspects `.META/files` line-by-line: rejects empty entries, leading slashes, double slashes (`//`), path traversal (`..`), dot segments, invalid characters (`^[a-zA-Z0-9._/+-]+$`), and any payload path under the reserved package-manager namespace `var/lib/spm/`. Payload symlinks whose targets resolve into `var/lib/spm/` are rejected too.
   - Deep inspection of all destination directory path components under `TARGET_ROOT`: rejects any path component resolving outside `TARGET_ROOT` or into the reserved `var/lib/spm/` namespace via existing filesystem symlinks.
   - Audits payload paths against `/var/lib/spm/providers`:
     - If a path is already owned by another package: **ABORT (Conflict)**.
     - If a path exists on disk but is unrecorded in `providers`:
       - If `base=true`: allowed only as a strict bootstrap claim when type, mode, symlink target and content/SHA-256 match the validated payload exactly; any mismatch aborts before mutation. The claim is journaled and recorded in `providers`.
       - If `base=false`: **ABORT (Unowned file collision)**.
     - If a path is owned by another package: **ABORT (File collision)**, regardless of `base=true`.
     - If a path is owned by the same package: allowed (idempotent self-upgrade).
4. **Staging Extraction, Parity & Checksum Verification**:
   - Extracts archive to scratch directory `/var/lib/spm/staging/tx-<pkg>-<pid>/`.
   - **Bidirectional 1:1 Manifest Parity**: Compares `.META/files` against actual entries in `./x/` payload. Rejects ghost entries (in manifest but missing in payload) and unrecorded entries (in payload but missing from manifest). Rejects duplicate entries.
   - **Fail-Closed SHA-256 Verification**: Mandates `.META/sha256` exists. Validates 64-character hex digests. Enforces exact 1:1 match across all regular files in payload (every regular file must have a checksum, and every checksum must correspond to a regular file).
   - Validates declarative `ninit` service snippets (single line, no shell metacharacters, no system state or IPC keywords).
5. **Atomic Commit via `rename(2)` & Obsolete File Pruning**:
   - **Unified Rollback Journal**: Snapshots pre-install database state (`installed/<pkg>`, `providers`, `rdeps`, `world`) and initializes filesystem rollback records (`created` and `backup`) in `/var/lib/spm/staging/tx-<pkg>-<pid>/.journal/`.
   - Re-verifies destination directory path components against symlink escapes under `TARGET_ROOT`.
   - Moves files into destination root using `mv -f` (calling `rename(2)` / atomic dentry replacement). Backs up replaced files into rollback backup.
   - **Obsolete File Pruning on Self-Upgrade**: Compares old `installed/<pkg>/files.list` against new manifest. Obsolete files absent in the new version are safely moved to the rollback backup (pruned from disk, preserved for rollback), and empty obsolete directories are pruned bottom-up.
   - **Unified Fault Recovery**: If any failure occurs during file movement or subsequent database commit, automated rollback restores both the filesystem (restoring regular files and symlinks from backup via `find \( -type f -o -type l \) -print0`, purging created files) and database state from the journal.
6. **Database Commit & Journal Cleanup**:
   - Updates `installed/<pkg>/` (`package`, `sha256`, `depends`, `version`, `files.list`).
   - Updates `providers` index: removes all old package entries and registers new payload files.
   - Updates `rdeps/` reverse dependency index. `world` is updated only when the package is an explicit root request; in a sane-base plan only `sane-base` is a root, so dependency-only closure members are not added to world and pre-existing explicit world entries are preserved.
   - Atomically completes transaction, cleans up staging scratch directory, and releases lock.
   - Every commit point above is flushed through `spm-fsync` in dependency order; see §9 for the audit table and durability limits.

---

### 4.6 `spm remove <pkg-name>`
Safely uninstalls a package from the system using reverse depth bottom-up file removal.

```bash
spm remove sane-hello [--root <path>]
```

**Removal Stages** (journaled, crash-safe):
1. **Reverse Dependency Check**: Reads every installed package's `depends` file (the authoritative constraints; `rdeps/` is only a lookup index) through the same dependency parser. If any installed package still declares a constraint on this package, uninstallation is blocked:
   ```text
   ERROR: Cannot remove 'busybox': required by dependent package(s): sane-hello
   ```
   `--force` is allowed to leave dependents broken; the resulting state is detected and reported by the resolver and by `spm info` (`Status: broken`) and `spm query` (warning), never treated as healthy.
2. **Journal**: a snapshot of the package records, `providers`, `world` and `rdeps` is written to a transaction journal and atomically activated.
3. **Database Detach**: package records are removed from `providers`, `rdeps/` of its dependencies and `world`, and `installed/<pkg-name>/` is deleted - the database never claims files that are about to disappear.
4. **Trash**: payload files and symlinks are moved (`rename`) into the transaction trash instead of being unlinked.
5. **Commit**: a `.committed` sentinel is written, then the trash is purged and now-empty directories are pruned bottom-up (`rmdir` only).

A crash before the sentinel is rolled back automatically (files and database restored from the journal by `spm recover`, also run at boot); after the sentinel, recovery only purges the trash. Journal activation, database detach, trash backups and the sentinel are fsync barriers (§9).

Explicit semantics:
- Removal is a purge: payload files under `/etc` are removed too, including user edits. A crash before the sentinel restores them together with their edits.
- Trash moves use `rename(2)`; if the target lives on another filesystem (e.g. `/boot`), spm falls back to copy+unlink - a crash in between keeps the original file, never a lost one.
- After a post-sentinel crash, recovery purges the trash; empty directories left behind are accepted as harmless leftovers (they are pruned on a normal commit).

---

### 4.7 `spm recover`
Rolls back transactions that a crash or power loss interrupted, under the exclusive database lock. Also run automatically at boot (early service in `/etc/init.conf`) and before any mutating command.

```bash
spm recover [--root <path>]
```

- Uncommitted journals are rolled back; committed-but-uncleaned transactions are cleaned.
- Exit code is non-zero while any transaction still needs attention; the journal is preserved as evidence for manual handling.
- Read-only commands (`list`, `info`, `query`) fail with an `unfinished spm transaction` error when a pending transaction exists; they never read a half-applied DB and never run recovery themselves. Run `spm recover` first.
- Before automatic recovery starts a rollback, it resolves and executes the host durability helper. If no runnable helper is available it reports the transaction as needing attention and leaves the journal untouched and retryable once the helper is available.

---

### 4.8 `spm check-helper`
Verifies that this `spm` executable can use host `flock(1)` and resolve and execute the host durability helper (`spm-fsync`) and dependency resolver helper (`spm-resolve`) using the same resolution and root/non-root override policy as a transaction, without touching any target root or database.

```bash
spm check-helper
```

- Host-only and takes no arguments. Global `--root`/`--force` options are accepted by the parser but ignored; no target root or database is created.
- Runs the same `flock_preflight` check as locking commands: `flock(1)` must exist in `PATH` and be able to lock a private probe file.
- Resolves both `spm-fsync` and `spm-resolve` with the transaction selection/privilege policy, executes the durability helper, and runs a resolver smoke check (`package-identity 1.0 1`, verifying the expected output) without mutating any target.
- Provisioning callers (`scripts/make-image.sh`, `scripts/sane-install.sh`) run this before destructive disk or output-image replacement so a missing/unrunnable host `flock`, `spm-fsync` or `spm-resolve` cannot be discovered only after the target was replaced.
- Exits `0` and prints the resolved `flock` and helper paths when they are usable and run successfully; exits `1` otherwise, including the helper exit code and captured helper stderr when execution fails.

---

### 4.9 Dependency Constraints, Version Identity and Resolver

`spm` uses one helper, `spm-resolve` (statically linked, installed at
`/usr/libexec/spm-resolve`, built from `packages/spm/spm-resolve.c`), for all
dependency parsing, validation, version comparison and resolution. The shell
`spm` remains the lock/verification/transaction orchestrator.

**Grammar** (see `doc/package-format.md` §3.4): canonical `.META/depends` is
sorted, unique, one constraint per line, without whitespace. Operators are
`=`, `>=`, `>`, `<=`, `<`; constraints require a complete `version-release`,
support epochs (`name>=1:2.0.0-1`, default epoch `0`), and a bare name is a
legacy any-version constraint. Multiple constraints on one name are ANDed.
`!=`, OR (`|`), commas, parentheses and comments are rejected. The parser is
bounded and rejects control characters, blank lines in canonical `.META/depends`,
duplicates and oversized lines without evaluation. Package manifests are
validated with the same manifest grammar used for installed-DB records; blank
lines in a manifest are ignored consistently in both paths (the canonical
`.META/depends` file still rejects blank lines).

**Version identity**: `(epoch, upstream_version, release)`. The comparator is a
deterministic total order (epoch, then tokenized upstream version with numeric
segments compared numerically and explicit suffix ranks, then release).
Exact pins require exact identity including epoch and release. The full rules
are in `doc/package-format.md` §3.5.

**Resolver policies and candidate order** (`spm-resolve resolve`, pure: no
filesystem mutation; input is a tab-separated state + candidate catalog on
stdin):
- *install*: keep an installed version that satisfies all active constraints;
  otherwise choose the highest satisfying candidate. Lower versions are only
  used for an exact target pin.
- *upgrade*: choose the highest candidate allowed by dependent constraints and
  exact pins before falling back to keeping the installed version.
- *downgrade*: explicit policy only; otherwise downgrade happens only for an
  exact target pin.
- Candidate selection is deterministic (requested packages first, then required
  dependencies, then remaining installed packages; candidates descending by
  version, then arch/source/hash). It backtracks across candidates using an
  iterative heap-backed search stack, memoizes failed states, and has an
  explicit deterministic search limit (`limit`, default 50000 states). Plan
  emission keeps dependency-first order across tolerated pre-existing cycles
  too: cycle members are emitted to unblock the graph, then topological order
  continues for their descendants.
- A blocked removal reports the dependent package(s) that still require the
  package, for example `cannot remove 'alib': it is still required by app`.
- Legacy installed manifests without `release` keep their complete upstream
  version (including dashes) and default to release `1`, matching
  `package-identity` and the pre-resolution re-verification.
- Arch `all` is compatible with any target arch; two candidates with the same
  `(epoch, upstream_version, release)` identity (for example `x86_64` and
  `all`) are rejected as `AMBIGUOUS_CANDIDATE` instead of depending on input
  order.
- New cycles are rejected (`CYCLE`) because each `spm` transaction is
  per-package; an existing satisfied all-installed cycle is tolerated as
  existing state but never justifies a new cycle. Self-dependencies are
  rejected (`SELF_DEPENDENCY`).

**Distinct conflict categories** on stderr with request → dependency chain,
installed identity, candidate list and rejected reason:
`MISSING_DEPENDENCY`, `ARCH_MISMATCH`, `CONTRADICTORY_CONSTRAINTS`,
`CORRUPT_CANDIDATE`, `CONSTRAINT_MISMATCH`, `SELF_DEPENDENCY`, `CYCLE`,
`REMOVE_BLOCKED`, `SEARCH_LIMIT`, `AMBIGUOUS_CANDIDATE`.

**Helper CLI** (used by tests and tooling):
```
spm-resolve compare <version-a> <version-b>     # -1 | 0 | 1
spm-resolve parse-version <version>             # epoch<TAB>upstream<TAB>release<TAB>full
spm-resolve validate-version <version>
spm-resolve validate-upstream <version> [epoch]
spm-resolve package-identity <version> <release> [epoch]
spm-resolve validate-constraint <constraint>
spm-resolve normalize-dep-string <dependencies>
spm-resolve validate-depends <file>
spm-resolve validate-install-depends <file>
spm-resolve normalize-dependencies <file>
spm-resolve dependencies-names <file>
spm-resolve validate-manifest <file>
spm-resolve manifest-dependencies <file>
spm-resolve db-input <installed-dir>
spm-resolve dependents <installed-dir> <pkg>
spm-resolve broken-packages <installed-dir>   # <pkg><TAB><category><TAB><detail> per broken package
spm-resolve check-installed <installed-dir> <pkg>  # exit 0 healthy, 1 broken, 2 error
spm-resolve resolve < protocol
```

The installed DB is authoritative for dependency constraints: `rdeps/`
remains a name-only lookup index for diagnostics and compatibility, while
remove/upgrade decisions parse `installed/<pkg>/depends`. Legacy name-only
packages and old installed records without constraints are treated as
any-version; old `spm` fails closed on new constraint syntax.

### 4.10 `spm plan [--index FILE] [--allow-downgrade] <archives...>`
Preview a sane-base generation plan without persisting it or mutating package records or plan state. The archive set must contain exactly one `sane-base` archive plus every member of its flattened exact closure. The planner validates the target closure, checks target exact pins and architecture (`arch=all` allowed), computes the diff against installed state, reports removed members as `retained` (world or still required) or `orphan-candidate`, checks file-ownership collisions against `providers`, validates every target payload, and rejects upgrades of `spm`, `busybox`, `musl` or `ninit` under the `#108` gate until a safe self-upgrade mechanism exists. If `--index FILE` is supplied, the schema-2 header must match the target `sane-generation`. The command acquires the exclusive lock without running automatic journal recovery and refuses to run while transactions are pending; run `spm recover` first in that case. Acquiring the lock on a fresh `--root` creates the lock directory and `spm.lock` file, but no package DB or plan state is written.

### 4.11 `spm upgrade [--resume] [--abort] [--allow-downgrade] [--index FILE] <archives...>`
Creates and applies a **persisted** target plan under `/var/lib/spm/plan/`, or resumes the saved target with `--resume`. Any subsequent `spm upgrade` invocation that finds an unfinished plan automatically resumes that saved target (it never silently resolves a newer index/target); `--resume` is the explicit form. Every target archive is fully payload-validated (types, symlinks, hardlinks, setuid/setgid, manifest parity, checksums, service snippets) *before* the plan is persisted, so rejected input never leaves an activated plan behind; `spm upgrade --abort` discards a plan that is still in phase `planned` (no action committed). State records old/target sane-base identity and generation, index epoch/generation/sane-generation, full target closure, archive hashes, dependency-first actions and apply phase. Old `sane-base` installed constraints are superseded only within this active plan; other installed packages' constraints still apply. Members are applied first and `sane-base` is written last as the generation commit marker. A crash mid-plan leaves phase `applying` and a mixed-generation state; the next invocation refuses unrelated mutations and `spm upgrade`/`--resume` converges to the same stored target without reinstalling exact packages. A crash after the new `sane-base` record is finalized idempotently. `--allow-downgrade` is required when the explicit target contains lower versions than installed. Existing explicit world entries are preserved; removed generation members are not auto-removed.

### 4.12 `spm status`
Reports the installed sane-base generation, pending plan phase and target, index/plan metadata, an explicit `MIXED GENERATION` warning while a target is incomplete, `reboot-required` entries, world entries and orphan candidates. Before reporting it reconciles `reboot-required`: an entry clears only when the boot ID changed and `<root>/run/sane-boot-success` exists; otherwise it is retained and explained.

### 4.13 `spm world [list|add <pkg>|remove <pkg>|report]`
`list` prints `/var/lib/spm/world`; `add` and `remove` explicitly edit user intent (refused while a plan is unfinished); `remove` does not uninstall the package. `report` prints world entries and orphan candidates. An orphan candidate is an installed package that is not in world, not required by another installed package, not reachable from world roots, and not in the active target closure. v1 only reports orphans; there is no `autoremove`.

### 4.14 `spm snapshot-archives [--sane-base FILE] <packages-dir>`
Read-only selection of the sane-base generation closure from a local snapshot directory. It selects the highest-generation `type=meta`/`base=true` `sane-base` archive (or the archive given with `--sane-base`), verifies its flattened exact pins against available archive manifests (including `arch=all`), and prints one archive path per line with `sane-base` last. Installer and image builder use this instead of installing every archive in a directory. A tie for the highest generation is rejected as ambiguous and requires `--sane-base`; legacy archives outside the selected closure may remain in the directory without being installed.

---

## 5. Declarative Service Snippet Integration (`ninit`)

`spm` enforces strict security constraints on system services provided by packages:

### File Location & Permissions
- Service snippets must reside in `./x/usr/share/ninit/services/<name>.service`.
- Filename must end in `.service`.
- Snippet files are strictly non-executable regular files forced to mode `0644`. Symlinks are rejected.

### File Format & Invariants
- Each snippet consists of strictly a single line defining the service:
  ```
  [(<name>):](once|respawn):<command> [<args>...] [:<option>=<val>...]
  ```
  Examples:
  ```text
  sane-hello:once:/usr/bin/sane-hello
  respawn:/usr/sbin/sshd -D
  sane-hello:once:/usr/bin/sane-hello:memory_max=8M:timeout=10
  ```
- Ordinary command arguments may be quoted with balanced single or double
  quotes (quoted strings may contain spaces) or contain `=`; quotes are never
  evaluated or executed. No new shell syntax is recognized.
- The tail carries only these colon-separated keys: `:requires=`,
  `:memory_max=`, `:cpu_max=`, `:pids_max=`, `:timeout=`, `:grace=`, `:user=`,
  `:group=`, `:on_fail=`. Unknown or legacy keys (notably `:deps=`) are rejected with the
  full vocabulary and a `:requires=` migration hint. Empty `:user=`/`:group=`
  and a `:group=` without `:user=` are rejected.
- Snippet content is validated at packaging time by the **shared validator**
  in `spm` (also used during installation). Packaging only validates the
  file; it does **not** wire the service. Adding the service to
  `/etc/init.conf` remains an explicit action of the rootfs/image builder.
  Mode `0644` normalization is applied only after validation, on the
  validated source (builder) or staged payload (installer) path.

### Shared source audit (`spm validate-source DIR`)
`spm validate-source DIR` is a read-only audit of a package source tree
(`x/` + `.META/`): path invariants (no leading slash, traversal, dot or empty
components), the same symlink policy as the archive walker (absolute targets
only from the system allowlist; `/etc/hostname` and other unsupported
absolute targets are rejected; valid internal relative links roundtrip),
zero symlinks in `.META/`, `.META/depends` must be a regular file when present,
and the shared snippet grammar above. Source `.META/depends` is validated and
normalized with the legacy-capable parser so `build-package.sh` can canonicalize
unsorted constrained entries before packing; built archives are still validated
with the strict canonical parser at install time. It never takes a lock, creates
a target root or DB, writes the source, or normalizes snippet modes.
`build-package.sh` invokes it from its own script directory before any source
mutation, so builder and installer enforce one policy.

### Forbidden Pattern Checks
`spm` rejects any package containing a service snippet that contains:
1. IPC control endpoint: any reference to `initctl` -- the literal `/run/initctl`
   as well as non-canonical spellings that resolve to it (`/run//initctl`,
   `/run/./initctl`, `run/initctl`)
2. Direct system state commands: `reboot`, `poweroff`, `halt`, `kill`, `signal`
3. Shell metacharacters / redirects / pipes: `|`, `>`, `<`, `;`, `&`, '`', `$`

### Hook Ban
`spm` strictly forbids pre-install or post-install shell hooks. `spm` never writes to `/run/initctl` or signals PID 1. Services become active only when explicitly added to `/etc/init.conf` and the system restarts.

### Privileged `doas` preservation (no auto-grant)
Generic SPM archives are unprivileged: package names, paths, hashes or base
bits never grant setuid/setgid, and `build-package.sh` strips setuid/setgid
from packed files. Archive setuid/setgid rejection and trusted image
provisioning remain in force.

A pre-provisioned `/usr/bin/doas` that is a regular (non-symlink), root-owned,
mode `4755` file is treated as trusted. After staging and checksum/parity
validation, but before any target file or database record changes, `spm`
preflights any install/upgrade touching that path:

- staged file is a validated regular file with **identical bytes** → the
  replacement is skipped, preserving the original inode, mode and bytes;
  `files.list`, providers and records are still written;
- staged bytes differ, the replacement is not a regular file, or an upgrade
  would prune the trusted binary → rejected before any executable or record
  changes, with a diagnostic to provision the privileged binary via a trusted
  image or an administrator-controlled path;
- a fresh install with no pre-provisioned privileged `doas` remains
  unprivileged — no `chmod +s` or `chown` is ever applied to generic archive
  payloads.

Direct parent components must be non-symlinks at stage and target for the
preservation path; the trusted destination containment check is reused.

---

## 6. Base Package Semantics (`base=true` vs `base=false`)

The manifest field `base` distinguishes core operating system packages from user applications:

```mermaid
flowchart TD
    A["File on Disk exists?"] -->|No| B["Install allowed"]
    A -->|Yes| C["Owned in /var/lib/spm/providers?"]
    C -->|Yes: By other package| D["ABORT: Collision with Package Q"]
    C -->|Yes: By same package| E["Allow: Idempotent Upgrade"]
    C -->|No: Unowned file on disk| F{"Package Manifest base flag"}
    F -->|base=true| G["Validate type/mode/symlink/content/SHA-256 match payload exactly"]
    G -->|Match| H["Allow: Base package claims unowned file (journaled)"]
    G -->|Mismatch| I["ABORT: Content/mode/type mismatch before mutation"]
    F -->|base=false| J["ABORT: Collision with unowned system file"]
```

- **`base=true`**: Foundational distro components. It grants exactly two things:
  1. `spm remove` refuses removal without `--force`.
  2. During bootstrap/provisioning, the package may claim a pre-existing **unowned** file on disk only when type, mode, symlink target and content/SHA-256 match the package payload exactly. A mismatch fails before mutation. It never authorizes overwriting a file owned by another package (provider collision stays an error), and the claim is recorded in the rollback journal and `providers`.
- **`base=false`**: Standard user-space packages. They may replace files already owned by the same package during a self-upgrade, but can neither overwrite files owned by another package nor claim unowned pre-existing files.
- **Sane-base member**: A package selected into the supported `sane-base` generation. Membership is separate from `base=true` (though critical members should also be `base=true` so they remain protected if `sane-base` is force-removed). `sane-base` itself is `type=meta`, `base=true`, with no payload paths to claim.

---

## 6.1 Sane-base Generation, World, Upgrade and Rollback Model

**Single source of truth.** `packages/sane-base/sane-base.manifest` lists only direct members with exact `version-release` pins, category and reason. `scripts/sane-base-gen.sh` computes the full transitive closure with the resolver and generates `.META/package`, `.META/depends` (flattened exact pins for every direct and transitive member), `.META/closure` (direct/transitive provenance), `.META/manifest` and hashes. `--check` fails on duplicates, unknown packages, missing exact versions, cycles, arch mismatch (except declared `arch=all`), missing reasons, stale metadata, or closure/provenance changes without a generation bump. The chosen v1 mechanism is **flattened exact closure**, not an index closure snapshot; it works for local snapshots directly. `sane-base` is a true meta-package: `type=meta`, empty `./x/`, `.META/files` and `.META/sha256`; a regular empty package is rejected.

**World is root-only.** A fresh sane-base install adds only `sane-base` to `/var/lib/spm/world`. Dependency-only closure members are installed without becoming world roots. Existing explicit user world entries are preserved; a polluted existing world is reported with `spm world report` and can be edited only via explicit `spm world add/remove`, never pruned silently during adoption. `install` and `upgrade` journal the intended origin-aware world action, so crash recovery keeps the same semantics.

**Upgrade generations** use the persisted plan in §4.11: new members are installed, changed members move exact versions, removed members stay installed and are classified (`retained` if still in world or required by another installed package; otherwise `orphan-candidate`). Old `sane-base` pins are superseded only inside the active target plan; the old sane-base record stays until the final apply step. Intermediate state is visibly **mixed generation**, not claimed as a consistent set. File-ownership collisions with installed or other target packages fail during planning before mutation.

**Rollback** in v1 is **local-snapshot only**: an operator explicitly installs an older generation from a retained local archive snapshot (with `--allow-downgrade` when the target version is lower). Remote index retention and replay-safe rollback of old signed indexes are not implemented; an old index rejected by replay protection is not a valid rollback mechanism. Boot fallback entries belong to separate boot-issue work.

**Reboot-required.** When a boot/runtime package (`kernel`, `ninit`, `musl`, `busybox`, `spm`, `limine-static`, `disk-tools`) changes, `<root>/var/lib/spm/reboot-required` records package, version and current boot ID. It is reported at the end of every mutating command and retained across boot-ID changes until the boot success marker `<root>/run/sane-boot-success` exists.

**Self-upgrade gate (#108).** Until a safe mechanism exists, the planner rejects upgrades touching `spm`, `busybox`, `musl` or `ninit`. Boot-member safety gates (#125, #113) remain separate; #111 force-remove testing is separate from the #124 install/boot/upgrade/boot QEMU gate.

**Related work and limits.** `#121` owns the schema-2 signed index/update replay protocol (implemented here as epoch/generation + sane_generation pairing); `#122` owns the persisted planner/apply/resume/reboot state used by `sane-base`; `#108` gates self-upgrade of `spm`/`busybox`/`musl`/`ninit`; `#125` and `#113` gate boot-file versioning/retention/fallback and boot-success finalization; `#116` audits component metadata/base flags; `#111` covers real-rootfs force-remove testing; `#115` covers the live hybrid ISO. Remote index rollback and automatic orphan removal are deliberately not claimed in v1.

---

## 7. Security & Hardening Matrix

| Threat Vector | Mitigation Technique | Enforcement Point |
|---|---|---|
| **Tar-Slip Directory Traversal** | Pre-extraction inspection of member names with `tar -tf`. Rejection of `..` and leading `/`. | Stage 1 (Pre-extraction) |
| **Manifest Path Traversal & Injection** | Line-by-line validation of `.META/files`: rejection of leading slashes, double slashes (`//`), `..`, dot segments, characters outside `[a-zA-Z0-9._/+-]`, and payload paths under the reserved `var/lib/spm/` namespace. | Stage 3 (Pre-extraction) & Stage 4 |
| **Package-Manager Namespace Overwrite** | Payload entries under `var/lib/spm/`, symlink targets resolving there, and symlinked destinations resolving there are rejected. The durability helper is pinned in a private host-side `mktemp` directory (`0700`, outside `TARGET_ROOT`; a `TMPDIR` inside the target root is ignored). | Stage 1, Stage 3 (Manifest) & transaction start |
| **Payload Manifest Parity Desync** | Bidirectional 1:1 verification between `.META/files` and extracted `./x/` payload. Rejects ghost manifest entries and unrecorded payload files. | Stage 4 (Staging verification) |
| **Fail-Closed Checksum Bypass** | Mandatory `.META/sha256` manifest, 64-character hex format validation, and strict 1:1 match for every regular file in payload. | Stage 4 (Staging verification) |
| **Symlink Escape Attack (Payload)** | Traversal calculation of relative symlinks (`cur_depth >= 0`). Whitelisting of absolute symlink roots (`/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`, `/lib`, `/usr/lib`, `/usr/share`). Explicit ban on sensitive paths (`/etc/shadow`, `/etc/passwd`, `/proc`, `/sys`, `/dev`, `/root`, `/home`) and the reserved `var/lib/spm/` namespace. | Stage 1 (Pre-extraction) |
| **Destination Directory Symlink Escape** | Deep inspection of all directory path components under `TARGET_ROOT` prior to writing; aborts if any component resolves outside target root or into reserved `var/lib/spm/`. | Stage 3 (Pre-extraction) & Stage 5 |
| **Package Upgrade File Residue** | Automatic delta analysis between old `files.list` and new manifest; obsolete files are safely pruned bottom-up and stripped from `providers`. | Stage 5 (Commit) & Stage 6 (DB) |
| **Concurrent Mutation Race** | Single mechanism: Linux `flock(2)` via `flock(1)` on persistent `/var/lib/spm/spm.lock`; exclusive locks for mutations, shared locks for readers; fail-fast contention, no mkdir fallback, inode verified before commit. | Lock initialization and pre-commit sentinel |
| **ETXTBSY on Running Daemons** | Atomic replacement via `mv -f` (`rename(2)` dentry replacement) instead of in-place `cp`. | Stage 5 (Commit) |
| **Mid-Install I/O or DB Failure** | Unified rollback journal snapshotting database state and replaced files. Restores both filesystem (regular files and symlinks via `find \( -type f -o -type l \)`) and database on any error. | Stage 5 & 6 (Rollback handler) |
| **Supply-Chain Service Hijack** | Ban on executable hooks, restriction to single-line declarative `type:command` service definitions, regex verification, and keyword filtering. | Stage 4 (Staging verification) |
| **Accidental System Destruction** | Strict bottom-up file removal with `rm -f -- "$path"`. Pruning of directories exclusively via `rmdir` on empty nodes. Zero `rm -rf` on rootfs paths. | Stage 1 (Removal) |

---

## 8. Model vs. Conventional Package Managers

`spm` is deliberately a different shape from `apt`/`dpkg`, `pacman` or `apk`:

| Aspect | `spm` (S.A.N.E) | `apt` + `dpkg` | `pacman` | `apk` |
|---|---|---|---|---|
| Database | flat files under `/var/lib/spm/` | dpkg status + apt lists | local/sync DBs | Berkeley DB / sqlite |
| Repository client | out of core (companion `fetch-repo.sh`) | built in | built in | built in |
| Trust anchor | minisign signature over one index + per-package SHA-256 | OpenPGP keyring over Release files | PGP keyring over package signatures | RSA keys over the index |
| Shell hooks | forbidden (declarative ninit snippets only) | maintainer scripts | install scripts | install scripts |
| Transaction | staged install + unified rollback journal | dpkg unpack/configure, no apt rollback | none | none |
| Dependency solver | deterministic constrained resolver with bounded backtracking (`spm-resolve`) | complex | complex | simple |
| Offline install | first-class, no network needed | needs a local cache/mirror | needs a local cache | needs a local cache |

Why this shape:
- **Every byte is verified before it is written.** The package archive is self-describing (`.META/package`, `.META/files`, `.META/sha256`) and the installer's staging area enforces manifest parity and checksums before the commit phase touches the target.
- **The rollback journal is part of the transaction.** A failed commit restores both the filesystem and the database records.
- **Packages cannot execute code at install time.** Service integration is a declarative one-line ninit snippet, which keeps installs auditable.
- **The core stays offline.** Distribution is a separate concern (see below), so `spm` works the same on an air-gapped appliance.

### 8.1 Beginner quick start

```sh
# on a S.A.N.E system (as root)
spm init                                  # once: create /var/lib/spm

# install a package from a local archive (dependencies first)
spm install ./musl-1.2.5-1-x86_64.spm.tar.xz
spm install ./nano-9.3-2-x86_64.spm.tar.xz

spm list                                  # what is installed
spm info nano                             # metadata for one package
spm query /usr/bin/nano                   # which package owns a path
nano --version                            # proves the installed package runs

spm remove nano                           # uninstall (blocked if others depend on it)
```

Versions in the examples are the ones published when this document was written; the signed index always lists the current ones. `fetch-repo.sh` is POSIX `sh`, while `publish-repo.sh` needs `bash`.

`spm remove` refuses to remove a package that another installed package still depends on, and refuses to remove `base=true` packages without `--force`.

`--force` bypasses package-protection guards - the `base=true` guard, the guard for a package providing a trusted setuid `/usr/bin/doas` (the privileged escalation binary), and the dependent-constraint guard. It never bypasses authentication: spm already runs with the privileges you authenticated for (root or via doas). Forcing removal of a package that other packages require leaves a deliberately **broken** state (detected by `spm info`, `spm query` and the resolver; fix by reinstalling the dependency or removing/upgrading dependents). Removing a base package such as `ninit` with `--force` leaves a system that cannot boot - the rescue shell is part of ninit; a fallback boot entry is planned separately.

Package metadata format is canonical `key=value` lines, one per line, no trailing whitespace: the parser takes the first matching line and strips only CR/LF, so `base=true ` (trailing space) is NOT recognized as `true`.

### 8.2 Online repository (companion, not part of `spm`)

The S.A.N.E package repository is a plain object store (currently `s3://spm-repo-sane`, served over HTTPS) holding immutable `packages/<name>-<version>-<release>-<arch>.spm.tar.xz` files plus a signed `index.json`. The companion scripts in this repository are:

```sh
# client: verify the signature first, then resolve, download and optional install
sh scripts/fetch-repo.sh -d /tmp/pkgs nano
sh scripts/fetch-repo.sh --install nano     # resolve + download + spm install

# publisher (maintainers, needs the private signing key)
bash scripts/publish-repo.sh --s3 s3://spm-repo-sane
```

Client order is fixed: download index + signature, verify the signature with the minisign public key shipped with the client (`scripts/repo/minisign.pub`), only then parse/validate the index, then download packages and check each SHA-256 against the signed index. The installer additionally refuses expired indexes and enforces replay protection on the recorded `(epoch, generation, sane_generation, index SHA-256)` state; an older epoch/generation or a reused generation with different content is rejected. The replay state file is written under an exclusive `flock` so concurrent fetches cannot interleave and let an older index overwrite a newer floor. Without `minisign` the client refuses to run rather than proceeding unverified.

**Schema 2 and publish protocol.** The publisher emits `schema:2` with header `epoch`, `generation`, `sane_generation`, `expires`, `generated`; package entries carry `epoch` and `type`. Publication is ordered: (1) build and verify all exact members; (2) upload immutable package objects to every target bucket; (3) validate that the unsigned candidate index resolves the complete sane-base closure with exact pins, matching arch and no file (or file/directory) collisions; (4) sign and self-verify the signed result; (5) switch `index.json` and then its signature last. `index.json` and `index.json.sig` are **not** switched as one atomic pair: clients observe a short window where the pair does not verify and retry until it does. `--s3` is repeatable to update both SPM buckets. Publication rejects a component change without a sane-base generation bump, a changed/reused `sane-base` generation without bumping the index epoch/generation pair, stale generated metadata, missing exact components, duplicate names, or a candidate index that cannot resolve the complete closure. Before deriving replay floors, the publisher verifies each local/S3 previous index against its detached signature with the trusted public key. It also rejects archives whose `.META/files` does not exactly match the `./x` payload, meta archives with non-empty `./x`, `.META/files` or `.META/sha256`, and payload paths under `var/lib/spm`. Publisher state and the signed index record the paired index epoch/generation and the sane-base generation it points to; the same index generation can never be reused for a different package/sane-base set.

`fetch-repo.sh --install` passes a downloaded `sane-base` generation to `spm upgrade --index <verified index>` as one verified archive set; ordinary packages keep the dependency-first per-package install path. Without `--install` it only downloads and verifies.

Publishers serialize the read-floor/assign/publish/state sequence with local `flock` locks (per output directory and per S3 target) plus an S3 conditional-create lock object at `<prefix>.sane-publish.lock` (`PutObject` with `If-None-Match: *`) for each target, acquired in sorted target order. The lock object is deleted using its acquired ETag on exit. If a publisher process is killed before cleanup, the object remains as a stale lock and must be deleted manually only after confirming no publication is running. Header replay counters and the resolved epoch/generation are bounded to 18 decimal digits; package epoch/release/constraint values use the 20-digit canonical grammar shared with `spm-resolve`.

### 8.3 What `spm` does not do (yet)

- No repository client inside `spm` itself (`spm install <name>` from a repo is the companion script's job).
- No post-install file integrity monitoring: recorded digests are verified at install time, not on later runs.
- No delta updates or multi-architecture support beyond `x86_64`/`all`.
- No PGP keyring: trust is a single minisign public key.
- No remote generation rollback or multi-version index retention in v1: rollback generation requires a caller-retained local snapshot and explicit `--allow-downgrade` when lower.
- No automatic removal of orphan candidates (`autoremove` is deliberately out of scope).
- No safe self-upgrade of `spm`, `busybox`, `musl` or `ninit` yet (`#108` gate). Boot-file versioning/retention/boot-success finalization (`#125`/`#113`), live hybrid ISO (`#115`), component metadata audit (`#116`) and real-rootfs force-remove testing (`#111`) remain separate issues.

---

## 9. Transaction Durability (`fsync` commit points)

`rename(2)` and `unlink(2)` are atomic but not durable: without a barrier the
old or new directory entry can survive a power cut in either order. `spm`
therefore flushes every commit point through a tiny helper, `spm-fsync
PATH...`, shipped in the `spm` package at `/usr/libexec/spm-fsync`.

### 9.1 The helper and its resolution

- The helper `lstat`s each path and fsyncs only regular files and
  directories. Symlinks (including dangling ones) and special files (FIFOs,
  devices, sockets) are skipped: a symlink has no data of its own (its
  directory entry is covered by the parent-directory barrier), and opening a
  FIFO could block or a device could have side effects. It retries `EINTR`,
  closes the descriptor, and exits non-zero after reporting **every** path
  that failed. An empty path list is a successful no-op. Paths are passed
  directly, so a leading `-` is a path, not an option.
- The resolver helper `spm-resolve` uses the same resolution policy
  (`SPM_RESOLVE_HELPER`/`SPM_RESOLVE` for non-root tests, then
  `/usr/libexec/spm-resolve`, then the repo-tree built helper). When running
  directly from an unbuilt source tree, `spm` compiles it in the parent process
  into a private temporary directory (static build first, then dynamic, each
  verified by executing `package-identity 1.0 1`), reuses that helper for the
  invocation, and removes the directory on exit. It is invoked read-only and
  never mutates the target root or database.
- At transaction start `spm` copies the resolved helper into a private
  host-side directory created with `mktemp -d` (`0700`, outside
  `TARGET_ROOT`) and uses that pinned copy for every later barrier. The temp
  base honors `TMPDIR` only when it canonicalizes outside `TARGET_ROOT`;
  otherwise it falls back to `/tmp` or `/var/tmp`, and fails closed if no
  host directory outside the target root is usable. A concurrent
  self-upgrade or forced removal of `spm` cannot replace or delete it, and
  package payload publication cannot overwrite it (the unpredictable host
  path is outside the target, literal payload paths and symlink targets under
  `var/lib/spm/` are rejected, and symlinked destinations resolving there are
  rejected). The pinned copy is removed only after every barrier, including
  the staging-parent barrier after cleanup, has completed; a `SIGKILL` may
  leave an unused private temporary directory behind.
- One invocation takes many paths, so a transaction is not one process per
  file. Lists are flushed in bounded batches (byte budget, default 128 KiB)
  so a package with very many files cannot hit `E2BIG`/`ARG_MAX`; every
  batch must succeed before the dependent mutation proceeds.
- `spm` resolves the **host** helper: `SPM_FSYNC_HELPER` (tests),
  `SPM_FSYNC`, then `/usr/libexec/spm-fsync`, then the helper built next to
  the source tree (`packages/spm/x/usr/libexec/spm-fsync`). A bare override
  name is resolved through `PATH` to an absolute filesystem path before it is
  copied. It never looks under `TARGET_ROOT`: when installing into an offline
  rootfs the target helper could be for a different architecture. Both
  overrides are ignored
  when `spm` runs as root: an environment-controlled executable path is not
  a safe surface for a privileged process. The helper is linked statically
  in the package, so a libc upgrade cannot change it mid-transaction.
- `spm check-helper` verifies host `flock(1)` and resolves and executes both
  this helper and `spm-resolve` through the same policy (including ignoring the
  overrides for a root-run `spm`) so provisioning callers can prove the host
  prerequisites work before they destroy a disk or image.
- There is **no `sync` fallback**. A missing helper or a failed `fsync` is
  fail-closed: the transaction stops before the next step and the journal is
  left for `spm recover`.

### 9.2 Commit-point audit table

| Commit point | Mutation | Barrier before the next step depends on it |
|---|---|---|
| Transaction directory | `mkdir staging/tx-*`, `chmod 700` | fsync the transaction dir and its ancestors up to `TARGET_ROOT` |
| Journal activation | write `.journal.prep` (DB snapshots, `created`, recovery metadata), rename to `.journal` | fsync every prep file and directory, then fsync the transaction dir after the rename |
| Old payload / trash | backup temp, rename into `.journal/backup/`, unlink live source | fsync temp file before rename; fsync backup dir chain after rename; fsync source dir chain after unlink |
| Install payload | staged files renamed over live paths | fsync staged file contents (batched) before any rename; fsync each published destination file (a cross-device `mv` creates a new inode) and deduplicated destination dir chains after |
| Database switch | package record, `providers`, `world`, `rdeps` via temp + rename | fsync every temp file before its rename; fsync the DB files/directories after |
| Commit sentinel | create `.commit-uncertain`, rename `.journal` to `.committed` | fsync the uncertain marker (file and staging dir) before the rename; fsync the sentinel file and the transaction dir after |
| Cleanup | purge staging/trash, remove journal | fsync the staging parent after the unlink |
| Recovery rollback | restore payload/DB, remove journal | fsync restored files, directory chains and DB dirs; fsync the recovery guard before rollback; fsync `.rollback-done` before retirement; fsync the retirement marker; fsync parent after journal removal |
| Recovery post-commit | purge trash, remove journal | fsync parent after the unlink |

Every barrier is batched per step and deduplicated (a directory that is the
parent of many payload files is flushed once), so the cost is proportional to
the number of distinct changed nodes, not files.

### 9.3 Ordering invariants

1. **Journal durable before the first mutation.** No payload or DB entry is
   changed before the activated journal survives a power cut.
2. **Payload and DB durable before the sentinel.** The sentinel is the commit
   decision. If it survived while the DB switch did not, recovery would purge
   the trash and keep an inconsistent DB.
3. **Uncertain marker durable before the sentinel is published.** If the
   marker cannot be persisted, `.committed` is never created and the live
   journal remains for rollback.
4. **Newly created paths recorded before they are installed.** `created`
   entries appended during payload installation are flushed before the
   corresponding live renames.

### 9.4 Failure semantics

- A failed barrier **before** the sentinel stops the transaction and leaves
  the journal/staging for `spm recover` (which rolls back to the complete old
  state). It never continues to the next step.
- Before `.committed` is published, `spm` creates and fsyncs
  `.commit-uncertain`. If that marker cannot be made durable the sentinel is
  not published and the live journal is left for recovery to roll back.
- A failed **sentinel** barrier means the commit decision is unknown: when
  possible `.committed` is reverted to `.journal` and the trash/staging are
  retained, so recovery rolls back instead of purging. If the revert itself
  fails, `.commit-uncertain` is already durable; recovery retries the
  sentinel barrier and only then keeps the complete new state (never a half
  state), or retains the staging for a later retry. Because payload and DB
  were made durable *before* the sentinel, keeping the new state is safe.
  On a confirmed sentinel barrier the marker is removed before cleanup; a
  crash before that removal only causes recovery to recheck the barrier.
- A failed barrier **after** the sentinel (cleanup) never rolls back a
  committed install/removal. The committed state is kept, the command exits
  non-zero with a message that says the transaction is committed but cleanup
  is pending, and a retained `.committed` staging tree is finished
  idempotently by `spm recover`.
- A failed automatic rollback during recovery leaves the journal guarded and
  preserved; the current command aborts instead of starting a new transaction
  on top of an unknown state (`spm recover` reports it).
- A rollback that completed but whose journal retirement was lost to a power
  cut carries a durable `.rollback-done` marker: recovery finishes the
  retirement instead of replaying `created`/backup entries. A live `.journal`
  with `.rollback-done` is honored before `.rollback-incomplete`, so a crash
  after a failed commit's guarded rollback finished but before retirement
  cleans up instead of requiring manual recovery. The guard still blocks a
  live journal without `.rollback-done` and any unknown/incomplete rollback.
- Rollback replay after an interrupted automatic recovery is conflict-aware:
  a created regular file is removed only while its SHA-256 still matches the
  package payload recorded in `.META/sha256`; a backup restore is idempotent
  only when the live path matches the backup's content and mode/uid/gid,
  and preserves any path modified away from both the backup and the new
  payload. A replacement symlink is restored only while the live link target
  still matches the staged payload symlink; a created symlink is removed only
  while its target still matches the staged payload symlink too. A newer or
  externally replaced symlink is preserved instead of overwritten. Removal
  journals do not carry `.META/sha256` (package metadata is snapshotted under
  `.journal/installed_pkg`); for a removal journal, an existing live path
  that differs from its backup in content or metadata is likewise preserved
  instead of overwritten. Legacy/fixture install journals without
  `.META/sha256` retain the unconditional restore behavior. A preserved
  conflict is treated as an incomplete rollback: `.rollback-done` is not
  written and the journal and backups stay retained for manual recovery.
  Backups and DB snapshots stay retained until journal retirement. A power
  cut after rollback state is durable but before `.rollback-done` is durable
  can still replay the idempotent backup/DB restore steps; per-entry rollback
  progress journaling is not implemented.
- A rollback whose restore or barrier fails, or that preserves a conflicting
  path instead of restoring it, is marked `.rollback-incomplete`: the journal,
  backups and staging are preserved for manual recovery, and later mutating
  commands refuse to proceed.
- Automatic recovery resolves and executes the host helper before calling
  `do_rollback`. Without a runnable helper it leaves the journal unguarded
  and retryable instead of mutating live paths and only then failing the
  final barrier.

### 9.5 What this does and does not guarantee

Supported assumption: the filesystem honors `fsync` for files **and**
directories, and the storage stack does not lie about cache flushes.

- `fsync` does **not** make the multi-file DB switch atomic. The package
  record, `providers`, `world` and `rdeps` remain separate renames; the
  journal plus recovery reconciles them. `fsync` only ensures the decision
  and the data being reconciled are not lost.
- On filesystems where directory `fsync` is a no-op (`tmpfs`) or unsupported
  (some `overlayfs` configurations return `EINVAL`), the helper either
  succeeds without durability or fails. `spm` fails closed on an error, but a
  no-op filesystem means the ordering tests prove *order*, not power-loss
  durability. Real power-loss testing (QEMU with a log-writes device) is out
  of scope for the transaction unit tests.
- User configuration files, runtime state and cross-device moves (e.g. a
  separate `/boot` partition) have their own rules; a cross-device move is
  copy+unlink, not an atomic rename.
- Self-upgrade and forced removal of the `spm` package are covered for the
  transaction itself by the private host-side pinned helper copy outside
  `TARGET_ROOT`, which survives removal of the installed helper until the
  final staging-parent barrier finishes. If the package that provides `spm` is removed, running
  recovery afterward still requires an `spm` copy from outside the target
  root **and** a resolvable host `spm-fsync` helper for the new process's
  barriers (for example, place `spm-fsync` next to the external `spm` script,
  or set the non-root `SPM_FSYNC_HELPER`/`SPM_FSYNC` override). A new process
  does not reuse the removed transaction's pinned helper; without a
  resolvable helper, recovery fails closed before completing its barriers.
  The commit marker is written before cleanup, so recovery can finish once
  both are available.
