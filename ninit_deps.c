/*
 * ninit_deps.c - service dependency lookup, validation, and ordering
 *
 * Unity phase: this file is included by the single compilation entry point.
 * It is not a separate translation unit yet. Keep it free of direct references
 * to the main source file so the consumer guard stays green.
 */

/* ---------- dependencies ---------- */
static int find_service(const char *name)
{
    for (int i = 0; i < num_services; i++)
        if (strcmp(services[i].name, name) == 0) return i;
    return -1;
}

/* Next comma-separated token from deps_str WITHOUT mutating the original string:
   read offset is tracked in *off so callers can resume from the last point.
   Empty tokens (e.g. "a,,b") and outer whitespace are stripped.
   Returns 1 if token retrieved, 0 when exhausted. */
static int next_dep(const char *deps_str, int *off, char *out, size_t outsz)
{
    const char *s = deps_str + *off;

    for (;;) {
        size_t n = 0;
        while (*s == ',' || *s == ' ' || *s == '\t') s++;
        if (*s == 0) { *off = (int)(s - deps_str); return 0; }

        while (*s && *s != ',' && n < outsz - 1) out[n++] = *s++;
        /* Token exceeds output buffer size: discard remainder of this token
           so its trailing chunk is not parsed as a second dependency on the
           next call (audit SANE-03). deps_str length is already validated in
           parse_config(); this is a second line of defense ensuring the
           tokenizer never splits a single dependency name into two. */
        while (*s && *s != ',') s++;
        while (n > 0 && (out[n - 1] == ' ' || out[n - 1] == '\t')) n--;
        if (n > 0) { out[n] = 0; *off = (int)(s - deps_str); return 1; }
        /* empty token -> continue to next token */
    }
}

/* Every name in `:requires=` must exist in the service registry.
   Dependencies pointing to unknown services cause silently incorrect boot order
   (services running without prerequisites); falling back to the rescue shell
   is strictly preferred over an invalid partial boot. */
static int validate_dependencies(void)
{
    for (int i = 0; i < num_services; i++) {
        int off = 0;
        char token[256];
        while (next_dep(services[i].deps_str, &off, token, sizeof(token))) {
            if (find_service(token) < 0) {
                init_log("FATAL: Dependency '%s' for '%s' not found",
                         token, services[i].name);
                return -1;
            }
        }
    }
    return 0;
}

/* ---------- Topological Sort (Iterative DFS; mark BEFORE push) ----------
   Legacy implementations marked nodes on expansion rather than on push.
   Consequently, services still "pending" on the stack could be pushed again
   whenever another service expanded its dependencies, exceeding MAX_SERVICES
   and causing an out-of-bounds write on stack[] (stack overflow). By marking
   upon push, each service enters the stack at most once; since dependencies
   are processed sequentially, "gray" nodes strictly represent ancestors (not
   siblings), preventing diamond-shaped dependencies from falsely triggering
   cycle detection. */
static int sort_services(void)
{
    int visited[MAX_SERVICES]      = {0};   /* black: entered final sorted order */
    int temp_visited[MAX_SERVICES] = {0};   /* gray: currently on stack */
    int dep_off[MAX_SERVICES]      = {0};   /* deps_str read progress per service */
    service_t sorted[MAX_SERVICES];
    int sorted_count = 0;

    for (int i = 0; i < num_services; i++) {
        if (visited[i]) continue;

        int stack[MAX_SERVICES], stack_top = 0;

        if (stack_top >= MAX_SERVICES) {        /* guard before each push */
            init_log("FATAL: Stack overflow in topological sort!");
            return -1;
        }
        temp_visited[i] = 1;                    /* mark BEFORE push */
        stack[stack_top++] = i;

        while (stack_top > 0) {
            int curr = stack[stack_top - 1];
            char token[256];

            if (next_dep(services[curr].deps_str, &dep_off[curr], token, sizeof(token))) {
                int dep_idx = find_service(token);

                /* Unknown service names are already rejected by validate_dependencies();
                   if encountered here, skip the dependency. */
                if (dep_idx < 0) continue;

                if (temp_visited[dep_idx]) {
                    init_log("FATAL: CYCLE DETECTED at %s -> %s", services[curr].name, token);
                    return -1; /* Abort! */
                }
                if (!visited[dep_idx]) {
                    if (stack_top >= MAX_SERVICES) {
                        init_log("FATAL: Stack overflow in topological sort!");
                        return -1;
                    }
                    temp_visited[dep_idx] = 1;  /* mark BEFORE push */
                    dep_off[dep_idx]      = 0;
                    stack[stack_top++]    = dep_idx;
                }
                continue;   /* next dependency after child finishes */
            }

            /* All dependencies satisfied -> add to final ordering */
            visited[curr]          = 1;
            temp_visited[curr]     = 0;
            sorted[sorted_count++] = services[curr];
            stack_top--;
        }
    }

    for (int i = 0; i < sorted_count; i++) services[i] = sorted[i];
    return 0; /* Success */
}
