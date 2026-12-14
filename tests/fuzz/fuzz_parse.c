/*
 * fuzz_parse.c -- ASan + UBSan driver for ninit's input parsers.
 *
 * Built and fed by scripts/fuzz-parsers.sh; see tests/fuzz/README.md for the
 * corpus layout and how to extend the harness.
 *
 * mount_fstab() is executed for real, but mount(2), mkdir(2) and chmod(2) are
 * replaced by recording stubs (below), so arbitrary fstab input runs end-to-end
 * without touching the host filesystem. State file writes are disabled via
 * NINIT_FUZZ so parse_config() never touches /run either.
 *
 * Modes:
 *   config  <file>                    -> parse_config + validate_dependencies + sort_services
 *   fstab   <file>                    -> mount_fstab (stubbed syscalls) + option classifier
 *   initctl <file>                    -> initctl_parse_next against a reference model
 *   readline <file>                   -> read_line_checked against a byte-exact model
 *   mutate  <seed> <iters> [start]     -> deterministic token mutations, all parsers
 *   mutate-file <file> <seed> <iters>  -> deterministic byte mutations of a corpus seed
 *   verify  <unused>                  -> deterministic contract assertions
 *
 * Every mode asserts invariants and prints "FUZZ INVARIANT: ..." and exits 1
 * on violation; sanitizer findings are reported by the runtime instead.
 * The mutation loops write the input of the FIRST failing iteration to
 * $FUZZ_REPRO (with a .meta sidecar) and stop there, so a failing iteration
 * can be replayed exactly.
 */
#define NINIT_FUZZ 1
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <sys/types.h>

/* ninit's parsers take real files and really mount(2)/mkdir(2). Redirect the
   libc entry points to recording stubs so the production code paths run
   unchanged while the host filesystem stays untouched. The stubs are defined
   after the unity include; the prototypes keep the renamed declarations from
   the system headers compatible (internal linkage is preserved). */
static int fuzz_mount(const char *source, const char *target, const char *fstype,
                      unsigned long mountflags, const void *data);
static int fuzz_mkdir(const char *path, mode_t mode);
static int fuzz_chmod(const char *path, mode_t mode);
#define mount fuzz_mount
#define mkdir fuzz_mkdir
#define chmod fuzz_chmod

/* mount_fstab() opens FSTAB_PATH; point it at the file under test. */
static const char *fuzz_fstab_path = "/nonexistent";
#define FSTAB_PATH fuzz_fstab_path

#define main ninit_main_unused      /* ninit.c: main() refuses to run as non-PID-1 */
#include "../../ninit.c"
#undef main
#undef mount
#undef mkdir
#undef chmod
#undef FSTAB_PATH

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <limits.h>

#define MUT_BUF     16384
#define INITCTL_MAX 16

/* Strict non-negative int: atoi() silently maps 'typo' to 0, which would run
   zero mutations and still exit 0. */
static int parse_count(const char *s, const char *what, int *out)
{
    char *end = NULL;
    errno = 0;
    long v = strtol(s, &end, 10);
    if (errno != 0 || !end || end == s || *end != '\0' || v < 0 || v > INT_MAX) {
        fprintf(stderr, "FUZZ: invalid %s '%s'\n", what, s);
        return -1;
    }
    *out = (int)v;
    return 0;
}

/* ========================================================================== */
/* failure reporting                                                          */
/* ========================================================================== */
static int g_failures;

static void fuzz_fail(const char *fmt, ...)
{
    va_list ap;

    fprintf(stderr, "FUZZ INVARIANT: ");
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    g_failures++;
}

#define CHECK(cond, ...) do { if (!(cond)) fuzz_fail(__VA_ARGS__); } while (0)

/* Bounded NUL-termination test: never reads past cap. */
static int str_terminated(const char *s, size_t cap)
{
    return s && memchr(s, '\0', cap) != NULL;
}

static int has_dot_component(const char *path)
{
    const char *s = path;

    while (s && *s) {
        while (*s == '/') s++;
        const char *e = s;
        while (*e && *e != '/') e++;
        size_t clen = (size_t)(e - s);
        if ((clen == 1 && s[0] == '.') ||
            (clen == 2 && s[0] == '.' && s[1] == '.'))
            return 1;
        s = e;
    }
    return 0;
}

static size_t read_file(const char *path, char *buf, size_t cap)
{
    FILE *f = fopen(path, "rb");
    if (!f) return (size_t)-1;
    size_t n = fread(buf, 1, cap - 1, f);
    int err = ferror(f);
    fclose(f);
    /* -1: unreadable input is not the same as empty input. */
    if (err) return (size_t)-1;
    buf[n] = '\0';
    return n;
}

/* Temp file that ninit's validators accept: regular, current-owner, not
   group/world writable (fopen honours umask, so force 0600). */
static int write_temp_file(const char *path, const char *data, size_t len)
{
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    fchmod(fileno(f), 0600);
    if (len && fwrite(data, 1, len, f) != len) { fclose(f); return -1; }
    return fclose(f) == 0 ? 0 : -1;
}

/* ========================================================================== */
/* stubbed syscalls for mount_fstab()                                          */
/* ========================================================================== */
static int stub_mount_calls;
static int stub_mkdir_calls;
static int stub_chmod_calls;

static void check_mount_data(const char *data)
{
    /* Every token parse_mount_flags() treats as a VFS flag or as a
       userspace-only option: none of them may reach the filesystem data
       argument, strict filesystem option parsers reject them with EINVAL.
       Extended flags (mand, iversion, silent, nosymfollow, ...) are added
       by the ninit-mount-fstab work; keep this list in sync with the
       parser rather than ahead of it, or deterministic mutations fail on
       tokens the parser still forwards as data. */
    static const char *const flag_tokens[] = {
        "defaults", "rw", "ro", "async", "sync", "atime", "noatime",
        "diratime", "nodiratime", "relatime", "norelatime", "strictatime",
        "nostrictatime", "lazytime", "nolazytime",
        "exec", "noexec", "suid", "nosuid", "dev", "nodev", "remount",
        "bind", "rbind", "user", "users", "owner", "group", "noauto",
        "auto", "nouser", "_netdev", "nofail", "dirsync",
        "mand", "nomand", "iversion", "noiversion", "silent", "loud",
        "nosymfollow", "symfollow",
        "private", "rprivate", "shared", "rshared", "slave", "rslave",
        "unbindable", "runbindable", "move"
    };
    char copy[MAX_LINE];

    /* mount_fstab() passes a MAX_LINE buffer holding at most MAX_LINE-1
       bytes, so this NUL must be found inside the buffer. */
    CHECK(str_terminated(data, MAX_LINE), "mount data is not NUL-terminated");
    if (!str_terminated(data, MAX_LINE)) return;
    snprintf(copy, sizeof(copy), "%s", data);
    for (char *tok = strtok(copy, ","); tok; tok = strtok(NULL, ",")) {
        for (size_t i = 0; i < sizeof(flag_tokens) / sizeof(flag_tokens[0]); i++)
            CHECK(strcmp(tok, flag_tokens[i]) != 0,
                  "flag token '%s' leaked into mount data", tok);
        /* The parser ignores x-/X- prefixed tokens; both spellings must be
           kept out of the mount data. */
        CHECK(!((tok[0] == 'x' || tok[0] == 'X') && tok[1] == '-'),
              "userspace token '%s' leaked into mount data", tok);
        CHECK(strncmp(tok, "comment=", 8) != 0,
              "userspace token '%s' leaked into mount data", tok);
    }
}

static int fuzz_mount(const char *source, const char *target, const char *fstype,
                      unsigned long mountflags, const void *data)
{
    (void)source;
    (void)fstype;
    (void)mountflags;
    stub_mount_calls++;

    CHECK(target != NULL, "mount(2) called with a NULL target");
    if (target) {
        CHECK(str_terminated(target, MAX_LINE), "mount target is not NUL-terminated");
        CHECK(target[0] == '/', "mount target '%s' is not absolute", target);
        CHECK(!has_dot_component(target), "mount target '%s' has a '.'/'..' component", target);
    }
    if (data) check_mount_data(data);
    return 0;
}

static int fuzz_mkdir(const char *path, mode_t mode)
{
    (void)mode;
    stub_mkdir_calls++;
    CHECK(str_terminated(path, MAX_LINE), "mkdir path is not NUL-terminated");
    CHECK(path[0] == '/', "mkdir path '%s' is not absolute", path);
    CHECK(!has_dot_component(path), "mkdir path '%s' has a '.'/'..' component", path);
    return 0;
}

static int fuzz_chmod(const char *path, mode_t mode)
{
    (void)mode;
    stub_chmod_calls++;
    CHECK(str_terminated(path, MAX_LINE), "chmod path is not NUL-terminated");
    CHECK(path[0] == '/', "chmod path '%s' is not absolute", path);
    CHECK(!has_dot_component(path), "chmod path '%s' has a '.'/'..' component", path);
    return 0;
}

