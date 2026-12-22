/*
 * spm-fsync -- durability barrier helper for S.A.N.E spm (issue 107)
 *
 * Usage: spm-fsync PATH...
 *
 * Opens each PATH (regular file or directory) and calls fsync(2), then closes
 * it. Every path is attempted; failures are reported with the offending path
 * and the process exits non-zero if any open/fsync/close failed. spm treats a
 * missing helper or a non-zero exit as fail-closed: the transaction stops
 * before the next step and leaves the journal for recovery. There is no
 * global sync() fallback.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int fsync_path(const char *path)
{
    int fd;
    int ret = 0;
    int saved_errno;

    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "spm-fsync: open %s: %s\n", path, strerror(errno));
        return 1;
    }

    for (;;) {
        ret = fsync(fd);
        if (ret == 0 || errno != EINTR)
            break;
    }
    if (ret != 0) {
        saved_errno = errno;
        fprintf(stderr, "spm-fsync: fsync %s: %s\n", path,
                strerror(saved_errno));
        ret = 1;
    } else {
        ret = 0;
    }

    while (close(fd) != 0) {
        if (errno == EINTR)
            continue;
        saved_errno = errno;
        fprintf(stderr, "spm-fsync: close %s: %s\n", path,
                strerror(saved_errno));
        ret = 1;
        break;
    }
    return ret;
}

int main(int argc, char **argv)
{
    int i;
    int failed = 0;

    if (argc < 2) {
        fprintf(stderr, "Usage: %s PATH...\n", argv[0]);
        return 2;
    }

    for (i = 1; i < argc; i++) {
        if (fsync_path(argv[i]) != 0)
            failed = 1;
    }
    return failed ? 1 : 0;
}
