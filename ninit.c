/*
 * ninit - minimal init system (PID 1)
 * Compile : gcc -static -O2 -Wall -o ninit ninit.c
 * v5 Fixes: ppoll nfds, O_RDWR FIFO, strict cycle detection, robust parser.
 * v10+    : fstab data options, cgroup v2, non-blocking respawn timer, child
 *           signal mask, dependency validation, line-by-line initctl, topo-sort
 *           without stack overflow.
 * v1.0.0  : real rescue mode via enter_rescue_mode() (broken config,
 *           missing dependencies, cycles) + signal mask cleared before
 *           execl so Ctrl+C works in emergency shell.
 * v1.1.0  : cgroup v2 pre-exec handshake, hierarchical resource limits,
 *           fail-open lifecycle, respawn counter reset + pre-respawn cgroup
 *           flush, deterministic leaf cleanup, supervised rescue mode (PID 1
 *           never exits: the emergency shell is forked, reaped and respawned),
 *           non-blocking fork() EAGAIN retry, cgroup base override gated behind
 *           -DNINIT_TESTING.
 * v1.2.0  : interactive cttyhack console, fail-closed privilege drop parser (:user=/:group=), sane-ctl IPC /run/initctl lifecycle control
 * v1.3.0  : numeric :user=/:group= must exist in /etc/passwd//etc/group;
 *           numeric 0 is rejected -- write :user=root / :group=root instead,
 *           so a typo can never silently keep a service running as root.
 */
/*
 * ---------------------------------------------------------------------------
 * SECTION INDEX / SPLIT BLUEPRINT
 * ---------------------------------------------------------------------------
 * Keep ninit.c as ONE translation unit: PID 1 stays a single static binary.
 * The order below is the proposed module split if maintenance ever requires
 * it. Find a block by its banner:
 *     grep -n '^/\* ----------' ninit.c
 *
 *   prelude                    config macros, svc_state_t, service_t,  -> ninit_core.c
 *                              shared globals and forward declarations
 *   logging                    init_log(), trim()                     -> ninit_logging.c
 *   timing helpers             monotonic_ms(), sleep_ms()             -> ninit_util.c
 *   service state machine      svc_set_state() is the ONLY writer     -> ninit_state.c
 *   signal handlers            five flags-only setters                -> ninit_signals.c
 *   mount helpers              is_mounted, pseudo fs, hostname        -> ninit_mount.c
 *                              (enable_cgroup_subtree belongs to ninit_cgroup.c)
 *   cgroups v2                 setup/cleanup/kill/signal              -> ninit_cgroup.c
 *   config parser              validators + parse_config()            -> ninit_config.c
 *   dependencies               find_service, validate, topo sort      -> ninit_deps.c
 *   process management         spawn/reap/respawn/timeouts/cleanup    -> ninit_process.c
 *   shutdown                   shutdown_all()                         -> ninit_shutdown.c
 *   setup IPC                  initctl setup + command dispatch       -> ninit_ipc.c
 *   /etc/fstab                 parse_mount_flags, mount_fstab         -> ninit_fstab.c
 *   supervised rescue mode     rescue shell + rescue event loop       -> ninit_rescue.c
 *   main                       main() + event loop                    -> ninit_main.c
 *
 * Shared state lives in the prelude and is the split seam:
 *   services[], num_services           config/state/deps/process/ipc/main
 *   sigchld/sigterm/sigint/sigusr*     signals/process/main
 *   log_file_fd, g_log_fifo_fd         log/ipc/process/shutdown
 *   initctl_fd                         ipc/main
 *   shutting_down, rescue_*            process/rescue/main
 *   g_seen_mnt[], g_seen_cnt           fstab/shutdown
 *
 * Tooling coupled to the single file. Leave ALL of it untouched during the
 * unity phase; convert every consumer in the FINAL, separate per-TU commit:
 *   Makefile, packages/ninit/build.sh, tests/fuzz/fuzz_parse.c,
 *   .github/workflows/ci.yml (cppcheck), scripts/lint-log-patterns.py,
 *   scripts/verify-format-strings.py, scripts/test-config.sh,
 *   scripts/test-spawn-failure.sh, scripts/test-build-rootfs.sh,
 *   scripts/test-ci-workflow.py, .github/CODEOWNERS.
 * scripts/check-ninit-c-refs.sh fails CI if any NEW file joins this list.
 * Unity phase hides static/extern and missing-header errors by design; the
 * final per-TU commit is where they surface and get fixed.
 * Invariant at every step: ONE static /sbin/init, same size and behavior.
 * ---------------------------------------------------------------------------
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <signal.h>
#include <sys/wait.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/reboot.h>
#include <fcntl.h>
#include <errno.h>
#include <time.h>
#include <poll.h>
#include <ctype.h>
#include <sys/ioctl.h>   /* TIOCSCTTY: rescue shell controlling tty (T15) */
#include <pwd.h>
#include <grp.h>

/* ---------- prelude ---------- */
/* Unity phase: implementation lives in ninit_core.c, included here so this
 * stays one translation unit. */
#include "ninit_core.c"

/* ---------- logging ---------- */
/* Unity phase: implementation lives in ninit_logging.c, included here so this
 * stays one translation unit. */
#include "ninit_logging.c"

/* Incremental streaming buffer parser for /run/initctl commands.
   Consumes bytes from chunk (up to chunk_len, recording consumed byte count in
   *chunk_used), replacing embedded NUL bytes with spaces.
   Extracts up to max_cmds complete, newline-terminated, trimmed command strings
   into cmds without truncating full reads or wiping buffered prefixes.
   Uses *buf_len == buf_size as the sentinel state for discarding an overlong
   line until its terminating '\n', setting *discarded = 1.
   Preserves any remaining partial line (or remaining '\n'-lines when
   n == max_cmds) in buf with updated *buf_len. */