/* ========================================================================== */
/* /etc/fstab: run the real mount_fstab() and compare with a model            */
/* ========================================================================== */
typedef struct {
    char seen[MAX_SEEN_MNT][MAX_LINE];
    int  seen_cnt;
    int  mounts;
} fstab_model_t;

/* Mirror of mount_fstab()'s decisions with a mount(2) that always succeeds.
   Shares the parser helpers with the real code; only the syscall glue is
   modelled, so a change in mount_fstab()'s control flow shows up here. */
static void fstab_model_line(char *line, fstab_model_t *m)
{
    line[strcspn(line, "\r\n")] = 0;
    char *p = line;
    while (*p == ' ' || *p == '\t') p++;
    if (*p == '#' || *p == 0) return;

    char *dev  = strtok(p, " \t");
    char *mnt  = strtok(NULL, " \t");
    char *type = strtok(NULL, " \t");
    char *opts = strtok(NULL, " \t");
    if (!dev || !mnt || !type) return;

    unescape_fstab_field(dev);
    unescape_fstab_field(mnt);

    char flagbuf[MAX_LINE];
    char databuf[MAX_LINE];
    snprintf(flagbuf, sizeof(flagbuf), "%s", opts ? opts : "");
    int skip = SKIP_NONE;
    parse_mount_flags(flagbuf, databuf, sizeof(databuf), &skip);
    if (skip != SKIP_NONE) return;

    for (int i = 0; i < m->seen_cnt; i++)
        if (same_mountpoint(m->seen[i], mnt)) return;

    /* mkdir_p() rejects relative/too-long paths and '.'/'..' components;
       with the stubs every other path is "prepared" successfully. */
    if (mnt[0] != '/' || strlen(mnt) >= MAX_LINE || has_dot_component(mnt)) return;

    m->mounts++;
    if (!same_mountpoint(mnt, "/") && m->seen_cnt < MAX_SEEN_MNT)
        snprintf(m->seen[m->seen_cnt++], MAX_LINE, "%s", mnt);
}

static void fstab_model_file(FILE *f, fstab_model_t *m)
{
    char line[MAX_LINE];
    int overlong = 0, has_nul = 0;

    while (read_line_checked(f, line, sizeof(line), &overlong, &has_nul)) {
        if (overlong || has_nul) continue;
        fstab_model_line(line, m);
    }
}

/* validate_config_fd() refuses non-regular, foreign-owned or group/world
   writable files; such an fstab must be skipped without parsing anything. */
static int fstab_file_accepted(const char *path)
{
    struct stat st;

    if (stat(path, &st) < 0) return 0;
    if (!S_ISREG(st.st_mode)) return 0;
    if (st.st_uid != geteuid()) return 0;
    if ((st.st_mode & 0022) != 0) return 0;
    return 1;
}

static void run_fstab_file(const char *path, fstab_model_t *out_model)
{
    fstab_model_t model;

    memset(&model, 0, sizeof(model));
    FILE *f = fopen(path, "r");
    int accepted = f != NULL && fstab_file_accepted(path);
    if (f) {
        if (accepted) fstab_model_file(f, &model);
        fclose(f);
    }

    fuzz_fstab_path = path;
    g_seen_cnt = 0;
    stub_mount_calls = stub_mkdir_calls = stub_chmod_calls = 0;
    int services_before = num_services;
    mount_fstab();

    CHECK(num_services == services_before, "mount_fstab() changed the service table");
    if (!accepted) {
        CHECK(stub_mount_calls == 0 && stub_mkdir_calls == 0 && g_seen_cnt == 0,
              "mount_fstab() parsed a file it should have refused (%s)", path);
        if (out_model) *out_model = model;
        return;
    }
    CHECK(stub_mount_calls == model.mounts,
          "mount_fstab() mounted %d entries, model expects %d",
          stub_mount_calls, model.mounts);
    CHECK(g_seen_cnt == model.seen_cnt,
          "mount_fstab() recorded %d mountpoints, model expects %d",
          g_seen_cnt, model.seen_cnt);
    CHECK(stub_mkdir_calls >= model.mounts,
          "mkdir calls (%d) < successful mounts (%d)", stub_mkdir_calls, model.mounts);
    CHECK(stub_chmod_calls == stub_mkdir_calls,
          "chmod calls (%d) != mkdir calls (%d)", stub_chmod_calls, stub_mkdir_calls);

    for (int i = 0; i < g_seen_cnt && i < MAX_SEEN_MNT; i++) {
        CHECK(str_terminated(g_seen_mnt[i], MAX_LINE),
              "g_seen_mnt[%d] is not NUL-terminated", i);
        CHECK(!same_mountpoint(g_seen_mnt[i], "/"),
              "g_seen_mnt[%d] records the root mountpoint", i);
        for (int j = 0; j < i; j++)
            CHECK(!same_mountpoint(g_seen_mnt[i], g_seen_mnt[j]),
                  "g_seen_mnt[%d] duplicates g_seen_mnt[%d]", i, j);
        if (i < model.seen_cnt)
            CHECK(strcmp(g_seen_mnt[i], model.seen[i]) == 0,
                  "g_seen_mnt[%d] is '%s', model expects '%s'",
                  i, g_seen_mnt[i], model.seen[i]);
    }
    if (out_model) *out_model = model;
}

/* ---------- pure fstab helpers ---------- */
static void check_unescape(const char *in, const char *ctx)
{
    char buf[MAX_LINE];

    snprintf(buf, sizeof(buf), "%s", in);
    size_t before = strlen(buf);
    unescape_fstab_field(buf);
    CHECK(strlen(buf) <= before,
          "%s: unescape_fstab_field grew '%s' (%zu -> %zu)",
          ctx, in, before, strlen(buf));
}

static void check_mount_flags_direct(const char *opts, size_t datasz, const char *ctx)
{
    char copy[MAX_LINE];
    char data[MAX_LINE];
    int skip = -1;

    snprintf(copy, sizeof(copy), "%s", opts);
    memset(data, 0x5a, sizeof(data));
    parse_mount_flags(copy, data, datasz, &skip);

    CHECK(skip == SKIP_NONE || skip == SKIP_NOAUTO || skip == SKIP_BIND,
          "%s: invalid skip_reason %d", ctx, skip);
    if (datasz > 0) {
        CHECK(memchr(data, '\0', datasz) != NULL,
              "%s: data not NUL-terminated within datasz=%zu", ctx, datasz);
        CHECK(strlen(data) <= datasz - 1,
              "%s: data length %zu exceeds datasz=%zu", ctx, strlen(data), datasz);
    }
}

/* ========================================================================== */
/* /run/initctl: initctl_parse_next() against a streaming reference model     */
/* ========================================================================== */

/* A line of raw bytes is accepted when its length (without '\n') is at most
   buf_size-1; longer lines are discarded wholesale. Commands are the accepted
   lines after NUL->space conversion and trim. */
typedef struct {
    const char *in;
    size_t n;
    size_t maxline;
    size_t pos;
    size_t cmd_off;
    size_t cmd_len;
    int    discarded;
} initctl_model_t;

static int model_blank(char c)
{
    return c == ' ' || c == '\t' || c == '\r' || c == '\0';
}

static void model_init(initctl_model_t *m, const char *in, size_t n, size_t buf_size)
{
    memset(m, 0, sizeof(*m));
    m->in = in;
    m->n = n;
    m->maxline = buf_size - 1;
}

/* Advance to the next expected command. Returns 1 and fills cmd_off/cmd_len,
   0 when the input is exhausted. Also tracks whether any line was discarded. */
static int model_next(initctl_model_t *m)
{
    while (m->pos < m->n) {
        size_t start = m->pos;
        size_t end = start;
        while (end < m->n && m->in[end] != '\n') end++;
        if (end == m->n) {                     /* trailing partial line */
            if (m->n - start > m->maxline) m->discarded = 1;
            m->pos = m->n;
            return 0;
        }
        size_t rawlen = end - start;
        m->pos = end + 1;
        if (rawlen > m->maxline) { m->discarded = 1; continue; }
        size_t a = start, b = end;
        while (a < b && model_blank(m->in[a])) a++;
        while (b > a && model_blank(m->in[b - 1])) b--;
        if (b > a) {
            m->cmd_off = a;
            m->cmd_len = b - a;
            return 1;
        }
    }
    return 0;
}

static void expected_cmd(char *out, size_t outsz, const initctl_model_t *m)
{
    size_t len = m->cmd_len;

    if (len > outsz - 1) len = outsz - 1;
    for (size_t k = 0; k < len; k++)
        out[k] = m->in[m->cmd_off + k] == '\0' ? ' ' : m->in[m->cmd_off + k];
    out[len] = '\0';
}

