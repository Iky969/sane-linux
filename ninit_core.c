/*
 * ninit_core.c - core configuration, service types, and shared state
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

#ifndef MAX_SERVICES
#define MAX_SERVICES    64
#endif
#ifndef MAX_LINE
#define MAX_LINE        1024
#endif
#ifndef RESPAWN_DELAY
#define RESPAWN_DELAY   2
#endif
#ifndef MAX_SPAWN_RETRY
#define MAX_SPAWN_RETRY 3   /* maximum fork() retries for once services */
#endif
#ifndef ONCE_START_TIMEOUT
#define ONCE_START_TIMEOUT 30  /* maximum runtime (seconds) for once services */
#endif
#ifndef CRASH_LIMIT
#define CRASH_LIMIT        5   /* consecutive crashes before respawn is aborted */
#endif
#ifndef BACKOFF_MAX
#define BACKOFF_MAX        32  /* upper bound for exponential respawn backoff (seconds) */
#endif
#ifndef STABLE_RUNTIME
#define STABLE_RUNTIME     10  /* seconds of stable runtime before backoff is reset */
#endif
#ifndef SIGTERM_GRACE_SECS
#define SIGTERM_GRACE_SECS 5   /* T13: default SIGTERM -> SIGKILL grace window (seconds) */
#endif
#ifndef SPAWN_RETRY_BASE_MS
#define SPAWN_RETRY_BASE_MS 100 /* T11: fork() EAGAIN backoff base: 100/200/400 ms */
#endif

/* Global init log file: one shared sink for PID 1 messages and every service
   forwarded from /run/log.fifo. The size cap is global on purpose -- the FIFO
   is shared and carries no service identity, so per-service throttling would
   be guesswork. On reaching the cap the file is rotated to "<path>.1". */
#ifndef LOG_FILE_PATH
#define LOG_FILE_PATH "/var/log/ninit.log"
#endif
#ifndef LOG_FILE_MAX_BYTES
#define LOG_FILE_MAX_BYTES (1024 * 1024)
#endif

/* T8D: delay after the Nth consecutive crash. The first crash keeps the base
   RESPAWN_DELAY (2s); each later crash doubles the delay up to BACKOFF_MAX:
   2, 4, 8, 16, 32, 32, ... Keeping this pure makes the contract unit-testable
   without waiting for a real crash loop. */
static int respawn_backoff_seconds(int crash_count)
{
    int delay = RESPAWN_DELAY;

    if (delay > BACKOFF_MAX)
        delay = BACKOFF_MAX;
    if (crash_count > 1) {
        int doublings = crash_count - 1;
        while (doublings-- > 0 && delay < BACKOFF_MAX)
            delay *= 2;
    }
    /* A custom RESPAWN_DELAY need not divide BACKOFF_MAX exactly (for
       example 20 -> 40 with a cap of 32), so clamp after doubling too. */
    if (delay > BACKOFF_MAX)
        delay = BACKOFF_MAX;
    return delay;
}

/* Service lifecycle states (T10). The numeric values are part of the internal
   contract of svc_transition_allowed(); the relative order of the pre-existing
   states (STOPPED < RUNNING < DONE < FAILED) is preserved while STARTING (= 1)
   and STOPPING (= 3) are inserted at their canonical positions.
   Every write to service_t.state goes through svc_set_state(). */
typedef enum {
    SVC_STATE_STOPPED  = 0,   /* idle: never started, stopped, or waiting to respawn */
    SVC_STATE_STARTING = 1,   /* spawn sequence in progress (fork / retry backoff) */
    SVC_STATE_RUNNING  = 2,   /* spawned and tracked via pid/pgid */
    SVC_STATE_STOPPING = 3,   /* stop requested: SIGTERM sent, grace window running */
    SVC_STATE_DONE     = 4,   /* once service finished with exit status 0 */
    SVC_STATE_FAILED   = 5    /* terminal: spawn, exit, timeout, or dependency failure */
} svc_state_t;

typedef struct {
    char        name[128];
    char        cmd[512];
    pid_t       pid;
    pid_t       pgid;           /* service process group: child calls setsid() so
                                   pgid == pid at spawn. INTENTIONALLY not cleared when
                                   the leader exits — the group may outlive its
                                   leader (audit SANE-01). */
    int         respawn;
    int         need_respawn;   /* 1 = waiting for RESPAWN_DELAY window (without blocking loop) */
    int         spawn_tries;    /* consecutive fork() failures; reset to 0 on successful spawn */
    int         cgroup_fail_open; /* 1 = cgroup setup failed, orphan cleanup via kill(-pgid) */
    long long   last_start;     /* last spawn monotonic_ms() (once timeout & respawn backoff) */
    int         crash_count;    /* consecutive crashes during respawn (start-limit) */
    int         respawn_delay;  /* current respawn delay (seconds, exponential backoff) */
    int         timeout;        /* timeout for once service (seconds); default ONCE_START_TIMEOUT; 0 = disabled */
    char        deps_str[256];
    svc_state_t state;
    int         grace;          /* T13: SIGTERM grace seconds (:grace=N), default SIGTERM_GRACE_SECS */
    int         sigkill_sent;   /* T13: 1 = SIGKILL already escalated (log/report once) */
    int         fork_tries;     /* T11: EAGAIN retries used in the current start episode */
    long long   fork_retry_at;  /* T11: monotonic ms deadline of the next fork() retry; 0 = due/none */
    int         fork_first_logged; /* T11: 1 = "fork <name>: <errno>" logged for this episode */
    char        memory_max[64];
    char        cpu_max[64];
    char        pids_max[64];
    uid_t       uid;            /* FEAT-62: privilege dropping */
    gid_t       gid;
    char        acct[MAX_LINE]; /* canonical account name selected at parse time */
    int         need_drop;
    int         manual_stop;    /* FEAT-63: manually stopped via initctl */
    int         restart_pending;/* FEAT-63: restart requested via initctl */
    int         on_fail_rescue; /* 1 = enter supervised rescue shell on SVC_STATE_FAILED */
    long long   stop_t0;
} service_t;

static service_t services[MAX_SERVICES];
static int num_services = 0;

static int find_service(const char *name);
static void enable_cgroup_subtree(const char *path);
static void cgroup_kill_service(const char *name);
static void kill_service_group(const service_t *svc, int sig);
static int service_still_alive(service_t *svc);

static volatile sig_atomic_t sigchld_flag  = 0;
static volatile sig_atomic_t sigterm_flag  = 0;
static volatile sig_atomic_t sigint_flag   = 0;
static volatile sig_atomic_t sigusr1_flag  = 0;
static volatile sig_atomic_t sigusr2_flag  = 0;

static int log_file_fd = -1;
static long long log_file_bytes = 0; /* bytes in log_file_fd since (re)open */
static int log_file_rotating = 0;    /* reentrancy guard for rotation */
static int g_log_fifo_fd = -1;  /* read end of /run/log.fifo; also used during shutdown */
static int initctl_fd = -1;     /* /run/initctl fd; closed before exec */
static int shutting_down = 0;   /* 1 = shutdown in progress: do not respawn services */
static int rescue_active = 0;   /* 1 = rescue shell active: gate service start/restart */
static pid_t rescue_shell_pid = -1;

/* fstab mountpoints successfully mounted by mount_fstab(); used by
   shutdown_all() to unmount before reboot (T8E). */
#define MAX_SEEN_MNT 64
static char g_seen_mnt[MAX_SEEN_MNT][MAX_LINE];
static int  g_seen_cnt = 0;
