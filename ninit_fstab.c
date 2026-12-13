/*
 * ninit_fstab.c -- /etc/fstab parsing and mount handling
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* ---------- /etc/fstab ---------- */
#ifndef FSTAB_PATH
#define FSTAB_PATH "/etc/fstab"
#endif

#ifndef MS_LAZYTIME
#define MS_LAZYTIME (1U << 25)   /* kernel >= 4.0; missing in older glibc headers */
#endif
#ifndef MS_MANDLOCK
#define MS_MANDLOCK (1U << 6)
#endif
#ifndef MS_NOSYMFOLLOW
#define MS_NOSYMFOLLOW (1U << 8) /* kernel >= 5.10 */
#endif
#ifndef MS_SILENT
#define MS_SILENT (1U << 15)
#endif
#ifndef MS_I_VERSION
#define MS_I_VERSION (1U << 23)
#endif

/* Classify fstab options in a single pass (audit SANE-02, expanded
   following PR #2 review):
     1. VFS flags (ro, noatime, lazytime, ...) -> returned as MS_* flags
        for 4th argument of mount(). Inverse counterparts (rw, exec,
        suid, dev, async, atime, diratime) CLEAR opposing bits, and
        "user"/"users"/"owner"/"group" apply mount(8) implied flags —
        all processed left-to-right so later tokens take precedence.
     2. Pure userspace fstab options (_netdev, nofail, x- and X- prefixed,
        comment=*, ...) -> handled by mount(8)/systemd, NOT kernel: logged
        then ignored, never passed along as filesystem data.
     3. "noauto" -> entry is skipped entirely (*skip_reason = SKIP_NOAUTO),
        matching standard `mount -a` boot behavior.
     4. "bind"/"rbind" -> NOT supported: entry skipped with explicit reason
        (*skip_reason = SKIP_BIND) logged by caller.
        Bind mounts change first-column fstab semantics into a source path,
        whereas ninit treats it as a device node/filesystem label; partial
        support leads to silent mount failures.
     5. Other tokens -> filesystem-specific data options (size=, mode=, uid=, ...),
        copied to `data` for 5th argument of mount().
   Flag tokens MUST NOT leak into data buffer: strict filesystem option
   parsers (ext4, tmpfs) reject unknown data options with EINVAL. */
