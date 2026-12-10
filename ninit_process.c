/*
 * ninit_process.c -- service spawning, reaping, respawn timers, and cleanup
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* ---------- process management ----------
   Explicit service environment: a service must never inherit PID 1's
   environment. PID 1 is started by the kernel/bootloader with an
   attacker-influenced environment, and variables such as LD_PRELOAD, ENV or
   BASH_ENV turn every exec into code execution. Build a minimal environment
   instead: HOME/USER/LOGNAME follow the account the service actually runs as
   (never a hardcoded root identity for a dropped service), PATH is fixed and
   TERM is only passed through when it is a plain token.

   acct/home are resolved by the caller BEFORE dropping privileges: reopening
   /etc/passwd as the service uid could fail on a root-only identity file and
   turn a valid configuration into exit 126. */
static void exec_service_child(const service_t *svc, const char *acct, const char *home)
{
    const char *term = getenv("TERM");
    if (!term || !*term || strlen(term) > 32 ||
        strspn(term, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
            != strlen(term))
        term = "linux";

    char path_env[]    = "PATH=/usr/sbin:/usr/bin:/sbin:/bin";
    char home_env[MAX_LINE + 8];
    char user_env[MAX_LINE + 8];
    char logname_env[MAX_LINE + 8];
    char term_env[64];
    snprintf(home_env, sizeof(home_env), "HOME=%s", home);
    snprintf(user_env, sizeof(user_env), "USER=%s", acct);
    snprintf(logname_env, sizeof(logname_env), "LOGNAME=%s", acct);
    snprintf(term_env, sizeof(term_env), "TERM=%s", term);

    char *envp[] = { path_env, home_env, user_env, logname_env, term_env, NULL };
    execle("/bin/sh", "sh", "-c", svc->cmd, (char *)NULL, envp);
}

/* Return values:
     1 = concrete progress made (process spawned, OR terminal failure reached)
         -> caller may mark progress
     0 = no progress (delayed by RESPAWN_DELAY window, or fork() failed but
         retry attempts remain)
   Previously void, allowing spawn_eligible_services() to mark progress
   blindly without inspecting results. Fork failures had no terminal state,
   leaving once services indefinitely STOPPED and dependencies blocked without
   diagnostic logs. */
static int spawn_service(service_t *svc)
{
    if (shutting_down) return 0;   /* during shutdown: do not sleep, do not fork */

    long long now_ms = monotonic_ms();

    /* T11: a fork() EAGAIN retry episode is in progress (fork_tries > 0). The
       monotonic retry deadline OWNS the pacing: respawn_delay must not add its
       own window on top, or a 100 ms retry would silently wait the full 2 s.
       need_respawn stays set so respawn_pending() keeps the ppoll tick at 100 ms
       and nothing ever sleeps inside the spawn path. */
    if (svc->fork_tries > 0) {
        if (svc->fork_retry_at && monotonic_ms() < svc->fork_retry_at) {
            svc->need_respawn = 1;
            return 0;                   /* not due yet: ppoll wakes us in 100 ms */
        }
        svc->fork_retry_at = 0;         /* due: attempt the next fork() now */
    } else if (svc->last_start && (now_ms - svc->last_start) < (long long)svc->respawn_delay * 1000) {
        /* Never block event loop with sleep(): if within respawn_delay window,
           mark need_respawn and let ppoll timeout in main loop act as timer.
           respawn_delay increases exponentially on crash loops (T8D), rather than
           staying fixed at RESPAWN_DELAY. */
        if (!svc->need_respawn)
            init_log("%s: respawn delayed (timer %d seconds, loop unblocked)",
                     svc->name, svc->respawn_delay);
        svc->need_respawn = 1;
        return 0;
    }

    /* T12: the respawn delay has elapsed (or a once-service fork is being
       retried). Flush every process still attached to the service cgroup
       BEFORE the new generation is forked, so orphans/grandchildren from the
       previous generation can never survive into the new one. cgroup.kill
       sweeps the whole leaf; the kill inside setup_cgroup() afterwards is
       defense in depth. Skipped on the very first spawn (last_start == 0):
       there is no previous generation to flush. */
    if (svc->last_start) {
        init_log("%s: flushing cgroup before respawn", svc->name);
        cgroup_kill_service(svc->name);
    }

    /* T10: from this point the service is being started; the state leaves the
       idle STOPPED state so the lifecycle is observable while the spawn
       sequence (pipe setup, fork, backoff) is running. */
    svc_set_state(svc, SVC_STATE_STARTING);

    int sync_pipe[2] = { -1, -1 };
    int has_sync = 1;
    if (pipe2(sync_pipe, O_CLOEXEC) < 0) {
        if (pipe(sync_pipe) < 0) {
            /* Pipe creation failed: do not fork without synchronization, retry later */
            init_log("pipe2 %s: %s (spawn aborted, retry)",
                     svc->name, strerror(errno));
            svc->spawn_tries++;
            if (!svc->respawn && svc->spawn_tries >= MAX_SPAWN_RETRY) {
                init_log("%s: failed to create pipe %d times, service marked failed",
                         svc->name, svc->spawn_tries);
                svc_set_state(svc, SVC_STATE_FAILED);
                svc->spawn_tries = 0;
                return 1;
            }
            svc->need_respawn = 1;
            svc_set_state(svc, SVC_STATE_STOPPED);   /* start aborted, retry later */
            return 0;
        } else {
            /* Fallback pipe() succeeded: explicitly set FD_CLOEXEC.
               Fail-closed: if fcntl fails, the pipe MUST NOT be used
               (child could inherit synchronization FD across exec), so close
               both ends and retry via ppoll. */
            int fl0 = fcntl(sync_pipe[0], F_GETFD);
            int fl1 = fcntl(sync_pipe[1], F_GETFD);
            if (fl0 < 0 || fl1 < 0 ||
                fcntl(sync_pipe[0], F_SETFD, fl0 | FD_CLOEXEC) < 0 ||
                fcntl(sync_pipe[1], F_SETFD, fl1 | FD_CLOEXEC) < 0) {
                int err = errno;
                init_log("fcntl CLOEXEC %s: %s (spawn aborted, retry)",
                         svc->name, strerror(err));
                close(sync_pipe[0]);
                close(sync_pipe[1]);
                sync_pipe[0] = sync_pipe[1] = -1;
                svc->spawn_tries++;
                if (!svc->respawn && svc->spawn_tries >= MAX_SPAWN_RETRY) {
                    init_log("%s: failed to set CLOEXEC %d times, service marked failed",
                             svc->name, svc->spawn_tries);
                    svc_set_state(svc, SVC_STATE_FAILED);
                    svc->spawn_tries = 0;
                    return 1;
                }
                svc->need_respawn = 1;
                svc_set_state(svc, SVC_STATE_STOPPED);   /* start aborted, retry later */
                return 0;
            }
        }
    }

    sync_pipe[0] = move_fd_above_stdio(sync_pipe[0], 1);
    sync_pipe[1] = move_fd_above_stdio(sync_pipe[1], 1);

    svc->need_respawn = 0;
    svc->last_start   = monotonic_ms();

    /* T11: exactly ONE fork() attempt per event-loop pass, with a non-blocking
       exponential-backoff retry.
       fork() returns EAGAIN when the kernel cannot allocate a task — RLIMIT_NPROC,
       a saturated cgroup pids.max (the case scripts/test-spawn-failure.sh scenario 3
       reproduces), or pid-space exhaustion. That is a transient resource condition,
       so it is retried with 100/200/400 ms backoff — but PID 1 must never sleep:
       arming fork_retry_at + need_respawn hands the wait to the existing ppoll
       timer (compute_poll_timeout() -> 100 ms) and respawn_services() calls back
       here when the deadline is due. Total fork() calls stay bounded by
       MAX_SPAWN_RETRY + 1, and a non-EAGAIN errno is terminal immediately
       (waiting cannot fix ENOENT/ENOMEM-class errors). */
    pid_t pid = fork();
    int   err = 0;

    if (pid < 0) {
        err = errno;   /* capture before init_log(): open/dprintf modifies errno */
        if (has_sync) {
            if (sync_pipe[0] >= 0) close(sync_pipe[0]);
            if (sync_pipe[1] >= 0) close(sync_pipe[1]);
        }

        /* One line per start episode: this path now runs once per attempt, and
           the harness bounds the number of 'fork <name>' lines
           (test-spawn-failure.sh scenario 3: grep -c 'fork boot' <= 3). */
        if (!svc->fork_first_logged) {
            init_log("fork %s: %s", svc->name, strerror(err));
            svc->fork_first_logged = 1;
        }

        if (err == EAGAIN && svc->fork_tries < MAX_SPAWN_RETRY) {
            svc->fork_tries++;
            int delay_ms = SPAWN_RETRY_BASE_MS << (svc->fork_tries - 1);
            svc->fork_retry_at = monotonic_ms() + delay_ms;
            svc->need_respawn  = 1;
            /* No start has happened yet, so drop the start timestamp: the
               respawn_delay gate must not add a second delay on top of the retry
               deadline. The state stays STARTING — the start sequence is still in
               progress, it is neither RUNNING nor terminal. */
            svc->last_start = 0;
            svc_set_state(svc, SVC_STATE_STARTING);
            init_log("spawn: fork() EAGAIN for '%s', retrying in %dms (retry %d/%d)",
                     svc->name, delay_ms, svc->fork_tries, MAX_SPAWN_RETRY);
            return 0;   /* no progress: the ppoll timer drives the retry */
        }

        /* Retries exhausted (or the error is not retryable): release the sync
           pipe, log the critical failure and reach a terminal state. Once services
           are never respawned, so without a terminal state they stayed STOPPED
           forever and their dependents waited without any diagnostic; marking
           FAILED lets deps_satisfied() cancel them instead. */
        svc->spawn_tries++;
        if (err == EAGAIN)
            init_log("fork EAGAIN after %d retries for %s: %s",
                     MAX_SPAWN_RETRY, svc->name, strerror(err));
        init_log("fork %s: %s (%d attempts, service marked failed)",
                 svc->name, strerror(err), svc->fork_tries + 1);
        svc_set_state(svc, SVC_STATE_FAILED);
        svc->spawn_tries  = 0;
        svc->fork_tries   = 0;
        svc->fork_retry_at = 0;
        svc->fork_first_logged = 0;
        svc->need_respawn = 0;
        return 1;
    }

    if (pid == 0) {
        if (has_sync && sync_pipe[1] >= 0) {
            close(sync_pipe[1]);
        }

        /* The parent records pgid = pid on the assumption that this child
           became a session and process-group leader. If setsid() fails that
           assumption is false, so fail the child immediately instead of
           letting the parent signal a process group that does not exist. */
        if (setsid() < 0) {
            if (has_sync && sync_pipe[0] >= 0) close(sync_pipe[0]);
            _exit(127);
        }

        /* Child inherits PID 1 signal mask (SIGCHLD/SIGTERM/SIGINT/SIGUSR1/
           SIGUSR2 blocked in main() for ppoll). With this mask inherited,
           the service NEVER receives SIGTERM -> shutdown_all() would kill it
           via SIGKILL. Clear mask in child so service signal handlers and
           traps function properly. */
        sigset_t empty;
        sigemptyset(&empty);
        if (sigprocmask(SIG_SETMASK, &empty, NULL) < 0) {
            if (has_sync && sync_pipe[0] >= 0) close(sync_pipe[0]);
            _exit(126);
        }

        signal(SIGCHLD, SIG_DFL); signal(SIGTERM, SIG_DFL);
        signal(SIGINT,  SIG_DFL); signal(SIGUSR1, SIG_DFL); signal(SIGUSR2, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);

        int fd = open("/dev/null", O_RDONLY);
        if (fd >= 0) { dup2(fd, 0); if (fd > 0) close(fd); }

        /* Open FIFO blocking (without O_NONBLOCK) so child stdout/stderr does not return EAGAIN.
           Skip it when PID 1 refused the log endpoint: with no reader the blocking open
           would wait before exec and the console fallback below would never run. */
        fd = (g_log_fifo_fd >= 0) ? open("/run/log.fifo", O_WRONLY) : -1;
        if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        else {
            fd = open("/dev/console", O_WRONLY);
            if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        }

        /* Synchronization handshake: wait for parent confirmation after cgroup setup finishes */
        if (has_sync && sync_pipe[0] >= 0) {
            char sync_byte;
            ssize_t nr;
            while ((nr = read(sync_pipe[0], &sync_byte, 1)) < 0) {
                if (errno == EINTR) continue;
                break;
            }
            /* Strict validation: require exactly 1 byte containing '1' */
            if (nr != 1 || sync_byte != '1') {
                close(sync_pipe[0]);
                _exit(127);
            }
            close(sync_pipe[0]);
        }

        /* T8B: prevent PID 1 control fds from leaking to child services.
           O_CLOEXEC is set on parent fds, and move_fd_above_stdio keeps them > 2,
           so closing here never clobbers stdio 0..2 while guaranteeing privilege
           separation (SANE-06-01). */
        if (initctl_fd > 2)    close(initctl_fd);
        if (g_log_fifo_fd > 2) close(g_log_fifo_fd);
        if (log_file_fd > 2)   close(log_file_fd);

        /* Resolve the identity environment while still privileged: /etc/passwd
           may legitimately be unreadable to the service uid, and that must not
           turn a configuration accepted at parse time into exit 126. The
           account name is the one selected at parse time, so a second passwd
           entry sharing the uid cannot supply a foreign HOME/USER/LOGNAME. */
        char acct[MAX_LINE] = "root";
        char home[MAX_LINE] = "/root";
        snprintf(acct, sizeof(acct), "%s", svc->acct[0] ? svc->acct : "root");
        if (!lookup_account_by_name(acct, home, sizeof(home))) {
            if (svc->need_drop) _exit(126);   /* validated at parse time: fail closed */
            snprintf(home, sizeof(home), "/root");
        }

        if (svc->need_drop) {
            if (svc->uid == (uid_t)-1 || svc->gid == (gid_t)-1) _exit(126);
            if (setgroups(1, &svc->gid) < 0) _exit(126);
            if (setresgid(svc->gid, svc->gid, svc->gid) < 0) _exit(126);
            if (setresuid(svc->uid, svc->uid, svc->uid) < 0) _exit(126);
            gid_t rg, eg, sg;
            uid_t ru, eu, su;
            if (getresgid(&rg, &eg, &sg) < 0 ||
                rg != svc->gid || eg != svc->gid || sg != svc->gid)
                _exit(126);
            if (getresuid(&ru, &eu, &su) < 0 ||
                ru != svc->uid || eu != svc->uid || su != svc->uid)
                _exit(126);
            /* After the drop is verified, forbid ANY further privilege gain
               across exec (setuid/setgid/file capabilities). Irreversible and
               inherited, so a setuid helper executed by the service cannot
               regain root. Fail closed: no exec without this guarantee.
               Only for a real identity change: :user=root is the documented
               way to spell UID 0 and must behave exactly like a service
               without :user= (no NNP). A nonzero gid still counts as a drop. */
            if ((svc->uid != 0 || svc->gid != 0) &&
                prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0)
                _exit(126);
        }

        exec_service_child(svc, acct, home);
        _exit(127);
    }

    if (has_sync && sync_pipe[0] >= 0) {
        close(sync_pipe[0]);
    }

    svc->pid  = pid;
    svc->pgid = pid;   /* child called setsid(): acts as process group leader */
    svc_set_state(svc, SVC_STATE_RUNNING);
    svc->spawn_tries = 0;
    svc->sigkill_sent = 0;   /* T13: fresh process period, escalation not yet used */
    /* T11: the start episode succeeded: the next EAGAIN episode starts fresh
       (full retry budget and its own "fork <name>: <errno>" diagnostic). */
    svc->fork_tries   = 0;
    svc->fork_retry_at = 0;
    svc->fork_first_logged = 0;
    init_log("started %s (pid %d)", svc->name, pid);
    svc->cgroup_fail_open = setup_cgroup(svc->name, pid);

    if (has_sync && sync_pipe[1] >= 0) {
        ssize_t nw;
        do {
            nw = write(sync_pipe[1], "1", 1);
        } while (nw < 0 && errno == EINTR);
        (void)nw;
        close(sync_pipe[1]);
    }

    return 1;
}

/* T12: Reset the respawn generation counters of a service that is stopped or
   disabled. A service must never inherit the crash-loop backoff of a previous
   run: the next start begins with a clean generation (crash_count=0,
   respawn_delay=RESPAWN_DELAY). The reset is logged so the lifecycle stays
   auditable. Called on shutdown (service stopped) and when a service is
   disabled (marked FAILED: crash-loop, dependency failure, once timeout). */
static void reset_respawn_counters(service_t *svc)
{
    if (!svc) return;
    svc->crash_count   = 0;
    svc->respawn_delay = RESPAWN_DELAY;
    init_log("%s: respawn counters reset (generation=0, crash_count=0, respawn_delay=%d)",
             svc->name, svc->respawn_delay);
}

/* Clear svc->pgid once the process group is empty (ESRCH), avoiding stale PGID
   matches after kernel PID reuse. When wait_brief is nonzero, poll briefly for
   asynchronous SIGKILL delivery to finish before probing. */
static void clear_dead_pgid(service_t *svc, int wait_brief)
{
    if (!svc || svc->pgid <= 0) return;
    int tries = wait_brief ? 20 : 1;
    for (int k = 0; k < tries; k++) {
        if (kill(-svc->pgid, 0) < 0 && errno == ESRCH) {
            svc->pgid = 0;
            return;
        }
        if (k + 1 < tries) usleep(5000);
    }
}

/* Reconcile one reaped service child PID. Shared between reap_zombies() and
   rescue_loop() so service exits during rescue never leak stale pid/pgid/state. */
static void reap_service_exit(pid_t pid, int status)
{
    for (int i = 0; i < num_services; i++) {
        if (services[i].pid != pid) continue;

        init_log("%s (pid %d) exit status=0x%x", services[i].name, pid, status);
        services[i].pid = 0;

        if (!shutting_down && rescue_active) {
            services[i].restart_pending = 0;
            services[i].manual_stop = 0;
            services[i].need_respawn = 0;
            if (services[i].state != SVC_STATE_FAILED &&
                services[i].state != SVC_STATE_DONE) {
                svc_set_state(&services[i], SVC_STATE_STOPPED);
            }
            cgroup_kill_service(services[i].name);
            if (services[i].cgroup_fail_open && services[i].pgid > 0)
                kill(-services[i].pgid, SIGKILL);
            cleanup_cgroup(services[i].name);
            clear_dead_pgid(&services[i], 1);
            return;
        }

        if (services[i].restart_pending) {
            services[i].restart_pending = 0;
            services[i].manual_stop = 0;
            if (!shutting_down) {
                cgroup_kill_service(services[i].name);
                if (services[i].cgroup_fail_open && services[i].pgid > 0)
                    kill(-services[i].pgid, SIGKILL);
                cleanup_cgroup(services[i].name);
                clear_dead_pgid(&services[i], 1);
            }
            reset_respawn_counters(&services[i]);
            svc_set_state(&services[i], SVC_STATE_STOPPED);
            services[i].need_respawn = 1;
            return;
        }

        if (services[i].manual_stop) {
            if (services[i].state != SVC_STATE_FAILED &&
                services[i].state != SVC_STATE_DONE) {
                svc_set_state(&services[i], SVC_STATE_STOPPED);
            }
            if (!shutting_down) {
                cgroup_kill_service(services[i].name);
                if (services[i].cgroup_fail_open && services[i].pgid > 0)
                    kill(-services[i].pgid, SIGKILL);
                cleanup_cgroup(services[i].name);
                clear_dead_pgid(&services[i], 1);
            }
            services[i].need_respawn = 0;
            reset_respawn_counters(&services[i]);
            return;
        }

        if (!services[i].respawn) {
            if (services[i].state != SVC_STATE_FAILED &&
                services[i].state != SVC_STATE_DONE) {
                if (WIFEXITED(status) && WEXITSTATUS(status) == 0)
                    svc_set_state(&services[i], SVC_STATE_DONE);
                else
                    svc_set_state(&services[i], SVC_STATE_FAILED);
            }
            if (!shutting_down) {
                cgroup_kill_service(services[i].name);
                if (services[i].cgroup_fail_open && services[i].pgid > 0)
                    kill(-services[i].pgid, SIGKILL);
                cleanup_cgroup(services[i].name);
                clear_dead_pgid(&services[i], 1);
            }
            return;
        }

        svc_set_state(&services[i], SVC_STATE_STOPPED);
        if (!shutting_down) {
            cgroup_kill_service(services[i].name);
            if (services[i].cgroup_fail_open && services[i].pgid > 0)
                kill(-services[i].pgid, SIGKILL);

            long long lifetime_ms = services[i].last_start
                                    ? (monotonic_ms() - services[i].last_start) : 0;
            if (lifetime_ms >= 0 && lifetime_ms < (long long)RESPAWN_DELAY * 1000) {
                services[i].crash_count++;
                services[i].respawn_delay =
                    respawn_backoff_seconds(services[i].crash_count);
                if (services[i].crash_count >= CRASH_LIMIT) {
                    init_log("%s: crash-loop detected (%d consecutive failures), service marked failed",
                             services[i].name, services[i].crash_count);
                    svc_set_state(&services[i], SVC_STATE_FAILED);
                    services[i].need_respawn = 0;
                    reset_respawn_counters(&services[i]);
                    cleanup_cgroup(services[i].name);
                    clear_dead_pgid(&services[i], 1);
                } else {
                    init_log("%s: crash-loop #%d, respawn delay increased to %d seconds",
                             services[i].name, services[i].crash_count,
                             services[i].respawn_delay);
                    clear_dead_pgid(&services[i], 0);
                }
            } else {
                if (lifetime_ms > (long long)STABLE_RUNTIME * 1000) {
                    services[i].crash_count = 0;
                    services[i].respawn_delay = RESPAWN_DELAY;
                }
                clear_dead_pgid(&services[i], 0);
            }
        }
        return;
    }
}

static void reap_zombies(void)
{
    int status; pid_t pid;

    /* Only reap terminated child processes. NEVER spawn inside this while(waitpid) loop:
       if a respawned service immediately exits, waitpid() continues returning
       new PIDs -> loop never terminates, starving the main ppoll event loop
       and delaying shutdown signals. */
    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
        if (rescue_shell_pid > 0 && pid == rescue_shell_pid) {
            init_log("rescue shell exit status=0x%x", status);
            rescue_shell_pid = -1;
            continue;
        }
        reap_service_exit(pid, status);
    }
}

