/*
 * SPDX-License-Identifier: MIT
 * Copyright (c) 2026 Iky969
 *
 * spm-resolve -- strict dependency grammar, version comparator and pure
 * dependency resolver for S.A.N.E spm (issue #123).
 *
 * This program is intentionally self-contained and side-effect free with
 * respect to the target root and SPM database: it reads metadata/state from
 * arguments/stdin and writes a deterministic plan or conflict diagnostic to
 * stdout/stderr.  The shell spm remains the lock/verify/transaction orchestrator.
 *
 * Version identity (explicit tuple):
 *   (epoch, upstream_version, release)
 *   epoch             canonical unsigned decimal (default 0)
 *   upstream_version  1..128 bytes, [A-Za-z0-9] at both ends and
 *                     [A-Za-z0-9.+_~-] inside
 *   release           canonical unsigned decimal (required)
 *
 * A full identity is [epoch:]upstream-release.  Constraints are:
 *   name, name=ID, name>=ID, name>ID, name<=ID, name<ID
 * A bare name is the legacy any-version constraint.
 */

#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define MAX_DEP_LINE 512
#define MAX_DEP_LINES 4096
#define MAX_DEP_BYTES (1024 * 1024)
#define MAX_MANIFEST_BYTES 65536
#define MAX_MANIFEST_LINES 64
#define MAX_MANIFEST_LINE 1024
#define MAX_UPSTREAM_LEN 128
#define MAX_VERSION_STR 256
#define MAX_NAME_LEN 64
#define MAX_INPUT_LINE 16384
#define MAX_INPUT_LINES 200000
#define DEFAULT_SEARCH_LIMIT 50000
#define MAX_MEMO_ENTRIES 200000

static char g_err[4096];

static void set_error(const char *fmt, ...)
{
    va_list ap;
    char buf[sizeof(g_err)];
    /* Format into a separate buffer: callers may pass g_err itself as a %s
     * argument, and formatting directly into g_err would overlap source and
     * destination. */
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    memcpy(g_err, buf, strlen(buf) + 1);
}

static void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (!p) {
        fprintf(stderr, "ERROR: spm-resolve: out of memory\n");
        exit(125);
    }
    return p;
}

static void *xcalloc(size_t n, size_t sz)
{
    void *p = calloc(n ? n : 1, sz ? sz : 1);
    if (!p) {
        fprintf(stderr, "ERROR: spm-resolve: out of memory\n");
        exit(125);
    }
    return p;
}

static void *xrealloc(void *p, size_t n)
{
    void *q = realloc(p, n ? n : 1);
    if (!q) {
        fprintf(stderr, "ERROR: spm-resolve: out of memory\n");
        exit(125);
    }
    return q;
}

static char *xstrdup(const char *s)
{
    size_t n = strlen(s);
    char *p = xmalloc(n + 1);
    memcpy(p, s, n + 1);
    return p;
}

static char *xstrndup(const char *s, size_t n)
{
    char *p = xmalloc(n + 1);
    memcpy(p, s, n);
    p[n] = '\0';
    return p;
}

static int has_control(const char *s)
{
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        if (c < 0x20 || c == 0x7f)
            return 1;
    }
    return 0;
}

/* Package and dependency names share one strict grammar. */
static int valid_name_n(const char *s, size_t n)
{
    size_t i;
    if (n == 0 || n > MAX_NAME_LEN)
        return 0;
    if (!((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= '0' && s[0] <= '9')))
        return 0;
    for (i = 1; i < n; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-'))
            return 0;
    }
    return 1;
}

static int valid_name(const char *s)
{
    return valid_name_n(s, strlen(s));
}

static int canonical_uint_n(const char *s, size_t n, size_t max_digits)
{
    size_t i;
    if (n == 0 || n > max_digits)
        return 0;
    if (n > 1 && s[0] == '0')
        return 0;
    for (i = 0; i < n; i++) {
        if (s[i] < '0' || s[i] > '9')
            return 0;
    }
    return 1;
}

static int canonical_uint(const char *s)
{
    return canonical_uint_n(s, strlen(s), 20);
}

static int valid_upstream(const char *s)
{
    size_t n = strlen(s), i;
    unsigned char first, last;
    if (n == 0 || n > MAX_UPSTREAM_LEN)
        return 0;
    first = (unsigned char)s[0];
    last = (unsigned char)s[n - 1];
    if (!isalnum(first) || !isalnum(last))
        return 0;
    for (i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!(isalnum(c) || c == '.' || c == '+' || c == '_' || c == '~' || c == '-'))
            return 0;
    }
    return 1;
}

typedef struct {
    char *epoch;
    char *upstream;
    char *release;
} Version;

static void version_free(Version *v)
{
    if (!v)
        return;
    free(v->epoch);
    free(v->upstream);
    free(v->release);
    v->epoch = v->upstream = v->release = NULL;
}

static int version_equal(const Version *a, const Version *b)
{
    return strcmp(a->epoch, b->epoch) == 0 &&
           strcmp(a->upstream, b->upstream) == 0 &&
           strcmp(a->release, b->release) == 0;
}

/* Parse [epoch:]upstream-release.  On failure g_err is set and *out untouched. */
static int parse_full_version(const char *s, Version *out)
{
    const char *colon = NULL, *lastdash = NULL, *p;
    char *epoch = NULL, *up = NULL, *rel = NULL;

    if (!s || !*s || strlen(s) > MAX_VERSION_STR) {
        set_error("invalid version string (empty or too long)");
        return -1;
    }
    if (has_control(s) || strchr(s, ' ')) {
        set_error("invalid version string (control/whitespace forbidden)");
        return -1;
    }
    for (p = s; *p; p++) {
        if (*p == ':') {
            if (colon) {
                set_error("invalid version '%s': multiple epoch separators", s);
                return -1;
            }
            colon = p;
        }
    }
    for (p = s; *p; p++) {
        if (*p == '-')
            lastdash = p;
    }
    if (!lastdash || lastdash == s || lastdash[1] == '\0') {
        set_error("Invalid version '%s': missing complete version-release", s);
        return -1;
    }
    if (colon) {
        if (colon == s || !canonical_uint_n(s, (size_t)(colon - s), 20)) {
            set_error("invalid epoch in version '%s'", s);
            return -1;
        }
        epoch = xstrndup(s, (size_t)(colon - s));
        if (colon + 1 > lastdash) {
            set_error("Invalid version '%s': missing upstream version", s);
            free(epoch);
            return -1;
        }
    } else {
        epoch = xstrdup("0");
    }
    if (lastdash == (colon ? colon + 1 : s)) {
        set_error("Invalid version '%s': missing upstream version", s);
        free(epoch);
        return -1;
    }
    up = xstrndup(colon ? colon + 1 : s, (size_t)(lastdash - (colon ? colon + 1 : s)));
    rel = xstrdup(lastdash + 1);
    if (!valid_upstream(up)) {
        set_error("Invalid version '%s': invalid upstream_version '%s'", s, up);
        free(epoch); free(up); free(rel);
        return -1;
    }
    if (!canonical_uint_n(rel, strlen(rel), 20)) {
        set_error("Invalid version '%s': invalid release '%s'", s, rel);
        free(epoch); free(up); free(rel);
        return -1;
    }
    out->epoch = epoch;
    out->upstream = up;
    out->release = rel;
    return 0;
}

static void format_version(const Version *v, char *buf, size_t bufsz)
{
    if (strcmp(v->epoch, "0") == 0)
        snprintf(buf, bufsz, "%s-%s", v->upstream, v->release);
    else
        snprintf(buf, bufsz, "%s:%s-%s", v->epoch, v->upstream, v->release);
}

/* Canonical unsigned decimal comparison (both strings are canonical). */
static int uint_cmp(const char *a, const char *b)
{
    size_t la = strlen(a), lb = strlen(b);
    int c;
    if (la < lb) return -1;
    if (la > lb) return 1;
    c = strcmp(a, b);
    return c < 0 ? -1 : (c > 0 ? 1 : 0);
}

static int numeric_span_cmp(const char *a, size_t la, const char *b, size_t lb)
{
    size_t sa = 0, sb = 0, ra, rb;
    int c;
    while (sa + 1 < la && a[sa] == '0') sa++;
    while (sb + 1 < lb && b[sb] == '0') sb++;
    ra = la - sa;
    rb = lb - sb;
    if (ra < rb) return -1;
    if (ra > rb) return 1;
    c = memcmp(a + sa, b + sb, ra);
    return c < 0 ? -1 : (c > 0 ? 1 : 0);
}

/*
 * Token stream comparator for upstream_version.
 *
 * Separators '.', '_', '+', '-' are ignored between alphanumeric runs.  '~'
 * is a real low-precedence token (Debian-like, sorts before everything).
 * Numeric runs compare numerically.  Alphabetic runs carry an explicit rank:
 *   ~ < dev < alpha/a < beta/b < pre/preview < rc < base/end
 *     < unknown-alphabetic < numeric < p/patch/pl < post
 * Equal semantic sequences are broken deterministically by the raw upstream
 * string so compare(a,b)==0 iff the identity tuple is byte-identical.
 */
typedef enum {
    TOK_END = 0,
    TOK_TILDE,
    TOK_NUM,
    TOK_ALPHA
} TokType;

typedef struct {
    const char *p;
    TokType type;
    const char *start;
    size_t len;
    int rank;
} Tok;

static int alpha_rank(const char *s, size_t n)
{
    char buf[32];
    size_t i;
    if (n == 1 && (s[0] == 'a' || s[0] == 'A')) return 20;
    if (n == 1 && (s[0] == 'b' || s[0] == 'B')) return 30;
    if (n >= sizeof(buf)) return 62; /* unknown */
    for (i = 0; i < n; i++)
        buf[i] = (char)tolower((unsigned char)s[i]);
    buf[n] = '\0';
    if (strcmp(buf, "dev") == 0) return 10;
    if (strcmp(buf, "alpha") == 0) return 20;
    if (strcmp(buf, "beta") == 0) return 30;
    if (strcmp(buf, "pre") == 0 || strcmp(buf, "preview") == 0) return 40;
    if (strcmp(buf, "rc") == 0) return 50;
    if (strcmp(buf, "p") == 0 || strcmp(buf, "patch") == 0 || strcmp(buf, "pl") == 0) return 70;
    if (strcmp(buf, "post") == 0) return 80;
    return 62;
}

static Tok tok_next(const char *p)
{
    Tok t;
    t.type = TOK_END;
    t.start = p;
    t.len = 0;
    t.rank = 60;
    while (*p && (*p == '.' || *p == '_' || *p == '+' || *p == '-'))
        p++;
    if (!*p) {
        t.p = p;
        return t;
    }
    if (*p == '~') {
        t.type = TOK_TILDE;
        t.start = p;
        t.len = 1;
        t.rank = 0;
        t.p = p + 1;
        return t;
    }
    if (isdigit((unsigned char)*p)) {
        const char *q = p;
        while (isdigit((unsigned char)*q)) q++;
        t.type = TOK_NUM;
        t.start = p;
        t.len = (size_t)(q - p);
        t.rank = 65;
        t.p = q;
        return t;
    }
    if (isalpha((unsigned char)*p)) {
        const char *q = p;
        while (isalpha((unsigned char)*q)) q++;
        t.type = TOK_ALPHA;
        t.start = p;
        t.len = (size_t)(q - p);
        t.rank = alpha_rank(p, t.len);
        t.p = q;
        return t;
    }
    /* Should be unreachable for a validated upstream version. */
    t.type = TOK_END;
    t.p = p + 1;
    return t;
}

static int upstream_cmp(const char *a, const char *b)
{
    const char *pa = a, *pb = b;
    for (;;) {
        Tok ta = tok_next(pa), tb = tok_next(pb);
        int c;
        pa = ta.p;
        pb = tb.p;
        if (ta.type == TOK_END && tb.type == TOK_END)
            break;
        if (ta.rank != tb.rank)
            return ta.rank < tb.rank ? -1 : 1;
        if (ta.type == TOK_NUM) {
            c = numeric_span_cmp(ta.start, ta.len, tb.start, tb.len);
            if (c) return c;
        } else if (ta.type == TOK_ALPHA) {
            size_t i, minlen = ta.len < tb.len ? ta.len : tb.len;
            for (i = 0; i < minlen; i++) {
                int ca = tolower((unsigned char)ta.start[i]);
                int cb = tolower((unsigned char)tb.start[i]);
                if (ca != cb) return ca < cb ? -1 : 1;
            }
            if (ta.len != tb.len) return ta.len < tb.len ? -1 : 1;
        } else if (ta.type != tb.type) {
            return ta.type < tb.type ? -1 : 1;
        }
    }
    /* Deterministic tie-break for semantically equivalent spellings. */
    {
        int c = strcmp(a, b);
        return c < 0 ? -1 : (c > 0 ? 1 : 0);
    }
}

static int version_cmp(const Version *a, const Version *b)
{
    int c = uint_cmp(a->epoch, b->epoch);
    if (c) return c;
    c = upstream_cmp(a->upstream, b->upstream);
    if (c) return c;
    return uint_cmp(a->release, b->release);
}

/* Compare full version strings; returns -1/0/1 and sets g_err on parse error. */
static int parse_compare_strings(const char *a, const char *b, int *res)
{
    Version va, vb;
    if (parse_full_version(a, &va) != 0) return -1;
    if (parse_full_version(b, &vb) != 0) { version_free(&va); return -1; }
    *res = version_cmp(&va, &vb);
    version_free(&va); version_free(&vb);
    return 0;
}

typedef enum {
    OP_ANY = 0,
    OP_EQ,
    OP_GE,
    OP_GT,
    OP_LE,
    OP_LT
} ConstraintOp;

typedef struct {
    char *name;
    ConstraintOp op;
    Version ver;
    char *raw;
} Constraint;

typedef struct {
    Constraint *v;
    size_t n;
    size_t cap;
} ConstraintList;

static void constraint_free(Constraint *c)
{
    if (!c)
        return;
    free(c->name);
    if (c->op != OP_ANY)
        version_free(&c->ver);
    free(c->raw);
    c->name = c->raw = NULL;
    c->op = OP_ANY;
}

static void cl_init(ConstraintList *l)
{
    l->v = NULL;
    l->n = l->cap = 0;
}

static void cl_free(ConstraintList *l)
{
    size_t i;
    for (i = 0; i < l->n; i++)
        constraint_free(&l->v[i]);
    free(l->v);
    l->v = NULL;
    l->n = l->cap = 0;
}

static void cl_push(ConstraintList *l, Constraint c)
{
    if (l->n == l->cap) {
        l->cap = l->cap ? l->cap * 2 : 8;
        l->v = xrealloc(l->v, l->cap * sizeof(*l->v));
    }
    l->v[l->n++] = c;
}

static const char *op_string(ConstraintOp op)
{
    switch (op) {
        case OP_EQ: return "=";
        case OP_GE: return ">=";
        case OP_GT: return ">";
        case OP_LE: return "<=";
        case OP_LT: return "<";
        default: return "";
    }
}

