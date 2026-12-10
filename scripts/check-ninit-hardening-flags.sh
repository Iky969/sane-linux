#!/bin/sh
# Static + behavioral guard for the single ninit flag source.
# Wired into `make lint`: the development and package/release builds must never
# silently lose a hardening flag.
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC="$REPO_ROOT/scripts/ninit-cflags.sh"
MAKEFILE="$REPO_ROOT/Makefile"
PKG="$REPO_ROOT/packages/ninit/build.sh"
CC=${CC:-gcc}

fail() { printf 'FAIL: ninit hardening: %s\n' "$*" >&2; exit 1; }
ok()   { printf 'ok: ninit hardening: %s\n' "$*"; }

[ -f "$SRC" ] || fail "shared flag source $SRC is missing"

FLAGS=$(sh "$SRC")
for f in -static -fstack-protector-strong -Wformat=2 -D_FORTIFY_SOURCE=2 -Werror; do
	case " $FLAGS " in
		*" $f "*) ok "shared flags contain $f" ;;
		*) fail "shared flags do not contain $f (got: $FLAGS)" ;;
	esac
done

# The opt-in static-PIE mode is a separate flag set: it must replace -static
# with -static-pie (and add -fPIE), never combine both link modes.
SP_FLAGS=$(sh "$SRC" --static-pie)
for f in -static-pie -fPIE -fstack-protector-strong -Wformat=2 -D_FORTIFY_SOURCE=2 -Werror; do
	case " $SP_FLAGS " in
		*" $f "*) ok "static-PIE flags contain $f" ;;
		*) fail "static-PIE flags do not contain $f (got: $SP_FLAGS)" ;;
	esac
done
case " $SP_FLAGS " in
	*" -static "*) fail "static-PIE flags must not contain plain -static (got: $SP_FLAGS)" ;;
esac
grep -q '^static-pie:' "$MAKEFILE" || fail "Makefile has no static-pie target"

grep -q 'ninit-cflags.sh' "$MAKEFILE" || fail "Makefile does not use the shared flag source"
grep -q 'ninit-cflags.sh' "$PKG" || fail "packages/ninit/build.sh does not use the shared flag source"
grep -q -- '--check' "$MAKEFILE" || fail "Makefile does not probe the toolchain before building"
grep -q -- '--check' "$PKG" || fail "packages/ninit/build.sh does not probe the toolchain before building"

# A command-line NINIT_CFLAGS=... must not replace the canonical set: otherwise
# the probe validates one flag set while the compiler builds with another.
dryrun=$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
	make -C "$REPO_ROOT" -n -B ninit NINIT_CFLAGS=-O2 2>/dev/null) ||
	fail "make -n failed with a command-line NINIT_CFLAGS override"
cc_line=$(printf '%s\n' "$dryrun" | grep -E -- '-o ninit([[:space:]]|$)' | head -n 1)
[ -n "$cc_line" ] || fail "could not find the ninit compile line in make -n output"
for f in -static -fstack-protector-strong -Wformat=2 -D_FORTIFY_SOURCE=2 -Werror; do
	case " $cc_line " in
		*" $f "*) ;;
		*) fail "NINIT_CFLAGS=-O2 on the command line dropped $f (got: $cc_line)" ;;
	esac
done
ok "command-line NINIT_CFLAGS cannot override the canonical flags"

# Same guarantee for the opt-in static-PIE target: the probe must describe the
# binary that is actually built.
dryrun=$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
	make -C "$REPO_ROOT" -n -B static-pie STATIC_PIE_CFLAGS=-O2 2>/dev/null) ||
	fail "make -n failed with a command-line STATIC_PIE_CFLAGS override"
cc_line=$(printf '%s\n' "$dryrun" | grep -E -- '-o ninit-static-pie([[:space:]]|$)' | head -n 1)
[ -n "$cc_line" ] || fail "could not find the static-PIE compile line in make -n output"
for f in -static-pie -fPIE -fstack-protector-strong -Wformat=2 -D_FORTIFY_SOURCE=2 -Werror; do
	case " $cc_line " in
		*" $f "*) ;;
		*) fail "STATIC_PIE_CFLAGS=-O2 on the command line dropped $f (got: $cc_line)" ;;
	esac
done
ok "command-line STATIC_PIE_CFLAGS cannot override the static-PIE flags"

