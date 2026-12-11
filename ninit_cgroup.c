/*
 * ninit_cgroup.c -- cgroup v2 setup, cleanup, kill, and signal helpers
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* ---------- cgroup subtree helper ---------- */
static void enable_cgroup_subtree(const char *path)
{
    int fd = open(path, O_WRONLY);
    if (fd < 0) {
        init_log("cgroup: open %s failed: %s (nested/container tolerant)", path, strerror(errno));
        return;
    }

    if (write(fd, "+memory +cpu +pids\n", 19) < 0) {
        /* If multi-token write fails (e.g. a controller is unsupported by kernel),
           attempt writing each token individually */
        const char *controllers[] = {"+memory", "+cpu", "+pids"};
        for (size_t i = 0; i < sizeof(controllers) / sizeof(controllers[0]); i++) {
            char buf[32];
            snprintf(buf, sizeof(buf), "%s\n", controllers[i]);
            if (write(fd, buf, strlen(buf)) < 0) {
                init_log("cgroup: controller '%s' at %s failed: %s (partial tolerance)",
                         controllers[i], path, strerror(errno));
            }
        }
    }
    close(fd);
}

/* ---------- cgroups v2 ---------- */
/* Default base path for ninit service cgroup hierarchy. Can be overridden via
   NINIT_CGROUP_BASE environment variable so test suites can isolate cgroups
   to a dedicated per-run subtree without touching host /sys/fs/cgroup/ninit.
   Strict validation: path MUST begin with "/sys/fs/cgroup/" and must NOT
   contain ".." to prevent path traversal. */
#ifndef CGROUP_BASE_DEFAULT
#define CGROUP_BASE_DEFAULT "/sys/fs/cgroup/ninit"
#endif
#define CGROUP_BASE_PREFIX "/sys/fs/cgroup/"

#ifdef NINIT_TESTING
static char cgroup_base_buf[256];   /* storage for the NINIT_CGROUP_BASE override */

/* Reject "." and ".." components: the kernel normalizes them, so
   "/sys/fs/cgroup/." would pass the prefix check and then act on the host
   hierarchy root. */
static int cgroup_path_components_safe(const char *path)
{
    const char *p = path;
    while (*p) {
        while (*p == '/') p++;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t n = (size_t)(p - start);
        if (n == 1 && start[0] == '.') return 0;
        if (n == 2 && start[0] == '.' && start[1] == '.') return 0;
    }
    return 1;
}
#endif
static const char *cgroup_base_ptr = NULL;

static const char *get_cgroup_base(void)
{
    if (cgroup_base_ptr) return cgroup_base_ptr;

#ifdef NINIT_TESTING
    /* TEST BUILDS ONLY (Makefile target ninit-test). NINIT_CGROUP_BASE lets each
       suite isolate its cgroups into a per-run subtree instead of the host's
       /sys/fs/cgroup/ninit. The hook is COMPILED OUT of production binaries so
       the environment can never redirect cgroup operations: isolation must not
       depend on what the caller exported. Validation is not relaxed — absolute
       path, inside /sys/fs/cgroup/, no ".." (SANE-06-02). */
    const char *env = getenv("NINIT_CGROUP_BASE");
    if (env && env[0] == '/' &&
        strncmp(env, CGROUP_BASE_PREFIX, strlen(CGROUP_BASE_PREFIX)) == 0 &&
        cgroup_path_components_safe(env) &&
        strlen(env) < sizeof(cgroup_base_buf)) {
        /* Refuse the hierarchy root itself ("/sys/fs/cgroup" or
           "/sys/fs/cgroup/"): using it would enable controllers on the host
           root and create/kill leaves next to real system cgroups. The
           override must name a cgroup BELOW the mount point. */
        const char *below = env + strlen(CGROUP_BASE_PREFIX);
        while (*below == '/') below++;
        if (*below != '\0') {
            strncpy(cgroup_base_buf, env, sizeof(cgroup_base_buf) - 1);
            cgroup_base_buf[sizeof(cgroup_base_buf) - 1] = 0;
            /* Strip trailing slashes */
            size_t len = strlen(cgroup_base_buf);
            while (len > 1 && cgroup_base_buf[len - 1] == '/')
                cgroup_base_buf[--len] = 0;
            cgroup_base_ptr = cgroup_base_buf;
            init_log("cgroup: base path overridden: %s", cgroup_base_ptr);
            return cgroup_base_ptr;
        }
    }
    /* Never silently ignore an explicit isolation request: falling back to the
       host default is exactly what the override exists to prevent. A rejected
       override must not reuse leaf names that a real run may own (setup would
       kill their members), so fall back to a unique per-process subtree. */
    if (env) {
        snprintf(cgroup_base_buf, sizeof(cgroup_base_buf),
                 "%sninit-rejected-%d", CGROUP_BASE_PREFIX, (int)getpid());
        cgroup_base_ptr = cgroup_base_buf;
        init_log("cgroup: NINIT_CGROUP_BASE '%s' rejected, using %s",
                 env, cgroup_base_ptr);
        return cgroup_base_ptr;
    }
#else
    /* Production build: the override is not compiled in. Say so out loud if the
       environment tries anyway, so a mis-built binary is obvious in the log
       instead of silently ignoring the request. */
    if (getenv("NINIT_CGROUP_BASE"))
        init_log("cgroup: NINIT_CGROUP_BASE ignored (binary built without -DNINIT_TESTING)");
#endif

    cgroup_base_ptr = CGROUP_BASE_DEFAULT;
    return cgroup_base_ptr;
}