static int initctl_parse_next(char *buf, size_t buf_size, size_t *buf_len,
                              const char *chunk, size_t chunk_len,
                              size_t *chunk_used,
                              char cmds[][MAX_LINE], int max_cmds,
                              int *discarded)
{
    if (discarded) *discarded = 0;
    if (chunk_used) *chunk_used = 0;
    if (!buf || buf_size < 2 || !buf_len || max_cmds <= 0) return 0;

    size_t cur = *buf_len;
    if (cur > buf_size) {
        cur = 0;
        buf[0] = '\0';
    }

    int n = 0;
    if (cur > 0 && cur < buf_size) {
        buf[cur] = '\0';
        char *start = buf;
        char *nl;
        while (n < max_cmds &&
               (nl = memchr(start, '\n', (size_t)(buf + cur - start))) != NULL) {
            *nl = '\0';
            char *cmdline = trim(start);
            if (*cmdline != '\0') {
                snprintf(cmds[n], MAX_LINE, "%.*s", (int)MAX_LINE - 1, cmdline);
                n++;
            }
            start = nl + 1;
        }
        size_t rem = (size_t)(buf + cur - start);
        if (rem > 0 && start != buf)
            memmove(buf, start, rem);
        cur = rem;
        buf[cur] = '\0';
    }

    size_t pos = 0;
    while (n < max_cmds && chunk && pos < chunk_len) {
        char c = chunk[pos++];
        if (c == '\0') c = ' ';

        if (cur == buf_size) {
            if (c == '\n') {
                cur = 0;
                buf[0] = '\0';
            }
            continue;
        }

        if (c == '\n') {
            buf[cur] = '\0';
            char *cmdline = trim(buf);
            if (*cmdline != '\0') {
                snprintf(cmds[n], MAX_LINE, "%.*s", (int)MAX_LINE - 1, cmdline);
                n++;
            }
            cur = 0;
            buf[0] = '\0';
        } else if (cur < buf_size - 1) {
            buf[cur++] = c;
            buf[cur] = '\0';
        } else {
            if (discarded) *discarded = 1;
            cur = buf_size;
            buf[0] = '\0';
        }
    }

    *buf_len = cur;
    if (chunk_used) *chunk_used = pos;
    return n;
}

/* Single-call streaming parser wrapper retained for fuzz driver compatibility. */
__attribute__((unused))
static int initctl_parse_stream(char *buf, size_t buf_size, size_t *buf_len,
                                const char *chunk, size_t chunk_len,
                                char cmds[][MAX_LINE], int max_cmds,
                                int *discarded)
{
    size_t used = 0;
    int n = initctl_parse_next(buf, buf_size, buf_len, chunk, chunk_len,
                               &used, cmds, max_cmds, discarded);
    if (chunk && used < chunk_len && buf && buf_size >= 2 && buf_len) {
        size_t rem = chunk_len - used;
        size_t cur = *buf_len;
        if (cur < buf_size && rem <= buf_size - 1 - cur) {
            for (size_t k = 0; k < rem; k++) {
                char c = chunk[used + k];
                buf[cur + k] = (c == '\0') ? ' ' : c;
            }
            cur += rem;
            buf[cur] = '\0';
            *buf_len = cur;
        }
    }
    return n;
}



/* ---------- timing helpers (T11/T13) ---------- */
/* Unity phase: implementation lives in ninit_util.c, included here so this
 * stays one translation unit. Convert to a real per-TU build in the final
 * tooling commit (see the split blueprint in the header). */
#include "ninit_util.c"

/* ---------- service state machine (T10) ---------- */
/* Unity phase: implementation lives in ninit_state.c, included here so this
 * stays one translation unit. */
#include "ninit_state.c"

/* ---------- signal handlers ---------- */
/* Unity phase: implementation lives in ninit_signals.c, included here so
 * this stays one translation unit. */
#include "ninit_signals.c"

/* ---------- stdio guards ---------- */
/* Ensure stdin/stdout/stderr (fds 0..2) are occupied before PID 1 opens
   internal control/log fds so dup2()/close() in forked children never
   clobber sync_pipe or stdio descriptors. */
static void ensure_stdio_open(void)
{
    for (int target = 0; target <= 2; target++) {
        if (fcntl(target, F_GETFD) >= 0 || errno != EBADF)
            continue;
        int fd = open("/dev/null", O_RDWR);
        if (fd < 0)
            fd = open("/", O_RDONLY);
        if (fd >= 0 && fd != target) {
            dup2(fd, target);
            if (fd > 2) close(fd);
        }
    }
}

/* Keep internal PID 1 descriptors above fd 2 even if stdio setup failed. */
static int move_fd_above_stdio(int fd, int cloexec)
{
    if (fd < 0 || fd > 2) return fd;
    int nfd = fcntl(fd, cloexec ? F_DUPFD_CLOEXEC : F_DUPFD, 3);
    if (nfd >= 0) {
        close(fd);
        return nfd;
    }
    return fd;
}

/* ---------- mount helpers ---------- */
/* Unity phase: implementation lives in ninit_mount.c, included here so
 * this stays one translation unit. */
#include "ninit_mount.c"

/* ---------- cgroups v2 ---------- */
/* Unity phase: implementation lives in ninit_cgroup.c, included here so this
 * stays one translation unit. */
#include "ninit_cgroup.c"

/* ---------- config parser (FIXED: Robust) ---------- */
/* Unity phase: implementation lives in ninit_config.c, included here so
 * this stays one translation unit. */
#include "ninit_config.c"

/* ---------- dependencies ---------- */
/* Unity phase: implementation lives in ninit_deps.c, included here so
 * this stays one translation unit. */
#include "ninit_deps.c"

/* ---------- process management ---------- */
/* Unity phase: implementation lives in ninit_process.c, included here so
 * this stays one translation unit. */
#include "ninit_process.c"

/* ---------- shutdown ---------- */
static void shutdown_all(int reboot_cmd, int force)
{
    shutting_down = 1;   /* mark shutdown in progress: respawning disabled */

    if (force) {
        init_log("FORCE shutdown (cmd=%d)", reboot_cmd);
        for (int i = 0; i < num_services; i++) {
            /* Probe first (addressing PR #2 review note): service_still_alive()
               cleans up stale pgids from services that exited earlier, preventing
               SIGKILL from targeting recycled process groups.
               Processes escaping their group are still terminated by cgroup.kill. */
            if (service_still_alive(&services[i])) {
                svc_set_state(&services[i], SVC_STATE_STOPPING);
                kill_service_group(&services[i], SIGKILL);
            } else {
                cgroup_kill_service(services[i].name);
            }
            /* T12: the service is stopped: reset its generation counters so a
               future start never inherits this run's crash-loop backoff. */
            reset_respawn_counters(&services[i]);
            cleanup_cgroup(services[i].name);
        }
        if (rescue_shell_pid > 0) kill(rescue_shell_pid, SIGKILL);
        rmdir(CGROUP_BASE);
        reap_zombies(); prepare_filesystems(); sync();
        if (reboot(reboot_cmd) < 0) init_log("reboot(%d) failed: %s", reboot_cmd, strerror(errno));
        while (1) pause();
    }

    init_log("graceful shutdown (cmd=%d)", reboot_cmd);
    if (rescue_shell_pid > 0) kill(rescue_shell_pid, SIGTERM);
    stop_services_gracefully(1);
    if (rescue_shell_pid > 0) kill(rescue_shell_pid, SIGKILL);
    rmdir(CGROUP_BASE);
    prepare_filesystems();
    sync();
    if (reboot(reboot_cmd) < 0) init_log("reboot(%d) failed: %s", reboot_cmd, strerror(errno));
    while (1) pause();
}

/* ---------- setup IPC (FIXED: O_RDWR) ---------- */
/* T8B: O_CLOEXEC mandatory on PID 1 control fds to prevent leaks to child
   services (SANE-06-01). O_RDWR ensures the FIFO always has an active reader. */
