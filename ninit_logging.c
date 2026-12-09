/*
 * ninit_logging.c - log sink formatting and whitespace trimming
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* The format attribute must be visible at the declaration so gcc -Wformat=2
   checks every init_log call site (verify-format-strings.py asserts it). */
static void init_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

/* Defined later in the unity entry point, after this module is included. */
static int move_fd_above_stdio(int fd, int cloexec);

/* Install the log sink descriptor and seed the byte counter from its current
   size: a file left large by a previous boot rotates on the next write instead
   of growing further first. */
static void log_file_set_fd(int fd)
{
    struct stat st;

    log_file_fd = fd;
    log_file_bytes = 0;
    if (fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode))
        log_file_bytes = (long long)st.st_size;
}

/* Move the current log aside and reopen a fresh one. O_NOFOLLOW keeps a
   planted symlink at the log path from redirecting PID 1's writes and
   O_CLOEXEC keeps the descriptor out of every service. */
static void log_file_rotate(void)
{
    if (log_file_rotating) return;
    log_file_rotating = 1;

    if (log_file_fd >= 0) {
        close(log_file_fd);
        log_file_fd = -1;
    }
    int rotated = 0, rename_failed = 0;
    if (rename(LOG_FILE_PATH, LOG_FILE_PATH ".1") == 0) {
        rotated = 1;
    } else if (errno != ENOENT) {
        rename_failed = 1;
        fprintf(stderr, "[ninit] log rotation: rename %s failed: %s\n",
                LOG_FILE_PATH, strerror(errno));
    }

    int fd = open(LOG_FILE_PATH,
                  O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0644);
    log_file_set_fd(fd >= 0 ? move_fd_above_stdio(fd, 1) : -1);

    if (rotated && log_file_fd >= 0) {
        /* The guard stays set while announcing: if the rename had failed the
           file would still be over the cap and this notice would otherwise
           rotate recursively. */
        init_log("log file rotated: %s.1 kept, a new %s started",
                 LOG_FILE_PATH, LOG_FILE_PATH);
    } else if (rotated) {
        fprintf(stderr, "[ninit] log rotation: %s.1 kept but reopening %s failed\n",
                LOG_FILE_PATH, LOG_FILE_PATH);
    } else if (rename_failed && log_file_fd >= 0) {
        /* The counter must keep describing the file. If the rename keeps
           failing (e.g. a directory at ninit.log.1), resetting it would allow
           another full cap of growth every cycle, forever. Truncate in place
           instead; if even that fails, drop the file sink until the next boot
           rather than let the log grow unbounded. */
        if (ftruncate(log_file_fd, 0) == 0) {
            log_file_bytes = 0;
            init_log("log file truncated in place: rotation of %s failed",
                     LOG_FILE_PATH);
        } else {
            close(log_file_fd);
            log_file_fd = -1;
            log_file_bytes = 0;
            fprintf(stderr, "[ninit] log rotation keeps failing, file log disabled\n");
        }
    }
    log_file_rotating = 0;
}

/* Append one formatted line to the global log sink, rotating first when the
   cap would be exceeded. A single line longer than the cap is still written
   once into an empty file, so rotation can never loop on itself. */
static void log_file_write(const char *line, size_t len)
{
    if (log_file_fd < 0 || !line || len == 0) return;

    if (log_file_bytes > 0 && log_file_bytes + (long long)len > LOG_FILE_MAX_BYTES)
        log_file_rotate();
    if (log_file_fd < 0) return;

    size_t off = 0;
    while (off < len) {
        ssize_t n = write(log_file_fd, line + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
    log_file_bytes += (long long)off;
}

static void init_log(const char *fmt, ...)
{
    char buf[1024];
    char time_buf[32];
    time_t now = time(NULL);
    struct tm tm_info;
    localtime_r(&now, &tm_info);
    strftime(time_buf, sizeof(time_buf), "[%Y-%m-%d %H:%M:%S]", &tm_info);

    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    /* 1. Kernel log */
    int kfd = open("/dev/kmsg", O_WRONLY);
    if (kfd >= 0) { dprintf(kfd, "ninit: %s\n", buf); close(kfd); }

    /* 2. Console */
    fprintf(stderr, "%s ninit: %s\n", time_buf, buf);

    /* 3. File log (bounded: rotates at LOG_FILE_MAX_BYTES) */
    if (log_file_fd >= 0) {
        char line[1200];
        int n = snprintf(line, sizeof(line), "%s ninit: %s\n", time_buf, buf);
        if (n > 0) {
            size_t len = (size_t)n < sizeof(line) ? (size_t)n : sizeof(line) - 1;
            log_file_write(line, len);
        }
    }
}

/* Strip leading and trailing whitespace/tabs/CR in-place and return pointer to
   start of trimmed text. Used by /run/initctl command reader. */
static char *trim(char *s)
{
    while (*s == ' ' || *s == '\t' || *s == '\r') s++;
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r')) s[--n] = 0;
    return s;
}