/* Check if all service dependencies are satisfied:
   - Once services must have completed successfully (SVC_STATE_DONE).
   - Respawn services must be currently running (pid > 0).
   Returns:
     1 = all dependencies satisfied
     0 = still waiting on dependencies
    -1 = dependency failed (once failed/timed out, or respawn marked FAILED)
*/
static int deps_satisfied(const service_t *svc, const char **failed_dep)
{
    int off = 0;
    char token[256];
    while (next_dep(svc->deps_str, &off, token, sizeof(token))) {
        int idx = find_service(token);
        if (idx < 0) continue;
        const service_t *dep = &services[idx];
        if (dep->respawn) {
            if (dep->state == SVC_STATE_FAILED) {
                if (failed_dep) *failed_dep = dep->name;
                return -1;
            }
            if (dep->pid <= 0) return 0;
        } else {
            if (dep->state == SVC_STATE_FAILED) {
                if (failed_dep) *failed_dep = dep->name;
                return -1;
            }
            if (dep->state != SVC_STATE_DONE) return 0;
        }
    }
    return 1;
}

/* Spawn all services whose dependencies are satisfied. */
static void spawn_eligible_services(void)
{
    if (shutting_down || rescue_active) return;

    int progress;
    do {
        progress = 0;
        for (int i = 0; i < num_services; i++) {
            service_t *svc = &services[i];
            if (svc->manual_stop)
                continue;
            if (svc->pid > 0 || svc->state == SVC_STATE_DONE || svc->state == SVC_STATE_FAILED)
                continue;
            if (svc->need_respawn)
                continue;

            const char *failed_dep = NULL;
            int ret = deps_satisfied(svc, &failed_dep);
            if (ret < 0) {
                init_log("service '%s' cancelled: dependency '%s' failed", svc->name, failed_dep);
                svc_set_state(svc, SVC_STATE_FAILED);
                reset_respawn_counters(svc);
                if (svc->on_fail_rescue) return;
                progress = 1;
            } else if (ret == 1) {
                /* Only mark progress if spawn_service made actual state changes.
                   Otherwise, fork() failures (which only set need_respawn) would
                   cause the do-while loop to spin repeatedly without state progress. */
                if (spawn_service(svc)) {
                    if (svc->on_fail_rescue && svc->state == SVC_STATE_FAILED)
                        return;
                    progress = 1;
                }
            }
        }
    } while (progress);
}