#define SKIP_NONE   0
#define SKIP_NOAUTO 1
#define SKIP_BIND   2
static unsigned long parse_mount_flags(char *opts, char *data, size_t datasz, int *skip_reason)
{
    unsigned long flags = 0;
    char *tok;

    if (data && datasz) data[0] = 0;
    if (skip_reason) *skip_reason = SKIP_NONE;
    if (!opts) return 0;

    /* Tokens processed LEFT TO RIGHT matching mount(8): negating tokens
       clear opposing bits (ro then rw ends up rw), and "user"
       applies implications that can be overridden by subsequent tokens
       (user,exec ends up exec) — PR #2 review items 1 & 2. */
    for (tok = strtok(opts, ","); tok; tok = strtok(NULL, ",")) {
        if (!strcmp(tok, "defaults")) continue;
        else if (!strcmp(tok, "rw"))          flags &= ~(unsigned long)MS_RDONLY;
        else if (!strcmp(tok, "async"))       flags &= ~(unsigned long)MS_SYNCHRONOUS;
        else if (!strcmp(tok, "atime"))       flags &= ~(unsigned long)(MS_NOATIME | MS_RELATIME | MS_STRICTATIME);
        else if (!strcmp(tok, "diratime"))    flags &= ~(unsigned long)MS_NODIRATIME;
        else if (!strcmp(tok, "exec"))        flags &= ~(unsigned long)MS_NOEXEC;
        else if (!strcmp(tok, "suid"))        flags &= ~(unsigned long)MS_NOSUID;
        else if (!strcmp(tok, "dev"))         flags &= ~(unsigned long)MS_NODEV;
        else if (!strcmp(tok, "ro"))          flags |= MS_RDONLY;
        else if (!strcmp(tok, "noexec"))      flags |= MS_NOEXEC;
        else if (!strcmp(tok, "nosuid"))      flags |= MS_NOSUID;
        else if (!strcmp(tok, "nodev"))       flags |= MS_NODEV;
        else if (!strcmp(tok, "sync"))        flags |= MS_SYNCHRONOUS;
        else if (!strcmp(tok, "dirsync"))     flags |= MS_DIRSYNC;
        else if (!strcmp(tok, "remount"))     flags |= MS_REMOUNT;
        else if (!strcmp(tok, "bind"))        flags |= MS_BIND;
        else if (!strcmp(tok, "rbind"))       flags |= MS_BIND | MS_REC;
        else if (!strcmp(tok, "noatime"))     { flags |= MS_NOATIME;     flags &= ~(unsigned long)(MS_RELATIME | MS_STRICTATIME); }
        else if (!strcmp(tok, "relatime"))    { flags |= MS_RELATIME;    flags &= ~(unsigned long)(MS_NOATIME | MS_STRICTATIME); }
        else if (!strcmp(tok, "strictatime")) { flags |= MS_STRICTATIME; flags &= ~(unsigned long)(MS_NOATIME | MS_RELATIME); }
        else if (!strcmp(tok, "nodiratime"))  flags |= MS_NODIRATIME;
        else if (!strcmp(tok, "lazytime"))    flags |= MS_LAZYTIME;
        /* Negations/companions of the VFS flags above: mount(8) consumes
           these, so forwarding them as filesystem data makes strict
           filesystems reject the whole mount with EINVAL. */
        else if (!strcmp(tok, "norelatime"))   flags &= ~(unsigned long)MS_RELATIME;
        else if (!strcmp(tok, "nostrictatime")) flags &= ~(unsigned long)MS_STRICTATIME;
        else if (!strcmp(tok, "nolazytime"))   flags &= ~(unsigned long)MS_LAZYTIME;
        else if (!strcmp(tok, "mand"))         flags |= MS_MANDLOCK;
        else if (!strcmp(tok, "nomand"))       flags &= ~(unsigned long)MS_MANDLOCK;
        else if (!strcmp(tok, "iversion"))     flags |= MS_I_VERSION;
        else if (!strcmp(tok, "noiversion"))   flags &= ~(unsigned long)MS_I_VERSION;
        else if (!strcmp(tok, "silent"))       flags |= MS_SILENT;
        else if (!strcmp(tok, "loud"))         flags &= ~(unsigned long)MS_SILENT;
        else if (!strcmp(tok, "nosymfollow"))  flags |= MS_NOSYMFOLLOW;
        else if (!strcmp(tok, "symfollow"))    flags &= ~(unsigned long)MS_NOSYMFOLLOW;
        else if (!strcmp(tok, "user") || !strcmp(tok, "users")) {
            /* mount(8): user/users implies noexec+nosuid+nodev
               (can be overridden by subsequent exec/suid/dev tokens). */
            flags |= MS_NOEXEC | MS_NOSUID | MS_NODEV;
            init_log("fstab: option '%s' applies noexec,nosuid,nodev", tok);
        }
        else if (!strcmp(tok, "owner") || !strcmp(tok, "group")) {
            /* mount(8): owner/group implies nosuid+nodev. */
            flags |= MS_NOSUID | MS_NODEV;
            init_log("fstab: option '%s' applies nosuid,nodev", tok);
        }
        /* Mount propagation options are separate mount(2) calls in mount(8)
           (MS_PRIVATE/MS_SHARED/MS_SLAVE/MS_UNBINDABLE/MS_MOVE), not VFS
           flags and not filesystem data: forwarding them as data makes
           strict filesystems reject the mount with EINVAL. ninit does not
           implement propagation changes, so log and ignore them. */
        else if (!strcmp(tok, "private") || !strcmp(tok, "rprivate") ||
                 !strcmp(tok, "shared")  || !strcmp(tok, "rshared")  ||
                 !strcmp(tok, "slave")   || !strcmp(tok, "rslave")   ||
                 !strcmp(tok, "unbindable") || !strcmp(tok, "runbindable") ||
                 !strcmp(tok, "move")) {
            init_log("fstab: propagation option '%s' is not applied, ignored", tok);
        }
        else if (!strcmp(tok, "noauto")) {
            if (skip_reason && *skip_reason == SKIP_NONE) *skip_reason = SKIP_NOAUTO;
        }
        else if (!strcmp(tok, "auto") || !strcmp(tok, "nouser") ||
                 !strcmp(tok, "_netdev") || !strcmp(tok, "nofail") ||
                 !strncmp(tok, "x-", 2) || !strncmp(tok, "X-", 2) ||
                 !strncmp(tok, "comment=", 8)) {
            init_log("fstab: option '%s' is userspace-only, ignored", tok);
        }
        else {
            init_log("fstab: option '%s' is not a flag, passed as data", tok);
            if (data && datasz) {
                if (data[0]) strncat(data, ",", datasz - strlen(data) - 1);
                strncat(data, tok, datasz - strlen(data) - 1);
            }
        }
    }
    /* MS_BIND has no negating token: once bind/rbind (including combinations
       like remount,bind) appears, the entry is unsupported and skipped —
       decided here in the parser so callers skip BEFORE creating mountpoints
       (preventing phantom directories for unmounted entries). */
    if ((flags & MS_BIND) && skip_reason && *skip_reason == SKIP_NONE)
        *skip_reason = SKIP_BIND;
    return flags;
}