static int setup_initctl(void)
{
    mkfifo("/run/initctl", 0600);
    return move_fd_above_stdio(open("/run/initctl", O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW), 1);
}
static int setup_log_fifo(void)
{
    mkfifo("/run/log.fifo", 0600);
    return move_fd_above_stdio(open("/run/log.fifo", O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW), 1);
}

static void initctl_stop_service(const char *name)
{
    int idx = find_service(name);
    if (idx < 0) {
        init_log("initctl: service '%s' not found", name);
        return;
    }
    service_t *svc = &services[idx];
    svc->manual_stop = 1;
    svc->restart_pending = 0;
    svc->need_respawn = 0;
    svc->fork_tries = 0;
    svc->fork_retry_at = 0;
    svc->fork_first_logged = 0;
    svc->stop_t0 = monotonic_ms();
    svc->sigkill_sent = 0;
    if (service_still_alive(svc)) {
        init_log("initctl: stopping service '%s' (pid %d)", svc->name, (int)svc->pid);
        svc_set_state(svc, SVC_STATE_STOPPING);
        kill_service_group(svc, SIGTERM);
    } else {
        svc_set_state(svc, SVC_STATE_STOPPED);
        cgroup_kill_service(svc->name);
        cleanup_cgroup(svc->name);
        init_log("initctl: service '%s' stopped", svc->name);
    }
}

static void initctl_start_service(const char *name)
{
    if (shutting_down || rescue_active) {
        init_log("initctl: cannot start service '%s' in %s mode",
                 name, shutting_down ? "shutdown" : "rescue");
        return;
    }
    int idx = find_service(name);
    if (idx < 0) {
        init_log("initctl: service '%s' not found", name);
        return;
    }
    service_t *svc = &services[idx];
    if (service_still_alive(svc)) {
        init_log("initctl: service '%s' is already running", svc->name);
        return;
    }
    const char *failed_dep = NULL;
    int ret = deps_satisfied(svc, &failed_dep);
    if (ret < 0) {
        init_log("initctl: service '%s' cannot be restarted: dependency '%s' failed", svc->name, failed_dep);
        return;
    }
    if (ret == 0) {
        init_log("initctl: service '%s' cannot be started: dependencies not satisfied", svc->name);
        return;
    }
    svc->manual_stop = 0;
    svc->restart_pending = 0;
    svc->need_respawn = 0;
    svc->fork_tries = 0;
    svc->fork_retry_at = 0;
    svc->fork_first_logged = 0;
    reset_respawn_counters(svc);
    svc_set_state(svc, SVC_STATE_STOPPED);
    init_log("initctl: starting service '%s'", svc->name);
    spawn_service(svc);
}

static void initctl_restart_service(const char *name)
{
    if (shutting_down || rescue_active) {
        init_log("initctl: cannot restart service '%s' in %s mode",
                 name, shutting_down ? "shutdown" : "rescue");
        return;
    }
    int idx = find_service(name);
    if (idx < 0) {
        init_log("initctl: service '%s' not found", name);
        return;
    }
    service_t *svc = &services[idx];
    svc->manual_stop = 0;
    if (service_still_alive(svc)) {
        init_log("initctl: restarting service '%s' (pid %d)", svc->name, (int)svc->pid);
        svc->restart_pending = 1;
        svc->need_respawn = 1;
        svc->stop_t0 = monotonic_ms();
        svc->sigkill_sent = 0;
        svc_set_state(svc, SVC_STATE_STOPPING);
        kill_service_group(svc, SIGTERM);
    } else {
        const char *failed_dep = NULL;
        int ret = deps_satisfied(svc, &failed_dep);
        if (ret < 0) {
            init_log("initctl: service '%s' cannot be restarted: dependency '%s' failed", svc->name, failed_dep);
            return;
        }
        if (ret == 0) {
            init_log("initctl: service '%s' cannot be restarted: dependencies not satisfied", svc->name);
            return;
        }
        svc->restart_pending = 0;
        svc->need_respawn = 0;
        svc->fork_tries = 0;
        svc->fork_retry_at = 0;
        svc->fork_first_logged = 0;
        reset_respawn_counters(svc);
        svc_set_state(svc, SVC_STATE_STOPPED);
        init_log("initctl: starting service '%s'", svc->name);
        spawn_service(svc);
    }
}

static void initctl_status(const char *name)
{
    if (name && *name) {
        int idx = find_service(name);
        if (idx < 0) {
            init_log("initctl: service '%s' not found", name);
            return;
        }
        service_t *svc = &services[idx];
        svc_write_state_file(svc);
        init_log("initctl: status '%s' is %s (pid %d)", svc->name, svc_state_name(svc->state), (int)svc->pid);
    } else {
        for (int i = 0; i < num_services; i++) {
            svc_write_state_file(&services[i]);
            init_log("initctl: status '%s' is %s (pid %d)", services[i].name, svc_state_name(services[i].state), (int)services[i].pid);
        }
    }
}

static void dispatch_initctl_cmd(char *cmd)
{
    init_log("initctl cmd: '%s'", cmd);
    if (!strcmp(cmd, "poweroff")) shutdown_all(RB_POWER_OFF, 0);
    else if (!strcmp(cmd, "reboot")) shutdown_all(RB_AUTOBOOT, 0);
    else if (!strcmp(cmd, "force-poweroff")) shutdown_all(RB_POWER_OFF, 1);
    else if (!strcmp(cmd, "force-reboot")) shutdown_all(RB_AUTOBOOT, 1);
    else if (strncmp(cmd, "stop ", 5) == 0) {
        initctl_stop_service(trim(cmd + 5));
    } else if (!strcmp(cmd, "stop")) {
        init_log("initctl: missing service name for stop");
    } else if (strncmp(cmd, "start ", 6) == 0) {
        initctl_start_service(trim(cmd + 6));
    } else if (!strcmp(cmd, "start")) {
        init_log("initctl: missing service name for start");
    } else if (strncmp(cmd, "restart ", 8) == 0) {
        initctl_restart_service(trim(cmd + 8));
    } else if (!strcmp(cmd, "restart")) {
        init_log("initctl: missing service name for restart");
    } else if (strncmp(cmd, "status ", 7) == 0) {
        initctl_status(trim(cmd + 7));
    } else if (!strcmp(cmd, "status")) {
        initctl_status("");
    } else {
        init_log("initctl: unknown command '%s'", cmd);
    }
}