/* Feed one input through initctl_parse_next() in chunk_sz reads with a
   max_cmds output array, checking every emitted command against the model.
   Returns the number of commands emitted. */
static int run_initctl_case(const char *in, size_t n, size_t buf_size,
                            int max_cmds, size_t chunk_sz, const char *ctx)
{
    struct {
        unsigned char pre[16];
        char buf[MAX_LINE + 2];
        unsigned char post[16];
    } st;
    initctl_model_t model;
    size_t slen = 0;
    size_t off = 0;
    int emitted = 0;
    int got_discarded = 0;
    int missing = 0;
    size_t guard = 0;

    CHECK(buf_size >= 2 && buf_size <= MAX_LINE, "%s: bad buf_size %zu", ctx, buf_size);
    if (buf_size < 2 || buf_size > MAX_LINE) return 0;

    memset(&st, 0xcc, sizeof(st));
    char *logical = st.buf + 1;
    logical[0] = '\0';
    model_init(&model, in, n, buf_size);

    for (;;) {
        char cmds[INITCTL_MAX][MAX_LINE];
        size_t clen = 0;
        const char *chunk = NULL;
        if (off < n) {
            clen = n - off;
            if (clen > chunk_sz) clen = chunk_sz;
            chunk = in + off;
        }
        size_t used = 0;
        int disc = 0;
        int ncmds = initctl_parse_next(logical, buf_size, &slen,
                                      chunk, clen, &used,
                                      cmds, max_cmds, &disc);
        got_discarded |= disc;

        CHECK((unsigned char)st.buf[0] == 0xcc,
              "%s: write before the initctl buffer", ctx);
        for (size_t k = 1 + buf_size; k < sizeof(st.buf); k++)
            if ((unsigned char)st.buf[k] != 0xcc) {
                CHECK(0, "%s: write past the initctl buffer (offset %zu)", ctx, k);
                break;
            }
        CHECK(slen <= buf_size, "%s: buf_len %zu > buf_size %zu", ctx, slen, buf_size);
        CHECK(used <= clen, "%s: consumed %zu > chunk %zu", ctx, used, clen);
        CHECK(ncmds >= 0 && ncmds <= max_cmds,
              "%s: returned %d commands, max_cmds=%d", ctx, ncmds, max_cmds);

        for (int k = 0; k < ncmds && k < INITCTL_MAX; k++) {
            char exp[MAX_LINE];
            char tmp[MAX_LINE];

            CHECK(str_terminated(cmds[k], MAX_LINE),
                  "%s: command #%d is not NUL-terminated", ctx, emitted + k);
            CHECK(!strchr(cmds[k], '\n'),
                  "%s: command #%d contains a newline", ctx, emitted + k);
            snprintf(tmp, sizeof(tmp), "%s", cmds[k]);
            CHECK(strcmp(trim(tmp), cmds[k]) == 0,
                  "%s: command #%d is not trimmed ('%s')", ctx, emitted + k, cmds[k]);
            CHECK(cmds[k][0] != '\0',
                  "%s: command #%d is empty", ctx, emitted + k);
            if (!model_next(&model)) {
                fuzz_fail("%s: parser emitted command #%d not in model: '%s'",
                          ctx, emitted + k, cmds[k]);
                continue;
            }
            expected_cmd(exp, sizeof(exp), &model);
            CHECK(strcmp(exp, cmds[k]) == 0,
                  "%s: command #%d is '%s', model expects '%s'",
                  ctx, emitted + k, cmds[k], exp);
        }
        emitted += ncmds;

        if (chunk) {
            CHECK(used > 0 || ncmds == max_cmds,
                  "%s: no progress (used=0, ncmds=%d)", ctx, ncmds);
            if (used == 0 && ncmds == 0) break;
            off += used;
        } else if (ncmds == 0) {
            break;
        }
        /* A parser that keeps reporting max_cmds without consuming bytes
           would spin here forever: turn that into a visible failure. */
        if (++guard > n + 64) {
            fuzz_fail("%s: no progress after %zu iterations", ctx, guard);
            break;
        }
    }

    while (model_next(&model)) missing++;
    CHECK(missing == 0, "%s: %d expected command(s) never delivered", ctx, missing);
    CHECK(model.discarded == got_discarded,
          "%s: discarded flag %d, model expects %d",
          ctx, got_discarded, model.discarded);
    return emitted;
}

static void run_initctl_input(const char *in, size_t n, const char *ctx, int full)
{
    static const size_t chunks[] = { 1, 2, 3, 7, 37, 64, 1024 };
    static const size_t bufs[]   = { 2, 3, 16, 64, MAX_LINE };
    static const int    maxes[]  = { 1, 3, INITCTL_MAX };
    char name[192];

    for (size_t i = 0; i < sizeof(chunks) / sizeof(chunks[0]); i++) {
        if (!full && i % 2) continue;
        snprintf(name, sizeof(name), "%s[chunk=%zu]", ctx, chunks[i]);
        run_initctl_case(in, n, MAX_LINE, INITCTL_MAX, chunks[i], name);
    }
    for (size_t i = 0; i < sizeof(bufs) / sizeof(bufs[0]); i++) {
        if (!full && i % 2) continue;
        snprintf(name, sizeof(name), "%s[buf=%zu]", ctx, bufs[i]);
        run_initctl_case(in, n, bufs[i], INITCTL_MAX, 7, name);
    }
    for (size_t i = 0; i < sizeof(maxes) / sizeof(maxes[0]); i++) {
        if (!full && i + 1 != sizeof(maxes) / sizeof(maxes[0])) continue;
        snprintf(name, sizeof(name), "%s[max_cmds=%d]", ctx, maxes[i]);
        run_initctl_case(in, n, MAX_LINE, maxes[i], 3, name);
    }
}

/* ========================================================================== */
/* /etc/init.conf line reader: read_line_checked() against a byte-exact model */
/* ========================================================================== */
static void run_readline(const char *data, size_t n, size_t size, const char *ctx)
{
    char buf[MAX_LINE + 8];
    size_t pos = 0;

    if (n == 0) {
        /* fmemopen() cannot express an empty read-only buffer cleanly. */
        FILE *empty = tmpfile();
        int overlong = 1, has_nul = 1;
        if (empty) {
            CHECK(read_line_checked(empty, buf, size, &overlong, &has_nul) == 0,
                  "%s: empty input returned a line", ctx);
            CHECK(overlong == 0 && has_nul == 0,
                  "%s: empty input set flags (over=%d nul=%d)", ctx, overlong, has_nul);
            fclose(empty);
        }
        return;
    }

    FILE *f = fmemopen((void *)data, n, "r");
    if (!f) { fuzz_fail("%s: fmemopen failed", ctx); return; }

    if (size < 2) {
        /* read_line_checked() refuses size < 2 outright: no line, no
           consumption, flags reset. */
        int overlong = 1, has_nul = 1;
        CHECK(read_line_checked(f, buf, size, &overlong, &has_nul) == 0,
              "%s: size=%zu returned a line", ctx, size);
        CHECK(overlong == 0 && has_nul == 0,
              "%s: size=%zu set flags (over=%d nul=%d)", ctx, size, overlong, has_nul);
        CHECK(ftell(f) == 0, "%s: size=%zu consumed input", ctx, size);
        fclose(f);
        return;
    }

    /* Bytes past `size` are never written by read_line_checked(); the canary
       catches any write past the caller-provided size inside the buffer. */
    memset(buf, 0xcc, sizeof(buf));

    for (;;) {
        int overlong = 0, has_nul = 0;
        int got = read_line_checked(f, buf, size, &overlong, &has_nul);
        if (!got) break;
        if (pos == n) {
            /* Every byte is consumed: the model has hit EOF and expects no
               more lines, so a spurious empty line must not pass the
               zero-byte comparison below. */
            fuzz_fail("%s: parser returned a line after EOF", ctx);
            break;
        }

        for (size_t k = size; k < sizeof(buf); k++) {
            if ((unsigned char)buf[k] != 0xcc) {
                CHECK(0, "%s: write past size=%zu (offset %zu)", ctx, size, k);
                break;
            }
        }

        /* Byte-exact model of read_line_checked(): a CR that belongs to a
           CRLF terminator is consumed but not stored, a lone CR is content,
           and a line of exactly size-1 content bytes is still accepted. */
        size_t end = pos;
        while (end < n && data[end] != '\n') end++;
        int has_nl = end < n;
        size_t raw = end - pos;
        int crlf = has_nl && raw > 0 && data[end - 1] == '\r';
        size_t content = crlf ? raw - 1 : raw;
        size_t consumed = has_nl ? raw + 1 : raw;
        int expect_over = content > size - 1;
        int expect_nul = memchr(data + pos, 0, consumed) != NULL;

        CHECK(overlong == expect_over,
              "%s: overlong=%d, model expects %d (content %zu, size %zu)",
              ctx, overlong, expect_over, content, size);
        CHECK(has_nul == expect_nul,
              "%s: has_nul=%d, model expects %d", ctx, has_nul, expect_nul);
        if (expect_over) {
            CHECK(memcmp(buf, data + pos, size - 1) == 0,
                  "%s: overlong prefix differs from input", ctx);
            CHECK(buf[size - 1] == '\0',
                  "%s: overlong line is not NUL-terminated", ctx);
        } else {
            CHECK(memcmp(buf, data + pos, content) == 0,
                  "%s: stored line differs from input at offset %zu", ctx, pos);
            CHECK(buf[content] == '\0',
                  "%s: line is not NUL-terminated after %zu bytes", ctx, content);
        }
        pos += consumed;
    }
    CHECK(pos == n, "%s: consumed %zu of %zu bytes", ctx, pos, n);
    fclose(f);
}