/* Respawn execution occurs only from the main event loop, outside reap_zombies().
   Dependencies MUST be checked here. Earlier versions only evaluated
   `respawn && pid == 0` before spawning immediately, reviving services whose
   once dependencies failed (marked FAILED) indefinitely — violating
   `requires=` order and rendering cancellation a no-op log.
   This path also serves as a retry handler for once services whose initial
   fork() failed (need_respawn): once services never respawn, so without this
   they remained stalled in STOPPED state forever. */
static void respawn_services(void)
{
    if (shutting_down || rescue_active) return;

    for (int i = 0; i < num_services; i++) {
        service_t *svc = &services[i];
        if (svc->manual_stop)
            continue;
        if (svc->pid > 0 || svc->state == SVC_STATE_DONE || svc->state == SVC_STATE_FAILED)
            continue;
        if (!svc->respawn && !svc->need_respawn)
            continue;   /* not yet attempted: handled by spawn_eligible_services() */

        const char *failed_dep = NULL;
        int ret = deps_satisfied(svc, &failed_dep);
        if (ret < 0) {
            init_log("service '%s' cancelled: dependency '%s' failed", svc->name, failed_dep);
            svc_set_state(svc, SVC_STATE_FAILED);
            svc->need_respawn = 0;
            reset_respawn_counters(svc);
            if (svc->on_fail_rescue) return;
            continue;
        }
        if (ret == 0) {
            /* Dependencies not yet satisfied: nothing further to attempt,
               so clear need_respawn. Otherwise, respawn_pending() wakes ppoll
               10 times/second indefinitely without making progress — and this
               service will be re-evaluated by spawn_eligible_services() on the
               next iteration regardless. */
            svc->need_respawn = 0;
            continue;
        }
        if (spawn_service(svc)) {
            if (svc->on_fail_rescue && svc->state == SVC_STATE_FAILED)
                return;
        }
    }
}