/* Create directory and parent hierarchy (mkdir -p), mode 0755 for each
   NEWLY created directory (explicit chmod applied so permissions do not
   depend on inherited PID 1 umask; chmod failure aborts entry).
   Entire path is PRE-SCANNED: "." and ".." components are rejected before
   creating any directories, preventing phantom directories on failure
   (fstab entries must not silently normalize to unexpected paths).
   Existing components must be directories: verified using stat() which
   FOLLOWS symlinks — symlinks to directories are accepted, symlinks to files
   or regular file components are rejected with clear diagnostic logs (without
   this, mkdir EEXIST would pass and mount() would fail with ENOTDIR far from
   the root cause). Path must be absolute and fit in buffer (no silent truncation).
   Returns 0 when mountpoint is ready, -1 if entry should be skipped. */
static int mkdir_p(const char *path)
{
    char buf[MAX_LINE];
    size_t len;

    if (!path) return -1;
    len = strlen(path);
    if (path[0] != '/' || len >= sizeof(buf)) {
        init_log("fstab: mountpoint '%s' invalid (must be absolute, max %zu chars)",
                 path, sizeof(buf) - 1);
        return -1;
    }

    /* Pre-scan components: reject "." / ".." before first mkdir call. */
    for (const char *s = path; *s; ) {
        while (*s == '/') s++;
        const char *e = s;
        while (*e && *e != '/') e++;
        size_t clen = (size_t)(e - s);
        if ((clen == 1 && s[0] == '.') ||
            (clen == 2 && s[0] == '.' && s[1] == '.')) {
            init_log("fstab: mountpoint '%s' contains component '%.*s', rejected",
                     path, (int)clen, s);
            return -1;
        }
        s = e;
    }

    memcpy(buf, path, len + 1);

    /* Iterate component-by-component; empty segments (double slashes,
       trailing slash, and "/" itself) resolve to existing directories
       and pass via EEXIST + stat check below. */
    for (char *p = buf + 1; ; p++) {
        if (*p != '/' && *p != '\0') continue;
        char save = *p;
        *p = '\0';
        if (mkdir(buf, 0755) == 0) {
            if (chmod(buf, 0755) < 0) {
                init_log("fstab: chmod '%s' failed: %s", buf, strerror(errno));
                return -1;
            }
        } else if (errno == EEXIST) {
            struct stat st;
            if (stat(buf, &st) < 0) {
                init_log("fstab: stat '%s' failed: %s", buf, strerror(errno));
                return -1;
            }
            if (!S_ISDIR(st.st_mode)) {
                init_log("fstab: component '%s' of mountpoint '%s' is not a directory", buf, path);
                return -1;
            }
        } else {
            init_log("fstab: mkdir '%s' failed: %s", buf, strerror(errno));
            return -1;
        }
        *p = save;
        if (save == '\0') break;
    }
    return 0;
}

