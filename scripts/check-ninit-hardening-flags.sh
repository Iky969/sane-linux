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

grep -q 'ninit-cflags.sh' "$MAKEFILE" || fail "Makefile does not use the shared flag source"
grep -q 'ninit-cflags.sh' "$PKG" || fail "packages/ninit/build.sh does not use the shared flag source"
grep -q -- '--check' "$MAKEFILE" || fail "Makefile does not probe the toolchain before building"
grep -q -- '--check' "$PKG" || fail "packages/ninit/build.sh does not probe the toolchain before building"

sh "$SRC" --check "$CC" >/dev/null || fail "toolchain probe failed for $CC"
ok "toolchain $CC accepts every mandatory flag"

# Behavioral probes: the shared flag set must really harden a compiled object.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ninit-hardening.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

cat > "$tmp/ssp.c" <<'EOF'
int f(const char *s) { char b[32]; for (int i = 0; i < 31; i++) b[i] = s[i]; b[31] = 0; return b[0]; }
int main(int argc, char **argv) { return argc > 1 ? f(argv[1]) : 0; }
EOF
# shellcheck disable=SC2086
"$CC" $FLAGS "$tmp/ssp.c" -o "$tmp/ssp" || fail "stack-protector probe did not compile"
if objdump -d "$tmp/ssp" 2>/dev/null | grep -q 'fs:0x28'; then
	ok "stack protector emitted a canary"
else
	fail "no stack canary in the probe binary"
fi

cat > "$tmp/fortify.c" <<'EOF'
#include <string.h>
int main(int argc, char **argv) { char b[16]; memcpy(b, argv[0], (size_t)argc); return b[0]; }
EOF
# shellcheck disable=SC2086
"$CC" $FLAGS "$tmp/fortify.c" -o "$tmp/fortify" || fail "FORTIFY probe did not compile"
if readelf -sW "$tmp/fortify" 2>/dev/null | grep -q '__memcpy_chk'; then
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

if readelf -lW "$tmp/ssp" 2>/dev/null | grep -q 'INTERP'; then
	fail "probe binary is dynamic despite -static"
else
	ok "probe binary is static (no PT_INTERP)"
fi