/* Are any services waiting on respawn_delay timer? If so, ppoll uses 100 ms
   timeout; otherwise NULL (blocks until signal or fd event). */
static int respawn_pending(void)
{
    for (int i = 0; i < num_services; i++)
        if (services[i].need_respawn)
            return 1;
    return 0;
}

/* ppoll timeout calculation for main loop housekeeping:
   - 100 ms if respawn pending (respawn_delay / backoff timer);
   - 1 second if once service running, ensuring enforce_once_timeout()
     executes even if ppoll would otherwise block indefinitely;
   - NULL (full block) when no housekeeping is pending. */
static struct timespec *compute_poll_timeout(struct timespec *ts)
{
    if (respawn_pending()) {
        ts->tv_sec = 0;
        ts->tv_nsec = 100 * 1000 * 1000;
        return ts;
    }
    for (int i = 0; i < num_services; i++) {
        if (services[i].state == SVC_STATE_STOPPING) {
            ts->tv_sec = 0;
            ts->tv_nsec = 100 * 1000 * 1000;
            return ts;
        }
    }
    for (int i = 0; i < num_services; i++) {
        if (services[i].respawn) continue;
        if (services[i].state == SVC_STATE_RUNNING && services[i].timeout > 0) {
            ts->tv_sec = 1;
            ts->tv_nsec = 0;
            return ts;
        }
    }
    return NULL;
}