static void process_initctl(void)
{
    static char ic_buf[MAX_LINE];
    static size_t ic_len = 0;

    if (initctl_fd < 0) return;

    for (int iter = 0; iter < 16; iter++) {
        char chunk[MAX_LINE];
        ssize_t n = read(initctl_fd, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            if (ic_len > 0 && ic_len < sizeof(ic_buf)) {
                for (;;) {
                    char cmds[16][MAX_LINE];
                    int discarded = 0;
                    size_t used = 0;
                    int ncmds = initctl_parse_next(ic_buf, sizeof(ic_buf), &ic_len,
                                                     NULL, 0, &used,
                                                     cmds, 16, &discarded);
                    if (discarded)
                        init_log("initctl: line exceeds %d bytes, discarded", MAX_LINE - 1);
                    if (ncmds <= 0) break;
                    for (int i = 0; i < ncmds; i++)
                        dispatch_initctl_cmd(cmds[i]);
                }
            }
            break;
        }
        if (n == 0) break;

        size_t off = 0;
        while (off < (size_t)n) {
            char cmds[16][MAX_LINE];
            int discarded = 0;
            size_t used = 0;
            int ncmds = initctl_parse_next(ic_buf, sizeof(ic_buf), &ic_len,
                                             chunk + off, (size_t)n - off, &used,
                                             cmds, 16, &discarded);
            if (discarded)
                init_log("initctl: line exceeds %d bytes, discarded", MAX_LINE - 1);
            for (int i = 0; i < ncmds; i++)
                dispatch_initctl_cmd(cmds[i]);
            if (used == 0) break;
            off += used;
        }
    }
}

/* ---------- /etc/fstab ---------- */
#ifndef FSTAB_PATH
#define FSTAB_PATH "/etc/fstab"
#endif

#ifndef MS_LAZYTIME
#define MS_LAZYTIME (1U << 25)   /* kernel >= 4.0; missing in older glibc headers */
#endif

/* Classify fstab options in a single pass (audit SANE-02, expanded
   following PR #2 review):
     1. VFS flags (ro, noatime, lazytime, ...) -> returned as MS_* flags
        for 4th argument of mount(). Inverse counterparts (rw, exec,
        suid, dev, async, atime, diratime) CLEAR opposing bits, and
        "user"/"users"/"owner"/"group" apply mount(8) implied flags —
        all processed left-to-right so later tokens take precedence.
     2. Pure userspace fstab options (_netdev, nofail, x-*, comment=*, ...) ->
        handled by mount(8)/systemd, NOT kernel: logged then ignored,
        never passed along as filesystem data.
     3. "noauto" -> entry is skipped entirely (*skip_reason = SKIP_NOAUTO),
        matching standard `mount -a` boot behavior.
     4. "bind"/"rbind" -> NOT supported: entry skipped with explicit reason
        (*skip_reason = SKIP_BIND) logged by caller.
        Bind mounts change first-column fstab semantics into a source path,
        whereas ninit treats it as a device node/filesystem label; partial
        support leads to silent mount failures.
     5. Other tokens -> filesystem-specific data options (size=, mode=, uid=, ...),
        copied to `data` for 5th argument of mount().
   Flag tokens MUST NOT leak into data buffer: strict filesystem option
   parsers (ext4, tmpfs) reject unknown data options with EINVAL. */
#define SKIP_NONE   0
#define SKIP_NOAUTO 1
#define SKIP_BIND   2
static unsigned long parse_mount_flags(char *opts, char *data, size_t datasz, int *skip_reason)
{
    unsigned long flags = 0;
    char *tok;

    if (data && datasz) data[0] = 0;
    if (skip_reason) *skip_reason = SKIP_NONE;
    if (!opts) return 0;

    /* Tokens processed LEFT TO RIGHT matching mount(8): negating tokens
       clear opposing bits (ro then rw ends up rw), and "user"
       applies implications that can be overridden by subsequent tokens
       (user,exec ends up exec) — PR #2 review items 1 & 2. */
    for (tok = strtok(opts, ","); tok; tok = strtok(NULL, ",")) {
        if (!strcmp(tok, "defaults")) continue;
        else if (!strcmp(tok, "rw"))          flags &= ~(unsigned long)MS_RDONLY;
        else if (!strcmp(tok, "async"))       flags &= ~(unsigned long)MS_SYNCHRONOUS;
        else if (!strcmp(tok, "atime"))       flags &= ~(unsigned long)(MS_NOATIME | MS_RELATIME | MS_STRICTATIME);
        else if (!strcmp(tok, "diratime"))    flags &= ~(unsigned long)MS_NODIRATIME;
        else if (!strcmp(tok, "exec"))        flags &= ~(unsigned long)MS_NOEXEC;
        else if (!strcmp(tok, "suid"))        flags &= ~(unsigned long)MS_NOSUID;
        else if (!strcmp(tok, "dev"))         flags &= ~(unsigned long)MS_NODEV;
        else if (!strcmp(tok, "ro"))          flags |= MS_RDONLY;
        else if (!strcmp(tok, "noexec"))      flags |= MS_NOEXEC;
        else if (!strcmp(tok, "nosuid"))      flags |= MS_NOSUID;
        else if (!strcmp(tok, "nodev"))       flags |= MS_NODEV;
        else if (!strcmp(tok, "sync"))        flags |= MS_SYNCHRONOUS;
        else if (!strcmp(tok, "dirsync"))     flags |= MS_DIRSYNC;
        else if (!strcmp(tok, "remount"))     flags |= MS_REMOUNT;
        else if (!strcmp(tok, "bind"))        flags |= MS_BIND;
        else if (!strcmp(tok, "rbind"))       flags |= MS_BIND | MS_REC;
        else if (!strcmp(tok, "noatime"))     { flags |= MS_NOATIME;     flags &= ~(unsigned long)(MS_RELATIME | MS_STRICTATIME); }
        else if (!strcmp(tok, "relatime"))    { flags |= MS_RELATIME;    flags &= ~(unsigned long)(MS_NOATIME | MS_STRICTATIME); }
        else if (!strcmp(tok, "strictatime")) { flags |= MS_STRICTATIME; flags &= ~(unsigned long)(MS_NOATIME | MS_RELATIME); }
        else if (!strcmp(tok, "nodiratime"))  flags |= MS_NODIRATIME;
        else if (!strcmp(tok, "lazytime"))    flags |= MS_LAZYTIME;
        else if (!strcmp(tok, "user") || !strcmp(tok, "users")) {
            /* mount(8): user/users implies noexec+nosuid+nodev
               (can be overridden by subsequent exec/suid/dev tokens). */
            flags |= MS_NOEXEC | MS_NOSUID | MS_NODEV;
            init_log("fstab: option '%s' applies noexec,nosuid,nodev", tok);
        }
        else if (!strcmp(tok, "owner") || !strcmp(tok, "group")) {
            /* mount(8): owner/group implies nosuid+nodev. */
            flags |= MS_NOSUID | MS_NODEV;
            init_log("fstab: option '%s' applies nosuid,nodev", tok);
        }
        else if (!strcmp(tok, "noauto")) {
            if (skip_reason && *skip_reason == SKIP_NONE) *skip_reason = SKIP_NOAUTO;
        }
        else if (!strcmp(tok, "auto") || !strcmp(tok, "nouser") ||
                 !strcmp(tok, "_netdev") || !strcmp(tok, "nofail") ||
                 !strncmp(tok, "x-", 2) || !strncmp(tok, "comment=", 8)) {
            init_log("fstab: option '%s' is userspace-only, ignored", tok);
        }
        else {
            init_log("fstab: option '%s' is not a flag, passed as data", tok);
            if (data && datasz) {
                if (data[0]) strncat(data, ",", datasz - strlen(data) - 1);
                strncat(data, tok, datasz - strlen(data) - 1);
            }
        }
    }
    /* MS_BIND has no negating token: once bind/rbind (including combinations
       like remount,bind) appears, the entry is unsupported and skipped —
       decided here in the parser so callers skip BEFORE creating mountpoints
       (preventing phantom directories for unmounted entries). */
    if ((flags & MS_BIND) && skip_reason && *skip_reason == SKIP_NONE)
        *skip_reason = SKIP_BIND;
    return flags;
}

