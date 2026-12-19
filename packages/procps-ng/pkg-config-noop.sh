#!/bin/sh
# procps-ng 4.0.8's configure hard-requires a pkg-config program, but the only
# module it probes by default is ncursesw. The build host has no pkg-config,
# and the static musl build must not link host glibc libraries anyway, so this
# stub satisfies the version check and answers every module probe with "not
# found". The recipe passes the private ncurses flags through NCURSES_CFLAGS /
# NCURSES_LIBS, which pkg.m4 checks before it ever invokes pkg-config.
case "$1" in
    --atleast-pkgconfig-version)
        exit 0
        ;;
    --version)
        printf '0.0-noop\n'
        exit 0
        ;;
esac
exit 1
