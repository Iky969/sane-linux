/*
 * ninit_shutdown.c -- orderly and forced shutdown paths
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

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