/* Decode octal escape sequences in fstab in-place, following getmntent(3)/mount(8):
   backslash followed by EXACTLY three octal digits (\040 space, \011 tab, \012
   newline, \134 backslash, and other \ooo) decodes to a single byte; other
   sequences are left intact. Decoded output is never longer than input,
   making in-place transformation safe. Applied to device and mountpoint fields
   BEFORE other validations (mkdir_p pre-scan, duplicate check), ensuring all
   checks operate on true paths — e.g. \056\056 decoding to ".." is still caught
   by mkdir_p pre-scan. Without decoding (finding PR3-C1), paths with spaces
   created literal directories like "spa\040ce", deviating silently from mount -a.
   Options field is NOT decoded: tokens are comma-separated by parse_mount_flags(),
   and decoded commas (\054) would alter token boundary semantics; spaces in paths
   live in device/mountpoint. */
static void unescape_fstab_field(char *s)
{
    char *r = s, *w = s;
    while (*r) {
        if (r[0] == '\\' && r[1] >= '0' && r[1] <= '7' &&
            r[2] >= '0' && r[2] <= '7' && r[3] >= '0' && r[3] <= '7') {
            unsigned int val = (unsigned int)((r[1] - '0') * 64 + (r[2] - '0') * 8 + (r[3] - '0'));
            if (val > 0 && val <= 255) {
                *w++ = (char)val;
                r += 4;
            } else {
                *w++ = *r++;
            }
        } else {
            *w++ = *r++;
        }
    }
    *w = '\0';
}

/* Two mountpoints are identical if equivalent after collapsing consecutive '/'
   and stripping trailing slashes ("/mnt//x/" and "/mnt/x" are identical;
   "///" and "/" are both "/"). Used for mount_fstab duplicate checking
   and '/' guard. */
static int same_mountpoint(const char *a, const char *b)
{
    if (!a || !b) return 0;
    size_t ia = 0, ib = 0;
    size_t la = strlen(a), lb = strlen(b);

    while (la > 1 && a[la - 1] == '/') la--;
    while (lb > 1 && b[lb - 1] == '/') lb--;

    while (ia < la && ib < lb) {
        if (a[ia] != b[ib]) return 0;
        if (a[ia] == '/') {
            while (ia < la && a[ia] == '/') ia++;
            while (ib < lb && b[ib] == '/') ib++;
        } else {
            ia++;
            ib++;
        }
    }
    return ia == la && ib == lb;
}