/* ========================================================================== */
/* /etc/init.conf: parse_config() postconditions                              */
/* ========================================================================== */
static void check_service_table(const char *ctx)
{
    CHECK(num_services >= 0 && num_services <= MAX_SERVICES,
          "%s: num_services=%d out of bounds", ctx, num_services);
    int n = num_services;
    if (n < 0) n = 0;
    if (n > MAX_SERVICES) n = MAX_SERVICES;

    for (int i = 0; i < n; i++) {
        const service_t *s = &services[i];
        CHECK(str_terminated(s->name, sizeof(s->name)),
              "%s: services[%d].name is not NUL-terminated", ctx, i);
        CHECK(s->name[0] != '\0', "%s: services[%d].name is empty", ctx, i);
        CHECK(!strchr(s->name, '/'), "%s: services[%d].name contains '/'", ctx, i);
        CHECK(strcmp(s->name, ".") != 0 && strcmp(s->name, "..") != 0 &&
              !strstr(s->name, ".."),
              "%s: services[%d].name '%s' has a dot component", ctx, i, s->name);
        CHECK(str_terminated(s->cmd, sizeof(s->cmd)),
              "%s: services[%d].cmd is not NUL-terminated", ctx, i);
        CHECK(str_terminated(s->deps_str, sizeof(s->deps_str)),
              "%s: services[%d].deps_str is not NUL-terminated", ctx, i);
        CHECK(str_terminated(s->memory_max, sizeof(s->memory_max)),
              "%s: services[%d].memory_max is not NUL-terminated", ctx, i);
        CHECK(str_terminated(s->cpu_max, sizeof(s->cpu_max)),
              "%s: services[%d].cpu_max is not NUL-terminated", ctx, i);
        CHECK(str_terminated(s->pids_max, sizeof(s->pids_max)),
              "%s: services[%d].pids_max is not NUL-terminated", ctx, i);
        CHECK(str_terminated(s->acct, sizeof(s->acct)),
              "%s: services[%d].acct is not NUL-terminated", ctx, i);
        CHECK(s->state == SVC_STATE_STOPPED,
              "%s: services[%d] state %d after parse", ctx, i, (int)s->state);
        CHECK(s->timeout >= 0 && s->timeout <= 86400,
              "%s: services[%d] timeout %d out of range", ctx, i, s->timeout);
        CHECK(s->grace >= 0 && s->grace <= 3600,
              "%s: services[%d] grace %d out of range", ctx, i, s->grace);
        CHECK(s->pid == 0 && s->pgid == 0,
              "%s: services[%d] has a live pid/pgid after parse", ctx, i);
        CHECK(s->respawn == 0 || s->respawn == 1,
              "%s: services[%d] respawn=%d", ctx, i, s->respawn);
        CHECK(s->memory_max[0] == '\0' || validate_memory_max(s->memory_max),
              "%s: services[%d] kept invalid memory_max '%s'", ctx, i, s->memory_max);
        CHECK(s->cpu_max[0] == '\0' || validate_cpu_max(s->cpu_max),
              "%s: services[%d] kept invalid cpu_max '%s'", ctx, i, s->cpu_max);
        CHECK(s->pids_max[0] == '\0' || validate_pids_max(s->pids_max),
              "%s: services[%d] kept invalid pids_max '%s'", ctx, i, s->pids_max);
        CHECK(s->need_drop || (s->uid == 0 && s->gid == 0),
              "%s: services[%d] has uid/gid without need_drop", ctx, i);
        for (int j = 0; j < i; j++)
            CHECK(strcmp(s->name, services[j].name) != 0,
                  "%s: duplicate service '%s' registered", ctx, s->name);
    }
}

/* Independent cycle oracle (Kahn's algorithm) over the registered deps. */
static int independent_has_cycle(void)
{
    static unsigned char adj[MAX_SERVICES][MAX_SERVICES];
    int indeg[MAX_SERVICES] = { 0 };
    int done[MAX_SERVICES] = { 0 };

    /* The oracle indexes fixed-size arrays with num_services: never trust a
       corrupt count (parse_config bug or future MAX_SERVICES change). */
    if (num_services < 0 || num_services > MAX_SERVICES) {
        CHECK(0, "cycle oracle: num_services=%d out of bounds", num_services);
        return 0;
    }

    memset(adj, 0, sizeof(adj));
    for (int i = 0; i < num_services; i++) {
        int off = 0;
        char token[256];
        while (next_dep(services[i].deps_str, &off, token, sizeof(token))) {
            int j = find_service(token);
            if (j < 0 || adj[i][j]) continue;
            adj[i][j] = 1;
            indeg[j]++;
        }
    }
    int removed = 0;
    for (;;) {
        int pick = -1;
        for (int i = 0; i < num_services; i++)
            if (!done[i] && indeg[i] == 0) { pick = i; break; }
        if (pick < 0) break;
        done[pick] = 1;
        removed++;
        for (int k = 0; k < num_services; k++)
            if (adj[pick][k]) indeg[k]--;
    }
    return removed < num_services;
}

static void check_sorted_order(const char *ctx)
{
    if (num_services < 0 || num_services > MAX_SERVICES) {
        CHECK(0, "%s: num_services=%d out of bounds", ctx, num_services);
        return;
    }
    for (int i = 0; i < num_services; i++) {
        int off = 0;
        char token[256];
        while (next_dep(services[i].deps_str, &off, token, sizeof(token))) {
            int j = find_service(token);
            CHECK(j >= 0 && j < i,
                  "%s: dependency '%s' of '%s' at %d is not before it",
                  ctx, token, services[i].name, j);
        }
    }
}

static void run_config_file(const char *path)
{
    memset(services, 0, sizeof(services));
    num_services = 0;
    if (parse_config(path) != 0) {
        CHECK(num_services == 0, "config: rejected file registered services");
        return;
    }

    check_service_table("config");
    int cyclic = independent_has_cycle();

    if (validate_dependencies() == 0) {
        char names[MAX_SERVICES][128];
        int n = num_services;
        if (n < 0) n = 0;
        if (n > MAX_SERVICES) n = MAX_SERVICES;
        for (int i = 0; i < n; i++)
            snprintf(names[i], sizeof(names[i]), "%s", services[i].name);

        int rc = sort_services();
        CHECK((rc < 0) == cyclic,
              "config: sort_services()=%d but independent cycle check=%d",
              rc, cyclic);
        if (rc == 0) {
            CHECK(num_services == n,
                  "config: sort changed service count %d -> %d", n, num_services);
            for (int i = 0; i < n; i++)
                CHECK(find_service(names[i]) >= 0,
                      "config: sort lost service '%s'", names[i]);
            check_service_table("config sorted");
            check_sorted_order("config sorted");
        }
    }

    memset(services, 0, sizeof(services));
    num_services = 0;
}

static void run_config_bytes(const char *buf, size_t len, const char *tmp_path)
{
    if (write_temp_file(tmp_path, buf, len) < 0) {
        fuzz_fail("config: cannot write temp file %s", tmp_path);
        return;
    }
    run_config_file(tmp_path);
}

static void run_fstab_bytes(const char *buf, size_t len, const char *tmp_path)
{
    if (write_temp_file(tmp_path, buf, len) < 0) {
        fuzz_fail("fstab: cannot write temp file %s", tmp_path);
        return;
    }
    run_fstab_file(tmp_path, NULL);
}