/* Create directory and parent hierarchy (mkdir -p), mode 0755 for each
   NEWLY created directory (explicit chmod applied so permissions do not
   depend on inherited PID 1 umask; chmod failure aborts entry).
   Entire path is PRE-SCANNED: "." and ".." components are rejected before
   creating any directories, preventing phantom directories on failure
   (fstab entries must not silently normalize to unexpected paths).
   Existing components must be directories: verified using stat() which
   FOLLOWS symlinks — symlinks to directories are accepted, symlinks to files
   or regular file components are rejected with clear diagnostic logs (without
   this, mkdir EEXIST would pass and mount() would fail with ENOTDIR far from
   the root cause). Path must be absolute and fit in buffer (no silent truncation).
   Returns 0 when mountpoint is ready, -1 if entry should be skipped. */
static int mkdir_p(const char *path)
{
    char buf[MAX_LINE];
    size_t len;

    if (!path) return -1;
    len = strlen(path);
    if (path[0] != '/' || len >= sizeof(buf)) {
        init_log("fstab: mountpoint '%s' invalid (must be absolute, max %zu chars)",
                 path, sizeof(buf) - 1);
        return -1;
    }

    /* Pre-scan components: reject "." / ".." before first mkdir call. */
    for (const char *s = path; *s; ) {
        while (*s == '/') s++;
        const char *e = s;
        while (*e && *e != '/') e++;
        size_t clen = (size_t)(e - s);
        if ((clen == 1 && s[0] == '.') ||
            (clen == 2 && s[0] == '.' && s[1] == '.')) {
            init_log("fstab: mountpoint '%s' contains component '%.*s', rejected",
                     path, (int)clen, s);
            return -1;
        }
        s = e;
    }

    memcpy(buf, path, len + 1);

    /* Iterate component-by-component; empty segments (double slashes,
       trailing slash, and "/" itself) resolve to existing directories
       and pass via EEXIST + stat check below. */
    for (char *p = buf + 1; ; p++) {
        if (*p != '/' && *p != '\0') continue;
        char save = *p;
        *p = '\0';
        if (mkdir(buf, 0755) == 0) {
            if (chmod(buf, 0755) < 0) {
                init_log("fstab: chmod '%s' failed: %s", buf, strerror(errno));
                return -1;
            }
        } else if (errno == EEXIST) {
            struct stat st;
            if (stat(buf, &st) < 0) {
                init_log("fstab: stat '%s' failed: %s", buf, strerror(errno));
                return -1;
            }
            if (!S_ISDIR(st.st_mode)) {
                init_log("fstab: component '%s' of mountpoint '%s' is not a directory", buf, path);
                return -1;
            }
        } else {
            init_log("fstab: mkdir '%s' failed: %s", buf, strerror(errno));
            return -1;
        }
        *p = save;
        if (save == '\0') break;
    }
    return 0;
}

/* Decode octal escape sequences in fstab in-place, following getmntent(3)/mount(8):
   backslash followed by EXACTLY three octal digits (\040 space, \011 tab, \012
   newline, \134 backslash, and other \ooo) decodes to a single byte; other
   sequences are left intact. Decoded output is never longer than input,
   making in-place transformation safe. Applied to device and mountpoint fields
   BEFORE other validations (mkdir_p pre-scan, duplicate check), ensuring all
   checks operate on true paths — e.g. \056\056 decoding to ".." is still caught
   by mkdir_p pre-scan. Without decoding (finding PR3-C1), paths with spaces
   created literal directories like "spa\040ce", deviating silently from mount -a.
   Options field is NOT decoded: tokens are comma-separated by parse_mount_flags(),
   and decoded commas (\054) would alter token boundary semantics; spaces in paths
   live in device/mountpoint. */
static void unescape_fstab_field(char *s)
{
    char *r = s, *w = s;
    while (*r) {
        if (r[0] == '\\' && r[1] >= '0' && r[1] <= '7' &&
            r[2] >= '0' && r[2] <= '7' && r[3] >= '0' && r[3] <= '7') {
            unsigned int val = (unsigned int)((r[1] - '0') * 64 + (r[2] - '0') * 8 + (r[3] - '0'));
            if (val > 0 && val <= 255) {
                *w++ = (char)val;
                r += 4;
            } else {
                *w++ = *r++;
            }
        } else {
            *w++ = *r++;
        }
    }
    *w = '\0';
}

/* Two mountpoints are identical if equivalent after collapsing consecutive '/'
   and stripping trailing slashes ("/mnt//x/" and "/mnt/x" are identical;
   "///" and "/" are both "/"). Used for mount_fstab duplicate checking
   and '/' guard. */
static int same_mountpoint(const char *a, const char *b)
{
    if (!a || !b) return 0;
    size_t ia = 0, ib = 0;
    size_t la = strlen(a), lb = strlen(b);

    while (la > 1 && a[la - 1] == '/') la--;
    while (lb > 1 && b[lb - 1] == '/') lb--;

    while (ia < la && ib < lb) {
        if (a[ia] != b[ib]) return 0;
        if (a[ia] == '/') {
            while (ia < la && a[ia] == '/') ia++;
            while (ib < lb && b[ib] == '/') ib++;
        } else {
            ia++;
            ib++;
        }
    }
    return ia == la && ib == lb;
}

