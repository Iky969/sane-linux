/*
 * SPDX-License-Identifier: MIT
 * Copyright (c) 2026 Iky969
 *
 * spm-fsync -- durability barrier helper for S.A.N.E spm (issue 107)
 *
 * Usage: spm-fsync PATH...
 *
 * Only regular files and directories are fsynced. Symlinks are skipped: a
 * symlink (dangling or not) has no data of its own to flush, and its directory
 * entry is made durable by fsyncing the parent directory. Special files
 * (FIFOs, devices, sockets) are skipped too: opening a FIFO can block and
 * opening a device can have side effects. Paths are lstat'ed first and the
 * opened descriptor is fstat'ed again with O_NOFOLLOW/O_NONBLOCK so a raced
 * replacement cannot turn into a blocking open or a symlink follow.
 *
 * Every path is attempted; failures are reported with the offending path and
 * the process exits non-zero if any open/fsync/close failed. An empty path
 * list is a successful no-op. spm treats a missing helper or a non-zero exit
 * as fail-closed: the transaction stops before the next step and leaves the
 * journal for recovery. There is no global sync() fallback.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int fsync_fd(const char *path, int fd)
{
    int ret = 0;
    int saved_errno;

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

static int fsync_path(const char *path)
{
    struct stat st;
    int fd;

    if (lstat(path, &st) != 0) {
        fprintf(stderr, "spm-fsync: stat %s: %s\n", path, strerror(errno));
        return 1;
    }
    if (S_ISLNK(st.st_mode))
        return 0;
    if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode))
        return 0;

    fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        fprintf(stderr, "spm-fsync: open %s: %s\n", path, strerror(errno));
        return 1;
    }
    if (fstat(fd, &st) != 0) {
        fprintf(stderr, "spm-fsync: fstat %s: %s\n", path, strerror(errno));
        close(fd);
        return 1;
    }
    if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode)) {
        close(fd);
        return 0;
    }
    return fsync_fd(path, fd);
}

int main(int argc, char **argv)
{
    int i;
    int failed = 0;

    for (i = 1; i < argc; i++) {
        if (fsync_path(argv[i]) != 0)
            failed = 1;
    }
    return failed ? 1 : 0;
}
