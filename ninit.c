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
/* Unity phase: implementation lives in ninit_shutdown.c, included here so
 * this stays one translation unit. */
#include "ninit_shutdown.c"

/* ---------- setup IPC (FIXED: O_RDWR) ---------- */
/* Unity phase: implementation lives in ninit_ipc.c, included here so
 * this stays one translation unit. */
#include "ninit_ipc.c"

/* ---------- /etc/fstab ---------- */
/* Unity phase: implementation lives in ninit_fstab.c, included here so
 * this stays one translation unit. */
#include "ninit_fstab.c"

/* ---------- supervised rescue mode (T15) ---------- */
/* Unity phase: implementation lives in ninit_rescue.c, included here so
 * this stays one translation unit. */
#include "ninit_rescue.c"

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
