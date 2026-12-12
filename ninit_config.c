/*
 * ninit_config.c -- service configuration parser and validators
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* Read a line from f into buf (capacity size), detecting BOTH overlong lines
   (more than size - 1 content bytes) AND embedded NUL bytes (audit P2 #8).
   Previously fgets() + strlen() missed lines > MAX_LINE-1 when an embedded
   '\0' stopped strlen() early, allowing the tail fragment to be parsed as a
   separate phantom entry.
   The LF terminator is not content: it is consumed but never stored, so a
   line of exactly size - 1 characters is accepted whether it ends with LF,
   CRLF or EOF (previously a 1023-character LF line was rejected while the
   same line at EOF was accepted).
   Returns 1 if a line was read (0 at EOF). Sets *overlong = 1 if the line
   exceeded size - 1 content bytes (draining the remainder up to '\n'/EOF),
   and *has_nul = 1 if any NUL byte was encountered. */
static int read_line_checked(FILE *f, char *buf, size_t size,
                             int *overlong, int *has_nul)
{
    if (overlong) *overlong = 0;
    if (has_nul) *has_nul = 0;
    if (!f || !buf || size < 2) return 0;

    size_t i = 0;
    int c;
    int is_over = 0;
    while ((c = fgetc(f)) != EOF) {
        if (c == '\0' && has_nul) *has_nul = 1;
        if (c == '\n') break;   /* terminator: consumed, never stored */
        if (c == '\r') {
            /* A CR that belongs to a CRLF terminator is not content, so a
               line of exactly size - 1 characters stays accepted. A lone CR
               is ordinary content. */
            int next = fgetc(f);
            if (next == '\n') break;
            if (next != EOF) ungetc(next, f);
        }
        if (i < size - 1) {
            buf[i++] = (char)c;
        } else {
            is_over = 1;
            while (c != EOF && c != '\n') {
                c = fgetc(f);
                if (c == '\0' && has_nul) *has_nul = 1;
            }
            break;
        }
    }
    if (i == 0 && c == EOF && !is_over) return 0;
    if (overlong) *overlong = is_over;
    buf[i] = '\0';
    return 1;
}

/* Validate cpu_max format: <quota> <period> (positive numbers separated by single space) */
static int validate_cpu_max(const char *s)
{
    if (!s || !*s) return 0;
    const char *sp = strchr(s, ' ');
    if (!sp) return 0;
    if (strchr(sp + 1, ' ')) return 0; /* reject if more than one space */
    if (sp == s || *(sp + 1) == '\0') return 0; /* empty quota or period */

    for (const char *p = s; p < sp; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }
    for (const char *p = sp + 1; *p; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }

    errno = 0;
    unsigned long long quota = strtoull(s, NULL, 10);
    if (errno == ERANGE || quota == 0) return 0;

    errno = 0;
    unsigned long long period = strtoull(sp + 1, NULL, 10);
    if (errno == ERANGE || period == 0) return 0;

    return 1;
}

/* Validate memory_max format: 'max' or number with K, M, G units (or raw bytes) */
static int validate_memory_max(const char *s)
{
    if (!s || !*s) return 0;
    if (strcmp(s, "max") == 0) return 1;

    size_t len = strlen(s);
    size_t num_len = len;
    char last = s[len - 1];
    unsigned long long unit = 1;

    if (last == 'k' || last == 'K') {
        if (len < 2) return 0;
        num_len = len - 1;
        unit = 1024ULL;
    } else if (last == 'm' || last == 'M') {
        if (len < 2) return 0;
        num_len = len - 1;
        unit = 1024ULL * 1024;
    } else if (last == 'g' || last == 'G') {
        if (len < 2) return 0;
        num_len = len - 1;
        unit = 1024ULL * 1024 * 1024;
    }

    for (size_t i = 0; i < num_len; i++) {
        if (!isdigit((unsigned char)s[i])) return 0;
    }

    errno = 0;
    unsigned long long val = strtoull(s, NULL, 10);
    if (errno == ERANGE || val == 0) return 0;
    /* The unit is applied by the kernel (memparse shifts left) without an
       overflow check, so a value that fits in u64 but overflows after
       scaling would wrap silently: e.g. 2^54 K == 2^64 -> 0, i.e.
       memory.max=0, OOM-killing every process in the leaf. Reject instead. */
    if (val > ~0ULL / unit) return 0;

    return 1;
}