/* T8D: transitively cancel all services dependent on a failed service.
   Transitive closure runs to a fixed point ensuring indirect dependents
   are cancelled as well. Currently running services (pid > 0) are left intact
   for shutdown handling. */
static void cancel_dependents(void)
{
    int changed = 1;
    while (changed) {
        changed = 0;
        for (int i = 0; i < num_services; i++) {
            service_t *svc = &services[i];
            if (svc->state == SVC_STATE_FAILED || svc->state == SVC_STATE_DONE)
                continue;
            if (svc->pid > 0) continue;
            int off = 0;
            char token[256];
            while (next_dep(svc->deps_str, &off, token, sizeof(token))) {
                int di = find_service(token);
                if (di >= 0 && services[di].state == SVC_STATE_FAILED) {
                    init_log("service '%s' cancelled: dependency '%s' failed",
                             svc->name, token);
                    svc_set_state(svc, SVC_STATE_FAILED);
                    reset_respawn_counters(svc);
                    changed = 1;
                    break;
                }
            }
        }
    }
}

/* T8D: once services exceeding their timeout threshold are marked failed
   (fail-closed). Default ONCE_START_TIMEOUT (30 seconds), or configured via
   :timeout= option. Setting :timeout=0 / none disables timeout enforcement.
   The process is killed and all waiting dependents are cancelled. */