/* Format: <device> <mountpoint> <fstype> <options> [dump] [pass]; '#' lines ignored */
static void mount_fstab(void)
{
    FILE *f = fopen(FSTAB_PATH, "r");
    if (!f) {
        init_log("fstab: %s does not exist, skipped", FSTAB_PATH);
        return;
    }

    /* Mountpoints ALREADY successfully mounted by an earlier entry during
       this pass (finding PR3-C2): mount(2) silently stacks duplicate mounts,
       where top mount options shadow underlying protections (nosuid lost
       without warning). Duplicate entries are now skipped and logged. Only
       SUCCESSFUL mounts are tracked, ensuring first-entry failures do not
       prevent subsequent valid entries from mounting to the same mountpoint.
       This tracking is also used by prepare_filesystems() at shutdown (T8E). */
    /* g_seen_mnt/g_seen_cnt defined at file scope (T8E). */

    char line[MAX_LINE];
    int overlong = 0, has_nul = 0;
    while (read_line_checked(f, line, sizeof(line), &overlong, &has_nul)) {
        if (overlong) {
            init_log("fstab: line exceeds MAX_LINE (%d), skipped", MAX_LINE);
            continue;
        }
        if (has_nul) {
            init_log("fstab: embedded NUL byte in line, skipped");
            continue;
        }
        line[strcspn(line, "\r\n")] = 0;
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == 0) continue;

        char raw_line[MAX_LINE];
        snprintf(raw_line, sizeof(raw_line), "%s", p);
        char *dev  = strtok(p, " \t");
        char *mnt  = strtok(NULL, " \t");
        char *type = strtok(NULL, " \t");
        char *opts = strtok(NULL, " \t");

        if (!dev || !mnt || !type) {
            init_log("fstab: incomplete line: '%s'", raw_line);
            continue;
        }

        /* Octal escapes decoded prior to any subsequent processing (see
           unescape_fstab_field): logs, mkdir, duplicate checks, and mount()
           all observe true filesystem paths. */
        unescape_fstab_field(dev);
        unescape_fstab_field(mnt);

        /* Options parsed ONCE by parse_mount_flags() from a string copy
           (strtok modifies original string in-place): flag tokens become MS_*
           flags (arg 4) and non-flag tokens become filesystem-specific data
           (arg 5). Flag tokens MUST NOT leak into data — strict option parsers
           (ext4/tmpfs) reject unknown data options with EINVAL (audit SANE-02). */
        char flagbuf[MAX_LINE];
        char databuf[MAX_LINE] = "";
        snprintf(flagbuf, sizeof(flagbuf), "%s", opts ? opts : "");
        int skip_reason = SKIP_NONE;
        unsigned long flags = parse_mount_flags(flagbuf, databuf, sizeof(databuf), &skip_reason);
        /* Skip decisions determined by parser and evaluated here,
           BEFORE mountpoints are created: skipped entries do not leave
           phantom directories on rootfs. */
        if (skip_reason == SKIP_NOAUTO) {
            init_log("fstab: %s -> %s skipped (noauto option)", dev, mnt);
            continue;
        }
        if (skip_reason == SKIP_BIND) {
            init_log("fstab: %s -> %s skipped (bind/rbind not supported)", dev, mnt);
            continue;
        }

        /* Duplicate check runs after parser skip decision, before mkdir:
           skipped entries do not leave phantom directories, identical to
           noauto/bind handling. */
        int is_dup = 0;
        for (int i = 0; i < g_seen_cnt; i++)
            if (same_mountpoint(g_seen_mnt[i], mnt)) { is_dup = 1; break; }
        if (is_dup) {
            init_log("fstab: %s -> %s skipped (duplicate mountpoint, already mounted by previous entry)", dev, mnt);
            continue;
        }

        if (mkdir_p(mnt) < 0) {
            init_log("fstab: %s -> %s skipped (mountpoint could not be prepared)", dev, mnt);
            continue;
        }
        if (mount(dev, mnt, type, flags, databuf[0] ? databuf : NULL) < 0)
            init_log("fstab: mount %s -> %s (%s) [data: %s] failed: %s", dev, mnt, type,
                     databuf[0] ? databuf : "-", strerror(errno));
        else {
            init_log("fstab: mount %s -> %s (%s) [data: %s] ok", dev, mnt, type,
                     databuf[0] ? databuf : "-");
            /* Never record "/" (or "///" normalizing to "/") in g_seen_mnt[],
               otherwise prepare_filesystems() would call umount2("/", MNT_DETACH). */
            if (!same_mountpoint(mnt, "/") && g_seen_cnt < MAX_SEEN_MNT)
                snprintf(g_seen_mnt[g_seen_cnt++], MAX_LINE, "%s", mnt);
        }
    }
    fclose(f);
}

/* ---------- supervised rescue mode (T15) ----------
   The sole fallback path when init cannot proceed with normal boot.

   PID 1 IS NEVER ALLOWED TO EXIT. An exited PID 1 makes the kernel panic
   ("Attempted to kill init!"), so the emergency shell is a SUPERVISED CHILD,
   not a replacement for PID 1. The old implementation execl()'d /bin/sh over
   PID 1, which made every rescue path a panic path: operator `exit`/Ctrl-D,
   a shell killed by OOM, or /bin/sh missing from the rootfs (execl fails ->
   _exit(1)) all killed PID 1.

   Requirements kept from the execl era, now enforced in the CHILD:
     1. PID 1's ppoll mask (SIGINT/SIGTERM/SIGCHLD/SIGUSR1/SIGUSR2) must be
        cleared for the shell, otherwise Ctrl+C never reaches the emergency
        shell. PID 1 itself keeps the mask: its event loop unblocks signals
        only for the duration of ppoll().
     2. SIGPIPE/SIGCHLD are reset to SIG_DFL in the child: PID 1 ignores
        SIGPIPE, and an inherited SIG_IGN breaks standard pipeline tools
        (yes | head -n 1).
     3. PID 1 keeps /run/initctl open (O_CLOEXEC keeps it out of the child), so
        a supervised rescue can still power the machine off cleanly.
     4. If the shell cannot run at all, PID 1 logs FATAL and parks in the rescue
        loop - it never _exit()s.

   enter_rescue_mode() and rescue_loop() never return. */

static int       rescue_spawns    = 0;   /* spawn attempts (successful forks) */
static long long rescue_spawn_ms  = 0;   /* monotonic_ms() of the last spawn */
#define MAX_RESCUE_RESPAWN         3
#define RESCUE_RESPAWN_COOLDOWN_MS 2000
#ifndef RESCUE_STABLE_MS
#ifdef NINIT_TESTING
#define RESCUE_STABLE_MS           2000
#else
#define RESCUE_STABLE_MS           10000
#endif
#endif

/* Rescue mode can be entered BEFORE main() opens the control fds (a config
   parse failure happens earlier), so open them here: without /run/initctl the
   supervised rescue has no clean way to power the machine off (T15). */
static void ensure_rescue_fds(void)
{
    ensure_stdio_open();
    if (initctl_fd < 0)    initctl_fd    = setup_initctl();
    if (g_log_fifo_fd < 0) g_log_fifo_fd = setup_log_fifo();
}

/* Best-effort console setup for the shell CHILD. Everything here is fail-open:
   a namespace test has no /dev/console at all and the shell must still run
   (only job control is lost), so no failure here may abort the rescue. */