# The static-pie target must compile with the static-PIE set (not plain
# -static) and stay independent of a command-line NINIT_CFLAGS override.
sp_dryrun=$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
	make -C "$REPO_ROOT" -n -B static-pie NINIT_CFLAGS=-O2 2>/dev/null) ||
	fail "make -n static-pie failed with a command-line NINIT_CFLAGS override"
sp_cc_line=$(printf '%s\n' "$sp_dryrun" | grep -E -- '-o ninit-static-pie([[:space:]]|$)' | head -n 1)
[ -n "$sp_cc_line" ] || fail "could not find the static-pie compile line in make -n output"
case " $sp_cc_line " in
	*" -static-pie "*) ok "static-pie compile line uses -static-pie" ;;
	*) fail "static-pie compile line does not use -static-pie (got: $sp_cc_line)" ;;
esac
case " $sp_cc_line " in
	*" -static "*) fail "static-pie compile line also uses plain -static (got: $sp_cc_line)" ;;
esac

sh "$SRC" --check "$CC" >/dev/null || fail "toolchain probe failed for $CC"
ok "toolchain $CC accepts every mandatory flag"

sh "$SRC" --check-static-pie "$CC" >/dev/null || fail "static-PIE toolchain probe failed for $CC"
ok "toolchain $CC supports the hardened static-PIE flag set"

# Behavioral probes: the shared flag set must really harden a compiled object.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ninit-hardening.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

cat > "$tmp/ssp.c" <<'EOF'
int f(const char *s) { char b[32]; for (int i = 0; i < 31; i++) b[i] = s[i]; b[31] = 0; return b[0]; }
int main(int argc, char **argv) { return argc > 1 ? f(argv[1]) : 0; }
EOF
# shellcheck disable=SC2086
"$CC" $FLAGS "$tmp/ssp.c" -o "$tmp/ssp" || fail "stack-protector probe did not compile"
# In a static glibc executable __stack_chk_fail is linked in even without the
# canary, so only the probe OBJECT proves that -fstack-protector-strong really
# emitted one. A symbol check is also portable: it does not assume the x86_64
# canary instruction (fs:0x28).
# shellcheck disable=SC2086
"$CC" $FLAGS -c "$tmp/ssp.c" -o "$tmp/ssp.o" || fail "stack-protector object did not compile"
if ! readelf -sW "$tmp/ssp.o" > "$tmp/ssp.syms" 2>/dev/null; then
	fail "readelf failed on the stack-protector probe object"
fi
if grep -q '__stack_chk_fail' "$tmp/ssp.syms"; then
	ok "stack protector emitted a canary (__stack_chk_fail)"
else
	fail "no stack canary in the probe object"
fi

cat > "$tmp/fortify.c" <<'EOF'
#include <string.h>
int main(int argc, char **argv) { char b[16]; memcpy(b, argv[0], (size_t)argc); return b[0]; }
EOF
# shellcheck disable=SC2086
"$CC" $FLAGS "$tmp/fortify.c" -o "$tmp/fortify" || fail "FORTIFY probe did not compile"
if ! readelf -sW "$tmp/fortify" > "$tmp/fortify.syms" 2>/dev/null; then
	fail "readelf failed on the FORTIFY probe"
fi
if grep -q '__memcpy_chk' "$tmp/fortify.syms"; then
	ok "FORTIFY_SOURCE emitted __memcpy_chk"
else
	fail "no fortified memcpy in the probe binary"
fi

cat > "$tmp/fmt.c" <<'EOF'
#include <stdio.h>
int main(int argc, char **argv) { (void)argc; printf(argv[1]); return 0; }
EOF
# shellcheck disable=SC2086
if "$CC" $FLAGS "$tmp/fmt.c" -o "$tmp/fmt" 2>/dev/null; then
	fail "-Wformat=2 did not reject a non-literal format"
else
	ok "-Wformat=2 + -Werror reject a non-literal format"
fi

if ! readelf -lW "$tmp/ssp" > "$tmp/ssp.phdr" 2>/dev/null; then
	fail "readelf failed on the static-ELF probe"
fi
if grep -q 'INTERP' "$tmp/ssp.phdr"; then
	fail "probe binary is dynamic despite -static"
else
	ok "probe binary is static (no PT_INTERP)"
fi
