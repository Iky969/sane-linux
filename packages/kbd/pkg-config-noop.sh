#!/bin/sh
# kbd 2.9.0's configure hard-requires a pkg-config program, but only uses it to
# probe OPTIONAL libraries (PAM, zlib, bzip2, liblzma, libzstd). The build host
# has no pkg-config, and the static musl build must not link host glibc
# libraries anyway, so this stub answers every module probe with "not found"
# while satisfying the version check. It never prints compiler or linker flags.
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