/* Access macro: all code previously using CGROUP_BASE transparently uses
   the resolved path. */
#define CGROUP_BASE (get_cgroup_base())

/* Second line of defense for cgroup paths (SANE-06-02): parse_config already
   rejects empty/"."/".."/names containing "..", but setup_cgroup(),
   cgroup_kill_service(), and cleanup_cgroup() construct paths as
   CGROUP_BASE/<name> — verify no problematic name escapes from internal
   state. Returns 1 if name is safe, 0 if rejected. */
static int cgroup_name_safe(const char *name)
{
    /* '/' must be rejected even though parse_config already refuses it:
       it turns the leaf name into a path. "a/b" aliases the leaf of "a",
       and "/" resolves back to CGROUP_BASE itself, so a kill or rmdir on
       such a name would act on the whole hierarchy instead of one leaf.
       This is the second line of defense (SANE-06-02). */
    if (!name || name[0] == '\0' || strchr(name, '/') != NULL ||
        strcmp(name, ".") == 0 || strcmp(name, "..") == 0 ||
        strstr(name, "..") != NULL) {
        init_log("cgroup: service name '%s' invalid, cgroup operation aborted",
                 name ? name : "(null)");
        return 0;
    }
    return 1;
}

/* Trigger service cgroup.kill (by NAME, not PID): kills all members of
   the cgroup, including processes whose process group changed.
   Called during respawn, leader exit, and shutdown. */
static void cgroup_kill_service(const char *name)
{
    if (!cgroup_name_safe(name)) return;
    char kill_path[512];
    snprintf(kill_path, sizeof(kill_path), "%s/%s/cgroup.kill", CGROUP_BASE, name);
    int fd = open(kill_path, O_WRONLY);
    ssize_t written = -1;
    if (fd >= 0) {
        written = write(fd, "1\n", 2);
        if (written < 0) {
            init_log("cgroup: write 1 to %s failed: %s", kill_path, strerror(errno));
        }
        close(fd);
        if (written >= 0) return;
    }

    /* Fallback for pre-Linux 5.14 or when cgroup.kill write fails:
       read cgroup.procs and send SIGKILL to every listed PID */
    char procs_path[512];
    snprintf(procs_path, sizeof(procs_path), "%s/%s/cgroup.procs", CGROUP_BASE, name);
    FILE *fp = fopen(procs_path, "r");
    if (fp) {
        int p;
        while (fscanf(fp, "%d", &p) == 1) {
            if (p > 1) {
                kill((pid_t)p, SIGKILL);
            }
        }
        fclose(fp);
    }
}

/* Deliver `sig` to EVERY process still attached to the service cgroup (T13).
   cgroup.kill is NOT usable for this: writing to it always delivers SIGKILL, so
   using it for the polite signal would silently skip the whole grace window and
   kill services that would have exited cleanly on SIGTERM (scripts/test-sigterm.sh
   scenario 1 asserts the "bye!" trap does run). The only correct whole-cgroup
   delivery of a non-fatal signal is walking cgroup.procs: that also reaches
   processes which called setsid()/setpgid() and therefore miss kill(-pgid).
   Processes that left the cgroup cannot be reached this way and are covered by
   kill_service_group()'s pgid path. */
