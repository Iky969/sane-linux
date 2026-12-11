/*
 * ninit_ipc.c -- /run/initctl FIFO setup and command dispatch
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* ---------- setup IPC (FIXED: O_RDWR) ---------- */
/* T8B: O_CLOEXEC mandatory on PID 1 control fds to prevent leaks to child
   services (SANE-06-01). O_RDWR ensures the FIFO always has an active reader.

   A pre-existing path is not trusted just because open() succeeds: poll() on a
   regular file is ALWAYS ready, so the event loop would spin at 100% CPU and
   the file contents would be parsed as commands. Only a FIFO owned by this
   process is accepted; its documented 0600 mode is enforced even when it was
   created earlier (mkfifo() only applies the mode at creation, minus umask). */
static int setup_control_fifo(const char *path)
{
    struct stat st;
    int fd;

    if (mkfifo(path, 0600) < 0 && errno != EEXIST) {
        init_log("Warning: mkfifo %s failed: %s", path, strerror(errno));
        return -1;
    }
    fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        init_log("Warning: open %s failed: %s", path, strerror(errno));
        return -1;
    }
    if (fstat(fd, &st) < 0 || !S_ISFIFO(st.st_mode) || st.st_uid != geteuid()) {
        init_log("Warning: %s is not a trusted FIFO, refusing to use it", path);
        close(fd);
        return -1;
    }
    if (fchmod(fd, 0600) < 0) {
        init_log("Warning: fchmod %s failed: %s", path, strerror(errno));
        close(fd);
        return -1;
    }
    return move_fd_above_stdio(fd, 1);
}
static int setup_initctl(void)
{
    return setup_control_fifo("/run/initctl");
}
static int setup_log_fifo(void)
{
    return setup_control_fifo("/run/log.fifo");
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
