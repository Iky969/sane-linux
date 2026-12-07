/*
 * ninit_rescue.c -- supervised rescue shell and rescue event loop
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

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