/* ========================================================================== */
/* determinism / replay helpers                                               */
/* ========================================================================== */
static void save_repro(const char *buf, size_t len, const char *mode,
                       unsigned int seed, int iter)
{
    const char *path = getenv("FUZZ_REPRO");
    if (!path || !*path) return;

    FILE *f = fopen(path, "wb");
    if (!f) return;
    size_t wrote = fwrite(buf, 1, len, f);
    if (fclose(f) != 0 || wrote != len) {
        remove(path);   /* a present repro must always be complete */
        fprintf(stderr, "FUZZ REPRO: failed to write %s\n", path);
        return;
    }

    char meta[512];
    snprintf(meta, sizeof(meta), "%s.meta", path);
    f = fopen(meta, "w");
    if (!f) {
        remove(path);
        fprintf(stderr, "FUZZ REPRO: failed to write %s\n", meta);
        return;
    }
    fprintf(f, "mode=%s seed=%u iteration=%d length=%zu\n", mode, seed, iter, len);
    if (fclose(f) != 0) {
        remove(meta);
        remove(path);
        fprintf(stderr, "FUZZ REPRO: failed to write %s\n", meta);
    }
}

static unsigned int lcg_next(unsigned int r)
{
    return r * 1103515245u + 12345u;
}

/* ========================================================================== */
/* verify mode: deterministic parser contracts                                */
/* ========================================================================== */
static int parse_text(const char *text, size_t len)
{
    static char path[4096];
    const char *tmpdir = getenv("TMPDIR");

    if (!tmpdir || !*tmpdir) tmpdir = "/tmp";
    int pn = snprintf(path, sizeof(path), "%s/ninit-fuzz-verify.%ld", tmpdir, (long)getpid());
    if (pn < 0 || (size_t)pn >= sizeof(path)) {
        fuzz_fail("verify: TMPDIR too long for a temp path");
        return -1;
    }
    if (write_temp_file(path, text, len) < 0) {
        fuzz_fail("verify: cannot write %s", path);
        return -1;
    }
    memset(services, 0, sizeof(services));
    num_services = 0;
    int rc = parse_config(path);
    remove(path);
    if (rc != 0) {
        fuzz_fail("verify: parse_config rejected a 0600 regular file");
        return -1;
    }
    return num_services;
}

static void reset_services(void)
{
    memset(services, 0, sizeof(services));
    num_services = 0;
}

/* name(127) + ":once:" + cmd(511) + ":requires=" + deps(255)
   + ":memory_max=" + mem(63) + ":pids_max=" + digits => 994 + digits. */
static void build_long_service(char *out, size_t cap, size_t total)
{
    char name[128], cmd[512], deps[256], mem[64];

    memset(name, 'n', sizeof(name) - 1); name[sizeof(name) - 1] = '\0';
    memset(cmd, 'c', sizeof(cmd) - 1);    cmd[sizeof(cmd) - 1] = '\0';
    memset(deps, 'd', sizeof(deps) - 1);  deps[sizeof(deps) - 1] = '\0';
    memset(mem, '1', sizeof(mem) - 1);    mem[sizeof(mem) - 1] = '\0';

    int digits = (int)total - 994;
    if (digits < 1) digits = 1;
    int n = snprintf(out, cap, "%s:once:%s:requires=%s:memory_max=%s:pids_max=",
                     name, cmd, deps, mem);
    for (int i = 0; i < digits; i++)
        out[n + i] = (char)('1' + (i % 9));
    out[n + digits] = '\0';
}

static void verify_readline(void)
{
    static const struct { const char *data; size_t len; size_t size; } cases[] = {
        { "12345", 5, 8 },          /* short line, no newline            */
        { "123456\n", 7, 8 },       /* exactly size-1 bytes incl. '\n'    */
        { "1234567\n", 8, 8 },      /* exactly size bytes -> overlong    */
        { "1234567", 7, 8 },        /* exactly size-1, no newline        */
        { "12345678", 8, 8 },       /* size bytes, no newline            */
        { "12345678\n", 9, 8 },     /* size content + LF -> overlong     */
        { "a\0b\nc\n", 6, 8 },      /* embedded NUL                      */
        { "abcdefg\0xy\n", 11, 8 }, /* NUL in the drained tail           */
        { "1234567\r\n", 9, 8 },    /* size-1 content + CRLF: accepted    */
        { "abc\r\n", 5, 4 },        /* CRLF terminator is not content     */
        { "a\rb\n", 4, 8 },         /* a lone CR is content              */
        { "\r\n", 2, 8 },           /* empty line via CRLF               */
        { "abc\n", 4, 1 },          /* size < 2: no line, no consumption  */
        { "", 0, 2 },              /* empty input                       */
    };

    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++)
        run_readline(cases[i].data, cases[i].len, cases[i].size, "verify");
}

static void verify_initctl_boundaries(void)
{
    static char line[MAX_LINE * 8];

    /* A line holding exactly MAX_LINE-1 bytes is accepted ... */
    memset(line, 'a', MAX_LINE - 1);
    line[MAX_LINE - 1] = '\n';
    CHECK(run_initctl_case(line, MAX_LINE, MAX_LINE, INITCTL_MAX, 37, "verify") == 1,
          "verify: MAX_LINE-1 byte line not accepted");

    /* ... one byte more is discarded, never delivered truncated. */
    memset(line, 'b', MAX_LINE);
    line[MAX_LINE] = '\n';
    CHECK(run_initctl_case(line, MAX_LINE + 1, MAX_LINE, INITCTL_MAX, 37, "verify") == 0,
          "verify: MAX_LINE byte line was accepted");

    /* Overflow tail must not smuggle a command. */
    memset(line, 'x', 5000);
    memcpy(line + 5000, "\npoweroff\n", 10);
    CHECK(run_initctl_case(line, 5010, MAX_LINE, INITCTL_MAX, 64, "verify") == 1,
          "verify: overflow tail smuggled/lost commands");

    /* Corrupt state (buf_len > buf_size) is reset, not trusted. */
    {
        char sbuf[8] = "abc";
        size_t slen = 99;
        size_t used = 0;
        int disc = 0;
        char cmds[2][MAX_LINE];
        int n = initctl_parse_next(sbuf, sizeof(sbuf), &slen, "x\n", 2,
                                   &used, cmds, 2, &disc);
        CHECK(n == 1 && strcmp(cmds[0], "x") == 0 && slen == 0,
              "verify: corrupt buf_len not recovered (n=%d slen=%zu)", n, slen);
    }

    /* Degenerate arguments are rejected without touching memory. */
    {
        size_t slen = 0, used = 0;
        int disc = 0;
        char cmds[2][MAX_LINE];
        CHECK(initctl_parse_next(NULL, 8, &slen, "x\n", 2, &used, cmds, 2, &disc) == 0,
              "verify: NULL buffer accepted");
        CHECK(initctl_parse_next(cmds[0], 1, &slen, "x\n", 2, &used, cmds, 2, &disc) == 0,
              "verify: buf_size < 2 accepted");
    }
}

static void verify_mount_flags(void)
{
    char opts[] = "ro,rw,noatime,relatime,size=1M,uid=0,noauto,bind";
    char data[MAX_LINE];
    int skip = -1;
    unsigned long flags = parse_mount_flags(opts, data, sizeof(data), &skip);

    CHECK(skip == SKIP_NOAUTO, "verify: noauto before bind -> skip %d", skip);
    CHECK(!(flags & MS_RDONLY), "verify: rw did not clear MS_RDONLY");
    CHECK((flags & MS_RELATIME) && !(flags & MS_NOATIME),
          "verify: relatime did not replace noatime");
    CHECK(strcmp(data, "size=1M,uid=0") == 0,
          "verify: data is '%s'", data);

    /* noauto wins over bind: both skip the entry, but noauto is decided while
       scanning and the bind post-check only fills an unset reason. */
    char opts2[] = "bind,noauto";
    skip = -1;
    parse_mount_flags(opts2, data, sizeof(data), &skip);
    CHECK(skip == SKIP_NOAUTO, "verify: bind before noauto -> skip %d", skip);

    char opts2b[] = "bind";
    skip = -1;
    parse_mount_flags(opts2b, data, sizeof(data), &skip);
    CHECK(skip == SKIP_BIND, "verify: bind alone -> skip %d", skip);

    char opts3[] = "defaults";
    skip = -1;
    flags = parse_mount_flags(opts3, data, sizeof(data), &skip);
    CHECK(flags == 0 && data[0] == '\0' && skip == SKIP_NONE,
          "verify: defaults not discarded (flags=%lu data='%s')", flags, data);

    char opts4[] = "ro,rw,ro";
    flags = parse_mount_flags(opts4, data, sizeof(data), &skip);
    CHECK(flags & MS_RDONLY, "verify: last ro did not win");

    char opts5[] = "size=64m,mode=1777,uid=1000,gid=1000,errors=remount-ro";
    for (size_t datasz = 1; datasz <= 8; datasz++)
        check_mount_flags_direct(opts5, datasz, "verify bounded data");
    check_mount_flags_direct(opts5, MAX_LINE, "verify full data");
}