/* Validate pids_max format: 'max' or positive integer */
static int validate_pids_max(const char *s)
{
    if (!s || !*s) return 0;
    if (strcmp(s, "max") == 0) return 1;

    for (const char *p = s; *p; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }

    errno = 0;
    unsigned long long val = strtoull(s, NULL, 10);
    if (errno == ERANGE || val == 0) return 0;

    return 1;
}

/* Helper: Safe tokenizer that preserves empty fields (unlike strtok).
   Extracts next field delimited by ':' and advances string pointer. */
static char *next_colon_field(char **p)
{
    if (!p || !*p) return NULL;
    char *start = *p;
    char *colon = strchr(start, ':');
    if (colon) {
        *colon = '\0';
        *p = colon + 1;
    } else {
        *p = NULL;
    }
    return start;
}

/* Helper: Strict numeric ID validation for UID/GID.
   Requires: non-empty, all decimal digits, valid numeric range, no trailing characters.
   Explicitly accepts 0 only when str consists exclusively of valid digits (e.g. "0"). */
static int parse_numeric_id(const char *str, unsigned long *out_val)
{
    if (!str || *str == '\0') return -1;
    for (const char *p = str; *p; p++) {
        if (!isdigit((unsigned char)*p)) return -1;
    }
    char *endptr = NULL;
    errno = 0;
    unsigned long val = strtoul(str, &endptr, 10);
    if (errno != 0 || endptr == str || *endptr != '\0') return -1;
    /* Reject (uid_t)-1 / (gid_t)-1 (4294967295): Linux setresuid/setresgid treat
       -1 as a no-op returning 0, leaving UID/GID 0 intact. */
    if (val >= (unsigned long)(uid_t)-1 || val >= (unsigned long)(gid_t)-1) return -1;
    *out_val = val;
    return 0;
}

/* Bounded copy that always NUL-terminates (no -Wformat-truncation noise from
   copying a MAX_LINE field into a smaller identity buffer). */