static void enforce_once_timeout(void)
{
    if (shutting_down) return;

    long long now_ms = monotonic_ms();
    for (int i = 0; i < num_services; i++) {
        service_t *svc = &services[i];
        if (svc->respawn) continue;
        if (svc->state != SVC_STATE_RUNNING) continue;
        if (svc->timeout <= 0) continue;
        if (!svc->last_start || (now_ms - svc->last_start) < (long long)svc->timeout * 1000) continue;

        init_log("%s: once service exceeded %d seconds timeout, marked failed",
                 svc->name, svc->timeout);
        /* T10: a timeout is a stop followed by a failure, so the state travels
           RUNNING -> STOPPING -> FAILED instead of jumping straight to FAILED. */
        svc_set_state(svc, SVC_STATE_STOPPING);
        svc_set_state(svc, SVC_STATE_FAILED);
        svc->need_respawn = 0;
        reset_respawn_counters(svc);
        if (svc->pid > 0)
            kill_service_group(svc, SIGKILL);
        cancel_dependents();
    }
}

static int same_mountpoint(const char *a, const char *b);

static void enforce_stop_timeout(void)
{
    if (shutting_down) return;

    long long now_ms = monotonic_ms();
    for (int i = 0; i < num_services; i++) {
        service_t *svc = &services[i];
        if (svc->state != SVC_STATE_STOPPING) continue;

        if (svc->pid == 0 && !service_still_alive(svc)) {
            int want_restart = svc->restart_pending;
            svc->restart_pending = 0;
            if (want_restart) svc->manual_stop = 0;
            svc->need_respawn = 0;
            cleanup_cgroup(svc->name);
            reset_respawn_counters(svc);
            svc_set_state(svc, SVC_STATE_STOPPED);
            if (want_restart && !rescue_active)
                svc->need_respawn = 1;
            continue;
        }

        if (service_still_alive(svc) && (now_ms - svc->stop_t0 >= (long long)svc->grace * 1000)) {
            if (!svc->sigkill_sent) {
                svc->sigkill_sent = 1;
                init_log("%s: stop grace expired, SIGKILL", svc->name);
                kill_service_group(svc, SIGKILL);
                cgroup_kill_service(svc->name);
            }
        }
    }
}