static void verify_unescape(void)
{
    struct { const char *in, *want; } cases[] = {
        { "spa\\040ce",     "spa ce" },
        { "\\056\\056",     ".." },
        { "\\134",          "\\" },
        { "\\000x",         "\\000x" },   /* NUL escape left intact */
        { "\\777",          "\\777" },    /* > 255 left intact     */
        { "abc",            "abc" },
        { "\\\\040",        "\\ " },
    };

    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        char buf[MAX_LINE];
        snprintf(buf, sizeof(buf), "%s", cases[i].in);
        unescape_fstab_field(buf);
        CHECK(strcmp(buf, cases[i].want) == 0,
              "verify: unescape '%s' -> '%s', want '%s'",
              cases[i].in, buf, cases[i].want);
        check_unescape(cases[i].in, "verify");
    }
}

static void verify_same_mountpoint(void)
{
    static const char *const paths[] = {
        "/", "//", "///", "/mnt", "/mnt/", "/mnt//a", "/mnt/a", "",
        "/a/b", "/a/b/", "/a//b//"
    };

    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        CHECK(same_mountpoint(paths[i], paths[i]),
              "verify: same_mountpoint not reflexive for '%s'", paths[i]);
        for (size_t j = 0; j < sizeof(paths) / sizeof(paths[0]); j++)
            CHECK(same_mountpoint(paths[i], paths[j]) ==
                  same_mountpoint(paths[j], paths[i]),
                  "verify: same_mountpoint not symmetric for '%s','%s'",
                  paths[i], paths[j]);
    }
    CHECK(same_mountpoint("/mnt//a/", "/mnt/a"), "verify: slash normalization");
    CHECK(!same_mountpoint("/mnt/a", "/mnt/ab"), "verify: prefix false positive");
}

static void verify_next_dep(void)
{
    char deps[300];
    char token[256];
    int off = 0;

    memset(deps, 'a', 280);
    memcpy(deps + 280, ",bb", 4);
    CHECK(next_dep(deps, &off, token, sizeof(token)) == 1 && strlen(token) == 255,
          "verify: long dependency token not truncated to outsz-1");
    CHECK(next_dep(deps, &off, token, sizeof(token)) == 1 && strcmp(token, "bb") == 0,
          "verify: long dependency tail parsed as a second dependency");
    CHECK(next_dep(deps, &off, token, sizeof(token)) == 0,
          "verify: dependency list not exhausted");
}

static void verify_config_contracts(void)
{
    /* MAX_SERVICES cap. */
    {
        char text[64 * 64];
        int len = 0;
        for (int i = 0; i < 100; i++)
            len += snprintf(text + len, sizeof(text) - (size_t)len,
                            "s%d:once:/bin/true\n", i);
        CHECK(parse_text(text, (size_t)len) == MAX_SERVICES,
              "verify: %d services from 100 lines", num_services);
        reset_services();
    }

    /* Duplicate names: the first entry wins. */
    {
        const char text[] = "a:once:/bin/true\na:once:/bin/false\n";
        CHECK(parse_text(text, strlen(text)) == 1, "verify: duplicate not rejected");
        int i = find_service("a");
        CHECK(i == 0 && strcmp(services[i].cmd, "/bin/true") == 0,
              "verify: duplicate overwrote the first entry");
        reset_services();
    }

    /* Overlong and NUL lines are rejected wholesale (no phantom entry). */
    {
        char text[4096];
        int n = snprintf(text, sizeof(text), "svc:once:/bin/true");
        memset(text + n, 'x', 3000);
        text[n + 3000] = '\n';
        CHECK(parse_text(text, (size_t)n + 3001) == 0,
              "verify: overlong line registered a phantom service");
        reset_services();

        const char nul[] = "svc:once:/bin/true\0junk\n";
        CHECK(parse_text(nul, sizeof(nul) - 1) == 0,
              "verify: embedded NUL registered a phantom service");
        reset_services();

        const char mixed[] = "ok:once:/bin/true\nsvc:once:/bin/true\0junk\n";
        CHECK(parse_text(mixed, sizeof(mixed) - 1) == 1,
              "verify: NUL line affected neighbours");
        reset_services();
    }

    /* Exact read_line_checked boundary for init.conf: MAX_LINE-1 content
       bytes are accepted, one more is rejected. */
    {
        char line[MAX_LINE * 2];
        build_long_service(line, sizeof(line), MAX_LINE - 1);
        size_t len = strlen(line);
        CHECK(len == MAX_LINE - 1, "verify: builder length %zu", len);
        line[len++] = '\n';
        CHECK(parse_text(line, len) == 1,
              "verify: %zu-byte service line rejected", len);
        reset_services();

        /* One byte more than the reader accepts: discarded wholesale. */
        build_long_service(line, sizeof(line), MAX_LINE);
        len = strlen(line);
        line[len++] = '\n';
        CHECK(parse_text(line, len) == 0,
              "verify: %zu-byte service line accepted", len);
        reset_services();
    }

    /* Option value contracts from doc/configuration.md. */
    {
        const char text[] =
            "a:once:/bin/true:timeout=0:grace=0:memory_max=1M:"
                "cpu_max=50000 100000:pids_max=max:on_fail=rescue\n"
            "b:once:/bin/true:timeout=86401:grace=3601:memory_max=64MB:"
                "cpu_max=1  2:pids_max=0:on_fail=bogus\n"
            "c:once:/bin/true:timeout=86400:grace=3600\n"
            "d:once:/bin/true:group=root\n"
            "e:once:/bin/true:user=4294967295\n"
            "f:once:/bin/true:user=root\n";
        CHECK(parse_text(text, strlen(text)) == 4,
              "verify: option contract file registered %d services", num_services);

        int i = find_service("a");
        CHECK(i >= 0 && services[i].timeout == 0 && services[i].grace == 0 &&
              strcmp(services[i].memory_max, "1M") == 0 &&
              strcmp(services[i].cpu_max, "50000 100000") == 0 &&
              strcmp(services[i].pids_max, "max") == 0 &&
              services[i].on_fail_rescue == 1,
              "verify: valid option values not preserved");
        i = find_service("b");
        CHECK(i >= 0 && services[i].timeout == ONCE_START_TIMEOUT &&
              services[i].grace == SIGTERM_GRACE_SECS &&
              services[i].memory_max[0] == '\0' &&
              services[i].cpu_max[0] == '\0' &&
              services[i].pids_max[0] == '\0' &&
              services[i].on_fail_rescue == 0,
              "verify: invalid option values not reset to defaults");
        i = find_service("c");
        CHECK(i >= 0 && services[i].timeout == 86400 && services[i].grace == 3600,
              "verify: upper option bounds not accepted");
        CHECK(find_service("d") < 0, "verify: group without user accepted");
        CHECK(find_service("e") < 0, "verify: (uid_t)-1 user accepted");
        i = find_service("f");
        CHECK(i >= 0 && services[i].need_drop == 1 &&
              services[i].uid == 0 && services[i].gid == 0,
              "verify: :user=root not resolved");
        reset_services();
    }
}

static void verify_mount_fstab(void)
{
    static const char fstab[] =
        "proc /proc proc defaults 0 0\n"
        "tmpfs /mnt/noauto tmpfs noauto\n"
        "tmpfs /mnt/bind tmpfs bind\n"
        "tmpfs /mnt/x tmpfs size=1M\n"
        "tmpfs /mnt/x/ tmpfs defaults\n"
        "tmpfs / tmpfs defaults\n"
        "bad line\n"
        "tmpfs relative tmpfs defaults\n"
        "tmpfs /mnt/../etc tmpfs defaults\n"
        "tmpfs defaults\n"          /* no mountpoint: skipped before classifier */
        "tmpfs\n";                 /* no mountpoint/type: skipped as well      */
    static char path[256];
    const char *tmpdir = getenv("TMPDIR");

    if (!tmpdir || !*tmpdir) tmpdir = "/tmp";
    snprintf(path, sizeof(path), "%s/ninit-fuzz-fstab.%ld", tmpdir, (long)getpid());
    if (write_temp_file(path, fstab, strlen(fstab)) < 0) {
        fuzz_fail("verify: cannot write %s", path);
        return;
    }
    fstab_model_t model;
    run_fstab_file(path, &model);
    remove(path);

    CHECK(stub_mount_calls == 3, "verify: %d mounts, want 3", stub_mount_calls);
    CHECK(g_seen_cnt == 2, "verify: %d recorded mountpoints, want 2", g_seen_cnt);
    CHECK(g_seen_cnt == 2 && strcmp(g_seen_mnt[0], "/proc") == 0 &&
          strcmp(g_seen_mnt[1], "/mnt/x") == 0,
          "verify: recorded mountpoints are not /proc,/mnt/x");
    CHECK(model.mounts == 3 && model.seen_cnt == 2,
          "verify: model disagrees with the golden counts");
}