static void cgroup_signal_service(const char *name, int sig)
{
    if (!cgroup_name_safe(name)) return;
    if (sig == SIGKILL) { cgroup_kill_service(name); return; }

    char procs_path[512];
    snprintf(procs_path, sizeof(procs_path), "%s/%s/cgroup.procs", CGROUP_BASE, name);
    FILE *fp = fopen(procs_path, "r");
    if (!fp) return;   /* no cgroup (fail-open) -> pgid path is the fallback */

    int p;
    while (fscanf(fp, "%d", &p) == 1) {
        if (p > 1) kill((pid_t)p, sig);
    }
    fclose(fp);
}

/* Explicit fail-open fallback when cgroup cannot be prepared */
static void cgroup_fail_open(const char *svc_name)
{
    init_log("cgroup: fail-open active for '%s' (cgroup unavailable)", svc_name);
    int idx = find_service(svc_name);
    if (idx >= 0) {
        const service_t *svc = &services[idx];
        if (svc->memory_max[0] || svc->cpu_max[0] || svc->pids_max[0]) {
            init_log("Warning: resource limits ignored on service '%s' because cgroup unavailable", svc_name);
        }
    }
}

/* Move service PID to /sys/fs/cgroup/ninit/<name>. Called from parent
   after successful fork(). Returns 0=ok, 1=fail-open. */
static int setup_cgroup(const char *svc_name, pid_t pid)
{
    char dir[448], procs[512];
    int fd;

    if (!cgroup_name_safe(svc_name)) return 1;   /* fail-open: do not touch path */

    /* cgroup v2 does not automatically create parent directories */
    if (mkdir(CGROUP_BASE, 0755) < 0 && errno != EEXIST) {
        init_log("cgroup: mkdir %s failed: %s", CGROUP_BASE, strerror(errno));
        cgroup_fail_open(svc_name);
        return 1;
    }
    {
        char subtree_path[512];
        snprintf(subtree_path, sizeof(subtree_path), "%s/cgroup.subtree_control", CGROUP_BASE);
        enable_cgroup_subtree(subtree_path);
    }

    snprintf(dir, sizeof(dir), "%s/%s", CGROUP_BASE, svc_name);
    if (mkdir(dir, 0755) < 0 && errno != EEXIST) {
        init_log("cgroup: mkdir %s failed: %s", dir, strerror(errno));
        cgroup_fail_open(svc_name);
        return 1;
    }

    /* R3: Clean up any old child/orphan processes before moving the new PID */
    cgroup_kill_service(svc_name);

    /* R2: Apply resource limits if configured */
    int idx = find_service(svc_name);
    if (idx >= 0) {
        const service_t *svc = &services[idx];
        if (svc->memory_max[0]) {
            char path[512];
            snprintf(path, sizeof(path), "%s/memory.max", dir);
            int lim_fd = open(path, O_WRONLY);
            if (lim_fd >= 0) {
                if (dprintf(lim_fd, "%s\n", svc->memory_max) < 0) {
                    int err = errno;
                    init_log("cgroup: write %s to %s failed: %s", svc->memory_max, path, strerror(err));
                    init_log("Warning: memory.max resource limit ignored on service '%s'", svc_name);
                } else {
                    init_log("cgroup: '%s' memory.max = %s", svc_name, svc->memory_max);
                }
                close(lim_fd);
            } else {
                int err = errno;
                init_log("cgroup: open %s failed: %s", path, strerror(err));
                init_log("Warning: memory.max resource limit ignored on service '%s'", svc_name);
            }

            /* Limit memory.swap.max=0 if supported, so memory_max does not leak to swap */
            snprintf(path, sizeof(path), "%s/memory.swap.max", dir);
            int swap_fd = open(path, O_WRONLY);
            if (swap_fd >= 0) {
                if (write(swap_fd, "0\n", 2) < 0) {
                    /* ignore if swap controller is not active or rejects */
                }
                close(swap_fd);
            }
        }
        if (svc->cpu_max[0]) {
            char path[512];
            snprintf(path, sizeof(path), "%s/cpu.max", dir);
            int lim_fd = open(path, O_WRONLY);
            if (lim_fd >= 0) {
                if (dprintf(lim_fd, "%s\n", svc->cpu_max) < 0) {
                    int err = errno;
                    init_log("cgroup: write %s to %s failed: %s", svc->cpu_max, path, strerror(err));
                    init_log("Warning: cpu.max resource limit ignored on service '%s'", svc_name);
                } else {
                    init_log("cgroup: '%s' cpu.max = %s", svc_name, svc->cpu_max);
                }
                close(lim_fd);
            } else {
                int err = errno;
                init_log("cgroup: open %s failed: %s", path, strerror(err));
                init_log("Warning: cpu.max resource limit ignored on service '%s'", svc_name);
            }
        }
        if (svc->pids_max[0]) {
            char path[512];
            snprintf(path, sizeof(path), "%s/pids.max", dir);
            int lim_fd = open(path, O_WRONLY);
            if (lim_fd >= 0) {
                if (dprintf(lim_fd, "%s\n", svc->pids_max) < 0) {
                    int err = errno;
                    init_log("cgroup: write %s to %s failed: %s", svc->pids_max, path, strerror(err));
                    init_log("Warning: pids.max resource limit ignored on service '%s'", svc_name);
                } else {
                    init_log("cgroup: '%s' pids.max = %s", svc_name, svc->pids_max);
                }
                close(lim_fd);
            } else {
                int err = errno;
                init_log("cgroup: open %s failed: %s", path, strerror(err));
                init_log("Warning: pids.max resource limit ignored on service '%s'", svc_name);
            }
        }
    }

    snprintf(procs, sizeof(procs), "%s/cgroup.procs", dir);
    fd = open(procs, O_WRONLY);
    if (fd < 0) {
        init_log("cgroup: open %s failed: %s", procs, strerror(errno));
        /* Clean up partial leaf directory to avoid leaks on the host */
        rmdir(dir);
        cgroup_fail_open(svc_name);
        return 1;
    }

    if (dprintf(fd, "%d\n", (int)pid) < 0) {
        init_log("cgroup: write pid %d to %s failed: %s", (int)pid, procs, strerror(errno));
        close(fd);
        /* Clean up partial leaf directory */
        rmdir(dir);
        cgroup_fail_open(svc_name);
        return 1;
    }

    close(fd);
    init_log("cgroup: '%s' (pid %d) -> %s", svc_name, (int)pid, dir);
    return 0;
}