/* Format: <device> <mountpoint> <fstype> <options> [dump] [pass]; '#' lines ignored */
static void mount_fstab(void)
{
    FILE *f = fopen(FSTAB_PATH, "r");
    if (!f) {
        init_log("fstab: %s does not exist, skipped", FSTAB_PATH);
        return;
    }
    /* Same fd-based validation as /etc/init.conf: never trust a path that a
       non-root account could have swapped or edited between open and read. */
    if (validate_config_fd(fileno(f), FSTAB_PATH) < 0) {
        fclose(f);
        return;
    }

    /* Mountpoints ALREADY successfully mounted by an earlier entry during
       this pass (finding PR3-C2): mount(2) silently stacks duplicate mounts,
       where top mount options shadow underlying protections (nosuid lost
       without warning). Duplicate entries are now skipped and logged. Only
       SUCCESSFUL mounts are tracked, ensuring first-entry failures do not
       prevent subsequent valid entries from mounting to the same mountpoint.
       This tracking is also used by prepare_filesystems() at shutdown (T8E). */
    /* g_seen_mnt/g_seen_cnt defined at file scope (T8E). */

    char line[MAX_LINE];
    int overlong = 0, has_nul = 0;
    int untracked = 0;
    while (read_line_checked(f, line, sizeof(line), &overlong, &has_nul)) {
        if (overlong) {
            init_log("fstab: line exceeds MAX_LINE (%d), skipped", MAX_LINE);
            continue;
        }
        if (has_nul) {
            init_log("fstab: embedded NUL byte in line, skipped");
            continue;
        }
        line[strcspn(line, "\r\n")] = 0;
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == 0) continue;

        char raw_line[MAX_LINE];
        snprintf(raw_line, sizeof(raw_line), "%s", p);
        char *dev  = strtok(p, " \t");
        char *mnt  = strtok(NULL, " \t");
        char *type = strtok(NULL, " \t");
        char *opts = strtok(NULL, " \t");

        if (!dev || !mnt || !type) {
            init_log("fstab: incomplete line: '%s'", raw_line);
            continue;
        }

        /* Octal escapes decoded prior to any subsequent processing (see
           unescape_fstab_field): logs, mkdir, duplicate checks, and mount()
           all observe true filesystem paths. */
        unescape_fstab_field(dev);
        unescape_fstab_field(mnt);

        /* Options parsed ONCE by parse_mount_flags() from a string copy
           (strtok modifies original string in-place): flag tokens become MS_*
           flags (arg 4) and non-flag tokens become filesystem-specific data
           (arg 5). Flag tokens MUST NOT leak into data — strict option parsers
           (ext4/tmpfs) reject unknown data options with EINVAL (audit SANE-02). */
        char flagbuf[MAX_LINE];
        char databuf[MAX_LINE] = "";
        snprintf(flagbuf, sizeof(flagbuf), "%s", opts ? opts : "");
        int skip_reason = SKIP_NONE;
        unsigned long flags = parse_mount_flags(flagbuf, databuf, sizeof(databuf), &skip_reason);
        /* Skip decisions determined by parser and evaluated here,
           BEFORE mountpoints are created: skipped entries do not leave
           phantom directories on rootfs. */
        if (skip_reason == SKIP_NOAUTO) {
            init_log("fstab: %s -> %s skipped (noauto option)", dev, mnt);
            continue;
        }
        if (skip_reason == SKIP_BIND) {
            init_log("fstab: %s -> %s skipped (bind/rbind not supported)", dev, mnt);
            continue;
        }

        /* Duplicate check runs after parser skip decision, before mkdir:
           skipped entries do not leave phantom directories, identical to
           noauto/bind handling. */
        int is_dup = 0;
        for (int i = 0; i < g_seen_cnt; i++)
            if (same_mountpoint(g_seen_mnt[i], mnt)) { is_dup = 1; break; }
        if (is_dup) {
            init_log("fstab: %s -> %s skipped (duplicate mountpoint, already mounted by previous entry)", dev, mnt);
            continue;
        }

        if (mkdir_p(mnt) < 0) {
            init_log("fstab: %s -> %s skipped (mountpoint could not be prepared)", dev, mnt);
            continue;
        }
        if (mount(dev, mnt, type, flags, databuf[0] ? databuf : NULL) < 0)
            init_log("fstab: mount %s -> %s (%s) [data: %s] failed: %s", dev, mnt, type,
                     databuf[0] ? databuf : "-", strerror(errno));
        else {
            init_log("fstab: mount %s -> %s (%s) [data: %s] ok", dev, mnt, type,
                     databuf[0] ? databuf : "-");
            /* Never record "/" (or "///" normalizing to "/") in g_seen_mnt[],
               otherwise prepare_filesystems() would call umount2("/", MNT_DETACH). */
            if (!same_mountpoint(mnt, "/")) {
                if (g_seen_cnt < MAX_SEEN_MNT) {
                    snprintf(g_seen_mnt[g_seen_cnt++], MAX_LINE, "%s", mnt);
                } else {
                    /* Fixed capacity (ninit_core.c): never drop an entry
                       silently, shutdown would skip unmounting it and the
                       final remount of '/' read-only could fail EBUSY.
                       Log every dropped mount: a one-shot static flag hid
                       all overflows but the first. */
                    untracked++;
                    init_log("fstab: mount tracking table full (%d entries): "
                             "%s NOT tracked (#%d), will not be unmounted at shutdown",
                             MAX_SEEN_MNT, mnt, untracked);
                }
            }
        }
    }
    fclose(f);
}