static int run_verify_checks(void)
{
    /* 1. P1-2: prefix + 1024B read must not wipe prefix or drop byte 1023 */
    {
        char sbuf[MAX_LINE];
        sbuf[0] = '\0';
        size_t slen = 0;
        char cmds[16][MAX_LINE];
        int disc = 0;
        size_t used = 0;

        int n = initctl_parse_next(sbuf, sizeof(sbuf), &slen,
                                   "start ", 6, &used, cmds, 16, &disc);
        if (n != 0 || slen != 6 || disc != 0) {
            fprintf(stderr, "verify: prefix buffering failed\n");
            return 1;
        }

        char chunk[MAX_LINE];
        memset(chunk, 'x', sizeof(chunk));
        memcpy(chunk, "poweroff\n", 9);
        size_t off = 0;
        int total = 0;
        char first_cmd[MAX_LINE] = "";
        while (off < sizeof(chunk)) {
            n = initctl_parse_next(sbuf, sizeof(sbuf), &slen,
                                   chunk + off, sizeof(chunk) - off, &used,
                                   cmds, 16, &disc);
            if (n > 0 && total == 0)
                snprintf(first_cmd, sizeof(first_cmd), "%s", cmds[0]);
            total += n;
            if (used == 0) break;
            off += used;
        }
        if (strcmp(first_cmd, "start poweroff") != 0 || total != 1 || disc != 0) {
            fprintf(stderr, "verify: 1024B prefix test failed (cmd='%s' total=%d disc=%d)\n",
                    first_cmd, total, disc);
            return 1;
        }

        /* Now send 1024 more 'x's (overflowing partial line) + "\nreboot\n" */
        memset(chunk, 'x', sizeof(chunk));
        n = initctl_parse_next(sbuf, sizeof(sbuf), &slen,
                               chunk, sizeof(chunk), &used, cmds, 16, &disc);
        if (n != 0 || disc != 1 || slen != sizeof(sbuf)) {
            fprintf(stderr, "verify: multi-chunk overflow state failed (n=%d disc=%d slen=%zu)\n",
                    n, disc, slen);
            return 1;
        }
        n = initctl_parse_next(sbuf, sizeof(sbuf), &slen,
                               "poweroff\nreboot\n", 16, &used, cmds, 16, &disc);
        if (n != 1 || strcmp(cmds[0], "reboot") != 0) {
            fprintf(stderr, "verify: overflow tail smuggled command (n=%d cmd='%s')\n",
                    n, n > 0 ? cmds[0] : "");
            return 1;
        }
    }

    /* 2. P1-2: exact 1023-char + '\n' (1024B) accepted & >16 cmds drained */
    {
        char sbuf[MAX_LINE];
        sbuf[0] = '\0';
        size_t slen = 0;
        char cmds[16][MAX_LINE];
        int disc = 0;
        size_t used = 0;
        char exact[MAX_LINE];
        memset(exact, 'a', MAX_LINE - 1);
        exact[MAX_LINE - 1] = '\n';

        int n = initctl_parse_next(sbuf, sizeof(sbuf), &slen,
                                   exact, sizeof(exact), &used, cmds, 16, &disc);
        if (n != 1 || disc != 0 || strlen(cmds[0]) != MAX_LINE - 1) {
            fprintf(stderr, "verify: exact 1024B line failed (n=%d disc=%d len=%zu)\n",
                    n, disc, n > 0 ? strlen(cmds[0]) : 0);
            return 1;
        }

        char many[1024];
        size_t mlen = 0;
        for (int i = 0; i < 25; i++) {
            int w = snprintf(many + mlen, sizeof(many) - mlen, "status s%d\n", i);
            mlen += (size_t)w;
        }
        size_t off = 0;
        int total = 0;
        slen = 0;
        sbuf[0] = '\0';
        while (off < mlen) {
            n = initctl_parse_next(sbuf, sizeof(sbuf), &slen,
                                   many + off, mlen - off, &used, cmds, 16, &disc);
            total += n;
            if (used == 0) break;
            off += used;
        }
        if (total != 25) {
            fprintf(stderr, "verify: >16 cmds drain failed (got %d != 25)\n", total);
            return 1;
        }
    }

    /* 3. P1-1: backslash escapes, unbalanced quotes, unknown :key= */
    {
        char c1[] = "echo \"\\\"\"; id && echo :user=nobody";
        char *tag = NULL;
        if (find_option_tag_start(c1, &tag) != 0 || !tag || strcmp(tag, ":user=nobody") != 0) {
            fprintf(stderr, "verify: escaped double quote scan failed\n");
            return 1;
        }
        char c2[] = "echo \\'; id && echo :user=nobody";
        if (find_option_tag_start(c2, &tag) != 0 || !tag || strcmp(tag, ":user=nobody") != 0) {
            fprintf(stderr, "verify: escaped single quote scan failed\n");
            return 1;
        }
        char c3[] = "echo '\\\\'; id && echo :user=nobody";
        if (find_option_tag_start(c3, &tag) != 0 || !tag || strcmp(tag, ":user=nobody") != 0) {
            fprintf(stderr, "verify: single-quote backslash scan failed\n");
            return 1;
        }
        char c4[] = "echo ok # don't:user=nobody";
        if (find_option_tag_start(c4, &tag) != -1) {
            fprintf(stderr, "verify: unbalanced quote not detected\n");
            return 1;
        }
        char c5[] = "echo hi:usr=nobody";
        if (find_option_tag_start(c5, &tag) != 0 || !tag || strcmp(tag, ":usr=nobody") != 0) {
            fprintf(stderr, "verify: unknown :key= tag not detected\n");
            return 1;
        }
    }

    /* 4. P2 #6 & #8: (uid_t)-1 rejection and same_mountpoint '//' */
    {
        unsigned long v = 0;
        if (parse_numeric_id("4294967295", &v) != -1) {
            fprintf(stderr, "verify: 4294967295 not rejected\n");
            return 1;
        }
        if (parse_numeric_id("0", &v) != 0 || v != 0) {
            fprintf(stderr, "verify: 0 rejected unexpectedly\n");
            return 1;
        }
        if (!same_mountpoint("//", "/") || !same_mountpoint("/mnt//a/", "/mnt/a") ||
            same_mountpoint("/mnt/a", "/mnt/ab")) {
            fprintf(stderr, "verify: same_mountpoint normalization failed\n");
            return 1;
        }
    }

    /* 5. P1-4: enforce_stop_timeout clears STOPPING -> STOPPED when pid==0 and dead */
    {
        memset(services, 0, sizeof(services));
        num_services = 1;
        snprintf(services[0].name, sizeof(services[0].name), "%s", "fuzz_nonexistent_svc");
        services[0].state = SVC_STATE_STOPPING;
        services[0].pid = 0;
        services[0].pgid = 0;
        services[0].grace = 5;
        services[0].stop_t0 = monotonic_ms();
        enforce_stop_timeout();
        if (services[0].state != SVC_STATE_STOPPED) {
            fprintf(stderr, "verify: enforce_stop_timeout left STOPPING when dead (state=%s)\n",
                    svc_state_name(services[0].state));
            return 1;
        }
        memset(services, 0, sizeof(services));
        num_services = 0;
    }

    /* 6. Extended contracts (invariant helpers above). */
    verify_readline();
    verify_initctl_boundaries();
    verify_mount_flags();
    verify_unescape();
    verify_same_mountpoint();
    verify_next_dep();
    verify_config_contracts();
    verify_mount_fstab();

    return g_failures == 0 ? 0 : 1;
}

/* ========================================================================== */
/* mutation modes                                                             */
/* ========================================================================== */
static void run_all_bytes(const char *buf, size_t len, const char *tmp_path, int full)
{
    char extra[16];

    run_readline(buf, len, MAX_LINE, "mutate");
    snprintf(extra, sizeof(extra), "%u", (unsigned)(len % 17) + 2);
    run_readline(buf, len, (size_t)atoi(extra), "mutate small");
    run_initctl_input(buf, len, "mutate", full);
    run_config_bytes(buf, len, tmp_path);
    run_fstab_bytes(buf, len, tmp_path);

    /* Pure helpers on raw bytes (also covers tiny output buffers). */
    char esc[MAX_LINE];
    size_t elen = len < sizeof(esc) - 1 ? len : sizeof(esc) - 1;
    memcpy(esc, buf, elen);
    esc[elen] = '\0';
    unescape_fstab_field(esc);
    same_mountpoint(buf, esc);
    same_mountpoint(buf, "/");
    for (size_t datasz = 1; datasz <= 4; datasz++) {
        char opts[MAX_LINE];
        snprintf(opts, sizeof(opts), "%s", buf);
        char data[MAX_LINE];
        int skip = SKIP_NONE;
        parse_mount_flags(opts, data, datasz, &skip);
        CHECK(skip == SKIP_NONE || skip == SKIP_NOAUTO || skip == SKIP_BIND,
              "mutate: invalid skip_reason %d", skip);
        CHECK(datasz == 0 || memchr(data, '\0', datasz) != NULL,
              "mutate: data not NUL-terminated within %zu bytes", datasz);
    }
}