/* Remove the service leaf cgroup when the service stops (T14).
   Sequence: cgroup.kill (sweep every process in the leaf) -> bounded poll
   until cgroup.procs is empty -> rmdir. The empty-check is what makes the
   rmdir deterministic: rmdir on a cgroup with live processes fails with
   EBUSY. Failures are logged as warnings and never abort PID 1 (a leaking
   leaf is recoverable on the next boot; a crashed init is not). */
static void cleanup_cgroup(const char *svc_name)
{
    if (!cgroup_name_safe(svc_name)) return;

    char dir[448], procs[512];
    snprintf(dir, sizeof(dir), "%s/%s", CGROUP_BASE, svc_name);
    snprintf(procs, sizeof(procs), "%s/cgroup.procs", dir);

    cgroup_kill_service(svc_name);

    /* cgroup.kill is asynchronous: wait (bounded, no unbounded sleep loop)
       until the kernel has reaped every process from the leaf before
       attempting rmdir. */
    for (int i = 0; i < 50; i++) {
        FILE *fp = fopen(procs, "r");
        if (!fp) break;              /* leaf already gone */
        int p, n = 0;
        while (fscanf(fp, "%d", &p) == 1) n++;
        fclose(fp);
        if (n == 0) break;
        usleep(10000);
    }

    for (int i = 0; i < 20; i++) {
        if (rmdir(dir) == 0) {
            init_log("cgroup: cleaned up '%s'", svc_name);
            return;
        }
        if (errno != EBUSY) {
            if (errno != ENOENT) {
                init_log("cgroup cleanup failed for '%s': %s", svc_name, strerror(errno));
            }
            return;
        }
        usleep(5000);
    }
    init_log("cgroup cleanup failed for '%s': %s", svc_name, strerror(errno));
}