/* Read ALL pending service output from /run/log.fifo and forward to
   stderr + init log. Used by the event loop AND shutdown_all(): otherwise,
   final log messages emitted by services shutting down on SIGTERM (e.g. "bye!")
   would never be captured since the main loop stops draining FIFO during shutdown.
   Capped at 64 iterations per invocation to prevent CPU monopolization and
   avoid delaying ppoll signal handling. */
static void drain_log_fifo(void)
{
    if (g_log_fifo_fd < 0) return;

    for (int i = 0; i < 64; i++) {
        char log_buf[1024];
        ssize_t n = read(g_log_fifo_fd, log_buf, sizeof(log_buf) - 1);
        if (n <= 0) return;   /* EAGAIN (empty) or EOF */
        log_buf[n] = 0;

        char time_buf[32]; time_t now = time(NULL);
        struct tm tm_info; localtime_r(&now, &tm_info);
        strftime(time_buf, sizeof(time_buf), "[%Y-%m-%d %H:%M:%S]", &tm_info);

        char line[1200];
        int ln = snprintf(line, sizeof(line), "%s [service] %s", time_buf, log_buf);
        if (ln > 0) {
            size_t len = (size_t)ln < sizeof(line) ? (size_t)ln : sizeof(line) - 1;
            fwrite(line, 1, len, stderr);
            log_file_write(line, len);
        }
    }
}


/* Send signal to entire service process group (via recorded pgid,
   NOT leader pid: leader may have exited while child processes remain active —
   audit SANE-01), and to the whole cgroup as well: SIGKILL through cgroup.kill,
   any other signal (T13 SIGTERM) through cgroup_signal_service(). The two paths
   are complementary — the pgid covers processes that left the cgroup, the cgroup
   covers processes that left the process group (setsid/setpgid). */
static void kill_service_group(const service_t *svc, int sig)
{
    if (svc->pgid > 0) {
        if (kill(-svc->pgid, sig) < 0 && errno == ESRCH && svc->pid > 0)
            kill(svc->pid, sig);
    } else if (svc->pid > 0) {
        kill(svc->pid, sig);
    }

    cgroup_signal_service(svc->name, sig);
}

/* Is any process in this service still alive? Leader (pid) OR any process
   in its process group. Empty groups are detected via kill(-pgid, 0) failing
   with ESRCH; pgid is then cleared to avoid misdirected signals if the PID
   is later recycled by the kernel. */
static int cgroup_has_procs(const char *name)
{
    if (!cgroup_name_safe(name)) return 0;
    char procs_path[512];
    snprintf(procs_path, sizeof(procs_path), "%s/%s/cgroup.procs", CGROUP_BASE, name);
    FILE *fp = fopen(procs_path, "r");
    if (!fp) return 0;
    int p, found = 0;
    while (fscanf(fp, "%d", &p) == 1) {
        if (p > 1) { found = 1; break; }
    }
    fclose(fp);
    return found;
}

static int service_still_alive(service_t *svc)
{
    if (svc->pid > 0) return 1;
    if (svc->pgid > 0) {
        if (kill(-svc->pgid, 0) == 0 || errno == EPERM) return 1;
        svc->pgid = 0;
    }
    if (cgroup_has_procs(svc->name)) return 1;
    return 0;
}

/* T8E: MS_REMOUNT with NULL source and fstype fails with EINVAL on several
   rootfs types. Recover the root mount's real identity from /proc/mounts
   (source mountpoint fstype options dump pass) and use it for the remount. */
static int root_mount_identity(char *src, size_t srclen,
                               char *fstype, size_t typelen)
{
    FILE *f = fopen("/proc/mounts", "r");
    char line[MAX_LINE];
    int found = -1;

    if (!f) return -1;
    while (fgets(line, sizeof(line), f)) {
        char dev[MAX_LINE], mnt[MAX_LINE], type[MAX_LINE];
        if (sscanf(line, "%1023s %1023s %1023s", dev, mnt, type) != 3)
            continue;
        if (strcmp(mnt, "/") != 0) continue;
        snprintf(src, srclen, "%s", dev);
        snprintf(fstype, typelen, "%s", type);
        found = 0;
        break;
    }
    fclose(f);
    return found;
}

/* T8E: prepare filesystems before reboot. Remount / read-only first to prevent
   further writes to the rootfs, then detach fstab entries recorded by
   mount_fstab() with MNT_DETACH (safe even if processes still reference them).
   Failures are logged and do not abort shutdown. */
static void prepare_filesystems(void)
{
    /* Close /var/log/ninit.log before remounting / read-only: any open
       writable fd on / causes MS_REMOUNT | MS_RDONLY to fail with EBUSY.
       init_log() continues to write to /dev/kmsg and stderr. */
    if (log_file_fd >= 0) {
        close(log_file_fd);
        log_file_fd = -1;
    }

    /* Detach fstab mountpoints in reverse mount order before remounting /
       read-only so nested mounts are unmounted before their parents. */
    for (int i = g_seen_cnt - 1; i >= 0; i--) {
        if (same_mountpoint(g_seen_mnt[i], "/")) continue;
        if (umount2(g_seen_mnt[i], MNT_DETACH) < 0) {
            if (errno != EINVAL && errno != ENOENT)
                init_log("shutdown: umount2 %s failed: %s", g_seen_mnt[i], strerror(errno));
        } else {
            init_log("shutdown: umount2 %s ok", g_seen_mnt[i]);
        }
    }

    {
        char src[MAX_LINE], fstype[MAX_LINE];
        int remounted = 0, first_errno = 0;

        if (root_mount_identity(src, sizeof(src), fstype, sizeof(fstype)) == 0) {
            if (mount(src, "/", fstype, MS_REMOUNT | MS_RDONLY, NULL) == 0)
                remounted = 1;
            else
                first_errno = errno;
        }
        /* Compatibility fallback: some rootfs types accept the NULL form. */
        if (!remounted) {
            if (mount(NULL, "/", NULL, MS_REMOUNT | MS_RDONLY, NULL) == 0)
                remounted = 1;
            else if (!first_errno)
                first_errno = errno;
        }
        if (remounted)
            init_log("shutdown: / remounted read-only");
        else
            init_log("shutdown: FATAL: remount / read-only failed: %s; root left writable",
                     strerror(first_errno));
    }
}