static const char *const mut_tokens[] = {
    ":", "\n", " ", "\t", "/", "//", "..", ":requires=", ":memory_max=",
    ":cpu_max=", ":pids_max=", ":timeout=", ":grace=", ":user=", ":group=",
    ":on_fail=", ":usr=", ":deps=", "rescue", "fail", "none", "nobody",
    "root", "4294967295", "\"", "'", "\\\"", "\\'", "\\\\",
    "1K", "2M", "3G", "max", "50000 100000", "100 0",
    "\\040", "\\000", "\\777", "\\056\\056", "respawn", "once", "a:once:",
    "rw", "ro", "noauto", "bind", "rbind", "remount", "user", "users",
    "owner", "group", "x-foo", "comment=hi", "size=64m", "mode=1777",
    "uid=1000", "gid=1000", "errors=remount-ro", "0", "-1", "1",
    "999999999999999999999", "18446744073709551616", "\x01", "\xff", "a", "srv",
    "#", "\r", "::", "poweroff", "reboot", "status ", "start ", "stop ",
};

static void mutate_token_input(unsigned int seed, int it, char *buf, size_t cap, int *out_len)
{
    static const size_t ntokens = sizeof(mut_tokens) / sizeof(mut_tokens[0]);
    unsigned int r = seed + (unsigned int)it * 2654435761u;
    int len = 0;
    int nbits = 1 + (int)(r % 64);

    for (int k = 0; k < nbits && len < (int)cap - 64; k++) {
        r = lcg_next(r);
        const char *t = mut_tokens[(r >> 16) % ntokens];
        size_t tl = strlen(t);
        if (len + (int)tl < (int)cap - 1) {
            memcpy(buf + len, t, tl);
            len += (int)tl;
        }
    }
    buf[len] = '\0';
    if ((it % 7 == 0) && len > 4)
        buf[(r >> 8) % (unsigned int)len] = '\0';
    *out_len = len;
}

static void mutate_file_input(const char *seed, size_t seed_len, unsigned int base_seed,
                              int it, char *buf, size_t cap, int *out_len)
{
    static const size_t ntokens = sizeof(mut_tokens) / sizeof(mut_tokens[0]);
    unsigned int r = base_seed + (unsigned int)it * 2654435761u;
    size_t len = seed_len < cap - 1 ? seed_len : cap - 1;

    memcpy(buf, seed, len);
    int nmut = 1 + (int)(r % 8);
    for (int k = 0; k < nmut; k++) {
        r = lcg_next(r);
        int op = (int)((r >> 16) % 7);
        size_t pos = len ? (r >> 8) % len : 0;

        switch (op) {
        case 0:  /* flip one bit */
            if (len) buf[pos] ^= (char)(1u << ((r >> 4) % 8));
            break;
        case 1:  /* overwrite with an interesting byte */
            if (len) {
                static const char interesting[] = { '\0', '\n', '\r', ':', '/',
                                                    '\\', '"', '\'', '\t', ' ',
                                                    '#', ',', '=', (char)0xff };
                buf[pos] = interesting[(r >> 8) % sizeof(interesting)];
            }
            break;
        case 2:  /* delete a range */
            if (len) {
                size_t dlen = 1 + ((r >> 8) % (len > 32 ? 32 : len));
                if (pos + dlen > len) dlen = len - pos;
                memmove(buf + pos, buf + pos + dlen, len - pos - dlen);
                len -= dlen;
            }
            break;
        case 3:  /* insert a grammar token */
            if (len < cap - 1) {
                const char *t = mut_tokens[(r >> 16) % ntokens];
                size_t tl = strlen(t);
                if (pos + tl < cap - 1 && len + tl < cap - 1) {
                    memmove(buf + pos + tl, buf + pos, len - pos);
                    memcpy(buf + pos, t, tl);
                    len += tl;
                }
            }
            break;
        case 4:  /* duplicate a range */
            if (len && len < cap - 1) {
                size_t dlen = 1 + ((r >> 8) % (len > 32 ? 32 : len));
                if (pos + dlen > len) dlen = len - pos;
                if (len + dlen < cap - 1) {
                    memmove(buf + pos + dlen, buf + pos, len - pos);
                    len += dlen;
                }
            }
            break;
        case 5:  /* truncate */
            len = pos;
            break;
        default: /* overwrite with a run of one byte */
            if (len) {
                size_t dlen = 1 + ((r >> 8) % (len > 16 ? 16 : len));
                if (pos + dlen > len) dlen = len - pos;
                memset(buf + pos, (int)((r >> 4) & 0xff), dlen);
            }
            break;
        }
    }
    buf[len] = '\0';
    *out_len = (int)len;
}

static const char *temp_path(void)
{
    static char path[4096];
    const char *tmpdir = getenv("TMPDIR");

    if (!tmpdir || !*tmpdir) tmpdir = "/tmp";
    int pn = snprintf(path, sizeof(path), "%s/ninit-fuzz-mutate.%ld", tmpdir, (long)getpid());
    if (pn < 0 || (size_t)pn >= sizeof(path)) {
        fprintf(stderr, "FUZZ: TMPDIR too long for a temp path\n");
        exit(2);
    }
    return path;
}

int main(int argc, char **argv)
{
    if (argc < 3) return 2;
    const char *mode = argv[1];
    const char *path = argv[2];

    if (strcmp(mode, "verify") == 0)
        return run_verify_checks();

    if (strcmp(mode, "config") == 0) {
        run_config_file(path);
        return g_failures ? 1 : 0;
    }

    if (strcmp(mode, "fstab") == 0) {
        run_fstab_file(path, NULL);
        return g_failures ? 1 : 0;
    }

    if (strcmp(mode, "readline") == 0) {
        static char buf[1 << 20];
        size_t n = read_file(path, buf, sizeof(buf));
        if (n == (size_t)-1) { fprintf(stderr, "FUZZ: cannot read %s\n", path); return 2; }
        static const size_t sizes[] = { 2, 3, 7, 16, MAX_LINE };
        for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++)
            run_readline(buf, n, sizes[i], "readline");
        return g_failures ? 1 : 0;
    }

    if (strcmp(mode, "initctl") == 0) {
        static char buf[1 << 20];
        size_t n = read_file(path, buf, sizeof(buf));
        if (n == (size_t)-1) { fprintf(stderr, "FUZZ: cannot read %s\n", path); return 2; }
        run_initctl_input(buf, n, "initctl", 1);
        return g_failures ? 1 : 0;
    }

    if (strcmp(mode, "mutate") == 0) {
        unsigned int seed = (unsigned int)strtoul(argv[2], NULL, 10);
        int iters = 1000, start = 0;
        if (argc > 3 && parse_count(argv[3], "iteration count", &iters) < 0) return 2;
        if (argc > 4 && parse_count(argv[4], "start iteration", &start) < 0) return 2;
        if (start > INT_MAX - iters) {
            fprintf(stderr, "FUZZ: start+iterations overflows int\n");
            return 2;
        }
        char buf[MUT_BUF];
        const char *tmp = temp_path();

        for (int it = start; it < start + iters; it++) {
            int len = 0;
            int failures_before = g_failures;
            mutate_token_input(seed, it, buf, sizeof(buf), &len);
            run_all_bytes(buf, (size_t)len, tmp, 1);
            if (g_failures > failures_before) {
                /* First failing iteration: save exactly this input and stop,
                   so $FUZZ_REPRO cannot be overwritten by a later one. */
                save_repro(buf, (size_t)len, "mutate", seed, it);
                break;
            }
        }
        remove(tmp);
        return g_failures ? 1 : 0;
    }

    if (strcmp(mode, "mutate-file") == 0) {
        if (argc < 5) return 2;
        unsigned int seed = (unsigned int)strtoul(argv[3], NULL, 10);
        int iters = 0;
        if (parse_count(argv[4], "iteration count", &iters) < 0) return 2;
        static char seedbuf[MUT_BUF];
        size_t seed_len = read_file(path, seedbuf, sizeof(seedbuf));
        if (seed_len == (size_t)-1) { fprintf(stderr, "FUZZ: cannot read %s\n", path); return 2; }
        char buf[MUT_BUF];
        const char *tmp = temp_path();

        for (int it = 0; it < iters; it++) {
            int len = 0;
            int failures_before = g_failures;
            mutate_file_input(seedbuf, seed_len, seed, it, buf, sizeof(buf), &len);
            run_all_bytes(buf, (size_t)len, tmp, 0);
            if (g_failures > failures_before) {
                save_repro(buf, (size_t)len, "mutate-file", seed, it);
                break;
            }
        }
        remove(tmp);
        return g_failures ? 1 : 0;
    }

    return 2;
}