static int parse_constraint(const char *s, Constraint *out)
{
    size_t len, i, nlen, oplen;
    ConstraintOp op;
    Version ver;

    memset(out, 0, sizeof(*out));
    if (!s || !*s) {
        set_error("Invalid dependency name ''");
        return -1;
    }
    len = strlen(s);
    if (len > MAX_DEP_LINE) {
        set_error("Dependency constraint exceeds %d bytes", MAX_DEP_LINE);
        return -1;
    }
    if (has_control(s)) {
        set_error("Control character is forbidden in dependency constraint");
        return -1;
    }
    i = 0;
    while (i < len) {
        char c = s[i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')
            i++;
        else
            break;
    }
    if (i == len) {
        if (!valid_name_n(s, len)) {
            set_error("Invalid dependency name '%s'", s);
            return -1;
        }
        out->name = xstrdup(s);
        out->op = OP_ANY;
        out->raw = xstrdup(s);
        return 0;
    }
    if (s[i] != '=' && s[i] != '<' && s[i] != '>') {
        if (s[i] == ' ' || s[i] == '\t') {
            if (strpbrk(s + i, "=<>") != NULL)
                set_error("Whitespace is forbidden in dependency constraint '%s'", s);
            else
                set_error("Invalid dependency name '%s'", s);
        } else if (s[i] == '!') {
            set_error("Unsupported dependency operator '!' in '%s' (allowed: =, >=, >, <=, <)", s);
        } else if (s[i] == '|' || s[i] == ',' || s[i] == '(' || s[i] == ')' ||
                   s[i] == '#' || s[i] == '&') {
            set_error("Unsupported dependency syntax in '%s' (only =, >=, >, <=, <; OR/comma/parentheses/comments are forbidden)", s);
        } else {
            set_error("Invalid dependency name '%s'", s);
        }
        return -1;
    }
    nlen = i;
    if (!valid_name_n(s, nlen)) {
        set_error("Invalid dependency name '%.*s'", (int)nlen, s);
        return -1;
    }
    if (s[i] == '>') {
        if (s[i + 1] == '=') { op = OP_GE; oplen = 2; }
        else { op = OP_GT; oplen = 1; }
    } else if (s[i] == '<') {
        if (s[i + 1] == '=') { op = OP_LE; oplen = 2; }
        else { op = OP_LT; oplen = 1; }
    } else {
        if (s[i + 1] == '=' || s[i + 1] == '<' || s[i + 1] == '>') {
            set_error("Unsupported dependency operator in '%s' (allowed: =, >=, >, <=, <)", s);
            return -1;
        }
        op = OP_EQ;
        oplen = 1;
    }
    if (i + oplen >= len) {
        set_error("Constraint '%s' is missing version-release", s);
        return -1;
    }
    if (s[i + oplen] == ' ' || s[i + oplen] == '\t' || strchr(s + i + oplen, ' ') ||
        strchr(s + i + oplen, '\t')) {
        set_error("Whitespace is forbidden in dependency constraint '%s'", s);
        return -1;
    }
    if (strpbrk(s + i + oplen, "()|,!#&") != NULL) {
        set_error("Unsupported dependency syntax in '%s' (only =, >=, >, <=, <; OR/comma/parentheses/comments are forbidden)", s);
        return -1;
    }
    if (parse_full_version(s + i + oplen, &ver) != 0) {
        set_error("Invalid version in dependency constraint '%s': %s", s, g_err);
        return -1;
    }
    {
        char fv[512];
        char opstr[4];
        size_t rl;
        format_version(&ver, fv, sizeof(fv));
        snprintf(opstr, sizeof(opstr), "%s", op_string(op));
        rl = nlen + strlen(opstr) + strlen(fv) + 1;
        out->raw = xmalloc(rl);
        memcpy(out->raw, s, nlen);
        memcpy(out->raw + nlen, opstr, strlen(opstr));
        strcpy(out->raw + nlen + strlen(opstr), fv);
    }
    out->name = xstrndup(s, nlen);
    out->op = op;
    out->ver = ver;
    return 0;
}

static int constraint_matches(const Constraint *c, const Version *v)
{
    int cmp;
    if (c->op == OP_ANY)
        return 1;
    if (c->op == OP_EQ)
        return version_equal(&c->ver, v);
    cmp = version_cmp(v, &c->ver);
    switch (c->op) {
        case OP_GE: return cmp >= 0;
        case OP_GT: return cmp > 0;
        case OP_LE: return cmp <= 0;
        case OP_LT: return cmp < 0;
        default: return 1;
    }
}

/* Return 1 when 'upper' is exactly 'lower' + 1 in canonical decimal form. */
static int release_is_successor(const char *lower, const char *upper)
{
    size_t n = strlen(lower), i;
    char *next = xmalloc(n + 2);
    int carry = 1;
    int res;

    memcpy(next, lower, n + 1);
    for (i = n; i > 0 && carry; i--) {
        int d = next[i - 1] - '0' + carry;
        if (d >= 10) {
            next[i - 1] = (char)('0' + (d - 10));
            carry = 1;
        } else {
            next[i - 1] = (char)('0' + d);
            carry = 0;
        }
    }
    if (carry) {
        memmove(next + 1, next, n + 1);
        next[0] = '1';
    }
    res = strcmp(next, upper) == 0;
    free(next);
    return res;
}

/* Check satisfiability of a same-name constraint set (order independent). */
static int constraints_satisfiable(const Constraint **arr, size_t n,
                                   char *reason, size_t rsz)
{
    const Constraint *eq = NULL, *lo = NULL, *hi = NULL;
    size_t i;

    for (i = 0; i < n; i++) {
        const Constraint *c = arr[i];
        if (c->op == OP_ANY)
            continue;
        if (c->op == OP_EQ) {
            if (eq && !version_equal(&eq->ver, &c->ver)) {
                if (reason)
                    snprintf(reason, rsz, "conflicting exact pins '%s' and '%s'", eq->raw, c->raw);
                return 0;
            }
            if (!eq)
                eq = c;
        } else if (c->op == OP_GE || c->op == OP_GT) {
            if (!lo) {
                lo = c;
            } else {
                int cmp = version_cmp(&c->ver, &lo->ver);
                if (cmp > 0 || (cmp == 0 && c->op == OP_GT && lo->op == OP_GE))
                    lo = c;
            }
        } else { /* LE / LT */
            if (!hi) {
                hi = c;
            } else {
                int cmp = version_cmp(&c->ver, &hi->ver);
                if (cmp < 0 || (cmp == 0 && c->op == OP_LT && hi->op == OP_LE))
                    hi = c;
            }
        }
    }
    if (eq) {
        for (i = 0; i < n; i++) {
            if (!constraint_matches(arr[i], &eq->ver)) {
                if (reason)
                    snprintf(reason, rsz, "exact pin '%s' conflicts with '%s'", eq->raw, arr[i]->raw);
                return 0;
            }
        }
        return 1;
    }
    if (lo && hi) {
        int cmp = version_cmp(&lo->ver, &hi->ver);
        if (cmp > 0 || (cmp == 0 && (lo->op == OP_GT || hi->op == OP_LT))) {
            if (reason)
                snprintf(reason, rsz, "lower bound '%s' exceeds upper bound '%s'", lo->raw, hi->raw);
            return 0;
        }
        /* Strict bounds between consecutive releases of the same
         * epoch/upstream cannot match any identity. */
        if (cmp < 0 && lo->op == OP_GT && hi->op == OP_LT &&
            strcmp(lo->ver.epoch, hi->ver.epoch) == 0 &&
            strcmp(lo->ver.upstream, hi->ver.upstream) == 0 &&
            release_is_successor(lo->ver.release, hi->ver.release)) {
            if (reason)
                snprintf(reason, rsz,
                         "lower bound '%s' and upper bound '%s' leave no possible release",
                         lo->raw, hi->raw);
            return 0;
        }
    }
    return 1;
}

static int constraint_list_check_all(ConstraintList *l)
{
    size_t i, j;
    for (i = 0; i < l->n; i++) {
        int seen_before = 0;
        const Constraint **group;
        size_t gn = 0;
        char reason[256];

        for (j = 0; j < i; j++) {
            if (strcmp(l->v[j].name, l->v[i].name) == 0) {
                seen_before = 1;
                break;
            }
        }
        if (seen_before)
            continue;
        group = xmalloc((l->n - i) * sizeof(*group));
        for (j = i; j < l->n; j++) {
            if (strcmp(l->v[j].name, l->v[i].name) == 0)
                group[gn++] = &l->v[j];
        }
        if (!constraints_satisfiable(group, gn, reason, sizeof(reason))) {
            set_error("Contradictory dependency constraints for '%s': %s", l->v[i].name, reason);
            free(group);
            return -1;
        }
        free(group);
    }
    return 0;
}

static int constraint_raw_cmp(const void *a, const void *b)
{
    const Constraint *ca = a, *cb = b;
    return strcmp(ca->raw, cb->raw);
}

static void cl_sort_unique(ConstraintList *l)
{
    size_t i, w = 0;
    if (l->n < 2)
        return;
    qsort(l->v, l->n, sizeof(*l->v), constraint_raw_cmp);
    for (i = 0; i < l->n; i++) {
        if (w > 0 && strcmp(l->v[w - 1].raw, l->v[i].raw) == 0) {
            constraint_free(&l->v[i]);
            continue;
        }
        if (w != i)
            l->v[w] = l->v[i];
        w++;
    }
    l->n = w;
}

static int cl_has_duplicate_raw(const ConstraintList *l)
{
    size_t i, j;
    for (i = 0; i < l->n; i++)
        for (j = i + 1; j < l->n; j++)
            if (strcmp(l->v[i].raw, l->v[j].raw) == 0)
                return 1;
    return 0;
}

static int read_file_bytes(const char *path, size_t maxbytes, char **out, size_t *outlen)
{
    FILE *fp;
    char *buf = NULL;
    size_t cap = 0, len = 0;

    if (strcmp(path, "-") == 0) {
        fp = stdin;
    } else {
        fp = fopen(path, "rb");
        if (!fp) {
            set_error("cannot open '%s': %s", path, strerror(errno));
            return -1;
        }
    }
    for (;;) {
        size_t got;
        if (len == cap) {
            size_t ncap = cap ? cap * 2 : 4096;
            if (ncap > maxbytes + 1)
                ncap = maxbytes + 1;
            if (cap == ncap)
                break;
            buf = xrealloc(buf, ncap);
            cap = ncap;
        }
        got = fread(buf + len, 1, cap - len, fp);
        len += got;
        if (len > maxbytes) {
            set_error("file '%s' exceeds %zu byte limit", path, maxbytes);
            if (fp != stdin) fclose(fp);
            free(buf);
            return -1;
        }
        if (got == 0) {
            if (ferror(fp)) {
                set_error("cannot read '%s': %s", path, strerror(errno));
                if (fp != stdin) fclose(fp);
                free(buf);
                return -1;
            }
            break;
        }
    }
    if (fp != stdin && fclose(fp) != 0) {
        set_error("cannot close '%s': %s", path, strerror(errno));
        free(buf);
        return -1;
    }
    if (!buf)
        buf = xmalloc(1);
    buf[len] = '\0';
    *out = buf;
    *outlen = len;
    return 0;
}

/* Strict canonical .META/depends parser: sorted, unique, one per line, no whitespace. */
static int parse_depends_strict_file(const char *path, ConstraintList *out)
{
    char *buf = NULL, *prev = NULL;
    size_t len = 0, pos = 0, lines = 0;
    int rc = -1;

    if (read_file_bytes(path, MAX_DEP_BYTES, &buf, &len) != 0)
        return -1;
    while (pos < len) {
        const char *start, *nl;
        size_t llen, k;
        char *line = NULL;
        Constraint c;

        lines++;
        if (lines > MAX_DEP_LINES) {
            set_error(".META/depends exceeds %d lines", MAX_DEP_LINES);
            goto out;
        }
        start = buf + pos;
        nl = memchr(start, '\n', len - pos);
        llen = nl ? (size_t)(nl - start) : (len - pos);
        if (llen > MAX_DEP_LINE) {
            set_error(".META/depends line exceeds %d bytes", MAX_DEP_LINE);
            goto out;
        }
        if (llen == 0) {
            set_error("Blank line is forbidden in canonical .META/depends");
            goto out;
        }
        for (k = 0; k < llen; k++) {
            unsigned char ch = (unsigned char)start[k];
            if (ch == ' ' || ch == '\t') {
                set_error("Whitespace is forbidden in canonical .META/depends");
                goto out;
            }
            if (ch < 0x20 || ch == 0x7f) {
                set_error("Control character is forbidden in .META/depends");
                goto out;
            }
        }
        line = xstrndup(start, llen);
        if (prev && strcmp(line, prev) <= 0) {
            if (strcmp(line, prev) == 0)
                set_error("Duplicate dependency constraint '%s'", line);
            else
                set_error(".META/depends is not sorted: '%s' before '%s'", prev, line);
            free(line);
            goto out;
        }
        if (parse_constraint(line, &c) != 0) {
            free(line);
            goto out;
        }
        if (out->n > 0) {
            int ccmp = strcmp(out->v[out->n - 1].raw, c.raw);
            if (ccmp == 0) {
                set_error("Duplicate dependency constraint '%s'", c.raw);
                constraint_free(&c);
                free(line);
                goto out;
            }
            if (ccmp > 0) {
                set_error(".META/depends is not canonically sorted: '%s' before '%s'",
                          out->v[out->n - 1].raw, c.raw);
                constraint_free(&c);
                free(line);
                goto out;
            }
        }
        cl_push(out, c);
        free(prev);
        prev = line;
        pos += llen + (nl ? 1 : 0);
    }
    if (constraint_list_check_all(out) != 0)
        goto out;
    rc = 0;
out:
    free(prev);
    free(buf);
    if (rc != 0)
        cl_free(out);
    return rc;
}

typedef enum {
    DEP_LEGACY = 0,
    DEP_INSTALL_META
} DepMode;

static int depends_has_constraint_syntax(const char *buf, size_t len)
{
    size_t i;
    for (i = 0; i < len; i++) {
        char c = buf[i];
        if (c == '=' || c == '<' || c == '>' || c == '!' || c == '|' ||
            c == '(' || c == ')' || c == '#' || c == ',' || c == '&')
            return 1;
    }
    return 0;
}

/*
 * Legacy/installed-DB/manifest depends parser.  Accepts legacy bare-name
 * lists (including comma-separated manifest dependencies=), trims legacy
 * separators, validates every token with the same constraint parser and
 * rejects contradictions.  DEP_INSTALL_META additionally enforces canonical
 * strictness whenever any constraint syntax is present; pure bare-name legacy
 * .META/depends are accepted (unsorted) for old published packages.
 */
static int parse_depends_legacy_file(const char *path, DepMode mode, ConstraintList *out)
{
    char *buf = NULL;
    size_t len = 0, pos = 0, lines = 0;
    int rc = -1;

    if (read_file_bytes(path, MAX_DEP_BYTES, &buf, &len) != 0)
        return -1;
    if (mode == DEP_INSTALL_META && len > 0 &&
        depends_has_constraint_syntax(buf, len)) {
        free(buf);
        return parse_depends_strict_file(path, out);
    }
    if (memchr(buf, '\0', len) != NULL) {
        set_error("NUL byte is forbidden in .META/depends");
        free(buf);
        return -1;
    }
    while (pos < len) {
        const char *start = buf + pos, *nl;
        size_t llen, k;
        char *line = NULL;

        lines++;
        if (lines > MAX_DEP_LINES) {
            set_error(".META/depends exceeds %d lines", MAX_DEP_LINES);
            goto out;
        }
        nl = memchr(start, '\n', len - pos);
        llen = nl ? (size_t)(nl - start) : (len - pos);
        if (llen > MAX_DEP_LINE) {
            set_error(".META/depends line exceeds %d bytes", MAX_DEP_LINE);
            goto out;
        }
        for (k = 0; k < llen; k++) {
            unsigned char ch = (unsigned char)start[k];
            if (ch == '\0' || (ch < 0x20 && ch != '\t' && ch != '\r') || ch == 0x7f) {
                set_error("Control character is forbidden in .META/depends");
                goto out;
            }
        }
        line = xstrndup(start, llen);
        if (mode == DEP_INSTALL_META) {
            /* Pure bare-name legacy mode: validate the raw line verbatim. */
            Constraint c;
            if (llen == 0) {
                set_error("Blank line is forbidden in .META/depends");
                free(line);
                goto out;
            }
            if (parse_constraint(line, &c) != 0) {
                free(line);
                goto out;
            }
            cl_push(out, c);
        } else {
            const char *ts = line, *end = line + llen;
            while (ts <= end) {
                const char *comma = memchr(ts, ',', (size_t)(end - ts));
                const char *te = comma ? comma : end;
                const char *a = ts, *b = te;
                char *tok;
                Constraint c;
                while (a < b && (*a == ' ' || *a == '\t' || *a == '\r')) a++;
                while (b > a && (b[-1] == ' ' || b[-1] == '\t' || b[-1] == '\r')) b--;
                if (a == b) {
                    if (!comma) break;
                    ts = comma + 1;
                    continue;
                }
                tok = xstrndup(a, (size_t)(b - a));
                if (parse_constraint(tok, &c) != 0) {
                    free(tok);
                    free(line);
                    goto out;
                }
                free(tok);
                cl_push(out, c);
                if (!comma)
                    break;
                ts = comma + 1;
            }
        }
        free(line);
        pos += llen + (nl ? 1 : 0);
    }
    if (mode == DEP_INSTALL_META && cl_has_duplicate_raw(out)) {
        set_error("Duplicate dependency constraint in .META/depends");
        goto out;
    }
    cl_sort_unique(out);
    if (constraint_list_check_all(out) != 0)
        goto out;
    rc = 0;
out:
    free(buf);
    if (rc != 0)
        cl_free(out);
    return rc;
}

static void print_constraint_list(const ConstraintList *l)
{
    size_t i;
    for (i = 0; i < l->n; i++)
        printf("%s\n", l->v[i].raw);
}


/* -------------------------------------------------------------------------
 * Pure dependency resolver core
 * ------------------------------------------------------------------------- */

typedef enum {
    POL_INSTALL = 0,
    POL_UPGRADE,
    POL_DOWNGRADE
} Policy;

typedef struct {
    int is_installed;
    Version ver;
    char *arch;
    char *source;
    char *hash;
    int corrupt;
    char *corrupt_detail;
    ConstraintList deps;
} Option;

typedef struct {
    char *name;
    int has_installed;
    Option installed;
    ConstraintList installed_deps_tmp;
    Option *cands;
    size_t nc, capc;
    int removed;
    int requested;
    ConstraintList requests;
} Package;

typedef struct {
    char *arch;
    Policy policy;
    size_t search_limit;
    Package *pkgs;
    size_t npkgs, cappkgs;
    int early;
    char early_category[64];
    char early_detail[2048];
} Resolver;

typedef struct {
    char *name;
    Version ver;
    char *arch;
    Constraint dep;
} PendingCdep;

static int valid_arch(const char *s)
{
    size_t n, i;
    if (!s)
        return 0;
    n = strlen(s);
    if (n == 0 || n > 64)
        return 0;
    for (i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.'))
            return 0;
    }
    return 1;
}

static void option_init(Option *o)
{
    memset(o, 0, sizeof(*o));
    cl_init(&o->deps);
}

static void option_free(Option *o)
{
    version_free(&o->ver);
    free(o->arch);
    free(o->source);
    free(o->hash);
    free(o->corrupt_detail);
    cl_free(&o->deps);
    memset(o, 0, sizeof(*o));
}

static void package_init(Package *p, const char *name)
{
    memset(p, 0, sizeof(*p));
    p->name = xstrdup(name);
    cl_init(&p->installed_deps_tmp);
    cl_init(&p->requests);
}

static void package_free(Package *p)
{
    size_t i;
    free(p->name);
    if (p->has_installed)
        option_free(&p->installed);
    cl_free(&p->installed_deps_tmp);
    for (i = 0; i < p->nc; i++)
        option_free(&p->cands[i]);
    free(p->cands);
    cl_free(&p->requests);
}

static void resolver_init(Resolver *r)
{
    memset(r, 0, sizeof(*r));
    r->arch = xstrdup("x86_64");
    r->policy = POL_INSTALL;
    r->search_limit = DEFAULT_SEARCH_LIMIT;
}

static void resolver_free(Resolver *r)
{
    size_t i;
    for (i = 0; i < r->npkgs; i++)
        package_free(&r->pkgs[i]);
    free(r->pkgs);
    free(r->arch);
    memset(r, 0, sizeof(*r));
}

static int resolver_early(Resolver *r, const char *cat, const char *fmt, ...)
{
    va_list ap;
    if (r->early)
        return 1;
    r->early = 1;
    snprintf(r->early_category, sizeof(r->early_category), "%s", cat);
    va_start(ap, fmt);
    vsnprintf(r->early_detail, sizeof(r->early_detail), fmt, ap);
    va_end(ap);
    return 1;
}

static Package *resolver_get_pkg(Resolver *r, const char *name)
{
    size_t i;
    for (i = 0; i < r->npkgs; i++) {
        if (strcmp(r->pkgs[i].name, name) == 0)
            return &r->pkgs[i];
    }
    if (r->npkgs == r->cappkgs) {
        r->cappkgs = r->cappkgs ? r->cappkgs * 2 : 16;
        r->pkgs = xrealloc(r->pkgs, r->cappkgs * sizeof(*r->pkgs));
    }
    package_init(&r->pkgs[r->npkgs], name);
    return &r->pkgs[r->npkgs++];
}

static int pkg_name_cmp(const void *a, const void *b)
{
    const Package *pa = a, *pb = b;
    return strcmp(pa->name, pb->name);
}

static int option_desc_cmp(const void *pa, const void *pb)
{
    const Option *a = pa, *b = pb;
    int c = version_cmp(&a->ver, &b->ver);
    if (c) return -c;
    c = strcmp(a->arch, b->arch);
    if (c) return c;
    c = strcmp(a->source, b->source);
    if (c) return c;
    return strcmp(a->hash, b->hash);
}

static Package *resolver_find_pkg(Resolver *r, const char *name)
{
    size_t lo = 0, hi = r->npkgs;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        int c = strcmp(r->pkgs[mid].name, name);
        if (c == 0)
            return &r->pkgs[mid];
        if (c < 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    return NULL;
}

static int version_from_fields(const char *epoch, const char *up, const char *rel,
                               Version *out)
{
    if (!canonical_uint(epoch)) {
        set_error("invalid epoch '%s'", epoch);
        return -1;
    }
    if (!valid_upstream(up)) {
        set_error("invalid upstream_version '%s'", up);
        return -1;
    }
    if (!canonical_uint(rel)) {
        set_error("invalid release '%s'", rel);
        return -1;
    }
    out->epoch = xstrdup(epoch);
    out->upstream = xstrdup(up);
    out->release = xstrdup(rel);
    return 0;
}

static void option_add_candidate(Package *p, Option o)
{
    if (p->nc == p->capc) {
        p->capc = p->capc ? p->capc * 2 : 4;
        p->cands = xrealloc(p->cands, p->capc * sizeof(*p->cands));
    }
    p->cands[p->nc++] = o;
}

static int split_tabs(char *line, char **fields, int maxfields)
{
    int n = 0;
    char *p = line;
    fields[n++] = p;
    while ((p = strchr(p, '\t')) != NULL) {
        *p++ = '\0';
        if (n >= maxfields)
            return -1;
        fields[n++] = p;
    }
    return n;
}

/*
 * Resolver stdin protocol (tab-separated records, order independent except
 * policy/arch/limit should appear at most once):
 *
 *   arch      <target-arch>
 *   policy    install|upgrade|downgrade
 *   limit     <positive-search-limit>
 *   request   <constraint>                       (root request; may repeat)
 *   installed <name><epoch><upstream><release><arch>
 *   idep      <pkg><constraint>                  (installed package dep)
 *   candidate <name><epoch><upstream><release><arch><source><hash>[<state>[<detail>]]
 *   cdep      <name><epoch><upstream><release><arch><constraint>
 *   remove    <name>                             (plan removal; blocks if needed)
 */
static int parse_resolver_input(Resolver *r)
{
    char *line = NULL;
    size_t cap = 0;
    ssize_t got;
    size_t lineno = 0;
    int arch_seen = 0, policy_seen = 0, limit_seen = 0;
    PendingCdep *pending = NULL;
    size_t npending = 0, cappending = 0;
    size_t i, j;
    int rc = -1;

    while ((got = getline(&line, &cap, stdin)) != -1) {
        char *fields[16];
        int nf;
        size_t k;

        lineno++;
        if (lineno > MAX_INPUT_LINES) {
            set_error("resolver input line %zu: too many input lines", lineno);
            goto out;
        }
        if ((size_t)got > MAX_INPUT_LINE) {
            set_error("resolver input line %zu: line too long", lineno);
            goto out;
        }
        if (got > 0 && line[got - 1] == '\n')
            line[--got] = '\0';
        else
            line[got] = '\0';
        if (got == 0)
            continue;
        for (k = 0; k < (size_t)got; k++) {
            unsigned char ch = (unsigned char)line[k];
            if (ch == '\r' ||
                (ch < 0x20 && ch != '\t') ||
                ch == 0x7f) {
                set_error("resolver input line %zu: control character forbidden", lineno);
                goto out;
            }
        }
        nf = split_tabs(line, fields, 16);
        if (nf < 1) {
            set_error("resolver input line %zu: malformed record", lineno);
            goto out;
        }
        if (strcmp(fields[0], "arch") == 0) {
            if (nf != 2 || arch_seen) {
                set_error("resolver input line %zu: invalid/duplicate arch record", lineno);
                goto out;
            }
            if (!valid_arch(fields[1])) {
                set_error("resolver input line %zu: invalid target arch '%s'", lineno, fields[1]);
                goto out;
            }
            free(r->arch);
            r->arch = xstrdup(fields[1]);
            arch_seen = 1;
        } else if (strcmp(fields[0], "policy") == 0) {
            if (nf != 2 || policy_seen) {
                set_error("resolver input line %zu: invalid/duplicate policy record", lineno);
                goto out;
            }
            if (strcmp(fields[1], "install") == 0) r->policy = POL_INSTALL;
            else if (strcmp(fields[1], "upgrade") == 0) r->policy = POL_UPGRADE;
            else if (strcmp(fields[1], "downgrade") == 0) r->policy = POL_DOWNGRADE;
            else {
                set_error("resolver input line %zu: invalid policy '%s'", lineno, fields[1]);
                goto out;
            }
            policy_seen = 1;
        } else if (strcmp(fields[0], "limit") == 0) {
            char *endp = NULL;
            unsigned long v;
            if (nf != 2 || limit_seen) {
                set_error("resolver input line %zu: invalid/duplicate limit record", lineno);
                goto out;
            }
            errno = 0;
            v = strtoul(fields[1], &endp, 10);
            if (errno || !endp || *endp || v == 0 || v > 10000000UL ||
                (fields[1][0] == '0' && fields[1][1] != '\0')) {
                set_error("resolver input line %zu: invalid search limit '%s'", lineno, fields[1]);
                goto out;
            }
            r->search_limit = (size_t)v;
            limit_seen = 1;
        } else if (strcmp(fields[0], "request") == 0) {
            Constraint c;
            Package *p;
            if (nf != 2) {
                set_error("resolver input line %zu: request expects one constraint", lineno);
                goto out;
            }
            if (parse_constraint(fields[1], &c) != 0) {
                set_error("resolver input line %zu: %s", lineno, g_err);
                goto out;
            }
            p = resolver_get_pkg(r, c.name);
            p->requested = 1;
            cl_push(&p->requests, c);
        } else if (strcmp(fields[0], "installed") == 0) {
            Package *p;
            Option o;
            if (nf != 6) {
                set_error("resolver input line %zu: installed expects name/epoch/upstream/release/arch", lineno);
                goto out;
            }
            if (!valid_name(fields[1]) || !valid_arch(fields[5])) {
                set_error("resolver input line %zu: invalid installed name or arch", lineno);
                goto out;
            }
            option_init(&o);
            o.is_installed = 1;
            if (version_from_fields(fields[2], fields[3], fields[4], &o.ver) != 0) {
                set_error("resolver input line %zu: %s", lineno, g_err);
                option_free(&o);
                goto out;
            }
            o.arch = xstrdup(fields[5]);
            o.source = xstrdup("-");
            o.hash = xstrdup("-");
            p = resolver_get_pkg(r, fields[1]);
            if (p->has_installed) {
                set_error("resolver input line %zu: duplicate installed package '%s'", lineno, fields[1]);
                option_free(&o);
                goto out;
            }
            p->installed = o;
            p->has_installed = 1;
        } else if (strcmp(fields[0], "idep") == 0) {
            Constraint c;
            Package *p, *target;
            if (nf != 3 || !valid_name(fields[1])) {
                set_error("resolver input line %zu: invalid idep record", lineno);
                goto out;
            }
            if (parse_constraint(fields[2], &c) != 0) {
                set_error("resolver input line %zu: %s", lineno, g_err);
                goto out;
            }
            target = resolver_get_pkg(r, c.name);
            (void)target;
            p = resolver_get_pkg(r, fields[1]);
            cl_push(&p->installed_deps_tmp, c);
        } else if (strcmp(fields[0], "candidate") == 0) {
            Package *p;
            Option o;
            if (nf < 8 || nf > 10) {
                set_error("resolver input line %zu: candidate expects name/epoch/upstream/release/arch/source/hash", lineno);
                goto out;
            }
            if (!valid_name(fields[1]) || !valid_arch(fields[5]) ||
                fields[6][0] == '\0' || fields[7][0] == '\0' ||
                strlen(fields[6]) > 4096 || strlen(fields[7]) > 1024) {
                set_error("resolver input line %zu: invalid candidate metadata", lineno);
                goto out;
            }
            option_init(&o);
            if (version_from_fields(fields[2], fields[3], fields[4], &o.ver) != 0) {
                set_error("resolver input line %zu: %s", lineno, g_err);
                option_free(&o);
                goto out;
            }
            o.arch = xstrdup(fields[5]);
            o.source = xstrdup(fields[6]);
            o.hash = xstrdup(fields[7]);
            if (nf >= 9) {
                if (strcmp(fields[8], "ok") == 0) {
                    o.corrupt = 0;
                } else if (strcmp(fields[8], "corrupt") == 0) {
                    o.corrupt = 1;
                    o.corrupt_detail = xstrdup(nf >= 10 && fields[9][0] ? fields[9] : "candidate marked corrupt");
                } else {
                    set_error("resolver input line %zu: invalid candidate state '%s'", lineno, fields[8]);
                    option_free(&o);
                    goto out;
                }
            }
            p = resolver_get_pkg(r, fields[1]);
            option_add_candidate(p, o);
        } else if (strcmp(fields[0], "cdep") == 0) {
            PendingCdep pc;
            Constraint c;
            if (nf != 7 || !valid_name(fields[1]) || !valid_arch(fields[5])) {
                set_error("resolver input line %zu: invalid cdep record", lineno);
                goto out;
            }
            memset(&pc, 0, sizeof(pc));
            pc.name = xstrdup(fields[1]);
            pc.arch = xstrdup(fields[5]);
            if (version_from_fields(fields[2], fields[3], fields[4], &pc.ver) != 0) {
                set_error("resolver input line %zu: %s", lineno, g_err);
                free(pc.name); free(pc.arch);
                goto out;
            }
            if (parse_constraint(fields[6], &c) != 0) {
                set_error("resolver input line %zu: %s", lineno, g_err);
                free(pc.name); free(pc.arch); version_free(&pc.ver);
                goto out;
            }
            pc.dep = c;
            resolver_get_pkg(r, c.name);
            if (npending == cappending) {
                cappending = cappending ? cappending * 2 : 16;
                pending = xrealloc(pending, cappending * sizeof(*pending));
            }
            pending[npending++] = pc;
        } else if (strcmp(fields[0], "remove") == 0) {
            Package *p;
            if (nf != 2 || !valid_name(fields[1])) {
                set_error("resolver input line %zu: invalid remove record", lineno);
                goto out;
            }
            p = resolver_get_pkg(r, fields[1]);
            p->removed = 1;
        } else {
            set_error("resolver input line %zu: unknown record type '%s'", lineno, fields[0]);
            goto out;
        }
    }
    if (ferror(stdin)) {
        set_error("error reading resolver input: %s", strerror(errno));
        goto out;
    }

    /* Sort packages deterministically by name. */
    if (r->npkgs > 1)
        qsort(r->pkgs, r->npkgs, sizeof(*r->pkgs), pkg_name_cmp);

    /* Sort candidates descending and reject ambiguous same-identity entries. */
    for (i = 0; i < r->npkgs; i++) {
        Package *p = &r->pkgs[i];
        if (p->nc > 1)
            qsort(p->cands, p->nc, sizeof(*p->cands), option_desc_cmp);
        for (j = 1; j < p->nc; j++) {
            if (version_equal(&p->cands[j - 1].ver, &p->cands[j].ver)) {
                char ver[512];
                format_version(&p->cands[j - 1].ver, ver, sizeof(ver));
                resolver_early(r, "AMBIGUOUS_CANDIDATE",
                    "package '%s' has ambiguous candidate identity '%s' (arch '%s' vs '%s'); input order cannot resolve this",
                    p->name, ver, p->cands[j - 1].arch, p->cands[j].arch);
                rc = 1;
                goto out;
            }
        }
        if (p->has_installed && p->removed) {
            /* valid: remove the installed copy */
        }
        if (p->installed_deps_tmp.n > 0) {
            if (!p->has_installed) {
                set_error("idep references package '%s' that has no installed record", p->name);
                goto out;
            }
            p->installed.deps = p->installed_deps_tmp;
            cl_init(&p->installed_deps_tmp);
        }
        if (p->removed && !p->has_installed) {
            set_error("remove references package '%s' that is not installed", p->name);
            goto out;
        }
    }

    /* Bind candidate dependencies to exact candidate identities. */
    for (i = 0; i < npending; i++) {
        PendingCdep *pc = &pending[i];
        Package *p = resolver_find_pkg(r, pc->name);
        Option *found = NULL;
        if (!p) {
            set_error("cdep references unknown candidate package '%s'", pc->name);
            goto out;
        }
        for (j = 0; j < p->nc; j++) {
            if (version_equal(&p->cands[j].ver, &pc->ver) &&
                strcmp(p->cands[j].arch, pc->arch) == 0) {
                found = &p->cands[j];
                break;
            }
        }
        if (!found) {
            char ver[512];
            format_version(&pc->ver, ver, sizeof(ver));
            set_error("cdep references unknown candidate '%s=%s' arch '%s'", pc->name, ver, pc->arch);
            goto out;
        }
        cl_push(&found->deps, pc->dep);
        memset(&pc->dep, 0, sizeof(pc->dep));
    }
    for (i = 0; i < npending; i++) {
        free(pending[i].name);
        free(pending[i].arch);
        version_free(&pending[i].ver);
        constraint_free(&pending[i].dep);
    }
    free(pending);
    pending = NULL;
    npending = 0;

    /* Canonicalize dependency/request ordering for deterministic resolution. */
    for (i = 0; i < r->npkgs; i++) {
        Package *p = &r->pkgs[i];
        if (p->has_installed)
            cl_sort_unique(&p->installed.deps);
        for (j = 0; j < p->nc; j++)
            cl_sort_unique(&p->cands[j].deps);
        cl_sort_unique(&p->requests);
    }

    /* Self-dependency is always rejected, even before search starts. */
    for (i = 0; i < r->npkgs; i++) {
        Package *p = &r->pkgs[i];
        if (p->has_installed && !p->removed) {
            for (j = 0; j < p->installed.deps.n; j++) {
                if (strcmp(p->installed.deps.v[j].name, p->name) == 0) {
                    resolver_early(r, "SELF_DEPENDENCY",
                        "package '%s' declares a dependency on itself (%s)",
                        p->name, p->installed.deps.v[j].raw);
                    rc = 1;
                    goto out;
                }
            }
        }
        for (size_t c = 0; c < p->nc; c++) {
            Option *o = &p->cands[c];
            for (j = 0; j < o->deps.n; j++) {
                if (strcmp(o->deps.v[j].name, p->name) == 0) {
                    char ver[512];
                    format_version(&o->ver, ver, sizeof(ver));
                    resolver_early(r, "SELF_DEPENDENCY",
                        "candidate '%s=%s' declares a dependency on itself (%s)",
                        p->name, ver, o->deps.v[j].raw);
                    rc = 1;
                    goto out;
                }
            }
        }
    }
    rc = 0;
out:
    free(line);
    if (pending) {
        for (i = 0; i < npending; i++) {
            free(pending[i].name);
            free(pending[i].arch);
            version_free(&pending[i].ver);
            constraint_free(&pending[i].dep);
        }
        free(pending);
    }
    return rc;
}

/* -------------------------------------------------------------------------
 * Resolver search infrastructure
 * ------------------------------------------------------------------------- */

typedef struct {
    const Constraint *c;
    int from_root;
    int from_idx; /* selected package index, -1 for request */
} ActiveReq;

static int find_pkg_index(const Resolver *r, const char *name)
{
    size_t lo = 0, hi = r->npkgs;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        int c = strcmp(r->pkgs[mid].name, name);
        if (c == 0)
            return (int)mid;
        if (c < 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    return -1;
}

/* assignment value: -1 unassigned, -2 installed keep, -3 removed, >=0 candidate */
static const Option *selected_option(const Resolver *r, const int *assign, size_t idx)
{
    int a = assign[idx];
    if (a == -2)
        return r->pkgs[idx].has_installed ? &r->pkgs[idx].installed : NULL;
    if (a >= 0 && (size_t)a < r->pkgs[idx].nc)
        return &r->pkgs[idx].cands[a];
    return NULL;
}

static int arch_compatible(const char *opt_arch, const char *target)
{
    return strcmp(opt_arch, target) == 0 || strcmp(opt_arch, "all") == 0;
}

static void format_option_ident(const Resolver *r, const Package *p, const Option *o,
                                char *buf, size_t n)
{
    char fv[512];
    format_version(&o->ver, fv, sizeof(fv));
    if (o->arch && strcmp(o->arch, r->arch) != 0 && strcmp(o->arch, "all") != 0)
        snprintf(buf, n, "%s=%s(%s)", p->name, fv, o->arch);
    else
        snprintf(buf, n, "%s=%s", p->name, fv);
}

static void format_candidate_list(const Resolver *r, const Package *p, char *buf, size_t n)
{
    size_t i, off = 0;
    if (n == 0)
        return;
    if (p->nc == 0) {
        snprintf(buf, n, "(none)");
        return;
    }
    buf[0] = '\0';
    for (i = 0; i < p->nc && off + 1 < n; i++) {
        const Option *o = &p->cands[i];
        char id[512];
        int written;
        format_option_ident(r, p, o, id, sizeof(id));
        written = snprintf(buf + off, n - off, "%s%s%s",
                            i ? ", " : "", id, o->corrupt ? " [corrupt]" : "");
        if (written < 0)
            break;
        if ((size_t)written >= n - off) {
            off = n - 1;
            break;
        }
        off += (size_t)written;
    }
}

static void format_installed(const Resolver *r, const Package *p, char *buf, size_t n)
{
    if (!p->has_installed) {
        snprintf(buf, n, "(none)");
        return;
    }
    format_option_ident(r, p, &p->installed, buf, n);
}

static int collect_active_constraints(const Resolver *r, const int *assign,
                                      size_t pkg_idx, ActiveReq **out, size_t *outn)
{
    const Package *p = &r->pkgs[pkg_idx];
    ActiveReq *arr = NULL;
    size_t n = 0, cap = 0, i;
    size_t s;

    cap = p->requests.n + 8;
    arr = xmalloc(cap * sizeof(*arr));
    for (i = 0; i < p->requests.n; i++) {
        if (n == cap) {
            cap *= 2;
            arr = xrealloc(arr, cap * sizeof(*arr));
        }
        arr[n].c = &p->requests.v[i];
        arr[n].from_root = 1;
        arr[n].from_idx = -1;
        n++;
    }
    for (s = 0; s < r->npkgs; s++) {
        const Option *opt = selected_option(r, assign, s);
        size_t d;
        if (!opt)
            continue;
        for (d = 0; d < opt->deps.n; d++) {
            const Constraint *c = &opt->deps.v[d];
            if (strcmp(c->name, p->name) != 0)
                continue;
            if (n == cap) {
                cap *= 2;
                arr = xrealloc(arr, cap * sizeof(*arr));
            }
            arr[n].c = c;
            arr[n].from_root = 0;
            arr[n].from_idx = (int)s;
            n++;
        }
    }
    *out = arr;
    *outn = n;
    return 0;
}

static int all_constraints_match(const ActiveReq *reqs, size_t n, const Version *v)
{
    size_t i;
    for (i = 0; i < n; i++) {
        if (!constraint_matches(reqs[i].c, v))
            return 0;
    }
    return 1;
}

static int active_constraints_satisfiable(const ActiveReq *reqs, size_t n,
                                          char *reason, size_t rsz)
{
    const Constraint **arr;
    size_t i;
    int ok;
    if (n == 0)
        return 1;
    arr = xmalloc(n * sizeof(*arr));
    for (i = 0; i < n; i++)
        arr[i] = reqs[i].c;
    ok = constraints_satisfiable(arr, n, reason, rsz);
    free(arr);
    return ok;
}

/* ---------------- failure reporting ---------------- */

typedef struct {
    int set;
    char category[64];
    char chain[8192];
    char constraints[4096];
    char installed[1024];
    char candidates[8192];
    char reason[4096];
} FailInfo;

static void fail_init(FailInfo *f)
{
    memset(f, 0, sizeof(*f));
}

static void appendf(char *buf, size_t cap, size_t *off, const char *fmt, ...)
{
    va_list ap;
    int n;
    if (*off >= cap)
        return;
    va_start(ap, fmt);
    n = vsnprintf(buf + *off, cap - *off, fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    if ((size_t)n >= cap - *off)
        *off = cap - 1;
    else
        *off += (size_t)n;
}

static char *build_state_key(const Resolver *r, const int *assign)
{
    size_t cap = r->npkgs * 24 + 32, len = 0, i;
    char *key = xmalloc(cap);
    for (i = 0; i < r->npkgs; i++) {
        if (assign[i] == -1)
            continue;
        if (len + 32 >= cap) {
            cap *= 2;
            key = xrealloc(key, cap);
        }
        len += (size_t)snprintf(key + len, cap - len, "%zu=%d;", i, assign[i]);
    }
    key[len] = '\0';
    return key;
}

static int path_dfs(const Resolver *r, const int *assign, int u, int target,
                    int *visited, int *nodes, const Constraint **cons, int depth)
{
    const Option *opt;
    size_t d;

    if (u == target)
        return 1;
    visited[u] = 1;
    opt = selected_option(r, assign, (size_t)u);
    if (opt) {
        for (d = 0; d < opt->deps.n; d++) {
            const Constraint *dep = &opt->deps.v[d];
            int v = find_pkg_index(r, dep->name);
            if (v < 0 || visited[v])
                continue;
            nodes[depth + 1] = v;
            cons[depth] = dep;
            if (path_dfs(r, assign, v, target, visited, nodes, cons, depth + 1))
                return 1;
        }
    }
    /* Keep visited[u] set for the whole diagnostic traversal: a failed
     * reachability result is reused through every incoming path instead of
     * re-exploring the shared subtree. */
    return 0;
}

static void build_failure_chain(const Resolver *r, const int *assign, int target_idx,
                                char *buf, size_t cap)
{
    size_t off = 0;
    int *visited = xcalloc(r->npkgs ? r->npkgs : 1, sizeof(int));
    int *nodes = xmalloc((r->npkgs ? r->npkgs : 1) * sizeof(int));
    const Constraint **cons = xmalloc((r->npkgs ? r->npkgs : 1) * sizeof(*cons));
    size_t i;
    int found_root = -1, found_depth = 0;

    buf[0] = '\0';
    if (target_idx < 0 || (size_t)target_idx >= r->npkgs) {
        appendf(buf, cap, &off, "state: (unknown package)\n");
        goto out;
    }
    if (r->pkgs[target_idx].requested) {
        Package *p = &r->pkgs[target_idx];
        if (p->requests.n > 0)
            appendf(buf, cap, &off, "request: %s\n", p->requests.v[0].raw);
        else
            appendf(buf, cap, &off, "request: %s\n", p->name);
        goto out;
    }
    for (i = 0; i < r->npkgs; i++) {
        if (!r->pkgs[i].requested)
            continue;
        memset(visited, 0, (r->npkgs ? r->npkgs : 1) * sizeof(int));
        nodes[0] = (int)i;
        if (path_dfs(r, assign, (int)i, target_idx, visited, nodes, cons, 0)) {
            int depth = 0;
            while (nodes[depth] != target_idx)
                depth++;
            found_root = (int)i;
            found_depth = depth;
            break;
        }
    }
    if (found_root >= 0) {
        Package *rp = &r->pkgs[found_root];
        appendf(buf, cap, &off, "request: %s\n",
                rp->requests.n ? rp->requests.v[0].raw : rp->name);
        /* Re-run the path once more to capture stable nodes/cons arrays. */
        memset(visited, 0, (r->npkgs ? r->npkgs : 1) * sizeof(int));
        nodes[0] = found_root;
        if (path_dfs(r, assign, found_root, target_idx, visited, nodes, cons, 0)) {
            int e;
            for (e = 0; e < found_depth; e++) {
                const Option *parent = selected_option(r, assign, (size_t)nodes[e]);
                char id[512];
                if (!parent)
                    snprintf(id, sizeof(id), "%s", r->pkgs[nodes[e]].name);
                else
                    format_option_ident(r, &r->pkgs[nodes[e]], parent, id, sizeof(id));
                appendf(buf, cap, &off, "  -> %s requires %s\n", id, cons[e]->raw);
            }
        }
        goto out;
    }
    /* No root request path (for example a broken all-installed dependency):
     * show the first selected incoming dependency edge. */
    {
        size_t s;
        int shown = 0;
        for (s = 0; s < r->npkgs && !shown; s++) {
            const Option *opt = selected_option(r, assign, s);
            size_t d;
            if (!opt)
                continue;
            for (d = 0; d < opt->deps.n; d++) {
                const Constraint *dep = &opt->deps.v[d];
                if (strcmp(dep->name, r->pkgs[target_idx].name) == 0) {
                    char id[512];
                    format_option_ident(r, &r->pkgs[s], opt, id, sizeof(id));
                    appendf(buf, cap, &off, "installed state:\n");
                    appendf(buf, cap, &off, "  -> %s requires %s\n", id, dep->raw);
                    shown = 1;
                    break;
                }
            }
        }
        if (!shown)
            appendf(buf, cap, &off, "state: package '%s' is required by the installed set\n",
                    r->pkgs[target_idx].name);
    }
out:
    free(visited);
    free(nodes);
    free(cons);
}

static void fail_record(Resolver *r, const int *assign, FailInfo *f,
                        const char *category, int pkg_idx,
                        const ActiveReq *reqs, size_t nreqs,
                        const char *reason)
{
    size_t i, off = 0;
    char chain[8192];
    char constraints[4096];
    char installed[1024];
    char candidates[8192];
    int overwrite = strcmp(category, "SEARCH_LIMIT") == 0;

    if (f->set && !overwrite)
        return;
    constraints[0] = '\0';
    off = 0;
    for (i = 0; i < nreqs; i++) {
        size_t j;
        int dup = 0;
        for (j = 0; j < i; j++) {
            if (strcmp(reqs[j].c->raw, reqs[i].c->raw) == 0) {
                dup = 1;
                break;
            }
        }
        if (!dup)
            appendf(constraints, sizeof(constraints), &off, "%s%s",
                    off ? ", " : "", reqs[i].c->raw);
    }
    if (pkg_idx >= 0 && (size_t)pkg_idx < r->npkgs) {
        format_installed(r, &r->pkgs[pkg_idx], installed, sizeof(installed));
        format_candidate_list(r, &r->pkgs[pkg_idx], candidates, sizeof(candidates));
    } else {
        snprintf(installed, sizeof(installed), "(none)");
        snprintf(candidates, sizeof(candidates), "(none)");
    }
    build_failure_chain(r, assign, pkg_idx, chain, sizeof(chain));
    memset(f, 0, sizeof(*f));
    f->set = 1;
    snprintf(f->category, sizeof(f->category), "%s", category);
    snprintf(f->chain, sizeof(f->chain), "%s", chain);
    snprintf(f->constraints, sizeof(f->constraints), "%s", constraints);
    snprintf(f->installed, sizeof(f->installed), "%s", installed);
    snprintf(f->candidates, sizeof(f->candidates), "%s", candidates);
    snprintf(f->reason, sizeof(f->reason), "%s", reason);
}

static void fail_record_custom(FailInfo *f, const char *category, const char *chain,
                               const char *reason)
{
    if (f->set && strcmp(category, "SEARCH_LIMIT") != 0)
        return;
    memset(f, 0, sizeof(*f));
    f->set = 1;
    snprintf(f->category, sizeof(f->category), "%s", category);
    snprintf(f->chain, sizeof(f->chain), "%s", chain ? chain : "");
    snprintf(f->reason, sizeof(f->reason), "%s", reason ? reason : "");
}

static const char *category_label(const char *cat)
{
    if (strcmp(cat, "MISSING_DEPENDENCY") == 0) return "Missing dependency";
    if (strcmp(cat, "ARCH_MISMATCH") == 0) return "Architecture mismatch";
    if (strcmp(cat, "CONTRADICTORY_CONSTRAINTS") == 0) return "Contradictory dependency constraints";
    if (strcmp(cat, "CORRUPT_CANDIDATE") == 0) return "Corrupt candidate";
    if (strcmp(cat, "CONSTRAINT_MISMATCH") == 0) return "Constraint mismatch";
    if (strcmp(cat, "SELF_DEPENDENCY") == 0) return "Self-dependency";
    if (strcmp(cat, "CYCLE") == 0) return "Dependency cycle";
    if (strcmp(cat, "REMOVE_BLOCKED") == 0) return "Remove blocked by dependent constraint";
    if (strcmp(cat, "SEARCH_LIMIT") == 0) return "Search limit reached";
    if (strcmp(cat, "AMBIGUOUS_CANDIDATE") == 0) return "Ambiguous candidate identity";
    return "Resolution failed";
}

static void fail_print(const FailInfo *f)
{
    fprintf(stderr, "ERROR: dependency resolution failed [%s]: %s\n",
            f->category, category_label(f->category));
    if (f->chain[0])
        fprintf(stderr, "%s", f->chain);
    if (f->constraints[0])
        fprintf(stderr, "constraints: %s\n", f->constraints);
    fprintf(stderr, "installed: %s\n", f->installed[0] ? f->installed : "(none)");
    fprintf(stderr, "candidates: %s\n", f->candidates[0] ? f->candidates : "(none)");
    fprintf(stderr, "rejected: %s\n", f->reason[0] ? f->reason : "no viable selection");
}

static void print_early_conflict(Resolver *r)
{
    fprintf(stderr, "ERROR: dependency resolution failed [%s]: %s\n",
            r->early_category, category_label(r->early_category));
    fprintf(stderr, "rejected: %s\n", r->early_detail);
}

/* ---------------- failure memoization ---------------- */

typedef struct {
    int used;
    uint64_t hash;
    char *key;
} MemoSlot;

typedef struct {
    MemoSlot *slots;
    size_t cap;
    size_t count;
} Memo;

static uint64_t fnv1a64(const char *s)
{
    uint64_t h = 1469598103934665603ULL;
    unsigned char c;
    while ((c = (unsigned char)*s++) != 0) {
        h ^= c;
        h *= 1099511628211ULL;
    }
    return h ? h : 1;
}

static void memo_init(Memo *m)
{
    m->slots = NULL;
    m->cap = 0;
    m->count = 0;
}

static void memo_free(Memo *m)
{
    size_t i;
    for (i = 0; i < m->cap; i++)
        free(m->slots[i].key);
    free(m->slots);
    m->slots = NULL;
    m->cap = m->count = 0;
}

static int memo_lookup(const Memo *m, const char *key, uint64_t h)
{
    size_t idx, start;
    if (!m->slots || m->cap == 0)
        return 0;
    idx = (size_t)(h & (m->cap - 1));
    start = idx;
    while (m->slots[idx].used) {
        if (m->slots[idx].hash == h && strcmp(m->slots[idx].key, key) == 0)
            return 1;
        idx = (idx + 1) & (m->cap - 1);
        if (idx == start)
            break;
    }
    return 0;
}

static void memo_rehash(Memo *m, size_t ncap)
{
    MemoSlot *ns = xcalloc(ncap, sizeof(*ns));
    size_t i;
    for (i = 0; i < m->cap; i++) {
        if (!m->slots[i].used)
            continue;
        size_t idx = (size_t)(m->slots[i].hash & (ncap - 1));
        while (ns[idx].used)
            idx = (idx + 1) & (ncap - 1);
        ns[idx] = m->slots[i];
    }
    free(m->slots);
    m->slots = ns;
    m->cap = ncap;
}

static void memo_insert(Memo *m, const char *key)
{
    uint64_t h;
    size_t idx;
    if (m->count >= MAX_MEMO_ENTRIES)
        return;
    if (!m->slots) {
        memo_rehash(m, 1024);
    } else if ((m->count + 1) * 10 >= m->cap * 7) {
        if (m->cap >= 1u << 20)
            return;
        memo_rehash(m, m->cap * 2);
    }
    h = fnv1a64(key);
    idx = (size_t)(h & (m->cap - 1));
    while (m->slots[idx].used) {
        if (m->slots[idx].hash == h && strcmp(m->slots[idx].key, key) == 0)
            return;
        idx = (idx + 1) & (m->cap - 1);
    }
    m->slots[idx].used = 1;
    m->slots[idx].hash = h;
    m->slots[idx].key = xstrdup(key);
    m->count++;
}

typedef struct {
    int val; /* -3 remove, -2 keep, >=0 candidate index */
} Choice;

typedef struct {
    Resolver *r;
    int *assign;
    Memo memo;
    size_t nodes;
    int limit_hit;
    char *cycle_buf;
    FailInfo fail;
} Search;

typedef struct {
    int chosen;
    Choice *choices;
    size_t nch;
    size_t next_k;
    int entered;
} SearchFrame;

static int exact_pin_matches(const ActiveReq *reqs, size_t n, const Version *v)
{
    size_t i;
    for (i = 0; i < n; i++) {
        if (reqs[i].c->op == OP_EQ && version_equal(&reqs[i].c->ver, v))
            return 1;
    }
    return 0;
}

/* Describe the packages/requests that still need a package being removed. */
static void format_remove_blockers(const Resolver *r, const ActiveReq *reqs,
                                    size_t nreqs, char *buf, size_t cap)
{
    size_t i, j, off = 0;
    if (cap == 0)
        return;
    buf[0] = '\0';
    for (i = 0; i < nreqs; i++) {
        const char *who;
        char rootbuf[256];
        int dup = 0;
        for (j = 0; j < i; j++) {
            if (reqs[j].from_root != reqs[i].from_root ||
                reqs[j].from_idx != reqs[i].from_idx)
                continue;
            if (!reqs[i].from_root ||
                strcmp(reqs[j].c->raw, reqs[i].c->raw) == 0) {
                dup = 1;
                break;
            }
        }
        if (dup)
            continue;
        if (reqs[i].from_idx >= 0 && (size_t)reqs[i].from_idx < r->npkgs) {
            who = r->pkgs[reqs[i].from_idx].name;
        } else {
            snprintf(rootbuf, sizeof(rootbuf), "request %s", reqs[i].c->raw);
            who = rootbuf;
        }
        if (off + (off ? 2 : 0) + strlen(who) >= cap - 1)
            break;
        off += (size_t)snprintf(buf + off, cap - off, "%s%s",
                                 off ? ", " : "", who);
    }
    if (buf[0] == '\0')
        snprintf(buf, cap, "a dependent package");
}

static void record_failure_fmt(Search *s, size_t idx, const ActiveReq *reqs, size_t nreqs,
                               const char *category, const char *fmt, ...)
{
    char reason[4096];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(reason, sizeof(reason), fmt, ap);
    va_end(ap);
    fail_record(s->r, s->assign, &s->fail, category, (int)idx, reqs, nreqs, reason);
}

static void choice_add(Choice **arr, size_t *n, size_t *cap, int val)
{
    size_t i;
    for (i = 0; i < *n; i++) {
        if ((*arr)[i].val == val)
            return;
    }
    if (*n == *cap) {
        *cap = *cap ? *cap * 2 : 8;
        *arr = xrealloc(*arr, *cap * sizeof(**arr));
    }
    (*arr)[*n].val = val;
    (*n)++;
}

/*
 * Build deterministic option order for pkg idx under current active
 * constraints.  Returns 1 if choices were produced, 0 if this branch cannot
 * select any valid option (and records an actionable failure diagnostic).
 */
static int build_choices(Search *s, size_t idx, Choice **choices_out, size_t *n_out)
{
    Resolver *r = s->r;
    Package *p = &r->pkgs[idx];
    ActiveReq *reqs = NULL;
    size_t nr = 0, i, nch = 0, cap = 0;
    Choice *ch = NULL;
    Choice keep_choice;
    int have_keep = 0, keep_ok = 0;
    int any_candidate = 0, saw_compat = 0, saw_match = 0, saw_good = 0;
    int saw_corrupt = 0, saw_lower_blocked = 0;
    char reason[1024];
    const char *corrupt_detail = NULL;
    Choice *high = NULL, *low = NULL, *all = NULL;
    size_t nh = 0, ch_cap = 0, nl = 0, cl_cap = 0, na = 0, ca_cap = 0;

    *choices_out = NULL;
    *n_out = 0;
    collect_active_constraints(r, s->assign, idx, &reqs, &nr);
    if (nr > 0 && !active_constraints_satisfiable(reqs, nr, reason, sizeof(reason))) {
        record_failure_fmt(s, idx, reqs, nr, "CONTRADICTORY_CONSTRAINTS", "%s", reason);
        free(reqs);
        return 0;
    }
    if (p->removed) {
        if (nr > 0) {
            char blockers[1024];
            format_remove_blockers(r, reqs, nr, blockers, sizeof(blockers));
            record_failure_fmt(s, idx, reqs, nr, "REMOVE_BLOCKED",
                "cannot remove '%s': it is still required by %s", p->name, blockers);
            free(reqs);
            return 0;
        }
        if (p->has_installed) {
            choice_add(&ch, &nch, &cap, -3);
            *choices_out = ch;
            *n_out = nch;
        }
        free(reqs);
        return nch > 0;
    }

    if (p->has_installed) {
        const Option *inst = &p->installed;
        if (arch_compatible(inst->arch, r->arch) &&
            all_constraints_match(reqs, nr, &inst->ver)) {
            keep_ok = 1;
            keep_choice.val = -2;
            have_keep = 1;
        }
    }

    for (i = 0; i < p->nc; i++) {
        Option *c = &p->cands[i];
        int cmp;
        any_candidate = 1;
        if (!arch_compatible(c->arch, r->arch))
            continue;
        saw_compat++;
        if (!all_constraints_match(reqs, nr, &c->ver))
            continue;
        saw_match++;
        if (c->corrupt) {
            saw_corrupt++;
            if (!corrupt_detail)
                corrupt_detail = c->corrupt_detail;
            continue;
        }
        saw_good++;
        if (p->has_installed) {
            cmp = version_cmp(&c->ver, &p->installed.ver);
            if (cmp == 0)
                continue;
            if (cmp < 0) {
                /* Issue #123: a downgrade is allowed when the target is an
                 * exact pin or the policy explicitly requests it; the
                 * resolver never silently downgrades merely to find a
                 * solution. */
                if (r->policy == POL_DOWNGRADE ||
                    exact_pin_matches(reqs, nr, &c->ver)) {
                    choice_add(&low, &nl, &cl_cap, (int)i);
                } else {
                    saw_lower_blocked++;
                }
            } else {
                choice_add(&high, &nh, &ch_cap, (int)i);
            }
        } else {
            choice_add(&all, &na, &ca_cap, (int)i);
        }
    }

    if (p->has_installed) {
        if (r->policy == POL_DOWNGRADE) {
            for (i = 0; i < nl; i++) choice_add(&ch, &nch, &cap, low[i].val);
            if (have_keep) choice_add(&ch, &nch, &cap, keep_choice.val);
            for (i = 0; i < nh; i++) choice_add(&ch, &nch, &cap, high[i].val);
        } else if (r->policy == POL_UPGRADE) {
            for (i = 0; i < nh; i++) choice_add(&ch, &nch, &cap, high[i].val);
            if (have_keep) choice_add(&ch, &nch, &cap, keep_choice.val);
            for (i = 0; i < nl; i++) choice_add(&ch, &nch, &cap, low[i].val);
        } else {
            if (have_keep) choice_add(&ch, &nch, &cap, keep_choice.val);
            for (i = 0; i < nh; i++) choice_add(&ch, &nch, &cap, high[i].val);
            for (i = 0; i < nl; i++) choice_add(&ch, &nch, &cap, low[i].val);
        }
    } else {
        for (i = 0; i < na; i++)
            choice_add(&ch, &nch, &cap, all[i].val);
    }
    free(high);
    free(low);
    free(all);

    if (nch == 0) {
        const char *cat;
        if (!p->has_installed) {
            if (!any_candidate) {
                cat = "MISSING_DEPENDENCY";
                snprintf(reason, sizeof(reason),
                         "package '%s' is not installed and no candidate exists", p->name);
            } else if (!saw_compat) {
                cat = "ARCH_MISMATCH";
                snprintf(reason, sizeof(reason),
                         "no candidate for '%s' matches target arch '%s'", p->name, r->arch);
            } else if (saw_corrupt > 0 && saw_good == 0) {
                cat = "CORRUPT_CANDIDATE";
                snprintf(reason, sizeof(reason),
                         "matching candidate(s) for '%s' are corrupt: %s", p->name,
                         corrupt_detail ? corrupt_detail : "failed validation");
            } else {
                cat = "CONSTRAINT_MISMATCH";
                snprintf(reason, sizeof(reason),
                         "no candidate for '%s' satisfies active constraints", p->name);
            }
        } else {
            if (any_candidate && saw_compat == 0) {
                cat = "ARCH_MISMATCH";
                snprintf(reason, sizeof(reason),
                         "no candidate for '%s' matches target arch '%s' and installed version does not satisfy constraints",
                         p->name, r->arch);
            } else if (saw_corrupt > 0 && saw_good == 0 && saw_match > 0 &&
                       !keep_ok) {
                cat = "CORRUPT_CANDIDATE";
                snprintf(reason, sizeof(reason),
                         "matching candidate(s) for '%s' are corrupt: %s", p->name,
                         corrupt_detail ? corrupt_detail : "failed validation");
            } else if (saw_lower_blocked > 0 && !keep_ok) {
                cat = "CONSTRAINT_MISMATCH";
                snprintf(reason, sizeof(reason),
                         "installed '%s' does not satisfy constraints and lower candidate(s) require an exact target pin or explicit downgrade policy",
                         p->name);
            } else {
                cat = "CONSTRAINT_MISMATCH";
                snprintf(reason, sizeof(reason),
                         "no available version of '%s' satisfies active constraints", p->name);
            }
        }
        record_failure_fmt(s, idx, reqs, nr, cat, "%s", reason);
        free(ch);
        free(reqs);
        return 0;
    }

    free(reqs);
    *choices_out = ch;
    *n_out = nch;
    return 1;
}

/* Find a dependency cycle containing 'start' (a newly selected/changed package). */
static int cycle_from_dfs(const Resolver *r, const int *assign, int start,
                          size_t u, int top, int *color, int *stack,
                          char *cycle, size_t cap, size_t *off)
{
    const Option *opt = selected_option(r, assign, u);
    size_t d;
    color[u] = 1;
    stack[top] = (int)u;
    if (opt) {
        for (d = 0; d < opt->deps.n; d++) {
            const Constraint *dep = &opt->deps.v[d];
            int v = find_pkg_index(r, dep->name);
            if (v < 0)
                continue;
            if (assign[v] == -1 || assign[v] == -3)
                continue;
            if (v == start) {
                int k;
                size_t o = *off;
                appendf(cycle, cap, &o, "  cycle (new transaction edge):");
                for (k = 0; k <= top; k++) {
                    char id[512];
                    const Option *so = selected_option(r, assign, (size_t)stack[k]);
                    if (so)
                        format_option_ident(r, &r->pkgs[stack[k]], so, id, sizeof(id));
                    else
                        snprintf(id, sizeof(id), "%s", r->pkgs[stack[k]].name);
                    appendf(cycle, cap, &o, " %s ->", id);
                }
                {
                    char id[512];
                    const Option *so = selected_option(r, assign, (size_t)start);
                    if (so)
                        format_option_ident(r, &r->pkgs[start], so, id, sizeof(id));
                    else
                        snprintf(id, sizeof(id), "%s", r->pkgs[start].name);
                    appendf(cycle, cap, &o, " %s\n", id);
                }
                *off = o;
                color[u] = 2;
                return 1;
            }
            if (color[v] == 0) {
                if (cycle_from_dfs(r, assign, start, (size_t)v, top + 1,
                                   color, stack, cycle, cap, off)) {
                    color[u] = 2;
                    return 1;
                }
            }
        }
    }
    color[u] = 2;
    return 0;
}

static int detect_new_cycle(const Resolver *r, const int *assign,
                            char *chain, size_t cap)
{
    size_t i;
    int *color = xmalloc((r->npkgs ? r->npkgs : 1) * sizeof(int));
    int *stack = xmalloc((r->npkgs ? r->npkgs : 1) * sizeof(int));

    for (i = 0; i < r->npkgs; i++) {
        size_t off = 0, k;
        char path[4096];
        if (assign[i] < 0)
            continue; /* only cycles containing a new/different candidate are new */
        memset(color, 0, (r->npkgs ? r->npkgs : 1) * sizeof(int));
        if (cycle_from_dfs(r, assign, (int)i, i, 0, color, stack,
                           chain, cap, &off)) {
            /* Prepend request/dependency path when available. */
            memset(color, 0, (r->npkgs ? r->npkgs : 1) * sizeof(int));
            build_failure_chain(r, assign, (int)i, path, sizeof(path));
            if (path[0]) {
                char combined[8192];
                snprintf(combined, sizeof(combined), "%s%s", path, chain);
                snprintf(chain, cap, "%s", combined);
            }
            /* Ensure cycle text remains visible if prepending truncated it. */
            k = strlen(chain);
            if (k == 0 || strstr(chain, "cycle (new transaction edge):") == NULL) {
                size_t o = 0;
                chain[0] = '\0';
                cycle_from_dfs(r, assign, (int)i, i, 0, color, stack,
                               chain, cap, &o);
            }
            free(color);
            free(stack);
            return 1;
        }
    }
    free(color);
    free(stack);
    return 0;
}

/*
 * Evaluate the current assignment once: account for the search node, check
 * the failure memo, validate every assignment, pick the next variable and
 * build its deterministic choice list.
 * Returns 1 when a complete valid assignment is found, 0 on failure and 2
 * when choices are ready in f.
 */
static int search_enter(Search *s, SearchFrame *f)
{
    Resolver *r = s->r;
    size_t i;
    int chosen = -1;
    Choice *choices = NULL;
    size_t nch = 0;
    char *key;

    s->nodes++;
    if (s->nodes > r->search_limit) {
        fail_record_custom(&s->fail, "SEARCH_LIMIT", "",
                           "deterministic search limit reached");
        s->limit_hit = 1;
        return 0;
    }

    key = build_state_key(r, s->assign);
    if (memo_lookup(&s->memo, key, fnv1a64(key))) {
        free(key);
        return 0;
    }
    free(key);

    /* Validate every assignment against all active constraints. */
    for (i = 0; i < r->npkgs; i++) {
        int a = s->assign[i];
        ActiveReq *reqs = NULL;
        size_t nr = 0;
        if (a == -1)
            continue;
        collect_active_constraints(r, s->assign, i, &reqs, &nr);
        if (a == -3) {
            if (nr > 0) {
                char blockers[1024];
                format_remove_blockers(r, reqs, nr, blockers, sizeof(blockers));
                record_failure_fmt(s, i, reqs, nr, "REMOVE_BLOCKED",
                    "cannot remove '%s': it is still required by %s",
                    r->pkgs[i].name, blockers);
                free(reqs);
                return 0;
            }
        } else {
            const Option *opt = selected_option(r, s->assign, i);
            char reason[1024];
            if (!opt) {
                record_failure_fmt(s, i, reqs, nr, "CORRUPT_CANDIDATE",
                    "selected option for '%s' is unavailable", r->pkgs[i].name);
                free(reqs);
                return 0;
            }
            if (!arch_compatible(opt->arch, r->arch)) {
                record_failure_fmt(s, i, reqs, nr, "ARCH_MISMATCH",
                    "selected '%s' has arch '%s' incompatible with target '%s'",
                    r->pkgs[i].name, opt->arch, r->arch);
                free(reqs);
                return 0;
            }
            if (nr > 0 && !active_constraints_satisfiable(reqs, nr, reason, sizeof(reason))) {
                record_failure_fmt(s, i, reqs, nr, "CONTRADICTORY_CONSTRAINTS", "%s", reason);
                free(reqs);
                return 0;
            }
            if (!all_constraints_match(reqs, nr, &opt->ver)) {
                char id[512];
                format_option_ident(r, &r->pkgs[i], opt, id, sizeof(id));
                record_failure_fmt(s, i, reqs, nr, "CONSTRAINT_MISMATCH",
                    "selected %s does not satisfy active constraints", id);
                free(reqs);
                return 0;
            }
        }
        free(reqs);
    }

    /* Deterministic variable choice: requests, then newly required deps, then
     * remaining installed packages (including removals). */
    for (i = 0; i < r->npkgs; i++) {
        if (r->pkgs[i].requested && s->assign[i] == -1) {
            chosen = (int)i;
            break;
        }
    }
    if (chosen < 0) {
        int best = -1;
        for (i = 0; i < r->npkgs; i++) {
            const Option *opt;
            size_t d;
            if (s->assign[i] == -1 || s->assign[i] == -3)
                continue;
            opt = selected_option(r, s->assign, i);
            if (!opt)
                continue;
            for (d = 0; d < opt->deps.n; d++) {
                int t = find_pkg_index(r, opt->deps.v[d].name);
                if (t >= 0 && s->assign[t] == -1 && (best < 0 || t < best))
                    best = t;
            }
        }
        chosen = best;
    }
    if (chosen < 0) {
        for (i = 0; i < r->npkgs; i++) {
            if (r->pkgs[i].has_installed && s->assign[i] == -1) {
                chosen = (int)i;
                break;
            }
        }
    }

    if (chosen < 0) {
        s->cycle_buf[0] = '\0';
        if (detect_new_cycle(r, s->assign, s->cycle_buf, 8192)) {
            fail_record_custom(&s->fail, "CYCLE", s->cycle_buf,
                               "dependency cycle would be introduced by a new or changed package");
            return 0;
        }
        return 1;
    }

    if (!build_choices(s, (size_t)chosen, &choices, &nch)) {
        if (!s->limit_hit) {
            char *k2 = build_state_key(r, s->assign);
            memo_insert(&s->memo, k2);
            free(k2);
        }
        return 0;
    }
    f->chosen = chosen;
    f->choices = choices;
    f->nch = nch;
    f->next_k = 0;
    return 2;
}

static void search_frame_release(SearchFrame *f)
{
    free(f->choices);
    f->choices = NULL;
    f->nch = 0;
    f->next_k = 0;
    f->chosen = -1;
    f->entered = 0;
}

/*
 * Iterative depth-first search over an explicit heap-backed stack. Keeping
 * the search stack off the native stack allows large installed databases to
 * resolve without exhausting the process stack.
 */
static int search_run(Search *s)
{
    SearchFrame *stack = NULL;
    size_t sp = 0, cap = 64;
    int result = 0;

    stack = xcalloc(cap, sizeof(*stack));
    stack[0].chosen = -1;
    sp = 1;

    while (sp > 0) {
        SearchFrame *f = &stack[sp - 1];

        if (!f->entered) {
            int st;
            f->entered = 1;
            st = search_enter(s, f);
            if (st == 1) {
                result = 1;
                break;
            }
            if (st == 0) {
                search_frame_release(f);
                sp--;
                if (sp == 0) {
                    result = 0;
                    break;
                }
                s->assign[stack[sp - 1].chosen] = -1;
                if (s->limit_hit || s->r->early) {
                    result = 0;
                    break;
                }
                continue;
            }
        }

        if (f->next_k < f->nch) {
            size_t k = f->next_k++;
            s->assign[f->chosen] = f->choices[k].val;
            if (sp == cap) {
                cap *= 2;
                stack = xrealloc(stack, cap * sizeof(*stack));
            }
            memset(&stack[sp], 0, sizeof(stack[sp]));
            stack[sp].chosen = -1;
            sp++;
            continue;
        }

        /* Exhausted every choice for this state: memoize the failure and
         * backtrack to the parent's next choice. */
        if (!s->limit_hit && !s->r->early) {
            char *k2 = build_state_key(s->r, s->assign);
            memo_insert(&s->memo, k2);
            free(k2);
        }
        search_frame_release(f);
        sp--;
        if (sp == 0) {
            result = 0;
            break;
        }
        s->assign[stack[sp - 1].chosen] = -1;
        if (s->limit_hit || s->r->early) {
            result = 0;
            break;
        }
    }

    while (sp > 0) {
        sp--;
        search_frame_release(&stack[sp]);
    }
    free(stack);
    return result;
}

static const char *plan_action(const Package *p, const Option *cur)
{
    int cmp;
    if (!p->has_installed)
        return "install";
    cmp = version_cmp(&cur->ver, &p->installed.ver);
    if (cmp > 0)
        return "upgrade";
    if (cmp < 0)
        return "downgrade";
    return "upgrade";
}

static void print_plan_node(const Resolver *r, const int *assign, int pick)
{
    Package *p = &r->pkgs[pick];
    int a = assign[pick];
    const Option *cur;
    const char *action;
    if (a == -2) {
        cur = &p->installed;
        action = "keep";
    } else {
        cur = &p->cands[a];
        action = plan_action(p, cur);
    }
    printf("%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n",
           action, p->name, cur->ver.epoch, cur->ver.upstream,
           cur->ver.release, cur->arch ? cur->arch : "-",
           a == -2 ? "-" : (cur->source ? cur->source : "-"),
           a == -2 ? "-" : (cur->hash ? cur->hash : "-"),
           p->has_installed ? p->installed.ver.epoch : "-",
           p->has_installed ? p->installed.ver.upstream : "-",
           p->has_installed ? p->installed.ver.release : "-",
           p->has_installed && p->installed.arch ? p->installed.arch : "-");
}

/*
 * Emit every remaining selected node in dependency-first order, collapsing
 * strongly connected components. Tolerated pre-existing cycles are emitted as
 * one component once their external dependencies are done, and descendants of
 * those cycles keep topological order.
 */
static void emit_remaining_components(const Resolver *r, const int *assign,
                                       const unsigned char *selected,
                                       unsigned char *done,
                                       int **adj, const size_t *adjn)
{
    size_t n = r->npkgs;
    size_t i, j, sp = 0, order_n = 0;
    unsigned char *state = xcalloc(n ? n : 1, 1);
    size_t *edge_idx = xcalloc(n ? n : 1, sizeof(size_t));
    int *stack = xmalloc((n ? n : 1) * sizeof(int));
    int *order = xmalloc((n ? n : 1) * sizeof(int));

    /* First pass: finishing order over the remaining selected graph. */
    for (i = 0; i < n; i++) {
        if (!selected[i] || done[i] || state[i] != 0)
            continue;
        sp = 0;
        stack[sp++] = (int)i;
        state[i] = 1;
        while (sp > 0) {
            int u = stack[sp - 1];
            int v = -1;
            while (edge_idx[u] < adjn[u]) {
                int cand = adj[u][edge_idx[u]++];
                if (!selected[cand] || done[cand])
                    continue;
                v = cand;
                break;
            }
            if (v < 0) {
                state[u] = 2;
                order[order_n++] = u;
                sp--;
            } else if (state[v] == 0) {
                state[v] = 1;
                stack[sp++] = v;
            }
        }
    }

    /* Reverse adjacency for the second pass. */
    int **radj = xcalloc(n ? n : 1, sizeof(*radj));
    size_t *radjn = xcalloc(n ? n : 1, sizeof(*radjn));
    size_t *radjcap = xcalloc(n ? n : 1, sizeof(*radjcap));
    for (i = 0; i < n; i++) {
        if (!selected[i] || done[i])
            continue;
        for (j = 0; j < adjn[i]; j++) {
            int v = adj[i][j];
            if (!selected[v] || done[v])
                continue;
            if (radjn[v] == radjcap[v]) {
                radjcap[v] = radjcap[v] ? radjcap[v] * 2 : 4;
                radj[v] = xrealloc(radj[v], radjcap[v] * sizeof(*radj[v]));
            }
            radj[v][radjn[v]++] = (int)i;
        }
    }

    int *comp = xmalloc((n ? n : 1) * sizeof(int));
    for (i = 0; i < n; i++)
        comp[i] = -1;
    int ncomp = 0;
    for (i = order_n; i > 0; i--) {
        int start = order[i - 1];
        if (comp[start] != -1)
            continue;
        int cid = ncomp++;
        sp = 0;
        stack[sp++] = start;
        comp[start] = cid;
        while (sp > 0) {
            int u = stack[--sp];
            for (j = 0; j < radjn[u]; j++) {
                int v = radj[u][j];
                if (comp[v] == -1) {
                    comp[v] = cid;
                    stack[sp++] = v;
                }
            }
        }
    }

    /* Component membership lists in ascending package index order. */
    int *comp_head = xmalloc((ncomp ? ncomp : 1) * sizeof(int));
    int *comp_tail = xmalloc((ncomp ? ncomp : 1) * sizeof(int));
    int *comp_next = xmalloc((n ? n : 1) * sizeof(int));
    size_t *comp_size = xcalloc(ncomp ? ncomp : 1, sizeof(size_t));
    for (i = 0; i < (size_t)ncomp; i++) {
        comp_head[i] = -1;
        comp_tail[i] = -1;
    }
    for (i = 0; i < n; i++) {
        int c;
        if (!selected[i] || done[i])
            continue;
        c = comp[i];
        comp_next[i] = -1;
        if (comp_head[c] < 0) {
            comp_head[c] = (int)i;
            comp_tail[c] = (int)i;
        } else {
            comp_next[comp_tail[c]] = (int)i;
            comp_tail[c] = (int)i;
        }
        comp_size[c]++;
    }

    /* Condensed component graph. */
    int *cindeg = xcalloc(ncomp ? ncomp : 1, sizeof(int));
    int **cadj = xcalloc(ncomp ? ncomp : 1, sizeof(*cadj));
    size_t *cadjn = xcalloc(ncomp ? ncomp : 1, sizeof(*cadjn));
    size_t *cadjcap = xcalloc(ncomp ? ncomp : 1, sizeof(*cadjcap));
    int *mark = xcalloc(ncomp ? ncomp : 1, sizeof(int));
    for (i = 0; i < n; i++) {
        int cu;
        if (!selected[i] || done[i])
            continue;
        cu = comp[i];
        for (j = 0; j < adjn[i]; j++) {
            int v = adj[i][j];
            int cv;
            if (!selected[v] || done[v])
                continue;
            cv = comp[v];
            if (cu == cv || mark[cv] == cu + 1)
                continue;
            mark[cv] = cu + 1;
            if (cadjn[cu] == cadjcap[cu]) {
                cadjcap[cu] = cadjcap[cu] ? cadjcap[cu] * 2 : 4;
                cadj[cu] = xrealloc(cadj[cu], cadjcap[cu] * sizeof(*cadj[cu]));
            }
            cadj[cu][cadjn[cu]++] = cv;
            cindeg[cv]++;
        }
    }

    /* Kahn over components, deterministic by smallest member index. */
    size_t emitted = 0;
    while (emitted < order_n) {
        int pick = -1;
        int c;
        for (c = 0; c < ncomp; c++) {
            if (comp_size[c] == 0 || cindeg[c] != 0)
                continue;
            if (pick < 0 || comp_head[c] < comp_head[pick])
                pick = c;
        }
        if (pick < 0)
            break;
        {
            int node;
            for (node = comp_head[pick]; node >= 0; node = comp_next[node]) {
                done[node] = 1;
                print_plan_node(r, assign, node);
                emitted++;
            }
        }
        comp_size[pick] = 0;
        for (j = 0; j < cadjn[pick]; j++) {
            int cv = cadj[pick][j];
            if (cindeg[cv] > 0)
                cindeg[cv]--;
        }
    }
    /* Safety net: emit anything left deterministically. */
    for (i = 0; i < n; i++) {
        if (selected[i] && !done[i]) {
            done[i] = 1;
            print_plan_node(r, assign, (int)i);
        }
    }

    for (i = 0; i < n; i++)
        free(radj[i]);
    for (i = 0; i < (size_t)ncomp; i++)
        free(cadj[i]);
    free(radj);
    free(radjn);
    free(radjcap);
    free(cadj);
    free(cadjn);
    free(cadjcap);
    free(cindeg);
    free(mark);
    free(comp);
    free(comp_head);
    free(comp_tail);
    free(comp_next);
    free(comp_size);
    free(state);
    free(edge_idx);
    free(stack);
    free(order);
}

static void emit_plan(Search *s)
{
    Resolver *r = s->r;
    size_t i, j;
    int *indeg = xcalloc(r->npkgs ? r->npkgs : 1, sizeof(int));
    int **adj = xcalloc(r->npkgs ? r->npkgs : 1, sizeof(*adj));
    size_t *adjn = xcalloc(r->npkgs ? r->npkgs : 1, sizeof(*adjn));
    size_t *adjcap = xcalloc(r->npkgs ? r->npkgs : 1, sizeof(*adjcap));
    unsigned char *selected = xcalloc(r->npkgs ? r->npkgs : 1, 1);
    unsigned char *done = xcalloc(r->npkgs ? r->npkgs : 1, 1);

    for (i = 0; i < r->npkgs; i++)
        if (s->assign[i] != -1 && s->assign[i] != -3)
            selected[i] = 1;

    for (i = 0; i < r->npkgs; i++) {
        const Option *opt;
        size_t d;
        int *seen;
        if (!selected[i])
            continue;
        opt = selected_option(r, s->assign, i);
        if (!opt)
            continue;
        seen = xcalloc(r->npkgs ? r->npkgs : 1, sizeof(int));
        for (d = 0; d < opt->deps.n; d++) {
            int t = find_pkg_index(r, opt->deps.v[d].name);
            if (t < 0 || !selected[t] || seen[t])
                continue;
            seen[t] = 1;
            if (adjn[t] == adjcap[t]) {
                adjcap[t] = adjcap[t] ? adjcap[t] * 2 : 4;
                adj[t] = xrealloc(adj[t], adjcap[t] * sizeof(*adj[t]));
            }
            adj[t][adjn[t]++] = (int)i;
            indeg[i]++;
        }
        free(seen);
    }

    for (;;) {
        int pick = -1;
        for (i = 0; i < r->npkgs; i++) {
            if (selected[i] && !done[i] && indeg[i] == 0) {
                pick = (int)i;
                break;
            }
        }
        if (pick < 0) {
            /* No zero-indegree node remains: tolerated pre-existing cycles and
             * their descendants. Collapse SCCs and emit them dependency-first. */
            emit_remaining_components(r, s->assign, selected, done, adj, adjn);
            break;
        }
        done[pick] = 1;
        for (j = 0; j < adjn[pick]; j++) {
            int v = adj[pick][j];
            if (indeg[v] > 0)
                indeg[v]--;
        }
        print_plan_node(r, s->assign, pick);
    }
    /* Safety net: any node left after cycle-breaking is emitted deterministically. */
    for (i = 0; i < r->npkgs; i++) {
        if (selected[i] && !done[i]) {
            done[i] = 1;
            print_plan_node(r, s->assign, (int)i);
        }
    }
    /* Removed packages are emitted last (after any changed dependents). */
    for (i = 0; i < r->npkgs; i++) {
        const Option *cur;
        if (s->assign[i] != -3)
            continue;
        cur = &r->pkgs[i].installed;
        printf("remove\t%s\t%s\t%s\t%s\t%s\t-\t-\t%s\t%s\t%s\t%s\n",
               r->pkgs[i].name, cur->ver.epoch, cur->ver.upstream,
               cur->ver.release, cur->arch ? cur->arch : "-",
               cur->ver.epoch, cur->ver.upstream, cur->ver.release,
               cur->arch ? cur->arch : "-");
    }
    for (i = 0; i < r->npkgs; i++)
        free(adj[i]);
    free(adj);
    free(adjn);
    free(adjcap);
    free(indeg);
    free(selected);
    free(done);
}

static int cmd_resolve(void)
{
    Resolver r;
    Search s;
    int ok;
    resolver_init(&r);
    if (parse_resolver_input(&r) != 0) {
        if (r.early) {
            print_early_conflict(&r);
            resolver_free(&r);
            return 1;
        }
        fprintf(stderr, "ERROR: %s\n", g_err);
        resolver_free(&r);
        return 1;
    }
    if (r.early) {
        print_early_conflict(&r);
        resolver_free(&r);
        return 1;
    }
    memset(&s, 0, sizeof(s));
    s.r = &r;
    s.assign = xmalloc((r.npkgs ? r.npkgs : 1) * sizeof(int));
    for (size_t i = 0; i < r.npkgs; i++)
        s.assign[i] = -1;
    memo_init(&s.memo);
    s.cycle_buf = xmalloc(8192);
    fail_init(&s.fail);
    ok = search_run(&s);
    if (!ok) {
        if (r.early)
            print_early_conflict(&r);
        else if (s.fail.set)
            fail_print(&s.fail);
        else
            fprintf(stderr, "ERROR: dependency resolution failed [UNKNOWN]\n");
        free(s.cycle_buf);
        free(s.assign);
        memo_free(&s.memo);
        resolver_free(&r);
        return 1;
    }
    emit_plan(&s);
    free(s.cycle_buf);
    free(s.assign);
    memo_free(&s.memo);
    resolver_free(&r);
    return 0;
}

static int parse_dep_string_legacy(const char *s, ConstraintList *out)
{
    const char *p = s;
    for (;;) {
        const char *comma = strchr(p, ',');
        const char *end = comma ? comma : p + strlen(p);
        const char *a = p, *b = end;
        while (a < b && (*a == ' ' || *a == '\t' || *a == '\r')) a++;
        while (b > a && (b[-1] == ' ' || b[-1] == '\t' || b[-1] == '\r')) b--;
        if (a < b) {
            char *tok = xstrndup(a, (size_t)(b - a));
            Constraint c;
            if (parse_constraint(tok, &c) != 0) {
                free(tok);
                cl_free(out);
                return -1;
            }
            free(tok);
            cl_push(out, c);
        }
        if (!comma)
            break;
        p = comma + 1;
    }
    cl_sort_unique(out);
    if (constraint_list_check_all(out) != 0) {
        cl_free(out);
        return -1;
    }
    return 0;
}

static int read_manifest_dependencies(const char *path, int *has_deps,
                                      char **deps_value)
{
    char *buf = NULL;
    size_t len = 0, pos = 0, lines = 0, i;
    char *keys[128];
    size_t nkeys = 0;
    int found = 0;
    char *val = NULL;
    char *type_val = NULL;
    char *generation_val = NULL;
    size_t nonempty = 0;

    *has_deps = 0;
    *deps_value = NULL;
    if (read_file_bytes(path, MAX_MANIFEST_BYTES, &buf, &len) != 0)
        return -1;
    if (len == 0) {
        set_error("Invalid package manifest: empty file");
        free(buf);
        return -1;
    }
    while (pos < len) {
        const char *start = buf + pos, *nl;
        size_t llen, k, eqpos = 0;
        char *key;

        lines++;
        if (lines > MAX_MANIFEST_LINES) {
            set_error("Invalid package manifest: more than %d lines", MAX_MANIFEST_LINES);
            goto fail;
        }
        nl = memchr(start, '\n', len - pos);
        llen = nl ? (size_t)(nl - start) : (len - pos);
        if (llen > MAX_MANIFEST_LINE) {
            set_error("Invalid package manifest: line exceeds %d bytes", MAX_MANIFEST_LINE);
            goto fail;
        }
        if (llen == 0) {
            /* Blank lines are ignored consistently with installed-DB reads. */
            pos += nl ? (size_t)(nl - start) + 1 : len - pos;
            continue;
        }
        nonempty++;
        for (k = 0; k < llen; k++) {
            unsigned char ch = (unsigned char)start[k];
            if (ch < 0x20 || ch == 0x7f) {
                set_error("Invalid package manifest: control character forbidden");
                goto fail;
            }
            if (ch == '=' && eqpos == 0)
                eqpos = k;
        }
        if (eqpos == 0) {
            set_error("Invalid package manifest: line without key=value");
            goto fail;
        }
        if (start[0] < 'a' || start[0] > 'z') {
            set_error("Invalid package manifest: invalid key");
            goto fail;
        }
        for (k = 1; k < eqpos; k++) {
            char ch = start[k];
            if (!((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_')) {
                set_error("Invalid package manifest: invalid key");
                goto fail;
            }
        }
        key = xstrndup(start, eqpos);
        for (i = 0; i < nkeys; i++) {
            if (strcmp(keys[i], key) == 0) {
                set_error("Invalid package manifest: duplicate key '%s'", key);
                free(key);
                goto fail;
            }
        }
        if (nkeys >= sizeof(keys) / sizeof(keys[0])) {
            set_error("Invalid package manifest: too many keys");
            free(key);
            goto fail;
        }
        keys[nkeys++] = key;
        if (strlen(key) == 12 && strcmp(key, "dependencies") == 0) {
            found = 1;
            free(val);
            val = xstrndup(start + eqpos + 1, llen - eqpos - 1);
        } else if (strcmp(key, "type") == 0) {
            free(type_val);
            type_val = xstrndup(start + eqpos + 1, llen - eqpos - 1);
        } else if (strcmp(key, "generation") == 0) {
            free(generation_val);
            generation_val = xstrndup(start + eqpos + 1, llen - eqpos - 1);
        }
        pos += llen + (nl ? 1 : 0);
    }
    if (nonempty == 0) {
        set_error("Invalid package manifest: empty file");
        goto fail;
    }
    if (type_val && strcmp(type_val, "package") != 0 && strcmp(type_val, "meta") != 0) {
        set_error("Invalid package manifest: invalid package type '%s'", type_val);
        goto fail;
    }
    if (generation_val) {
        if (!canonical_uint(generation_val) || strcmp(generation_val, "0") == 0) {
            set_error("Invalid package manifest: generation must be a positive integer");
            goto fail;
        }
    }
    free(type_val);
    free(generation_val);
    for (i = 0; i < nkeys; i++)
        free(keys[i]);
    free(buf);
    *has_deps = found;
    *deps_value = val;
    return 0;
fail:
    free(type_val);
    free(generation_val);
    for (i = 0; i < nkeys; i++)
        free(keys[i]);
    free(val);
    free(buf);
    return -1;
}

static int cmd_validate_manifest(const char *path)
{
    int has = 0;
    char *val = NULL;
    ConstraintList l;
    if (read_manifest_dependencies(path, &has, &val) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    cl_init(&l);
    if (has && val && parse_dep_string_legacy(val, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        free(val);
        return 1;
    }
    cl_free(&l);
    free(val);
    return 0;
}

static int cmd_manifest_dependencies(const char *path)
{
    int has = 0;
    char *val = NULL;
    ConstraintList l;
    if (read_manifest_dependencies(path, &has, &val) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    cl_init(&l);
    if (has && val && parse_dep_string_legacy(val, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        free(val);
        return 1;
    }
    print_constraint_list(&l);
    cl_free(&l);
    free(val);
    return 0;
}

static int cmd_satisfies(const char *constraint_s, const char *epoch,
                         const char *upstream, const char *release)
{
    Constraint c;
    Version v;
    int ok;
    if (parse_constraint(constraint_s, &c) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 2;
    }
    if (version_from_fields(epoch, upstream, release, &v) != 0) {
        constraint_free(&c);
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 2;
    }
    ok = constraint_matches(&c, &v);
    version_free(&v);
    constraint_free(&c);
    return ok ? 0 : 1;
}

static int cmd_parse_version(const char *s, int canonical_only)
{
    Version v;
    char display[512];
    if (parse_full_version(s, &v) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    format_version(&v, display, sizeof(display));
    if (canonical_only)
        printf("%s\n", display);
    else
        printf("%s\t%s\t%s\t%s\n", v.epoch, v.upstream, v.release, display);
    version_free(&v);
    return 0;
}

static int cmd_normalize_dep_string(const char *s)
{
    ConstraintList l;
    cl_init(&l);
    if (parse_dep_string_legacy(s, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    print_constraint_list(&l);
    cl_free(&l);
    return 0;
}

static int cmd_validate_constraint(const char *s)
{
    Constraint c;
    if (parse_constraint(s, &c) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    constraint_free(&c);
    return 0;
}

static int cmd_compare(const char *a, const char *b)
{
    int res = 0;
    if (parse_compare_strings(a, b, &res) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    printf("%d\n", res);
    return 0;
}

static int cmd_validate_depends(const char *path)
{
    ConstraintList l;
    cl_init(&l);
    if (parse_depends_strict_file(path, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        cl_free(&l);
        return 1;
    }
    cl_free(&l);
    return 0;
}

static int cmd_validate_install_depends(const char *path)
{
    ConstraintList l;
    cl_init(&l);
    if (parse_depends_legacy_file(path, DEP_INSTALL_META, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        cl_free(&l);
        return 1;
    }
    cl_free(&l);
    return 0;
}

static int cmd_normalize_dependencies(const char *path)
{
    ConstraintList l;
    cl_init(&l);
    if (parse_depends_legacy_file(path, DEP_LEGACY, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        cl_free(&l);
        return 1;
    }
    print_constraint_list(&l);
    cl_free(&l);
    return 0;
}

static int cmd_dependencies_names(const char *path)
{
    ConstraintList l;
    char **names = NULL;
    size_t i, j, n = 0;
    cl_init(&l);
    if (parse_depends_legacy_file(path, DEP_LEGACY, &l) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        cl_free(&l);
        return 1;
    }
    names = xmalloc((l.n ? l.n : 1) * sizeof(*names));
    for (i = 0; i < l.n; i++) {
        int seen = 0;
        for (j = 0; j < n; j++) {
            if (strcmp(names[j], l.v[i].name) == 0) {
                seen = 1;
                break;
            }
        }
        if (!seen)
            names[n++] = l.v[i].name;
    }
    for (i = 1; i < n; i++) {
        char *key = names[i];
        j = i;
        while (j > 0 && strcmp(names[j - 1], key) > 0) {
            names[j] = names[j - 1];
            j--;
        }
        names[j] = key;
    }
    for (i = 0; i < n; i++)
        printf("%s\n", names[i]);
    free(names);
    cl_free(&l);
    return 0;
}

static int parse_package_identity(const char *raw_version, const char *release,
                                   const char *epoch_arg, Version *out,
                                   char *upstream_out, size_t upstream_cap,
                                   char *full_out, size_t full_cap)
{
    const char *up = raw_version;
    const char *colon;
    char *epoch = NULL;
    Version v;

    memset(&v, 0, sizeof(v));
    if (!raw_version || !*raw_version) {
        set_error("Invalid package version: empty");
        return -1;
    }
    colon = strchr(raw_version, ':');
    if (colon) {
        if (strchr(colon + 1, ':')) {
            set_error("Invalid package version '%s': multiple epoch separators", raw_version);
            return -1;
        }
        if (colon == raw_version || !canonical_uint_n(raw_version, (size_t)(colon - raw_version), 20)) {
            set_error("Invalid package version '%s': invalid epoch", raw_version);
            return -1;
        }
        epoch = xstrndup(raw_version, (size_t)(colon - raw_version));
        up = colon + 1;
        if (epoch_arg && *epoch_arg && strcmp(epoch_arg, epoch) != 0) {
            set_error("Invalid package epoch '%s': conflicts with version prefix '%s'", epoch_arg, epoch);
            free(epoch);
            return -1;
        }
    } else if (epoch_arg && *epoch_arg) {
        if (!canonical_uint(epoch_arg)) {
            set_error("Invalid package epoch '%s'", epoch_arg);
            return -1;
        }
        epoch = xstrdup(epoch_arg);
    } else {
        epoch = xstrdup("0");
    }
    if (!valid_upstream(up)) {
        set_error("Invalid package version '%s'", raw_version);
        free(epoch);
        return -1;
    }
    if (!release || !canonical_uint(release)) {
        set_error("Invalid package release '%s'", release ? release : "");
        free(epoch);
        return -1;
    }
    v.epoch = epoch;
    v.upstream = xstrdup(up);
    v.release = xstrdup(release);
    if (upstream_out)
        snprintf(upstream_out, upstream_cap, "%s", v.upstream);
    if (full_out)
        format_version(&v, full_out, full_cap);
    *out = v;
    return 0;
}

static int cmd_package_identity(const char *raw_version, const char *release,
                                 const char *epoch_arg)
{
    Version v;
    char full[512];
    memset(&v, 0, sizeof(v));
    if (parse_package_identity(raw_version, release, epoch_arg, &v,
                                NULL, 0, full, sizeof(full)) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    printf("%s\t%s\t%s\t%s\n", v.epoch, v.upstream, v.release, full);
    version_free(&v);
    return 0;
}

static int cmd_validate_upstream(const char *raw_version, const char *epoch_arg)
{
    Version v;
    char full[512];
    memset(&v, 0, sizeof(v));
    if (parse_package_identity(raw_version, "1", epoch_arg, &v,
                                NULL, 0, full, sizeof(full)) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    version_free(&v);
    return 0;
}

/*
 * Lenient, bounded manifest field reader for installed DB records and legacy
 * inputs.  Package metadata validation uses validate_manifest() (strict).
 */
typedef struct {
    char *name;
    char *version;
    char *release;
    char *epoch;
    char *arch;
    char *dependencies;
} ManifestFields;

static void manifest_fields_free(ManifestFields *f)
{
    free(f->name); free(f->version); free(f->release);
    free(f->epoch); free(f->arch); free(f->dependencies);
    memset(f, 0, sizeof(*f));
}

static int manifest_fields_read(const char *path, ManifestFields *out)
{
    char *buf = NULL;
    size_t len = 0, pos = 0, lines = 0;
    memset(out, 0, sizeof(*out));
    if (read_file_bytes(path, MAX_MANIFEST_BYTES, &buf, &len) != 0)
        return -1;
    while (pos < len) {
        const char *start = buf + pos, *nl;
        size_t llen, k, eq = 0;
        char *key = NULL, *val = NULL;
        lines++;
        if (lines > MAX_MANIFEST_LINES) {
            set_error("Invalid package manifest: more than %d lines", MAX_MANIFEST_LINES);
            goto fail;
        }
        nl = memchr(start, '\n', len - pos);
        llen = nl ? (size_t)(nl - start) : (len - pos);
        if (llen > MAX_MANIFEST_LINE) {
            set_error("Invalid package manifest: line exceeds %d bytes", MAX_MANIFEST_LINE);
            goto fail;
        }
        if (llen > 0 && start[llen - 1] == '\r')
            llen--;
        if (llen == 0) {
            pos += (nl ? (size_t)(nl - start) + 1 : len - pos);
            continue;
        }
        for (k = 0; k < llen; k++) {
            unsigned char ch = (unsigned char)start[k];
            if (ch < 0x20 || ch == 0x7f) {
                set_error("Invalid package manifest: control character forbidden");
                goto fail;
            }
            if (ch == '=' && eq == 0)
                eq = k;
        }
        if (eq == 0) {
            set_error("Invalid package manifest: line without key=value");
            goto fail;
        }
        key = xstrndup(start, eq);
        val = xstrndup(start + eq + 1, llen - eq - 1);
        if (strcmp(key, "name") == 0) {
            if (out->name) { set_error("Invalid package manifest: duplicate key 'name'"); goto fail_line; }
            out->name = val; val = NULL;
        } else if (strcmp(key, "version") == 0) {
            if (out->version) { set_error("Invalid package manifest: duplicate key 'version'"); goto fail_line; }
            out->version = val; val = NULL;
        } else if (strcmp(key, "release") == 0) {
            if (out->release) { set_error("Invalid package manifest: duplicate key 'release'"); goto fail_line; }
            out->release = val; val = NULL;
        } else if (strcmp(key, "epoch") == 0) {
            if (out->epoch) { set_error("Invalid package manifest: duplicate key 'epoch'"); goto fail_line; }
            out->epoch = val; val = NULL;
        } else if (strcmp(key, "arch") == 0) {
            if (out->arch) { set_error("Invalid package manifest: duplicate key 'arch'"); goto fail_line; }
            out->arch = val; val = NULL;
        } else if (strcmp(key, "dependencies") == 0) {
            if (out->dependencies) { set_error("Invalid package manifest: duplicate key 'dependencies'"); goto fail_line; }
            out->dependencies = val; val = NULL;
        }
        free(key); free(val);
        pos += (nl ? (size_t)(nl - start) + 1 : len - pos);
        continue;
    fail_line:
        free(key); free(val);
        goto fail;
    }
    free(buf);
    return 0;
fail:
    free(buf);
    manifest_fields_free(out);
    return -1;
}

typedef struct {
    char *name;
    Version ver;
    char *arch;
    ConstraintList deps;
} InstalledRecord;

static void installed_record_free(InstalledRecord *r)
{
    if (!r)
        return;
    free(r->name);
    version_free(&r->ver);
    free(r->arch);
    cl_free(&r->deps);
    memset(r, 0, sizeof(*r));
}

/*
 * Load one installed DB record.  Legacy manifests without release default to
 * release 1, and legacy name-only depends are kept as any-version constraints.
 */
static int load_installed_record(const char *installed_dir, const char *pkgname,
                                  InstalledRecord *rec)
{
    char path[4096];
    ManifestFields mf;
    const char *rel;
    size_t n;
    memset(rec, 0, sizeof(*rec));
    memset(&mf, 0, sizeof(mf));
    cl_init(&rec->deps);

    if (!valid_name(pkgname)) {
        set_error("Invalid installed package name '%s'", pkgname);
        return -1;
    }
    rec->name = xstrdup(pkgname);
    n = (size_t)snprintf(path, sizeof(path), "%s/%s/package", installed_dir, pkgname);
    if (n >= sizeof(path)) {
        set_error("Installed package path too long for '%s'", pkgname);
        goto fail;
    }
    if (manifest_fields_read(path, &mf) != 0)
        goto fail;
    if (mf.name && strcmp(mf.name, pkgname) != 0) {
        set_error("Installed package '%s' has mismatched manifest name '%s'", pkgname, mf.name);
        goto fail;
    }
    if (!mf.version || !*mf.version) {
        set_error("Installed package '%s' is missing version", pkgname);
        goto fail;
    }
    rel = (mf.release && *mf.release) ? mf.release : "1";
    /* A legacy manifest without release keeps its complete upstream version
     * (including any dashes) and uses the established default release 1,
     * matching package-identity and verify_candidate_before_apply. */
    if (parse_package_identity(mf.version, rel, mf.epoch, &rec->ver,
                                NULL, 0, NULL, 0) != 0)
        goto fail;
    if (!mf.arch || !valid_arch(mf.arch)) {
        set_error("Installed package '%s' has invalid or missing arch", pkgname);
        goto fail;
    }
    rec->arch = xstrdup(mf.arch);
    n = (size_t)snprintf(path, sizeof(path), "%s/%s/depends", installed_dir, pkgname);
    if (n >= sizeof(path)) {
        set_error("Installed package path too long for '%s'", pkgname);
        goto fail;
    }
    {
        FILE *probe = fopen(path, "rb");
        if (probe) {
            fclose(probe);
            if (parse_depends_legacy_file(path, DEP_LEGACY, &rec->deps) != 0)
                goto fail;
        } else if (mf.dependencies && *mf.dependencies) {
            if (parse_dep_string_legacy(mf.dependencies, &rec->deps) != 0)
                goto fail;
        }
    }
    manifest_fields_free(&mf);
    cl_sort_unique(&rec->deps);
    return 0;
fail:
    manifest_fields_free(&mf);
    installed_record_free(rec);
    return -1;
}

static int name_list_cmp(const void *a, const void *b)
{
    const char *sa = *(const char *const *)a;
    const char *sb = *(const char *const *)b;
    return strcmp(sa, sb);
}

static int list_installed_names(const char *installed_dir, char ***out, size_t *outn)
{
    DIR *d;
    struct dirent *de;
    char **names = NULL;
    size_t n = 0, cap = 0, i;
    *out = NULL;
    *outn = 0;
    d = opendir(installed_dir);
    if (!d) {
        if (errno == ENOENT)
            return 0;
        set_error("cannot open installed DB '%s': %s", installed_dir, strerror(errno));
        return -1;
    }
    while ((de = readdir(d)) != NULL) {
        char path[4096];
        struct stat st;
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)
            continue;
        if (snprintf(path, sizeof(path), "%s/%s", installed_dir, de->d_name) >= (int)sizeof(path))
            continue;
        if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode))
            continue;
        if (n == cap) {
            cap = cap ? cap * 2 : 16;
            names = xrealloc(names, cap * sizeof(*names));
        }
        names[n++] = xstrdup(de->d_name);
    }
    closedir(d);
    if (n > 1)
        qsort(names, n, sizeof(*names), name_list_cmp);
    for (i = 0; i < n; i++) {
        if (!valid_name(names[i])) {
            set_error("Invalid installed package directory name '%s'", names[i]);
            for (size_t j = 0; j < n; j++) free(names[j]);
            free(names);
            return -1;
        }
    }
    *out = names;
    *outn = n;
    return 0;
}

static void free_names(char **names, size_t n)
{
    size_t i;
    for (i = 0; i < n; i++)
        free(names[i]);
    free(names);
}

static int load_all_installed(const char *installed_dir, InstalledRecord **out, size_t *outn)
{
    char **names = NULL;
    size_t n = 0, i;
    InstalledRecord *recs = NULL;
    if (list_installed_names(installed_dir, &names, &n) != 0)
        return -1;
    recs = xcalloc(n ? n : 1, sizeof(*recs));
    for (i = 0; i < n; i++) {
        if (load_installed_record(installed_dir, names[i], &recs[i]) != 0) {
            size_t j;
            for (j = 0; j < i; j++)
                installed_record_free(&recs[j]);
            free(recs);
            free_names(names, n);
            return -1;
        }
    }
    free_names(names, n);
    *out = recs;
    *outn = n;
    return 0;
}

/*
 * Check one installed record's own dependency constraints and arch against the
 * installed set.  On failure fills category/detail and returns 0.
 */
static int installed_record_health(const InstalledRecord *recs, size_t n,
                                    const InstalledRecord *pkg,
                                    char *category, size_t catcap,
                                    char *detail, size_t detcap)
{
    char pkgver[512];
    size_t i, d;

    format_version(&pkg->ver, pkgver, sizeof(pkgver));
    if (!arch_compatible(pkg->arch, "x86_64")) {
        snprintf(category, catcap, "ARCH_MISMATCH");
        snprintf(detail, detcap,
                 "%s=%s has arch '%s' incompatible with target arch 'x86_64'",
                 pkg->name, pkgver, pkg->arch);
        return 0;
    }
    for (d = 0; d < pkg->deps.n; d++) {
        const Constraint *dep = &pkg->deps.v[d];
        const InstalledRecord *target = NULL;
        char depver[512];
        if (strcmp(dep->name, pkg->name) == 0) {
            snprintf(category, catcap, "SELF_DEPENDENCY");
            snprintf(detail, detcap,
                     "%s=%s declares a dependency on itself (%s)",
                     pkg->name, pkgver, dep->raw);
            return 0;
        }
        for (i = 0; i < n; i++) {
            if (strcmp(recs[i].name, dep->name) == 0) {
                target = &recs[i];
                break;
            }
        }
        if (!target) {
            snprintf(category, catcap, "MISSING_DEPENDENCY");
            snprintf(detail, detcap,
                     "%s=%s requires %s; package '%s' is not installed",
                     pkg->name, pkgver, dep->raw, dep->name);
            return 0;
        }
        format_version(&target->ver, depver, sizeof(depver));
        if (!arch_compatible(target->arch, "x86_64")) {
            snprintf(category, catcap, "ARCH_MISMATCH");
            snprintf(detail, detcap,
                     "%s=%s requires %s; package '%s' has arch '%s' incompatible with target arch 'x86_64'",
                     pkg->name, pkgver, dep->raw, target->name, target->arch);
            return 0;
        }
        if (!constraint_matches(dep, &target->ver)) {
            snprintf(category, catcap, "CONSTRAINT_MISMATCH");
            snprintf(detail, detcap,
                     "%s=%s requires %s; installed %s=%s does not satisfy the constraint",
                     pkg->name, pkgver, dep->raw, target->name, depver);
            return 0;
        }
    }
    return 1;
}

static int cmd_broken_packages(const char *installed_dir)
{
    InstalledRecord *recs = NULL;
    size_t n = 0, i;
    if (load_all_installed(installed_dir, &recs, &n) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 2;
    }
    for (i = 0; i < n; i++) {
        char category[64], detail[2048];
        if (!installed_record_health(recs, n, &recs[i],
                                      category, sizeof(category),
                                      detail, sizeof(detail))) {
            printf("%s\t%s\t%s\n", recs[i].name, category, detail);
        }
    }
    for (i = 0; i < n; i++)
        installed_record_free(&recs[i]);
    free(recs);
    return 0;
}

static int cmd_check_installed(const char *installed_dir, const char *pkg)
{
    InstalledRecord *recs = NULL;
    size_t n = 0, i;
    int rc = 2;
    if (!valid_name(pkg)) {
        fprintf(stderr, "ERROR: Invalid package name '%s'\n", pkg);
        return 2;
    }
    if (load_all_installed(installed_dir, &recs, &n) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 2;
    }
    for (i = 0; i < n; i++) {
        if (strcmp(recs[i].name, pkg) == 0) {
            char category[64], detail[2048];
            if (!installed_record_health(recs, n, &recs[i],
                                          category, sizeof(category),
                                          detail, sizeof(detail))) {
                printf("%s\t%s\t%s\n", recs[i].name, category, detail);
                rc = 1;
            } else {
                rc = 0;
            }
            break;
        }
    }
    if (i == n)
        fprintf(stderr, "ERROR: Package '%s' is not installed\n", pkg);
    for (i = 0; i < n; i++)
        installed_record_free(&recs[i]);
    free(recs);
    return rc;
}

static int cmd_db_input(const char *installed_dir)
{
    InstalledRecord *recs = NULL;
    size_t n = 0, i, j;
    if (load_all_installed(installed_dir, &recs, &n) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    for (i = 0; i < n; i++) {
        printf("installed\t%s\t%s\t%s\t%s\t%s\n",
               recs[i].name, recs[i].ver.epoch, recs[i].ver.upstream,
               recs[i].ver.release, recs[i].arch);
        for (j = 0; j < recs[i].deps.n; j++)
            printf("idep\t%s\t%s\n", recs[i].name, recs[i].deps.v[j].raw);
    }
    for (i = 0; i < n; i++)
        installed_record_free(&recs[i]);
    free(recs);
    return 0;
}

static int cmd_dependents(const char *installed_dir, const char *target)
{
    InstalledRecord *recs = NULL;
    size_t n = 0, i, j;
    if (!valid_name(target)) {
        fprintf(stderr, "ERROR: Invalid package name '%s'\n", target);
        return 1;
    }
    if (load_all_installed(installed_dir, &recs, &n) != 0) {
        fprintf(stderr, "ERROR: %s\n", g_err);
        return 1;
    }
    for (i = 0; i < n; i++) {
        for (j = 0; j < recs[i].deps.n; j++) {
            if (strcmp(recs[i].deps.v[j].name, target) == 0)
                printf("%s\t%s\n", recs[i].name, recs[i].deps.v[j].raw);
        }
    }
    for (i = 0; i < n; i++)
        installed_record_free(&recs[i]);
    free(recs);
    return 0;
}

static void usage(void)
{
    fprintf(stderr,
        "usage: spm-resolve <command> [args]\n"
        "  compare <version-a> <version-b>\n"
        "  parse-version <version>\n"
        "  validate-version <version>\n"
        "  validate-upstream <version> [epoch]\n"
        "  package-identity <version> <release> [epoch]\n"
        "  validate-constraint <constraint>\n"
        "  satisfies <constraint> <epoch> <upstream> <release>\n"
        "  normalize-dep-string <dependencies-value>\n"
        "  validate-depends <file>\n"
        "  validate-install-depends <file>\n"
        "  normalize-dependencies <file>\n"
        "  dependencies-names <file>\n"
        "  validate-manifest <file>\n"
        "  manifest-dependencies <file>\n"
        "  db-input <installed-dir>\n"
        "  dependents <installed-dir> <pkg>\n"
        "  broken-packages <installed-dir>\n"
        "  check-installed <installed-dir> <pkg>\n"
        "  resolve < protocol\n");
}

int main(int argc, char **argv)
{
    const char *cmd;
    if (argc < 2) {
        usage();
        return 2;
    }
    cmd = argv[1];
    if (strcmp(cmd, "compare") == 0 && argc == 4)
        return cmd_compare(argv[2], argv[3]);
    if (strcmp(cmd, "parse-version") == 0 && argc == 3)
        return cmd_parse_version(argv[2], 0);
    if (strcmp(cmd, "validate-version") == 0 && argc == 3)
        return cmd_parse_version(argv[2], 1);
    if (strcmp(cmd, "validate-upstream") == 0 && (argc == 3 || argc == 4))
        return cmd_validate_upstream(argv[2], argc == 4 ? argv[3] : "");
    if (strcmp(cmd, "package-identity") == 0 && (argc == 4 || argc == 5))
        return cmd_package_identity(argv[2], argv[3], argc == 5 ? argv[4] : "");
    if (strcmp(cmd, "validate-constraint") == 0 && argc == 3)
        return cmd_validate_constraint(argv[2]);
    if (strcmp(cmd, "satisfies") == 0 && argc == 6)
        return cmd_satisfies(argv[2], argv[3], argv[4], argv[5]);
    if (strcmp(cmd, "normalize-dep-string") == 0 && argc == 3)
        return cmd_normalize_dep_string(argv[2]);
    if (strcmp(cmd, "validate-depends") == 0 && argc == 3)
        return cmd_validate_depends(argv[2]);
    if (strcmp(cmd, "validate-install-depends") == 0 && argc == 3)
        return cmd_validate_install_depends(argv[2]);
    if (strcmp(cmd, "normalize-dependencies") == 0 && argc == 3)
        return cmd_normalize_dependencies(argv[2]);
    if (strcmp(cmd, "dependencies-names") == 0 && argc == 3)
        return cmd_dependencies_names(argv[2]);
    if (strcmp(cmd, "validate-manifest") == 0 && argc == 3)
        return cmd_validate_manifest(argv[2]);
    if (strcmp(cmd, "manifest-dependencies") == 0 && argc == 3)
        return cmd_manifest_dependencies(argv[2]);
    if (strcmp(cmd, "db-input") == 0 && argc == 3)
        return cmd_db_input(argv[2]);
    if (strcmp(cmd, "dependents") == 0 && argc == 4)
        return cmd_dependents(argv[2], argv[3]);
    if (strcmp(cmd, "broken-packages") == 0 && argc == 3)
        return cmd_broken_packages(argv[2]);
    if (strcmp(cmd, "check-installed") == 0 && argc == 4)
        return cmd_check_installed(argv[2], argv[3]);
    if (strcmp(cmd, "resolve") == 0 && argc == 2)
        return cmd_resolve();
    usage();
    return 2;
}
