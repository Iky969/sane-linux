#!/bin/sh
# ninit compile flags -- the ONE source shared by the Makefile (development
# binary) and packages/ninit/build.sh (package/release binary).
#
#   sh scripts/ninit-cflags.sh                  print the canonical flag set
#   sh scripts/ninit-cflags.sh --static-pie     print the opt-in static-PIE set
#   sh scripts/ninit-cflags.sh --check CC       probe every canonical flag with CC
#   sh scripts/ninit-cflags.sh --check-static-pie CC
#                                               probe the static-PIE set with CC
#
# Hardening flags are mandatory: a toolchain that cannot honour one is a build
# failure, never a silent downgrade. Flags are emitted whitespace-separated,
# one token per flag: consumers split on whitespace, so a flag must never
# contain spaces. -U_FORTIFY_SOURCE makes the explicit
# -D_FORTIFY_SOURCE=2 win even when the compiler driver predefines it (some
# distros do that at -O2, and a redefinition would trip -Werror).
# --check also verifies that FORTIFY is actually implemented (a fortified call
# appears), so a toolchain such as musl-gcc that accepts the define but ignores
# it fails loudly instead of producing a silently less-hardened binary.
# --check-static-pie additionally requires a real static PIE: a DYNAMIC
# segment with DF_1_PIE, and no PT_INTERP or DT_NEEDED entry.
set -eu

# Link-mode independent flags, in the historical order.
BASE_FLAGS='-O2 -Wall -Wextra -Werror -fstack-protector-strong -Wformat=2 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2'

# One flag per token: -static-pie and -fPIE are separate arguments so
# consumers that split on whitespace keep working.
flags_for() { # $1 = static | static-pie
	case $1 in
		static)     printf '%s %s\n' '-static' "$BASE_FLAGS" ;;
		static-pie) printf '%s %s\n' '-static-pie -fPIE' "$BASE_FLAGS" ;;
		*)
			printf 'ERROR: ninit-cflags: unknown link mode %s\n' "$1" >&2
			exit 2
			;;
	esac
}

case ${1:-} in
'')
	flags_for static
	exit 0
	;;
--static-pie)
	flags_for static-pie
	exit 0
	;;
--check)
	LINK=static
	;;
--check-static-pie)
	LINK=static-pie
	;;
*)
	printf 'ERROR: ninit-cflags: unknown argument %s (expected --static-pie, --check or --check-static-pie)\n' "$1" >&2
	exit 2
	;;
esac

MODE_LABEL=''
if [ "$LINK" = static-pie ]; then
	MODE_LABEL=' as a static PIE'
fi

FLAGS=$(flags_for "$LINK")
CC=${2:-${CC:-gcc}}
command -v "$CC" >/dev/null 2>&1 || {
	printf 'ERROR: ninit: compiler %s not found\n' "$CC" >&2
	exit 1
}
# The ELF checks below are part of the contract: without readelf they
# would be skipped and --check could report success for a dynamic or
# non-fortified binary.
command -v readelf >/dev/null 2>&1 || {
	printf 'ERROR: ninit: readelf is required to verify hardening flags\n' >&2
	exit 1
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/ninit-cflags.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
printf 'int main(void) { return 0; }\n' > "$tmp/probe.c"

# The full set is exactly what the build uses, so probe it first.
# shellcheck disable=SC2086
if ! "$CC" $FLAGS "$tmp/probe.c" -o "$tmp/probe" 2>"$tmp/err"; then
	# Identify the offending flag for an actionable message.
	bad=""
	for flag in $FLAGS; do
		case $flag in
			-U_FORTIFY_SOURCE) continue ;;   # probed together with -D below
			-D_FORTIFY_SOURCE=*) probe="-U_FORTIFY_SOURCE $flag" ;;
			*) probe=$flag ;;
		esac
		# shellcheck disable=SC2086
		if ! "$CC" -O2 $probe -Werror "$tmp/probe.c" -o "$tmp/probe" 2>/dev/null; then
			bad=$flag
			break
		fi
	done
	{
		printf 'ERROR: ninit cannot be built%s with the mandatory hardening flags.\n' "$MODE_LABEL"
		[ -n "$bad" ] && printf 'ERROR: unsupported flag: %s\n' "$bad"
		printf 'ERROR: refusing to build without hardening (no silent downgrade).\n'
		sed 's/^/  | /' "$tmp/err"
	} >&2
	exit 1
