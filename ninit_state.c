/*
 * ninit_state.c - service state machine (T10)
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* "/run/ninit-" (11) + name (<= 127) + ".state" (6) + NUL fits comfortably. */
#define SVC_STATE_FILE_MAX 160

static const char *svc_state_name(svc_state_t s)
{
    switch (s) {
    case SVC_STATE_STOPPED:  return "STOPPED";
    case SVC_STATE_STARTING: return "STARTING";
    case SVC_STATE_RUNNING:  return "RUNNING";
    case SVC_STATE_STOPPING: return "STOPPING";
    case SVC_STATE_DONE:     return "DONE";
    case SVC_STATE_FAILED:   return "FAILED";
    }
    return "UNKNOWN";
}

/* Invariant table for service lifecycle edges (T10). Linear paths:
     STOPPED  -> STARTING -> RUNNING -> STOPPING -> STOPPED
     STARTING -> STOPPED            (spawn aborted, retry via ppoll timer)
     STARTING -> FAILED             (fork/pipe failure, retries exhausted)
     RUNNING  -> DONE               (once service exited with status 0)
     RUNNING  -> STOPPED            (respawn service: leader exited, timer armed)
     RUNNING  -> FAILED             (non-zero exit, crash-loop, timeout, cancelled)
     STOPPING -> STOPPED | DONE | FAILED   (stop observed by the reaper)
     STOPPED  -> FAILED             (cancelled by a failed dependency)
     STOPPED  -> STOPPING           (SANE-01: leader exited, group members survive)
   DONE and FAILED are terminal for one boot: a service never leaves them.
   Returns 1 when allowed, 0 when the edge is absent from the table — the caller
   logs a warning and still applies the new state, because an unexpected
   transition must never be able to freeze or crash PID 1. */
static int svc_transition_allowed(svc_state_t from, svc_state_t to)
{
    if (from == to) return 1;   /* idempotent re-set: no-op, no log */

    switch (from) {
    case SVC_STATE_STOPPED:
        return to == SVC_STATE_STARTING || to == SVC_STATE_STOPPING ||
               to == SVC_STATE_FAILED;
    case SVC_STATE_STARTING:
        return to == SVC_STATE_RUNNING  || to == SVC_STATE_STOPPING ||
               to == SVC_STATE_STOPPED  || to == SVC_STATE_FAILED;
    case SVC_STATE_RUNNING:
        return to == SVC_STATE_STOPPING || to == SVC_STATE_STOPPED ||
               to == SVC_STATE_DONE     || to == SVC_STATE_FAILED;
    case SVC_STATE_STOPPING:
        return to == SVC_STATE_STOPPED  || to == SVC_STATE_DONE ||
               to == SVC_STATE_FAILED;
    case SVC_STATE_DONE:
    case SVC_STATE_FAILED:
        return to == SVC_STATE_STOPPED  || to == SVC_STATE_STARTING;
    }
    return 0;
}

/* Publish the current state as /run/ninit-<name>.state (T10) so tests and
   operators can read the lifecycle without parsing the log. Best effort:
   diagnostic telemetry must never abort PID 1, so failures are logged only.
   O_CLOEXEC keeps the descriptor out of every service's fd table (SANE-06-01). */
static void svc_write_state_file(const service_t *svc)
{
#ifdef NINIT_FUZZ
    (void)svc;
    return;
#else
    char path[SVC_STATE_FILE_MAX];
    int n = snprintf(path, sizeof(path), "/run/ninit-%s.state", svc->name);
    if (n < 0 || (size_t)n >= sizeof(path)) {
        init_log("Warning: state file path for '%s' too long, not written", svc->name);
        return;
    }
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (fd < 0) {
        init_log("Warning: cannot write state file %s: %s", path, strerror(errno));
        return;
    }
    if (dprintf(fd, "%s\n", svc_state_name(svc->state)) < 0)
        init_log("Warning: cannot write state file %s: %s", path, strerror(errno));
    close(fd);
#endif
}

/* The ONLY transition point for service_t.state (T10): validate the edge, log
   "[ninit] <name>: state <OLD> -> <NEW>" and publish the state file. */
static void svc_set_state(service_t *svc, svc_state_t new_state)
{
    if (!svc) return;
    if (svc->state == new_state) return;   /* no transition -> no log, no I/O */

    if (!svc_transition_allowed(svc->state, new_state))
        init_log("Warning: %s: illegal state transition %s -> %s (applied)",
                 svc->name, svc_state_name(svc->state), svc_state_name(new_state));

    init_log("%s: state %s -> %s", svc->name,
             svc_state_name(svc->state), svc_state_name(new_state));
    svc->state = new_state;
    svc_write_state_file(svc);
}