/* Graceful SIGTERM -> per-service grace wait -> SIGKILL sweep shared between
   shutdown_all() and runtime rescue handoff. When log_dead_skip is nonzero,
   logs dead-group SIGKILL skips identically to shutdown_all(). */
static void stop_services_gracefully(int log_dead_skip)
{
    int any_alive = 0;
    long long grace_t0_ms = monotonic_ms();

    /* T13 phase 1 — SIGTERM to every live non-terminal service, across BOTH
       its process group and its cgroup. Terminal FAILED/DONE services (such
       as a timed-out :on_fail=rescue service already killed by SIGKILL) are
       skipped here so they never undergo FAILED -> STOPPING -> STOPPED. */
    for (int i = 0; i < num_services; i++) {
        service_t *svc = &services[i];
        if (!shutting_down) {
            svc->restart_pending = 0;
            svc->need_respawn = 0;
        }
        if (svc->state == SVC_STATE_FAILED || svc->state == SVC_STATE_DONE)
            continue;
        if (service_still_alive(svc)) {
            any_alive = 1;
            svc->manual_stop = 1;
            svc_set_state(svc, SVC_STATE_STOPPING);
            kill_service_group(svc, SIGTERM);
        }
    }

    /* T13 phase 2 — per-service grace window (:grace=N, default
       SIGTERM_GRACE_SECS), polled every 100 ms with nanosleep(). */
    if (any_alive) {
        for (;;) {
            int alive = 0, waiting = 0;

            reap_zombies();
            drain_log_fifo();   /* capture last logs before death (e.g. "bye!") */
            long long elapsed_ms = monotonic_ms() - grace_t0_ms;

            for (int j = 0; j < num_services; j++) {
                service_t *svc = &services[j];
                if (svc->state == SVC_STATE_FAILED || svc->state == SVC_STATE_DONE)
                    continue;
                if (!service_still_alive(svc)) continue;
                alive = 1;
                if (elapsed_ms >= (long long)svc->grace * 1000) {
                    if (!svc->sigkill_sent) {
                        svc->sigkill_sent = 1;
                        init_log("%s: grace expired, SIGKILL", svc->name);
                        kill_service_group(svc, SIGKILL);
                    }
                } else {
                    waiting = 1;   /* still inside its grace window: keep polling */
                }
            }
            if (!alive || !waiting) break;
            sleep_ms(100);
        }
    }

    if (!any_alive && !log_dead_skip) {
        for (int i = 0; i < num_services; i++) {
            cgroup_kill_service(services[i].name);
            cleanup_cgroup(services[i].name);
            if (services[i].state != SVC_STATE_FAILED &&
                services[i].state != SVC_STATE_DONE) {
                reset_respawn_counters(&services[i]);
            }
        }
    } else {
        for (int i = 0; i < num_services; i++) {
            service_t *svc = &services[i];
            if (svc->sigkill_sent) {
                cgroup_kill_service(svc->name);
            } else if (service_still_alive(svc)) {
                kill_service_group(svc, SIGKILL);
            } else {
                if (log_dead_skip)
                    init_log("%s: process group already dead, SIGKILL skipped", svc->name);
                cgroup_kill_service(svc->name);
            }
            /* T12: the service is stopped: reset its generation counters so a
               future start never inherits this run's crash-loop backoff. */
            if (svc->state != SVC_STATE_FAILED && svc->state != SVC_STATE_DONE)
                reset_respawn_counters(svc);
            cleanup_cgroup(svc->name);
        }
    }

    /* When handing off to rescue_loop (!shutting_down), reap killed service
       children and clear residual pid/pgid/STOPPING state so rescue_loop and
       later shutdown_all() never see stale PIDs/PGIDs or stall on grace. */
    if (!shutting_down) {
        for (int attempt = 0; attempt < 50; attempt++) {
            reap_zombies();
            int pending_pid = 0;
            for (int i = 0; i < num_services; i++) {
                if (services[i].pid > 0) {
                    if (kill(services[i].pid, 0) < 0 && errno == ESRCH)
                        services[i].pid = 0;
                    else
                        pending_pid = 1;
                }
            }
            if (!pending_pid) break;
            sleep_ms(10);
        }
        for (int i = 0; i < num_services; i++) {
            service_t *svc = &services[i];
            if (svc->pid > 0 && kill(svc->pid, 0) < 0 && errno == ESRCH)
                svc->pid = 0;
            if (!service_still_alive(svc)) {
                svc->pgid = 0;
                if (svc->state == SVC_STATE_STOPPING)
                    svc_set_state(svc, SVC_STATE_STOPPED);
            }
        }
    }
}