static void attach_console_ctty(void)
{
    int fd = open("/dev/console", O_RDWR | O_NOCTTY);
    if (fd < 0) return;                     /* no console: nothing to attach */
    if (isatty(fd)) {
        if (ioctl(fd, TIOCSCTTY, 1) < 0)
            { /* not fatal: the shell runs without job control */ }
        if (tcsetpgrp(fd, getpgrp()) < 0)
            { /* not fatal: the shell is not the foreground group */ }
        /* Fill in ONLY descriptors that are not valid yet. An inherited stdin
           must be preserved: if it is a /dev/null, a pipe or a script, the
           shell has to read THAT (and hit EOF on it) instead of turning
           interactive on the console and ignoring its real input. */
        for (int f = 0; f < 3; f++) {
            if (f == fd) continue;
            if (fcntl(f, F_GETFD) < 0 && errno == EBADF) dup2(fd, f);
        }
    }
    if (fd > 2) close(fd);
}

/* fork() + exec the supervised rescue shell. The child reports its own failures
   through /dev/kmsg (it must not depend on stdio) and exits; the parent counts
   the attempt either way and keeps running. */
static void spawn_rescue_shell(void)
{
    pid_t pid = fork();

    if (pid < 0) {
        init_log("rescue: fork() for the rescue shell failed: %s", strerror(errno));
        rescue_shell_pid = -1;
        rescue_spawns++;
        rescue_spawn_ms  = monotonic_ms();
        return;
    }

    if (pid == 0) {
        if (initctl_fd > 2)    close(initctl_fd);
        if (g_log_fifo_fd > 2) close(g_log_fifo_fd);
        if (log_file_fd > 2)   close(log_file_fd);

        setsid();                 /* own session: the shell is a session leader */
        attach_console_ctty();    /* controlling tty for Ctrl-C (best effort) */

        sigset_t empty;
        sigemptyset(&empty);
        if (sigprocmask(SIG_SETMASK, &empty, NULL) < 0) {
            /* Fail-closed for the CHILD only: a shell with PID 1's ppoll mask
               cannot be interrupted. PID 1 stays alive either way. */
            int kfd = open("/dev/kmsg", O_WRONLY);
            if (kfd >= 0) {
                dprintf(kfd, "ninit: rescue shell: sigprocmask failed: %s\n", strerror(errno));
                close(kfd);
            }
            _exit(126);
        }
        signal(SIGPIPE, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);

        execl("/bin/sh", "sh", (char *)NULL);

        /* /bin/sh missing/broken: report it without relying on stdio, then exit.
           The parent sees a fast exit and never exits itself (no kernel panic). */
        int kfd = open("/dev/kmsg", O_WRONLY);
        if (kfd >= 0) {
            dprintf(kfd, "ninit: FATAL: execl /bin/sh failed: %s\n", strerror(errno));
            close(kfd);
        }
        _exit(127);
    }

    rescue_shell_pid = pid;
    rescue_spawns++;
    rescue_spawn_ms  = monotonic_ms();
    init_log("rescue shell started (pid %d)", (int)pid);
}

/* Rescue event loop. PID 1 stays in control: it serves /run/initctl
   (poweroff/reboot/force-*), drains the service log fifo, reaps the shell and
   respawns it with a bounded budget, then parks - alive - if the shell is
   unusable. Never returns. */
static void rescue_loop(void)
{
    struct pollfd fds[2];
    int nfds = 0;
    int exhausted = 0;

    if (initctl_fd >= 0) {
        fds[nfds].fd = initctl_fd; fds[nfds].events = POLLIN; nfds++;
    } else init_log("Warning: rescue initctl_fd invalid");
    if (g_log_fifo_fd >= 0) {
        fds[nfds].fd = g_log_fifo_fd; fds[nfds].events = POLLIN; nfds++;
    } else init_log("Warning: rescue log_fifo_fd invalid");

    for (;;) {
        if (!exhausted && rescue_shell_pid <= 0) {
            if (rescue_spawns < MAX_RESCUE_RESPAWN) {
                if (monotonic_ms() - rescue_spawn_ms >= RESCUE_RESPAWN_COOLDOWN_MS) {
                    if (rescue_spawns > 0)
                        init_log("rescue shell exited; respawning (%d/%d)",
                                 rescue_spawns + 1, MAX_RESCUE_RESPAWN);
                    spawn_rescue_shell();
                }
                /* else: still cooling down - the 500 ms poll below waits */
            } else {
                /* Shell unusable: PID 1 must NOT _exit() (kernel panic). Park in
                   this loop, keep serving initctl so the operator can still ask
                   for a clean shutdown, and say exactly that. */
                init_log("FATAL: rescue shell unavailable after %d attempts (PID 1 stays alive; poweroff via /run/initctl)",
                         rescue_spawns);
                exhausted = 1;
            }
        }

        /* 500 ms: responsive enough for initctl, never a busy spin. The mask
           argument keeps signals unblocked inside ppoll, so SIGTERM/SIGINT/
           SIGCHLD are all handled right here. */
        struct timespec ts;
        ts.tv_sec = 0;
        ts.tv_nsec = 500 * 1000 * 1000;
        sigset_t unblock_all;
        sigemptyset(&unblock_all);
        int ret = ppoll(fds, (nfds_t)nfds, &ts, &unblock_all);
        if (ret < 0 && errno != EINTR)
            init_log("rescue: ppoll error: %s", strerror(errno));

        if (sigterm_flag) { sigterm_flag = 0; shutdown_all(RB_POWER_OFF, 0); }
        if (sigusr1_flag) { sigusr1_flag = 0; shutdown_all(RB_POWER_OFF, 1); }
        if (sigusr2_flag) { sigusr2_flag = 0; shutdown_all(RB_AUTOBOOT,   1); }
        if (sigint_flag) {
            /* Ctrl-C belongs to the emergency shell now: forward it instead of
               rebooting PID 1. PID 1 itself stays alive either way. */
            sigint_flag = 0;
            if (rescue_shell_pid > 0) kill(rescue_shell_pid, SIGINT);
        }
        if (sigchld_flag) {
            /* WNOHANG + loop: a blocking waitpid() here would freeze the rescue
               event loop and no initctl command would ever be served. */
            sigchld_flag = 0;
            int status;
            pid_t p;
            while ((p = waitpid(-1, &status, WNOHANG)) > 0) {
                if (p == rescue_shell_pid) {
                    init_log("rescue shell exit status=0x%x", status);
                    if (monotonic_ms() - rescue_spawn_ms >= RESCUE_STABLE_MS) {
                        rescue_spawns = 0;
                        init_log("rescue shell ran >= %ds, respawn budget reset",
                                 RESCUE_STABLE_MS / 1000);
                    }
                    rescue_shell_pid = -1;
                } else {
                    reap_service_exit(p, status);
                }
            }
        }

        for (int i = 0; i < nfds; i++) {
            if (!(fds[i].revents & POLLIN)) continue;

            if (fds[i].fd == initctl_fd) {
                process_initctl();
            } else if (fds[i].fd == g_log_fifo_fd) {
                drain_log_fifo();
            }
        }
    }
}