fi

# A toolchain that quietly ignores -static would produce a dynamic PID 1.
# Check readelf's exit status separately: a failed inspection must never be
# mistaken for "no PT_INTERP found" (fail closed).
if ! readelf -lW "$tmp/probe" > "$tmp/probe.phdr" 2> "$tmp/readelf.err"; then
	printf 'ERROR: readelf failed to inspect the probe binary; refusing to assume it is static.\n' >&2
	sed 's/^/  | /' "$tmp/readelf.err" >&2
	exit 1
fi
if grep -q 'INTERP' "$tmp/probe.phdr"; then
	printf 'ERROR: %s produced a dynamic probe despite -static (PT_INTERP present).\n' "$CC" >&2
	printf 'ERROR: refusing to build a non-static ninit.\n' >&2
	exit 1
fi

if [ "$LINK" = static-pie ]; then
	# -static-pie must really produce a PIE. A toolchain that silently
	# ignores it links a plain static executable without PT_DYNAMIC.
	if ! grep -q 'DYNAMIC' "$tmp/probe.phdr"; then
		printf 'ERROR: %s did not produce a static PIE (no PT_DYNAMIC): -static-pie was ignored.\n' "$CC" >&2
		printf 'ERROR: refusing to fall back silently to a plain static binary.\n' >&2
		exit 1
	fi
	if ! readelf -dW "$tmp/probe" > "$tmp/probe.dyn" 2> "$tmp/readelf.err"; then
		printf 'ERROR: readelf failed to inspect the static-PIE dynamic section; refusing to assume it is self-contained.\n' >&2
		sed 's/^/  | /' "$tmp/readelf.err" >&2
		exit 1
	fi
	if grep -F -q '(NEEDED)' "$tmp/probe.dyn"; then
		printf 'ERROR: %s produced a static PIE with DT_NEEDED entries.\n' "$CC" >&2
		printf 'ERROR: refusing to build a static PIE that depends on shared libraries.\n' >&2
		exit 1
	fi
	if ! grep -E -q '\(FLAGS_1\).*PIE' "$tmp/probe.dyn"; then
		printf 'ERROR: %s produced a DYNAMIC probe without DF_1_PIE; that is not a static PIE.\n' "$CC" >&2
		exit 1
	fi
fi

# -D_FORTIFY_SOURCE is accepted by some toolchains without implementing
# anything (notably musl). Verify the actual fortified call, not just the
# absence of a compiler error: no silent loss of hardening.
cat > "$tmp/fortify.c" <<'EOF'
#include <string.h>
int main(int argc, char **argv) { char b[16]; memcpy(b, argv[0], (size_t)argc); return b[0]; }
EOF
# shellcheck disable=SC2086
if ! "$CC" $FLAGS "$tmp/fortify.c" -o "$tmp/fortify" 2>"$tmp/forterr"; then
	printf 'ERROR: %s cannot compile with the mandatory hardening flags.\n' "$CC" >&2
	sed 's/^/  | /' "$tmp/forterr" >&2
	exit 1
fi
if ! readelf -sW "$tmp/fortify" > "$tmp/fortify.syms" 2> "$tmp/readelf.err"; then
	printf 'ERROR: readelf failed to inspect the FORTIFY probe; refusing to assume FORTIFY works.\n' >&2
	sed 's/^/  | /' "$tmp/readelf.err" >&2
	exit 1
fi
if ! grep -q '__memcpy_chk' "$tmp/fortify.syms"; then
	printf 'ERROR: %s accepts -D_FORTIFY_SOURCE=2 but does not implement it\n' "$CC" >&2
	printf 'ERROR: (no __memcpy_chk in the probe). Refusing to build without FORTIFY.\n' >&2
	exit 1
fi

if [ "$LINK" = static-pie ]; then
	printf 'ninit static-PIE hardening flags supported by %s: %s\n' "$CC" "$FLAGS"
else
	printf 'ninit hardening flags supported by %s: %s\n' "$CC" "$FLAGS"
fi
exit 0