static void copy_trunc(char *dst, size_t dst_sz, const char *src)
{
    if (!dst || !src || dst_sz == 0) return;
    size_t n = strlen(src);
    if (n >= dst_sz) n = dst_sz - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static int lookup_user(const char *name_or_uid, uid_t *out_uid, gid_t *out_gid,
                       char *out_name, size_t out_name_sz)
{
    if (!name_or_uid || !*name_or_uid) return -1;

    unsigned long u = 0;
    if (parse_numeric_id(name_or_uid, &u) == 0) {
        /* T4: a numeric UID is no longer accepted blindly. It must name an
           account that actually exists in /etc/passwd, and numeric 0 is
           rejected outright -- write :user=root instead, so a typo such as
           :user=0 can never silently keep a service running as root. */
        if (u == 0) return -1;
        *out_uid = (uid_t)u;
        *out_gid = (gid_t)u;

        int found = 0;
        FILE *f = fopen("/etc/passwd", "r");
        if (!f) return -1;
        char buf[MAX_LINE];
        while (fgets(buf, sizeof(buf), f)) {
            buf[strcspn(buf, "\n")] = 0;
            char *ptr = buf;
            char *u_name = next_colon_field(&ptr);
            char *u_pwd  = next_colon_field(&ptr);
            char *u_uid  = next_colon_field(&ptr);
            char *u_gid  = next_colon_field(&ptr);

            if (u_name && u_pwd && u_uid && u_gid) {
                unsigned long rec_uid = 0, rec_gid = 0;
                if (parse_numeric_id(u_uid, &rec_uid) == 0 && rec_uid == u) {
                    if (parse_numeric_id(u_gid, &rec_gid) == 0) {
                        *out_gid = (gid_t)rec_gid;
                        copy_trunc(out_name, out_name_sz, u_name);
                        found = 1;
                        break;
                    }
                }
            }
        }
        fclose(f);
        return found ? 0 : -1;
    }

    FILE *f = fopen("/etc/passwd", "r");
    if (!f) return -1;

    char buf[MAX_LINE];
    int found = 0;
    while (fgets(buf, sizeof(buf), f)) {
        buf[strcspn(buf, "\n")] = 0;
        char *ptr = buf;
        char *u_name = next_colon_field(&ptr);
        char *u_pwd  = next_colon_field(&ptr);
        char *u_uid  = next_colon_field(&ptr);
        char *u_gid  = next_colon_field(&ptr);

        if (u_name && *u_name && u_pwd && u_uid && u_gid) {
            if (strcmp(u_name, name_or_uid) == 0) {
                unsigned long parsed_uid = 0, parsed_gid = 0;
                if (parse_numeric_id(u_uid, &parsed_uid) == 0 &&
                    parse_numeric_id(u_gid, &parsed_gid) == 0) {
                    *out_uid = (uid_t)parsed_uid;
                    *out_gid = (gid_t)parsed_gid;
                    copy_trunc(out_name, out_name_sz, u_name);
                    found = 1;
                    break;
                }
            }
        }
    }
    fclose(f);
    return found ? 0 : -1;
}

static int lookup_group(const char *name_or_gid, gid_t *out_gid)
{
    if (!name_or_gid || !*name_or_gid) return -1;

    unsigned long g = 0;
    if (parse_numeric_id(name_or_gid, &g) == 0) {
        /* T4: same rule as lookup_user -- numeric 0 is rejected (use
           :group=root), and any other numeric GID must exist in /etc/group. */
        if (g == 0) return -1;
        FILE *gf = fopen("/etc/group", "r");
        if (!gf) return -1;
        int gfound = 0;
        char gbuf[MAX_LINE];
        while (fgets(gbuf, sizeof(gbuf), gf)) {
            gbuf[strcspn(gbuf, "\n")] = 0;
            char *gptr = gbuf;
            char *g_name = next_colon_field(&gptr);
            char *g_pwd  = next_colon_field(&gptr);
            char *g_gid  = next_colon_field(&gptr);
            if (g_name && g_pwd && g_gid) {
                unsigned long rec_gid = 0;
                if (parse_numeric_id(g_gid, &rec_gid) == 0 && rec_gid == g) {
                    gfound = 1;
                    break;
                }
            }
        }
        fclose(gf);
        if (!gfound) return -1;
        *out_gid = (gid_t)g;
        return 0;
    }

    FILE *f = fopen("/etc/group", "r");
    if (!f) return -1;

    char buf[MAX_LINE];
    int found = 0;
    while (fgets(buf, sizeof(buf), f)) {
        buf[strcspn(buf, "\n")] = 0;
        char *ptr = buf;
        char *g_name = next_colon_field(&ptr);
        char *g_pwd  = next_colon_field(&ptr);
        char *g_gid  = next_colon_field(&ptr);

        if (g_name && *g_name && g_pwd && g_gid) {
            if (strcmp(g_name, name_or_gid) == 0) {
                unsigned long parsed_gid = 0;
                if (parse_numeric_id(g_gid, &parsed_gid) == 0) {
                    *out_gid = (gid_t)parsed_gid;
                    found = 1;
                    break;
                }
            }
        }
    }
    fclose(f);
    return found ? 0 : -1;
}

/* Read one colon-separated record of arbitrary length: a very long field
   (e.g. a >1KB GECOS) must not hide the fields after it. Field i is copied
   (truncated to cap[i]) into out[i] when that buffer is non-NULL. Returns the
   number of fields in the record, or 0 at EOF. */
static int read_colon_record(FILE *f, char *const *out, const size_t *cap, int nfields)
{
    int ch, field = 0, any = 0;
    size_t len[8] = { 0 };

    /* Only the first 8 fields can be extracted; extra fields are still
       consumed so the next record starts at the right place. */
    if (nfields > (int)(sizeof(len) / sizeof(len[0])))
        nfields = (int)(sizeof(len) / sizeof(len[0]));
    for (int i = 0; i < nfields; i++)
        if (out[i] && cap[i]) out[i][0] = '\0';
    while ((ch = fgetc(f)) != EOF) {
        any = 1;
        if (ch == '\n') break;
        if (ch == ':') { field++; continue; }
        if (field < nfields && out[field] && cap[field] > 0 &&
            len[field] < cap[field] - 1) {
            out[field][len[field]++] = (char)ch;
            out[field][len[field]] = '\0';
        }
    }
    return any ? field + 1 : 0;
}

/* Resolve the home directory of the exact account selected at parse time for
   the explicit service environment. Matching by name (not only by uid) matters
   when two passwd entries share a uid: a uid-only lookup could pick the other
   entry and hand the service a foreign HOME/USER/LOGNAME. /etc/passwd is parsed
   directly, like lookup_user()/lookup_group(), so PID 1 never depends on NSS
   modules in a static binary. Returns 1 on success, 0 when the account has no
   entry. */
static int lookup_account_by_name(const char *acct, char *home, size_t home_sz)
{
    if (!acct || !*acct || home_sz == 0) return 0;

    FILE *f = fopen("/etc/passwd", "r");
    if (!f) return 0;

    char u_name[MAX_LINE] = "", u_uid[32] = "", u_home[MAX_LINE] = "";
    char *fields[6] = { u_name, NULL, u_uid, NULL, NULL, u_home };
    size_t caps[6] = { sizeof(u_name), 0, sizeof(u_uid), 0, 0, sizeof(u_home) };
    int found = 0, nf;
    while ((nf = read_colon_record(f, fields, caps, 6)) > 0) {
        unsigned long parsed_uid = 0;
        if (nf < 6 || !u_name[0] || parse_numeric_id(u_uid, &parsed_uid) < 0)
            continue;
        if (strcmp(u_name, acct) != 0)
            continue;
        snprintf(home, home_sz, "%s", u_home[0] ? u_home : "/");
        found = 1;
        break;
    }
    fclose(f);
    return found;
}

/* Return 1 when p points to a ':key=' option tag candidate (identifier key
 * starting with [A-Za-z_] followed by [A-Za-z0-9_-]* and '='). */
static int is_option_tag_candidate(const char *p)
{
    if (!p || p[0] != ':') return 0;
    if (!isalpha((unsigned char)p[1]) && p[1] != '_') return 0;
    const char *q = p + 2;
    while (*q && (isalnum((unsigned char)*q) || *q == '_' || *q == '-'))
        q++;
    return *q == '=';
}

/* Find the earliest ninit option tag (:key=) outside single/double quotes so
 * commands containing ':', quoted strings, or backslash escapes remain intact.
 * Backslash escapes are honored everywhere EXCEPT inside '...' (POSIX shell).
 * Returns 0 on success (*out_tag is NULL or points to the first ':key=' tag),
 * or -1 if cmd ends with an unbalanced single or double quote. */
static int find_option_tag_start(char *cmd, char **out_tag)
{
    char quote = 0;
    *out_tag = NULL;

    for (char *p = cmd; *p; p++) {
        if (quote != '\'' && *p == '\\') {
            if (*(p + 1) != '\0') {
                p++;
                continue;
            }
            break;
        }
        if (quote) {
            if (*p == quote)
                quote = 0;
            continue;
        }
        if (*p == '"' || *p == '\'') {
            quote = *p;
            continue;
        }
        if (is_option_tag_candidate(p)) {
            *out_tag = p;
            return 0;
        }
    }
    if (quote != 0)
        return -1;
    return 0;
}

/* Expected owner of a configuration file. Production PID 1 runs as root and
   must refuse anything a non-root account could have modified. Test builds
   (ninit-test / fuzz driver) may run as an ordinary user or inside a user
   namespace, so they compare against the effective uid instead; this is a
   build-time override, never a runtime environment knob. */
static uid_t config_file_owner(void)
{
#if defined(NINIT_TESTING) || defined(NINIT_FUZZ)
    return geteuid();
#else
    return 0;
#endif
}

/* Validate an ALREADY OPENED configuration file through its descriptor.
   fstat(fileno(f)) instead of stat(path) closes the race where the path is
   replaced between the check and the parse: the fd keeps pointing at the file
   that was actually opened. Requirements: regular file, expected owner, and
   no group/world write permission. Returns 0 when safe, -1 when refused. */
static int validate_config_fd(int fd, const char *path)
{
    struct stat st;
    uid_t owner = config_file_owner();

    if (fstat(fd, &st) < 0) {
        init_log("Security: fstat %s failed: %s, refused", path, strerror(errno));
        return -1;
    }
    if (!S_ISREG(st.st_mode)) {
        init_log("Security: %s is not a regular file, refused", path);
        return -1;
    }
    if (st.st_uid != owner) {
        init_log("Security: %s owned by uid %u, expected %u, refused",
                 path, (unsigned)st.st_uid, (unsigned)owner);
        return -1;
    }
    if ((st.st_mode & 0022) != 0) {
        init_log("Security: %s is group/world-writable (mode %04o), refused",
                 path, (unsigned)(st.st_mode & 07777));
        return -1;
    }
    return 0;
}

static int parse_config(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) { init_log("open %s failed: %s", path, strerror(errno)); return -1; }
    if (validate_config_fd(fileno(f), path) < 0) { fclose(f); return -1; }

    char line[MAX_LINE];
    int overlong = 0, has_nul = 0;
    while (read_line_checked(f, line, sizeof(line), &overlong, &has_nul)) {
        if (overlong) {
            init_log("Parse err: line exceeds MAX_LINE (%d), line rejected", MAX_LINE);
            continue;
        }
        if (has_nul) {
            init_log("Parse err: embedded NUL byte in line, entry rejected");
            continue;
        }
        /* read_line_checked() consumed the LF terminator, so at most one
           trailing CR (CRLF line ending) remains. Strip only that: truncating
           at the first CR anywhere would silently drop the rest of a
           malformed line (a CR-only file would register just its first
           service per line and lose the others without a diagnostic). */
        size_t linelen = strlen(line);
        if (linelen > 0 && line[linelen - 1] == '\r')
            line[--linelen] = '\0';
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == 0) continue;
        if (strchr(line, '\r')) {
            init_log("Parse err: embedded CR in line, entry rejected");
            continue;
        }

        if (num_services >= MAX_SERVICES) {
            init_log("Warning: limit of %d services reached, '%s' ignored", MAX_SERVICES, p);
            continue;
        }

        char *name = p;
        char *c1 = strchr(p, ':'); if (!c1) { init_log("Parse err: no mode in %s", name); continue; }
        *c1 = 0;
        char *mode = c1 + 1;
        char *c2 = strchr(mode, ':'); if (!c2) { init_log("Parse err: no cmd in %s", name); continue; }
        *c2 = 0;
        char *cmd = c2 + 1;

        /* Service Name Validation: cannot contain '/' (used for cgroup directory) */
        if (strchr(name, '/')) {
            init_log("Parse err: service name '%s' cannot contain '/'", name);
            continue;
        }

        /* Reject empty names, ".", "..", or names containing "..": cgroup paths
           are constructed as CGROUP_BASE/<name>, and "."/".." components would
           allow path traversal escaping the base directory (SANE-06-02). */
        if (name[0] == '\0' || strcmp(name, ".") == 0 ||
            strcmp(name, "..") == 0 || strstr(name, "..") != NULL) {
            init_log("Parse err: service name '%s' invalid (empty, '.', '..' or contains '..'), entry rejected",
                     name);
            continue;
        }

        /* Reject duplicate names: find_service() always resolves to the first
           occurrence, so a second entry would silently share cgroup leaves,
           dependencies, and respawn schedules with the first (SANE-06-03). */
        if (find_service(name) >= 0) {
            init_log("Parse err: service name '%s' already registered, duplicate entry rejected", name);
            continue;
        }

        /* Mode Validation before option scanning: an unknown mode is a
           configuration error, and validating it first keeps un-named
           '<mode>:<cmd>' snippets classified as unknown mode rather than
           failing on quotes inside the misaligned cmd fragment. */
        int is_respawn = 0;
        if (strcmp(mode, "respawn") == 0) is_respawn = 1;
        else if (strcmp(mode, "once") != 0) {
            init_log("Parse err: unknown mode '%s' for '%s', entry rejected", mode, name);
            continue;
        }

        /* Scan for option tags (:requires=, :memory_max=, :cpu_max=, :pids_max=, :timeout=, :grace=, :user=, :group=, :on_fail=) */
        char *deps = "";
        char *mem_max = "";
        char *cpu_limit = "";
        char *pids_limit = "";
        int timeout_val = ONCE_START_TIMEOUT;
        int grace_val = SIGTERM_GRACE_SECS;   /* T13: SIGTERM -> SIGKILL grace window */
        int on_fail_rescue_val = 0;
        int user_seen = 0;
        int group_seen = 0;
        uid_t user_uid = 0;
        gid_t user_gid = 0;
        char  user_acct[MAX_LINE] = "root";
        gid_t group_gid = 0;
        int opt_err = 0;

        /* Find the earliest occurring tag outside quotes so commands containing ':' remain intact */
        char *first_tag = NULL;
        if (find_option_tag_start(cmd, &first_tag) < 0) {
            init_log("Parse err: unbalanced quote in command for service '%s', entry rejected", name);
            continue;
        }

        if (first_tag) {
            *first_tag = 0; /* Split cmd right before first option tag */
            char *scan = first_tag + 1;
            while (scan && *scan) {
                char *next_tag = strchr(scan, ':');
                if (next_tag) *next_tag = 0;

                if (strncmp(scan, "requires=", 9) == 0) {
                    deps = trim(scan + 9);
                } else if (strncmp(scan, "memory_max=", 11) == 0) {
                    mem_max = trim(scan + 11);
                    if (mem_max[0] == '\0' || !validate_memory_max(mem_max)) {
                        init_log("Parse err: invalid memory_max '%s' on service '%s', limit ignored",
                                 mem_max, name);
                        mem_max = "";
                    }
                } else if (strncmp(scan, "cpu_max=", 8) == 0) {
                    cpu_limit = trim(scan + 8);
                    if (cpu_limit[0] == '\0' || !validate_cpu_max(cpu_limit)) {
                        init_log("Parse err: invalid cpu_max '%s' on service '%s', limit ignored",
                                 cpu_limit, name);
                        cpu_limit = "";
                    }
                } else if (strncmp(scan, "pids_max=", 9) == 0) {
                    pids_limit = trim(scan + 9);
                    if (pids_limit[0] == '\0' || !validate_pids_max(pids_limit)) {
                        init_log("Parse err: invalid pids_max '%s' on service '%s', limit ignored",
                                 pids_limit, name);
                        pids_limit = "";
                    }
                } else if (strncmp(scan, "user=", 5) == 0) {
                    user_seen = 1;
                    char *uval = trim(scan + 5);
                    if (*uval == '\0') {
                        init_log("Parse err: empty user option on service '%s', entry rejected", name);
                        opt_err = 1;
                    } else {
                        uid_t tmp_u = 0;
                        gid_t tmp_g = 0;
                        char  tmp_name[MAX_LINE] = "";
                        if (lookup_user(uval, &tmp_u, &tmp_g, tmp_name, sizeof(tmp_name)) < 0) {
                            init_log("Parse err: user '%s' on service '%s' could not be resolved, entry rejected",
                                     uval, name);
                            opt_err = 1;
                        } else {
                            user_uid = tmp_u;
                            user_gid = tmp_g;
                            snprintf(user_acct, sizeof(user_acct), "%s", tmp_name);
                        }
                    }
                } else if (strncmp(scan, "group=", 6) == 0) {
                    group_seen = 1;
                    char *gval = trim(scan + 6);
                    if (*gval == '\0') {
                        init_log("Parse err: empty group option on service '%s', entry rejected", name);
                        opt_err = 1;
                    } else {
                        gid_t tmp_g = 0;
                        if (lookup_group(gval, &tmp_g) < 0) {
                            init_log("Parse err: group '%s' on service '%s' could not be resolved, entry rejected",
                                     gval, name);
                            opt_err = 1;
                        } else {
                            group_gid = tmp_g;
                        }
                    }
                } else if (strncmp(scan, "timeout=", 8) == 0) {
                    char *tout_str = trim(scan + 8);
                    if (strcmp(tout_str, "0") == 0 || strcmp(tout_str, "none") == 0 ||
                        strcmp(tout_str, "infinity") == 0) {
                        timeout_val = 0;
                    } else {
                        int valid = 1;
                        if (!*tout_str || strlen(tout_str) > 10) valid = 0;
                        for (const char *tp = tout_str; *tp; tp++) {
                            if (!isdigit((unsigned char)*tp)) { valid = 0; break; }
                        }
                        if (valid) {
                            long v = strtol(tout_str, NULL, 10);
                            if (v > 0 && v <= 86400) {
                                timeout_val = (int)v;
                            } else {
                                init_log("Parse err: timeout '%s' out of range (1-86400s) on service '%s', using default %ds",
                                         tout_str, name, ONCE_START_TIMEOUT);
                                timeout_val = ONCE_START_TIMEOUT;
                            }
                        } else {
                            init_log("Parse err: invalid timeout format '%s' on service '%s', using default %ds",
                                     tout_str, name, ONCE_START_TIMEOUT);
                            timeout_val = ONCE_START_TIMEOUT;
                        }
                    }
                } else if (strncmp(scan, "grace=", 6) == 0) {
                    /* T13: per-service SIGTERM grace window, same validation style
                       as :timeout= — digits only, bounded, default on rejection.
                       grace=0 is accepted and means "escalate immediately". */
                    char *gr_str = trim(scan + 6);
                    int valid = 1;
                    if (!*gr_str || strlen(gr_str) > 6) valid = 0;
                    for (const char *gp = gr_str; *gp; gp++) {
                        if (!isdigit((unsigned char)*gp)) { valid = 0; break; }
                    }
                    if (valid) {
                        long v = strtol(gr_str, NULL, 10);
                        if (v >= 0 && v <= 3600) {
                            grace_val = (int)v;
                        } else {
                            init_log("Parse err: grace '%s' out of range (0-3600s) on service '%s', using default %ds",
                                     gr_str, name, SIGTERM_GRACE_SECS);
                            grace_val = SIGTERM_GRACE_SECS;
                        }
                    } else {
                        init_log("Parse err: invalid grace format '%s' on service '%s', using default %ds",
                                 gr_str, name, SIGTERM_GRACE_SECS);
                        grace_val = SIGTERM_GRACE_SECS;
                    }
                } else if (strncmp(scan, "on_fail=", 8) == 0) {
                    char *of_str = trim(scan + 8);
                    if (strcmp(of_str, "rescue") == 0) {
                        on_fail_rescue_val = 1;
                    } else if (strcmp(of_str, "fail") == 0 || strcmp(of_str, "none") == 0) {
                        on_fail_rescue_val = 0;
                    } else {
                        init_log("Parse err: invalid on_fail '%s' on service '%s', ignored",
                                 of_str, name);
                        on_fail_rescue_val = 0;
                    }
                } else if (*scan == '\0') {
                    init_log("Parse err: empty option on service '%s', entry rejected", name);
                    opt_err = 1;
                    break;
                } else {
                    init_log("Parse err: unknown option '%s' on service '%s', entry rejected", scan, name);
                    opt_err = 1;
                    break;
                }

                if (next_tag && next_tag[1] == '\0') {
                    init_log("Parse err: empty option on service '%s', entry rejected", name);
                    opt_err = 1;
                    break;
                }
                scan = next_tag ? next_tag + 1 : NULL;
            }
        }

        /* Resolve user / group for privilege dropping (FEAT-62) */
        uid_t parsed_uid = 0;
        gid_t parsed_gid = 0;
        int need_drop = 0;

        if (group_seen && !user_seen) {
            /* A group without a user would keep uid 0 (setresuid(0,0,0))
               while looking like a privilege-dropped service: fail closed
               at parse time, consistent with the other entry rejections. */
            init_log("Parse err: group option on service '%s' requires user option, entry rejected", name);
            continue;
        }
        if (opt_err)
            continue;
        if (user_seen) {
            need_drop = 1;
            parsed_uid = user_uid;
            parsed_gid = group_seen ? group_gid : user_gid;
        }

        /* Reject entries where fields exceed buffer limits (audit SANE-03):
           earlier versions only warned and registered TRUNCATED services — names
           could collide with other services, commands could alter semantics, and
           truncated dependencies could point to invalid service names. Rejecting
           the entry fail-closed is safer than running with modified configuration. */
        int too_long = 0;
        if (strlen(name) >= sizeof(services[num_services].name)) {
            init_log("Parse err: service name too long (length %zu > max %d), entry rejected",
                     strlen(name), (int)sizeof(services[num_services].name) - 1);
            too_long = 1;
        }
        if (strlen(cmd) >= sizeof(services[num_services].cmd)) {
            init_log("Parse err: service command '%s' too long (length %zu > max %d), entry rejected",
                     name, strlen(cmd), (int)sizeof(services[num_services].cmd) - 1);
            too_long = 1;
        }
        if (strlen(deps) >= sizeof(services[num_services].deps_str)) {
            init_log("Parse err: service dependency '%s' too long (length %zu > max %d), entry rejected",
                     name, strlen(deps), (int)sizeof(services[num_services].deps_str) - 1);
            too_long = 1;
        }
        if (strlen(mem_max) >= sizeof(services[num_services].memory_max)) {
            init_log("Parse err: service memory_max '%s' too long (length %zu > max %d), entry rejected",
                     name, strlen(mem_max), (int)sizeof(services[num_services].memory_max) - 1);
            too_long = 1;
        }
        if (strlen(cpu_limit) >= sizeof(services[num_services].cpu_max)) {
            init_log("Parse err: service cpu_max '%s' too long (length %zu > max %d), entry rejected",
                     name, strlen(cpu_limit), (int)sizeof(services[num_services].cpu_max) - 1);
            too_long = 1;
        }
        if (strlen(pids_limit) >= sizeof(services[num_services].pids_max)) {
            init_log("Parse err: service pids_max '%s' too long (length %zu > max %d), entry rejected",
                     name, strlen(pids_limit), (int)sizeof(services[num_services].pids_max) - 1);
            too_long = 1;
        }
        if (too_long) continue;

        /* Bound precision to destination size to eliminate -Wformat-truncation warnings (name max 127 chars) */
        snprintf(services[num_services].name, sizeof(services[num_services].name), "%.*s",
                 (int)sizeof(services[num_services].name) - 1, name);
        snprintf(services[num_services].cmd,  sizeof(services[num_services].cmd),  "%.*s",
                 (int)sizeof(services[num_services].cmd) - 1, cmd);
        snprintf(services[num_services].deps_str, sizeof(services[num_services].deps_str), "%.*s",
                 (int)sizeof(services[num_services].deps_str) - 1, deps);
        snprintf(services[num_services].memory_max, sizeof(services[num_services].memory_max), "%.*s",
                 (int)sizeof(services[num_services].memory_max) - 1, mem_max);
        snprintf(services[num_services].cpu_max, sizeof(services[num_services].cpu_max), "%.*s",
                 (int)sizeof(services[num_services].cpu_max) - 1, cpu_limit);
        snprintf(services[num_services].pids_max, sizeof(services[num_services].pids_max), "%.*s",
                 (int)sizeof(services[num_services].pids_max) - 1, pids_limit);
        services[num_services].respawn      = is_respawn;
        services[num_services].need_respawn = 0;
        services[num_services].spawn_tries  = 0;
        services[num_services].crash_count  = 0;
        services[num_services].respawn_delay = RESPAWN_DELAY;
        services[num_services].timeout      = timeout_val;
        services[num_services].cgroup_fail_open = 0;
        services[num_services].pid          = 0;
        services[num_services].pgid         = 0;
        services[num_services].last_start   = 0;
        services[num_services].grace        = grace_val;
        services[num_services].sigkill_sent = 0;
        services[num_services].fork_tries   = 0;
        services[num_services].fork_retry_at = 0;
        services[num_services].fork_first_logged = 0;
        services[num_services].uid          = parsed_uid;
        services[num_services].gid          = parsed_gid;
        services[num_services].need_drop    = need_drop;
        snprintf(services[num_services].acct, sizeof(services[num_services].acct),
                 "%s", user_acct);
        services[num_services].manual_stop  = 0;
        services[num_services].restart_pending = 0;
        services[num_services].on_fail_rescue = on_fail_rescue_val;
        services[num_services].state        = SVC_STATE_STOPPED;
        /* T10: registration is not a transition (no log), while publishing
           initial STOPPED state file so sane-ctl status/stop sees dep-waiting services. */
        svc_set_state(&services[num_services], SVC_STATE_STOPPED);
        svc_write_state_file(&services[num_services]);
        num_services++;
    }
    fclose(f);
    return 0;
}