static void enter_rescue_mode(const char *reason)
{
    if (rescue_active) return;   /* idempotent: never re-enter the rescue loop */
    rescue_active = 1;

    if (reason) init_log("%s", reason);
    init_log("Entering rescue mode (shell).");

    /* Control fds BEFORE supervision: rescue is often entered before main()
       opened them, and a supervised rescue without /run/initctl could not be
       powered off cleanly. They stay open in PID 1 (O_CLOEXEC already keeps
       them out of the shell child), so the old pre-exec close() block is gone. */
    ensure_rescue_fds();

    rescue_loop();   /* never returns */
}

/* Transition to supervised rescue mode if any critical service flagged with
   :on_fail=rescue reached SVC_STATE_FAILED (exit != 0, fork fail, or timeout). */
static void check_rescue_on_fail(void)
{
    if (shutting_down) return;
    for (int i = 0; i < num_services; i++) {
        if (services[i].on_fail_rescue && services[i].state == SVC_STATE_FAILED) {
            drain_log_fifo();
            cancel_dependents();
            stop_services_gracefully(0);
            drain_log_fifo();
            char reason[256];
            snprintf(reason, sizeof(reason),
                     "FATAL: service '%.127s' failed (on_fail=rescue)",
                     services[i].name);
            enter_rescue_mode(reason);
        }
    }
}

/* ---------- main ---------- */
int main(int argc, char **argv)
{
    if (getpid() != 1) {
        fprintf(stderr, "ninit must be run as PID 1\n");
        return 1;
    }
    umask(022);
    ensure_stdio_open();

    sigset_t block, orig;
    sigemptyset(&block);
    sigaddset(&block, SIGCHLD); sigaddset(&block, SIGTERM); sigaddset(&block, SIGINT);
    sigaddset(&block, SIGUSR1); sigaddset(&block, SIGUSR2);
    sigprocmask(SIG_BLOCK, &block, &orig);
    sigemptyset(&orig);   /* force ppoll to unblock ALL signals (including inherited mask) */

    struct sigaction sa; memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigchld; sigaction(SIGCHLD, &sa, NULL);
    sa.sa_handler = on_sigterm; sigaction(SIGTERM, &sa, NULL);
    sa.sa_handler = on_sigint;  sigaction(SIGINT,  &sa, NULL);
    sa.sa_handler = on_sigusr1; sigaction(SIGUSR1, &sa, NULL);
    sa.sa_handler = on_sigusr2; sigaction(SIGUSR2, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    setup_pseudo_fs();
    ensure_stdio_open();
    mount_fstab();
    
    log_file_fd = move_fd_above_stdio(
        open("/var/log/ninit.log", O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644), 1);
    init_log("=== ninit start (PID 1) v1.2.0 ===");

    set_hostname();

    /* Without a valid readable config, boot has no blueprint; never
       proceed with zero services and claim "ready". */
    const char *conf = (argc > 1) ? argv[1] : "/etc/init.conf";
    if (parse_config(conf) < 0)
        enter_rescue_mode("Config failed to read/parse!");

    /* T16: a config that READS fine but registers zero services is just as
       blueprint-less as a missing one. Previously this booted into the main
       loop with no services and no shell, leaving a HALF-DEAD system the
       operator could not even log into. Every rejected entry (malformed lines,
       duplicate/over-long/service-name errors) lands here too. */
    if (num_services == 0)
        enter_rescue_mode("No services configured or all entries rejected!");

    /* Invoked immediately after parse_config(): dependencies must point to valid
       services. If any are missing, system hands control to rescue shell. */
    if (validate_dependencies() < 0)
        enter_rescue_mode("Invalid dependencies!");

    /* Invoke topological sort; if -1 (cycle detected), abort and enter rescue */
    if (num_services > 0 && sort_services() < 0)
        enter_rescue_mode("Cycle detected!");

    initctl_fd = setup_initctl();
    int log_fifo_fd = setup_log_fifo();
    g_log_fifo_fd = log_fifo_fd;

    spawn_eligible_services();
    check_rescue_on_fail();

    init_log("main loop ready");

    /* Dynamically configure fds array */
    struct pollfd fds[2];
    int nfds = 0;
    
    if (initctl_fd >= 0) {
        fds[nfds].fd = initctl_fd; 
        fds[nfds].events = POLLIN; 
        nfds++;
    } else init_log("Warning: initctl_fd invalid");

    if (log_fifo_fd >= 0) {
        fds[nfds].fd = log_fifo_fd; 
        fds[nfds].events = POLLIN; 
        nfds++;
    } else init_log("Warning: log_fifo_fd invalid");

    for (;;) {
        /* Dynamically configure nfds, ppoll using orig mask.
           Housekeeping timeout: 100 ms if respawn pending, or
           1 second if once service running (so enforce_once_timeout()
           executes without waiting for signals). */
        struct timespec ts;
        struct timespec *pto = compute_poll_timeout(&ts);

        int ret = ppoll(fds, (nfds_t)nfds, pto, &orig);
        int perr = errno;   /* capture immediately: errno easily modified by subsequent calls */
        if (ret < 0 && perr != EINTR) {
            init_log("ppoll error: %s", strerror(perr));
            usleep(100000); /* 100ms throttle to prevent log flooding on repeated errors */
            continue;
        }

        /* 1. Check Signals: shutdown is PRIORITIZED before reap_zombies()/respawn,
           ensuring SIGTERM arriving alongside SIGCHLD is handled immediately. */
        if (sigterm_flag) { sigterm_flag = 0; shutdown_all(RB_POWER_OFF, 0); }
        if (sigint_flag ) { sigint_flag  = 0; shutdown_all(RB_AUTOBOOT,   0); }
        if (sigusr1_flag) { sigusr1_flag = 0; shutdown_all(RB_POWER_OFF, 1); }
        if (sigusr2_flag) { sigusr2_flag = 0; shutdown_all(RB_AUTOBOOT,   1); }
        if (sigchld_flag) {
            sigchld_flag = 0;
            reap_zombies();
            check_rescue_on_fail();
            spawn_eligible_services();
            check_rescue_on_fail();
        }

        /* 2. Check active file descriptors */
        for (int i = 0; i < nfds; i++) {
            if (!(fds[i].revents & POLLIN)) continue;

            if (fds[i].fd == initctl_fd) {
                process_initctl();
            }
            else if (fds[i].fd == log_fifo_fd) {
                drain_log_fifo();
            }
        }

        /* End of loop: once service timeout housekeeping, followed by processing
           services with pending respawns. Also triggered on ppoll timeout
           (ret == 0) -> timer-driven respawn without blocking sleep(). */
        enforce_once_timeout();
        check_rescue_on_fail();
        enforce_stop_timeout();
        respawn_services();
        check_rescue_on_fail();
        spawn_eligible_services();
        check_rescue_on_fail();
    }
    return 0;
}
