/*
 * ninit_main.c -- program entry point and main event loop
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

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
    
    log_file_set_fd(move_fd_above_stdio(
        open(LOG_FILE_PATH, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0644), 1));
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
