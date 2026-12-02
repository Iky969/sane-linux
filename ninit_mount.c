/*
 * ninit_mount.c -- mount helpers, pseudo filesystems, and hostname
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* Implemented later in the entry file; remains here until the cgroup module is
 * extracted. */
static void enable_cgroup_subtree(const char *path);

/* Check whether tgt is already a mountpoint (e.g. from initramfs before
   switch_root) to prevent stacking duplicate mounts or shadowing /run. */
static int is_mounted(const char *tgt)
{
    FILE *fp = fopen("/proc/mounts", "r");
    if (fp) {
        char line[512];
        while (fgets(line, sizeof(line), fp)) {
            char dev[256], mnt[256];
            if (sscanf(line, "%255s %255s", dev, mnt) == 2) {
                if (!strcmp(mnt, tgt)) {
                    fclose(fp);
                    return 1;
                }
            }
        }
        fclose(fp);
        return 0;
    }
    /* Fallback if /proc is not yet mounted: compare st_dev with parent directory */
    struct stat st, pst;
    if (stat(tgt, &st) < 0) return 0;
    char parent[256];
    snprintf(parent, sizeof(parent), "%s/..", tgt);
    if (stat(parent, &pst) < 0) return 0;
    if (st.st_dev != pst.st_dev || st.st_ino == pst.st_ino)
        return 1;
    return 0;
}

static void try_mount(const char *src, const char *tgt, const char *fstype,
                      unsigned long flags, const char *data)
{
    mkdir(tgt, 0755);
    if (is_mounted(tgt)) {
        init_log("%s: %s already mounted", fstype, tgt);
        return;
    }
    if (mount(src, tgt, fstype, flags, data) < 0)
        init_log("mount %s -> %s failed: %s", src, tgt, strerror(errno));
}

static void setup_pseudo_fs(void)
{
    try_mount("proc",     "/proc", "proc",     0, NULL);
    try_mount("sysfs",    "/sys",  "sysfs",    0, NULL);
    try_mount("devtmpfs", "/dev",  "devtmpfs", 0, NULL);
    try_mount("tmpfs",    "/run",  "tmpfs",    MS_NOSUID | MS_NODEV, "mode=0755");
    try_mount("tmpfs",    "/tmp",  "tmpfs",    MS_NOSUID | MS_NODEV, "mode=1777");
    
    mkdir("/var", 0755);
    mkdir("/var/log", 0755);

    /* cgroup v2 (unified): mount only if not already mounted */
    {
        struct stat st;
        if (stat("/sys/fs/cgroup/cgroup.controllers", &st) == 0) {
            init_log("cgroup2: /sys/fs/cgroup already mounted");
        } else {
            mkdir("/sys/fs/cgroup", 0755);
            if (mount("cgroup2", "/sys/fs/cgroup", "cgroup2", 0, NULL) < 0)
                init_log("cgroup2: mount /sys/fs/cgroup failed: %s", strerror(errno));
            else
                init_log("cgroup2: /sys/fs/cgroup mounted");
        }
        enable_cgroup_subtree("/sys/fs/cgroup/cgroup.subtree_control");
    }
}

static void set_hostname(void)
{
    FILE *f = fopen("/etc/hostname", "r");
    if (!f) return;
    char buf[256];
    if (fgets(buf, sizeof(buf), f)) {
        buf[strcspn(buf, "\n")] = 0;
        if (sethostname(buf, strlen(buf)) < 0)
            init_log("sethostname: %s", strerror(errno));
        else
            init_log("hostname = %s", buf);
    }
    fclose(f);
}
