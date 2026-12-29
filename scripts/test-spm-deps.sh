#!/usr/bin/env bash
# scripts/test-spm-deps.sh -- issue #123 tests for dependency grammar,
# version identity/comparator, pure resolver, legacy compatibility and
# multi-archive install/remove integration.
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SPM_BIN="$REPO_ROOT/scripts/spm"
TEST_TMP="$(mktemp -d /tmp/sane-spm-deps-test-XXXXXX)"
trap 'rm -rf "$TEST_TMP"' EXIT INT TERM

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '[FAIL] %s: %s\n' "$1" "${2:-assertion failed}" >&2; }

CC="${CC:-cc}"
"$CC" -O2 -Wall -Wextra -Werror -std=c11 \
    "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$TEST_TMP/spm-resolve" || exit 1
"$CC" -O2 -Wall -Wextra -Werror -std=c11 \
    "$REPO_ROOT/packages/spm/spm-fsync.c" -o "$TEST_TMP/spm-fsync" || exit 1
export SPM_RESOLVE_HELPER="$TEST_TMP/spm-resolve"
export SPM_FSYNC_HELPER="$TEST_TMP/spm-fsync"
RESOLVE="$TEST_TMP/spm-resolve"

cat > "$TEST_TMP/mkpkg.py" <<'PYEOF'
import sys, os, io, tarfile, hashlib

def make(out, name, version, release, arch, base, desc, deps_raw, payload=None):
    if payload is None:
        payload = {f"usr/bin/{name}": f"{name} {version}-{release}\n"}
    dirs = set()
    for p in payload:
        parts = p.split('/')
        for i in range(1, len(parts)):
            dirs.add('/'.join(parts[:i]) + '/')
    files_txt = "".join(p + "\n" for p in sorted(dirs | set(payload)))
    if os.environ.get("BAD_SHA") == "1":
        first = sorted(payload)[0]
        sha_txt = f"{'0'*64}  {first}\n"
    else:
        sha_txt = "".join(
            f"{hashlib.sha256(v.encode() if isinstance(v,str) else v).hexdigest()}  {p}\n"
            for p, v in sorted(payload.items()))
    deps = [d for d in deps_raw.splitlines() if d.strip() != ""]
    pkg_txt = f"name={name}\nversion={version}\nrelease={release}\narch={arch}\ndescription={desc}\n"
    mdeps = os.environ.get("MANIFEST_DEPS")
    if mdeps is None:
        if deps:
            pkg_txt += "dependencies=" + ",".join(deps) + "\n"
    elif mdeps != "-":
        pkg_txt += "dependencies=" + mdeps + "\n"
    pkg_txt += f"base={'true' if base == 'true' else 'false'}\n"
    depends_txt = "".join(d + "\n" for d in deps)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:xz") as tf:
        for n, c in [("./.META/package", pkg_txt), ("./.META/files", files_txt),
                      ("./.META/depends", depends_txt), ("./.META/sha256", sha_txt)]:
            b = c.encode()
            ti = tarfile.TarInfo(n); ti.size = len(b); ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
        for d in sorted(dirs):
            ti = tarfile.TarInfo("./x/" + d); ti.type = tarfile.DIRTYPE; ti.mode = 0o755
            tf.addfile(ti)
        for p, v in sorted(payload.items()):
            b = v.encode() if isinstance(v, str) else v
            ti = tarfile.TarInfo("./x/" + p); ti.size = len(b); ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(b))
    with open(out, "wb") as f:
        f.write(buf.getvalue())

out, name, version, release, arch, base, desc, deps_raw = sys.argv[1:9]
make(out, name, version, release, arch, base, desc, deps_raw)
PYEOF

mkpkg() { python3 "$TEST_TMP/mkpkg.py" "$@"; }
run_spm() { sh "$SPM_BIN" "$@"; }

# -----------------------------------------------------------------------------
# 1. Parser grammar
# -----------------------------------------------------------------------------
{
    printf 'busybox\nmusl<1.3.0-1\nmusl>=1.2.5-1\npkg=1:2.0.0-3\n' > "$TEST_TMP/good.depends"
    if "$RESOLVE" validate-depends "$TEST_TMP/good.depends" >/dev/null 2>&1 &&
       "$RESOLVE" normalize-dependencies "$TEST_TMP/good.depends" > "$TEST_TMP/norm.depends" &&
       cmp -s "$TEST_TMP/good.depends" "$TEST_TMP/norm.depends"; then
        ok "canonical .META/depends accepted (sorted, range, epoch, bare legacy)"
    else
        bad "canonical .META/depends accepted" "validate/normalize failed"
    fi
}
check_reject() {
    local label="$1" content="$2" expect="${3:-}"
    printf '%b' "$content" > "$TEST_TMP/bad.depends"
    local err="" rc=0
    err="$("$RESOLVE" validate-depends "$TEST_TMP/bad.depends" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] && { [ -z "$expect" ] || printf '%s\n' "$err" | grep -qF "$expect"; }; then
        ok "parser rejects $label"
    else
        bad "parser rejects $label" "rc=$rc err=$err"
    fi
}
check_reject "whitespace" 'musl >=1.2.5-1\n' "Whitespace"
check_reject "unknown operator !=" 'musl!=1.2.5-1\n' "Unsupported dependency operator"
check_reject "unknown operator ===" 'musl==1.2.5-1\n' "Unsupported dependency operator"
check_reject "missing release" 'musl=1.2.5\n' \
    "Invalid version in dependency constraint 'musl=1.2.5': Invalid version '1.2.5': missing complete version-release"
check_reject "invalid name" 'Musl>=1.2.5-1\n' "Invalid dependency name"
check_reject "duplicate line" 'musl\nmusl\n' "Duplicate dependency"
check_reject "contradictory duplicate" 'musl=1.2.5-1\nmusl=1.2.6-1\n' "Contradictory dependency constraints"
check_reject "range contradiction" 'musl<1.0-1\nmusl>=2.0-1\n' "Contradictory dependency constraints"
check_reject "unsorted lines" 'zlib\nbusybox\n' "not sorted"
check_reject "OR operator" 'musl|glibc\n' "Unsupported dependency syntax"
check_reject "comma" 'musl,busybox\n' "Unsupported dependency syntax"
check_reject "parentheses" 'musl>=1.2.5-1)\n' "Unsupported dependency syntax"
check_reject "comment" '#musl\n' "Unsupported dependency syntax"
printf 'x%.0s' $(seq 1 700) > "$TEST_TMP/giant.depends"
rc=0
"$RESOLVE" validate-depends "$TEST_TMP/giant.depends" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "parser rejects giant line" || bad "parser rejects giant line" "accepted"

# Legacy unsorted bare names accepted only by install/legacy parser.
printf 'zeta\nalpha\n' > "$TEST_TMP/legacy.depends"
if "$RESOLVE" normalize-dependencies "$TEST_TMP/legacy.depends" 2>/dev/null | cmp -s - <(printf 'alpha\nzeta\n') &&
   "$RESOLVE" validate-install-depends "$TEST_TMP/legacy.depends" >/dev/null 2>&1; then
    ok "legacy name-only .META/depends accepted and normalized"
else
    bad "legacy name-only .META/depends accepted" "normalize/install failed"
fi

# Manifest parser strictness.
printf 'name=ok\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$TEST_TMP/good.manifest"
if "$RESOLVE" validate-manifest "$TEST_TMP/good.manifest" >/dev/null 2>&1; then
    ok "valid manifest accepted"
else
    bad "valid manifest accepted" "rejected"
fi
printf 'name=ok\nname=dup\nversion=1.0\n' > "$TEST_TMP/dup.manifest"
rc2=0
err="$("$RESOLVE" validate-manifest "$TEST_TMP/dup.manifest" 2>&1)" || rc2=$?
if [ "$rc2" -ne 0 ] && printf '%s\n' "$err" | grep -q "duplicate key"; then
    ok "manifest duplicate key rejected"
else
    bad "manifest duplicate key rejected" "rc=$rc2 err=$err"
fi

# -----------------------------------------------------------------------------
# 2. Comparator corpus + properties
# -----------------------------------------------------------------------------
check_cmp() {
    local a="$1" b="$2" want="$3" got=""
    got="$("$RESOLVE" compare "$a" "$b" 2>/dev/null)" || { bad "compare $a $b" "helper failed"; return; }
    if [ "$got" = "$want" ]; then ok "compare $a $b = $want"; else bad "compare $a $b" "want $want got $got"; fi
}
check_cmp "1.9-1" "1.10-1" "-1"
check_cmp "2026.9.1-1" "2026.12.29-1" "-1"
check_cmp "1.0alpha-1" "1.0beta-1" "-1"
check_cmp "1.0beta-1" "1.0rc1-1" "-1"
check_cmp "1.0rc1-1" "1.0-1" "-1"
check_cmp "1.0-1" "1.0_p1-1" "-1"
check_cmp "1.0-1" "1.0+git20261229-1" "-1"
check_cmp "1.0-1" "1.0-2" "-1"
check_cmp "1:1.0-1" "2.0-1" "1"
check_cmp "1.0-1" "1.0-1" "0"
check_cmp "1.0.0-1" "1.0-1" "1"
rc=0
"$RESOLVE" compare "1.0-1" "1.0" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "compare rejects missing release" || bad "compare rejects missing release" "accepted"
python3 - "$RESOLVE" <<'PY' && ok "comparator property tests (reflexive, antisymmetric, transitive, stable sort)" || bad "comparator property tests" "failed"
import random, subprocess, sys
H=sys.argv[1]
random.seed(1234)
tokens=['0','1','2','9','10','99','alpha','beta','pre','rc','p','patch','post','dev','git','x','~']
seps=['.','_','+','-']
base=['1.2.5','2026.12.29','2.43','1.0rc1','1.0_alpha','1.0_p1','1.0+git20261229','1.0~rc1','1.0.dev1','1.0.0','1.0','1.0-rc1','1.0beta2','1.0post1','1.0.1','2.0','10.0']
vers=list(base)
while len(vers)<90:
    n=random.randint(1,5)
    parts=[random.choice(tokens) for _ in range(n)]
    if parts[0]=='~': parts[0]='1'
    v=''.join(p+(random.choice(seps) if i<n-1 else '') for i,p in enumerate(parts))
    if v[0].isalnum() and v[-1].isalnum():
        vers.append(v)
full=[f'{v}-{random.choice(["1","2","10"])}' for v in vers]
def cmp(a,b):
    p=subprocess.run([H,'compare',a,b],capture_output=True,text=True)
    assert p.returncode==0,(a,b,p.stderr)
    return int(p.stdout.strip())
assert len(set(full))==len(full)
for a in full:
    assert cmp(a,a)==0
for a in full:
    for b in random.sample(full,5):
        ab=cmp(a,b); ba=cmp(b,a)
        assert ab==-ba,(a,b,ab,ba)
        assert (ab==0)==(a==b),(a,b)
for _ in range(800):
    a,b,c=random.sample(full,3)
    ab=cmp(a,b); bc=cmp(b,c); ac=cmp(a,c)
    if ab<0 and bc<0: assert ac<0,(a,b,c)
    if ab==0 and bc==0: assert ac==0
# deterministic sort
from functools import cmp_to_key
r1=sorted(full,key=cmp_to_key(cmp))
r2=sorted(full,key=cmp_to_key(cmp))
assert r1==r2
assert all(cmp(r1[i],r1[i+1])<0 for i in range(len(r1)-1))
PY

# -----------------------------------------------------------------------------
# 3. Pure resolver fixtures
# -----------------------------------------------------------------------------
tab="$(printf '\t')"
resolve_case() {
    local label="$1" expect_rc="$2" input="$3" grep_expect="$4"
    local out="" rc=0
    out="$(printf '%s' "$input" | "$RESOLVE" resolve 2>&1)" || rc=$?
    if [ "$rc" = "$expect_rc" ] && { [ -z "$grep_expect" ] || printf '%s\n' "$out" | grep -qF "$grep_expect"; }; then
        ok "$label"
    else
        bad "$label" "rc=$rc expected=$expect_rc out=$out"
    fi
}

backtrack_in="arch${tab}x86_64
policy${tab}install
request${tab}app
candidate${tab}app${tab}0${tab}2.0${tab}1${tab}x86_64${tab}repo/app2${tab}h2${tab}ok
cdep${tab}app${tab}0${tab}2.0${tab}1${tab}x86_64${tab}ghost>=1.0-1
candidate${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}repo/app1${tab}h1${tab}ok
cdep${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}lib>=1.0-1
candidate${tab}lib${tab}0${tab}1.0${tab}1${tab}x86_64${tab}repo/lib${tab}hl${tab}ok
"
resolve_case "resolver backtracks from highest failing candidate to valid older one" 0 "$backtrack_in" "install${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64"
out="$(printf '%s' "$backtrack_in" | "$RESOLVE" resolve)" && \
    [ "$(printf '%s\n' "$out" | head -n1 | cut -f1,2)" = "install${tab}lib" ] && \
    ok "resolver emits dependencies before dependents" || bad "resolver emits dependencies before dependents" "out=$out"

keep_in="arch${tab}x86_64
policy${tab}install
request${tab}app
installed${tab}lib${tab}0${tab}1.0${tab}1${tab}x86_64
candidate${tab}lib${tab}0${tab}2.0${tab}1${tab}x86_64${tab}repo/lib2${tab}h2${tab}ok
candidate${tab}lib${tab}0${tab}1.0${tab}1${tab}x86_64${tab}repo/lib1${tab}h1${tab}ok
candidate${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}repo/app${tab}ha${tab}ok
cdep${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}lib>=1.0-1
"
resolve_case "install policy keeps satisfying installed version (does not needlessly upgrade)" 0 "$keep_in" "keep${tab}lib"
up_in="$(printf '%s' "$keep_in" | sed 's/policy\tinstall/policy\tupgrade/')"
resolve_case "upgrade policy picks highest allowed candidate" 0 "$up_in" "upgrade${tab}lib"
miss_in="arch${tab}x86_64
request${tab}app
candidate${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/app${tab}ha${tab}ok
cdep${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}lib>=1.0-1
"
resolve_case "distinct MISSING_DEPENDENCY with request chain" 1 "$miss_in" "MISSING_DEPENDENCY"
arch_in="arch${tab}x86_64
request${tab}app
candidate${tab}app${tab}0${tab}1.0${tab}1${tab}arm64${tab}src/app${tab}ha${tab}ok
"
resolve_case "distinct ARCH_MISMATCH" 1 "$arch_in" "ARCH_MISMATCH"
corrupt_in="arch${tab}x86_64
request${tab}app
candidate${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/app${tab}ha${tab}corrupt${tab}sha mismatch
"
resolve_case "distinct CORRUPT_CANDIDATE" 1 "$corrupt_in" "CORRUPT_CANDIDATE"
contra_in="arch${tab}x86_64
request${tab}lib=2.0-1
installed${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}app${tab}lib<2.0-1
installed${tab}lib${tab}0${tab}1.0${tab}1${tab}x86_64
candidate${tab}lib${tab}0${tab}2.0${tab}1${tab}x86_64${tab}src/lib${tab}hl${tab}ok
"
resolve_case "distinct CONTRADICTORY_CONSTRAINTS for upgrade outside dependent constraint" 1 "$contra_in" "CONTRADICTORY_CONSTRAINTS"
cyc_in="arch${tab}x86_64
request${tab}a=1.0-1
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/a${tab}ha${tab}ok
cdep${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}b
candidate${tab}b${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/b${tab}hb${tab}ok
cdep${tab}b${tab}0${tab}1.0${tab}1${tab}x86_64${tab}a
"
resolve_case "new cycle rejected" 1 "$cyc_in" "CYCLE"
self_in="arch${tab}x86_64
request${tab}a
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/a${tab}ha${tab}ok
cdep${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}a
"
resolve_case "self-dependency rejected" 1 "$self_in" "SELF_DEPENDENCY"
amb_in="arch${tab}x86_64
request${tab}a
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/a${tab}ha${tab}ok
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}all${tab}src/a2${tab}hb${tab}ok
"
resolve_case "ambiguous same identity arch rejected" 1 "$amb_in" "AMBIGUOUS_CANDIDATE"
limit_in="arch${tab}x86_64
limit${tab}1
request${tab}a
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/a${tab}ha${tab}ok
"
resolve_case "search limit produces SEARCH_LIMIT" 1 "$limit_in" "SEARCH_LIMIT"
old_cycle_in="arch${tab}x86_64
policy${tab}install
installed${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}a${tab}b
installed${tab}b${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}b${tab}a
request${tab}c
candidate${tab}c${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/c${tab}hc${tab}ok
"
resolve_case "existing satisfied installed cycle tolerated for unrelated install" 0 "$old_cycle_in" "install${tab}c"
range_in="arch${tab}x86_64
policy${tab}install
request${tab}app
candidate${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/app${tab}ha${tab}ok
cdep${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}lib>=1.0-1
cdep${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64${tab}lib<2.0-1
candidate${tab}lib${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/lib10${tab}h10${tab}ok
candidate${tab}lib${tab}0${tab}1.5${tab}1${tab}x86_64${tab}src/lib15${tab}h15${tab}ok
candidate${tab}lib${tab}0${tab}2.0${tab}1${tab}x86_64${tab}src/lib20${tab}h20${tab}ok
"
resolve_case "range satisfied and highest satisfying candidate selected" 0 "$range_in" "install${tab}lib${tab}0${tab}1.5${tab}1${tab}x86_64"
err1="$(printf '%s' "$miss_in" | "$RESOLVE" resolve 2>&1)" || true
err2="$(printf '%s' "$miss_in" | "$RESOLVE" resolve 2>&1)" || true
[ "$err1" = "$err2" ] && ok "conflict chain deterministic across runs" || bad "conflict chain deterministic across runs" "diff"

# -----------------------------------------------------------------------------
# 4. spm integration
# -----------------------------------------------------------------------------
root1="$TEST_TMP/root1"
run_spm init --root "$root1" >/dev/null 2>&1 || { bad "spm init" "failed"; exit 1; }
mkpkg "$TEST_TMP/lib-1.0-1-x86_64.spm.tar.xz" lib 1.0 1 x86_64 false "lib 1.0" ""
mkpkg "$TEST_TMP/lib-2.0-1-x86_64.spm.tar.xz" lib 2.0 1 x86_64 false "lib 2.0" ""
mkpkg "$TEST_TMP/lib-3.0-1-x86_64.spm.tar.xz" lib 3.0 1 x86_64 false "lib 3.0" ""
mkpkg "$TEST_TMP/app-1.0-1-x86_64.spm.tar.xz" app 1.0 1 x86_64 false "app 1.0" "lib>=2.0-1"
mkpkg "$TEST_TMP/app2-2.0-1-x86_64.spm.tar.xz" app2 2.0 1 x86_64 false "app2 2.0" "lib>=3.0-1"
mkpkg "$TEST_TMP/app2-1.0-1-x86_64.spm.tar.xz" app2 1.0 1 x86_64 false "app2 1.0" "lib>=2.0-1"

# Missing dependency fails with actionable resolver diagnostic.
err="" rc=0
err="$(run_spm install "$TEST_TMP/app-1.0-1-x86_64.spm.tar.xz" --root "$root1" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q "MISSING_DEPENDENCY" &&
   printf '%s\n' "$err" | grep -q "app=1.0-1 requires lib>=2.0-1"; then
    ok "spm install rejects missing dependency with request chain"
else
    bad "spm install rejects missing dependency" "rc=$rc err=$err"
fi

# Install lib 1.0 then app requiring >=2.0 fails with constraint diagnostic.
run_spm install "$TEST_TMP/lib-1.0-1-x86_64.spm.tar.xz" --root "$root1" >/dev/null 2>&1 \
    || bad "install lib 1.0" "failed"
err="" rc=0
err="$(run_spm install "$TEST_TMP/app-1.0-1-x86_64.spm.tar.xz" --root "$root1" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q "lib>=2.0-1"; then
    ok "installed version outside constraint blocks install"
else
    bad "installed version outside constraint blocks install" "rc=$rc err=$err"
fi

# Multi-archive in one invocation: app first argument, lib second -> topological.
root2="$TEST_TMP/root2"
run_spm init --root "$root2" >/dev/null 2>&1 || bad "init root2" "failed"
if run_spm install "$TEST_TMP/app-1.0-1-x86_64.spm.tar.xz" "$TEST_TMP/lib-2.0-1-x86_64.spm.tar.xz" --root "$root2" >"$TEST_TMP/multi.out" 2>&1 &&
   [ -f "$root2/usr/bin/lib" ] && [ -f "$root2/usr/bin/app" ] &&
   grep -qx 'lib>=2.0-1' "$root2/var/lib/spm/installed/app/depends" &&
   grep -q 'app' "$root2/var/lib/spm/rdeps/lib"; then
    lib_line="$(grep -n "SUCCESS: Installed package 'lib'" "$TEST_TMP/multi.out" | cut -d: -f1)"
    app_line="$(grep -n "SUCCESS: Installed package 'app'" "$TEST_TMP/multi.out" | cut -d: -f1)"
    if [ -n "$lib_line" ] && [ -n "$app_line" ] && [ "$lib_line" -lt "$app_line" ]; then
        ok "multi-archive install resolves closure and applies topologically under one lock"
    else
        bad "multi-archive topological order" "lib=$lib_line app=$app_line out=$(cat "$TEST_TMP/multi.out")"
    fi
else
    bad "multi-archive install resolves closure" "out=$(cat "$TEST_TMP/multi.out" 2>/dev/null)"
fi

# Remove guard (constraint-based, installed depends authoritative).
rc=0
err="$(run_spm remove lib --root "$root2" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q "required by dependent package(s): app"; then
    ok "remove blocked by dependent constraint"
else
    bad "remove blocked by dependent constraint" "rc=$rc err=$err"
fi

# Force remove leaves detectable broken state.
if run_spm remove --force lib --root "$root2" >/dev/null 2>&1 &&
   [ ! -d "$root2/var/lib/spm/installed/lib" ] && [ -f "$root2/usr/bin/app" ]; then
    info_out="$(run_spm info app --root "$root2" 2>&1)" && \
    {
        printf '%s\n' "$info_out" | grep -q "Status: broken" &&
        printf '%s\n' "$info_out" | grep -q "MISSING_DEPENDENCY"
    } && ok "force remove leaves broken state reported by info" || \
        bad "force remove broken state reported by info" "info=$info_out"
    q_err="" q_rc=0
    q_out="$(run_spm query /usr/bin/app --root "$root2" 2>"$TEST_TMP/q.err")" || q_rc=$?
    q_err="$(cat "$TEST_TMP/q.err")"
    if [ "$q_rc" -eq 0 ] && printf '%s\n' "$q_out" | grep -q "is provided by app" &&
       printf '%s\n' "$q_err" | grep -q "broken"; then
        ok "query reports broken installed state without hiding provider"
    else
        bad "query reports broken installed state" "rc=$q_rc out=$q_out err=$q_err"
    fi
    rc=0
    run_spm install "$TEST_TMP/lib-2.0-1-x86_64.spm.tar.xz" --root "$root2" >/dev/null 2>&1 &&
        run_spm info app --root "$root2" 2>&1 | grep -q "Status: ok" &&
        ok "reinstalling missing dependency repairs broken state" || \
        bad "reinstalling missing dependency repairs broken state" "failed"
else
    bad "force remove leaves files of dependent and removes package" "failed"
fi

# Exact pin and explicit downgrade in one invocation.
root3="$TEST_TMP/root3"
run_spm init --root "$root3" >/dev/null 2>&1 || bad "init root3" "failed"
mkpkg "$TEST_TMP/lib-1.2.5-3-x86_64.spm.tar.xz" lib 1.2.5 3 x86_64 false "lib 1.2.5-3" ""
mkpkg "$TEST_TMP/lib-1.2.5-4-x86_64.spm.tar.xz" lib 1.2.5 4 x86_64 false "lib 1.2.5-4" ""
mkpkg "$TEST_TMP/pinapp-1.0-1-x86_64.spm.tar.xz" pinapp 1.0 1 x86_64 false "pin app" "lib=1.2.5-3"
run_spm install "$TEST_TMP/lib-1.2.5-4-x86_64.spm.tar.xz" --root "$root3" >/dev/null 2>&1 || bad "install lib 1.2.5-4" "failed"
if run_spm install "$TEST_TMP/pinapp-1.0-1-x86_64.spm.tar.xz" --root "$root3" >/dev/null 2>&1; then
    bad "exact pin mismatch blocked" "unexpected success"
else
    ok "exact pin rejects release mismatch (1.2.5-4 vs 1.2.5-3)"
fi
if run_spm install "$TEST_TMP/pinapp-1.0-1-x86_64.spm.tar.xz" "$TEST_TMP/lib-1.2.5-3-x86_64.spm.tar.xz" --root "$root3" >/dev/null 2>&1 &&
   [ "$(cat "$root3/var/lib/spm/installed/lib/version" 2>/dev/null)" = "1.2.5-3" ]; then
    ok "exact pin can downgrade when target archive is part of plan"
else
    bad "exact pin can downgrade" "version=$(cat "$root3/var/lib/spm/installed/lib/version" 2>/dev/null)"
fi

# san-base fixture with exact pin.
root4="$TEST_TMP/root4"
run_spm init --root "$root4" >/dev/null 2>&1 || bad "init root4" "failed"
mkpkg "$TEST_TMP/musl-1.2.5-3-x86_64.spm.tar.xz" musl 1.2.5 3 x86_64 false "musl 1.2.5-3" ""
mkpkg "$TEST_TMP/sane-base-1.0-1-x86_64.spm.tar.xz" sane-base 1.0 1 x86_64 true "sane base fixture" "musl=1.2.5-3"
if run_spm install "$TEST_TMP/sane-base-1.0-1-x86_64.spm.tar.xz" "$TEST_TMP/musl-1.2.5-3-x86_64.spm.tar.xz" --root "$root4" >/dev/null 2>&1 &&
   [ -f "$root4/usr/bin/sane-base" ] && [ -f "$root4/usr/bin/musl" ]; then
    ok "small sane-base fixture installs with exact pin"
else
    bad "small sane-base fixture installs with exact pin" "failed"
fi

# Multi-archive mid-failure keeps prior commits and rerun converges.
root5="$TEST_TMP/root5"
run_spm init --root "$root5" >/dev/null 2>&1 || bad "init root5" "failed"
BAD_SHA=1 mkpkg "$TEST_TMP/badapp-1.0-1-x86_64.spm.tar.xz" badapp 1.0 1 x86_64 false "bad app" "lib>=2.0-1"
mkpkg "$TEST_TMP/badappgood-1.0-1-x86_64.spm.tar.xz" badapp 1.0 1 x86_64 false "good app" "lib>=2.0-1"
rc=0
run_spm install "$TEST_TMP/lib-2.0-1-x86_64.spm.tar.xz" "$TEST_TMP/badapp-1.0-1-x86_64.spm.tar.xz" --root "$root5" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -f "$root5/usr/bin/lib" ] && [ ! -d "$root5/var/lib/spm/installed/badapp" ]; then
    ok "mid-failure keeps committed dependency and does not install failed target"
else
    bad "mid-failure keeps committed dependency" "rc=$rc"
fi
if run_spm install "$TEST_TMP/badappgood-1.0-1-x86_64.spm.tar.xz" --root "$root5" >/dev/null 2>&1 &&
   [ -f "$root5/usr/bin/badapp" ] && [ -d "$root5/var/lib/spm/installed/badapp" ]; then
    ok "rerun after mid-failure re-resolves and converges"
else
    bad "rerun after mid-failure converges" "failed"
fi

# Legacy name-only package (manifest without dependencies=, unsorted depends).
root6="$TEST_TMP/root6"
run_spm init --root "$root6" >/dev/null 2>&1 || bad "init root6" "failed"
MANIFEST_DEPS=- mkpkg "$TEST_TMP/oldlib-1.0-1-x86_64.spm.tar.xz" oldlib 1.0 1 x86_64 false "old lib" ""
MANIFEST_DEPS=- mkpkg "$TEST_TMP/oldapp-1.0-1-x86_64.spm.tar.xz" oldapp 1.0 1 x86_64 false "old app" "oldlib"
legacy_err="$(run_spm install "$TEST_TMP/oldlib-1.0-1-x86_64.spm.tar.xz" "$TEST_TMP/oldapp-1.0-1-x86_64.spm.tar.xz" --root "$root6" 2>&1)" && legacy_rc=0 || legacy_rc=$?
if [ "${legacy_rc:-1}" -eq 0 ] && [ -f "$root6/usr/bin/oldapp" ]; then
    ok "legacy name-only package installs"
else
    bad "legacy name-only package installs" "rc=${legacy_rc:-?} err=$legacy_err"
fi

# Legacy installed DB record (no constraints, release absent) treated as any-version.
root7="$TEST_TMP/root7"
run_spm init --root "$root7" >/dev/null 2>&1 || bad "init root7" "failed"
mkdir -p "$root7/var/lib/spm/installed/legacy-lib"
printf 'name=legacy-lib\nversion=1.0.0\narch=x86_64\ndescription=legacy\nbase=false\n' > "$root7/var/lib/spm/installed/legacy-lib/package"
: > "$root7/var/lib/spm/installed/legacy-lib/depends"
printf '1.0.0-1\n' > "$root7/var/lib/spm/installed/legacy-lib/version"
mkpkg "$TEST_TMP/newuser-1.0-1-x86_64.spm.tar.xz" newuser 1.0 1 x86_64 false "new app" "legacy-lib>=1.0-1"
legacy2_err="$(run_spm install "$TEST_TMP/newuser-1.0-1-x86_64.spm.tar.xz" --root "$root7" 2>&1)" && legacy2_rc=0 || legacy2_rc=$?
if [ "${legacy2_rc:-1}" -eq 0 ] && [ -f "$root7/usr/bin/newuser" ]; then
    ok "legacy installed DB (any-version, release default) satisfies new constraint"
else
    bad "legacy installed DB satisfies new constraint" "rc=${legacy2_rc:-?} err=$legacy2_err"
fi

# Upgrade dependency outside dependent constraint is blocked; upgrading
# dependent in the same plan succeeds.
root8="$TEST_TMP/root8"
run_spm init --root "$root8" >/dev/null 2>&1 || bad "init root8" "failed"
mkpkg "$TEST_TMP/consumer-1.0-1-x86_64.spm.tar.xz" consumer 1.0 1 x86_64 false "consumer v1" "lib<3.0-1"
run_spm install "$TEST_TMP/lib-2.0-1-x86_64.spm.tar.xz" "$TEST_TMP/consumer-1.0-1-x86_64.spm.tar.xz" --root "$root8" >/dev/null 2>&1 || bad "install consumer baseline" "failed"
rc=0
run_spm install "$TEST_TMP/lib-3.0-1-x86_64.spm.tar.xz" --root "$root8" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ "$(cat "$root8/var/lib/spm/installed/lib/version")" = "2.0-1" ]; then
    ok "dependency upgrade outside dependent constraint blocked"
else
    bad "dependency upgrade outside dependent constraint blocked" "rc=$rc"
fi
mkpkg "$TEST_TMP/consumer-2.0-1-x86_64.spm.tar.xz" consumer 2.0 1 x86_64 false "consumer v2" "lib>=3.0-1"
if run_spm install "$TEST_TMP/consumer-2.0-1-x86_64.spm.tar.xz" "$TEST_TMP/lib-3.0-1-x86_64.spm.tar.xz" --root "$root8" >/dev/null 2>&1 &&
   [ "$(cat "$root8/var/lib/spm/installed/lib/version")" = "3.0-1" ] &&
   [ "$(cat "$root8/var/lib/spm/installed/consumer/version")" = "2.0-1" ]; then
    ok "upgrading dependent and dependency together succeeds"
else
    bad "upgrading dependent and dependency together" "failed"
fi

# validate-source rejects invalid version grammar and malformed depends.
vsrc="$TEST_TMP/vsrc"
mkdir -p "$vsrc/x/usr/bin" "$vsrc/.META"
printf 'payload\n' > "$vsrc/x/usr/bin/tool"
printf 'name=vsrc\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=valid\nbase=false\n' > "$vsrc/.META/package"
: > "$vsrc/.META/depends"
if sh "$SPM_BIN" validate-source "$vsrc" >/dev/null 2>&1; then
    ok "validate-source accepts valid metadata"
else
    bad "validate-source accepts valid metadata" "rejected"
fi
printf 'name=vsrc\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=valid\nbase=false\n' > "$vsrc/.META/package"
printf 'x>=1.0\n' > "$vsrc/.META/depends"
if sh "$SPM_BIN" validate-source "$vsrc" >/dev/null 2>&1; then
    bad "validate-source rejects malformed depends" "accepted"
else
    ok "validate-source rejects malformed dependency constraint"
fi
printf 'name=vsrc\nversion=1.0\nrelease=1\narch=x86_64\ndescription=valid\nbase=false\n' > "$vsrc/.META/package"
printf 'x\n' > "$vsrc/.META/depends"
if sh "$SPM_BIN" validate-source "$vsrc" >/dev/null 2>&1; then
    ok "validate-source accepts name-only legacy depends with bare-name-only manifest"
else
    bad "validate-source accepts legacy depends" "rejected"
fi

# -----------------------------------------------------------------------------
# 5. Review regression tests
# -----------------------------------------------------------------------------
# Error formatting must not overlap the message buffer.
err=""
err="$("$RESOLVE" validate-constraint 'lib=1.0' 2>&1)" || true
if [ "$err" = "ERROR: Invalid version in dependency constraint 'lib=1.0': Invalid version '1.0': missing complete version-release" ]; then
    ok "invalid constraint error message is complete and not corrupted"
else
    bad "invalid constraint error message is complete" "got: $err"
fi

# Empty interval between consecutive releases is rejected; inclusive lower
# bound remains valid.
printf 'lib<1.0-2\nlib>1.0-1\n' > "$TEST_TMP/empty-interval.depends"
rc=0
"$RESOLVE" validate-depends "$TEST_TMP/empty-interval.depends" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "empty interval between consecutive releases rejected" || \
    bad "empty interval between consecutive releases rejected" "accepted"
printf 'lib<1.0-2\nlib>=1.0-1\n' > "$TEST_TMP/inclusive-interval.depends"
if "$RESOLVE" validate-depends "$TEST_TMP/inclusive-interval.depends" >/dev/null 2>&1; then
    ok "inclusive lower bound interval remains valid"
else
    bad "inclusive lower bound interval remains valid" "rejected"
fi

# Manifests with blank lines are handled consistently by strict validation and
# installed-DB reading.
printf 'name=pkgx\n\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n\n' > "$TEST_TMP/blank.manifest"
rm -rf "$TEST_TMP/blankdb"
mkdir -p "$TEST_TMP/blankdb/pkgx"
cp "$TEST_TMP/blank.manifest" "$TEST_TMP/blankdb/pkgx/package"
: > "$TEST_TMP/blankdb/pkgx/depends"
if "$RESOLVE" validate-manifest "$TEST_TMP/blank.manifest" >/dev/null 2>&1 && \
   [ "$("$RESOLVE" db-input "$TEST_TMP/blankdb" 2>/dev/null)" = "installed${tab}pkgx${tab}0${tab}1.0.0${tab}1${tab}x86_64" ]; then
    ok "manifest blank lines accepted consistently by validate-manifest and db-input"
else
    bad "manifest blank lines accepted consistently" "validate-manifest/db-input disagree"
fi
printf '\n' > "$TEST_TMP/onlyblank.manifest"
rc=0
"$RESOLVE" validate-manifest "$TEST_TMP/onlyblank.manifest" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "blank-only manifest rejected" || bad "blank-only manifest rejected" "accepted"

# Legacy manifest without release preserves the full upstream version and
# defaults release to 1.
rm -rf "$TEST_TMP/legacydb"
mkdir -p "$TEST_TMP/legacydb/oldpkg"
printf 'name=oldpkg\nversion=1.0-2\narch=x86_64\ndescription=d\nbase=false\n' > "$TEST_TMP/legacydb/oldpkg/package"
: > "$TEST_TMP/legacydb/oldpkg/depends"
if [ "$("$RESOLVE" db-input "$TEST_TMP/legacydb" 2>/dev/null)" = "installed${tab}oldpkg${tab}0${tab}1.0-2${tab}1${tab}x86_64" ]; then
    ok "legacy manifest without release keeps full upstream and default release 1"
else
    bad "legacy manifest without release" "got: $("$RESOLVE" db-input "$TEST_TMP/legacydb" 2>&1)"
fi

# REMOVE_BLOCKED names the dependent package, not the constraint text.
remove_block_in="arch${tab}x86_64
policy${tab}install
remove${tab}alib
installed${tab}app${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}app${tab}alib
installed${tab}alib${tab}0${tab}1.0${tab}1${tab}x86_64
"
err="$(printf '%s' "$remove_block_in" | "$RESOLVE" resolve 2>&1)" || true
if printf '%s\n' "$err" | grep -qF "cannot remove 'alib': it is still required by app"; then
    ok "REMOVE_BLOCKED names the dependent package"
else
    bad "REMOVE_BLOCKED names the dependent package" "got: $err"
fi

# Fallback plan loop (nodes left behind by a pre-existing kept cycle) must use
# version_cmp for install/upgrade/downgrade actions.
cycle_plan_in="arch${tab}x86_64
policy${tab}install
request${tab}a=1.0-1
installed${tab}a${tab}0${tab}2.0${tab}1${tab}x86_64
idep${tab}a${tab}b
installed${tab}b${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}b${tab}c
installed${tab}c${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}c${tab}b
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/a1${tab}h1${tab}ok
cdep${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}b
"
plan_out="$(printf '%s' "$cycle_plan_in" | "$RESOLVE" resolve 2>&1)" || true
if printf '%s\n' "$plan_out" | grep -q "^downgrade${tab}a${tab}"; then
    ok "fallback plan loop reports downgrade action correctly"
else
    bad "fallback plan loop reports downgrade action correctly" "got: $plan_out"
fi

# Large installed databases must resolve without exhausting the native stack.
bigdb="$TEST_TMP/bigdb"
mkdir -p "$bigdb"
i=0
while [ "$i" -lt 600 ]; do
    pname="p$(printf '%05d' "$i")"
    mkdir -p "$bigdb/$pname"
    printf 'name=%s\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' "$pname" > "$bigdb/$pname/package"
    : > "$bigdb/$pname/depends"
    i=$((i + 1))
done
{
    printf 'arch\tx86_64\npolicy\tinstall\nrequest\tnewpkg=1.0-1\n'
    printf 'candidate\tnewpkg\t0\t1.0\t1\tx86_64\tsrc/newpkg\thnew\tok\n'
    "$RESOLVE" db-input "$bigdb"
} > "$TEST_TMP/bigdb.in"
rc=0
"$RESOLVE" resolve < "$TEST_TMP/bigdb.in" > "$TEST_TMP/bigdb.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(wc -l < "$TEST_TMP/bigdb.out")" -eq 601 ]; then
    ok "600 installed records resolve without stack exhaustion"
else
    bad "600 installed records resolve" "rc=$rc lines=$(wc -l < "$TEST_TMP/bigdb.out")"
fi

# Per-package broken-state reporting: healthy package is not blamed for an
# unrelated broken package.
root9="$TEST_TMP/root9"
run_spm init --root "$root9" >/dev/null 2>&1 || bad "init root9" "failed"
mkpkg "$TEST_TMP/a-1.0-1-x86_64.spm.tar.xz" a 1.0 1 x86_64 false "a" ""
mkpkg "$TEST_TMP/b-1.0-1-x86_64.spm.tar.xz" b 1.0 1 x86_64 false "b" "lib>=1.0-1"
run_spm install "$TEST_TMP/a-1.0-1-x86_64.spm.tar.xz" "$TEST_TMP/b-1.0-1-x86_64.spm.tar.xz" \
    "$TEST_TMP/lib-1.0-1-x86_64.spm.tar.xz" --root "$root9" >/dev/null 2>&1 || bad "install root9" "failed"
run_spm remove --force lib --root "$root9" >/dev/null 2>&1 || bad "force remove lib root9" "failed"
q_out="" q_err=""
q_out="$(run_spm query /usr/bin/a --root "$root9" 2>"$TEST_TMP/q9.err")" || true
q_err="$(cat "$TEST_TMP/q9.err")"
if printf '%s\n' "$q_out" | grep -q "is provided by a" && \
   printf '%s\n' "$q_err" | grep -q "broken package(s): b" && \
   ! printf '%s\n' "$q_err" | grep -q "package 'a' is not healthy"; then
    ok "query reports unrelated broken package without blaming healthy owner"
else
    bad "query reports unrelated broken package" "out=$q_out err=$q_err"
fi
info_a="$(run_spm info a --root "$root9" 2>/dev/null)"
info_b="$(run_spm info b --root "$root9" 2>/dev/null)"
if printf '%s\n' "$info_a" | grep -q "^Status: ok$" && \
   printf '%s\n' "$info_b" | grep -q "^Status: broken$"; then
    ok "info reports per-package status (healthy owner ok, broken dependent broken)"
else
    bad "info reports per-package status" "a=$info_a b=$info_b"
fi
list_err="$(run_spm list --root "$root9" 2>&1 >/dev/null)"
if printf '%s\n' "$list_err" | grep -q "broken package(s): b"; then
    ok "list names the broken package"
else
    bad "list names the broken package" "err=$list_err"
fi

# Unreadable/corrupt installed DB surfaces the real helper error, and remove
# reports its own context when dependent detection fails.
root10="$TEST_TMP/root10"
run_spm init --root "$root10" >/dev/null 2>&1 || bad "init root10" "failed"
mkdir -p "$root10/var/lib/spm/installed/badpkg"
printf 'name=badpkg\nversion=bad!!ver\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' \
    > "$root10/var/lib/spm/installed/badpkg/package"
: > "$root10/var/lib/spm/installed/badpkg/depends"
list_err="$(run_spm list --root "$root10" 2>&1 >/dev/null)"
if printf '%s\n' "$list_err" | grep -q "Invalid package version 'bad!!ver'"; then
    ok "installed_state_error surfaces the original db-input stderr"
else
    bad "installed_state_error surfaces db-input stderr" "err=$list_err"
fi
rem_err="" rem_rc=0
rem_err="$(run_spm remove badpkg --root "$root10" 2>&1)" || rem_rc=$?
if [ "$rem_rc" -ne 0 ] && printf '%s\n' "$rem_err" | grep -q "Failed to determine dependents of 'badpkg'" && \
   printf '%s\n' "$rem_err" | grep -q "Invalid package version 'bad!!ver'"; then
    ok "remove reports context when dependent lookup fails"
else
    bad "remove reports context when dependent lookup fails" "rc=$rem_rc err=$rem_err"
fi

# validate-source enforces the shared 64-byte package-name limit.
vsrc_bad="$TEST_TMP/vsrc_len"
mkdir -p "$vsrc_bad/x/usr/bin" "$vsrc_bad/.META"
printf 'payload\n' > "$vsrc_bad/x/usr/bin/tool"
: > "$vsrc_bad/.META/depends"
long64="$(printf 'a%.0s' $(seq 1 64))"
long65="$(printf 'a%.0s' $(seq 1 65))"
printf 'name=%s\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' "$long64" > "$vsrc_bad/.META/package"
if sh "$SPM_BIN" validate-source "$vsrc_bad" >/dev/null 2>&1; then
    ok "validate-source accepts 64-byte package name"
else
    bad "validate-source accepts 64-byte package name" "rejected"
fi
printf 'name=%s\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' "$long65" > "$vsrc_bad/.META/package"
rc=0
sh "$SPM_BIN" validate-source "$vsrc_bad" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "validate-source rejects 65-byte package name" || \
    bad "validate-source rejects 65-byte package name" "accepted"

# check-helper verifies the resolver helper prerequisite too.
ch_out=""
ch_out="$(SPM_RESOLVE_HELPER="$RESOLVE" SPM_FSYNC_HELPER="$TEST_TMP/spm-fsync" sh "$SPM_BIN" check-helper 2>&1)" && ch_rc=0 || ch_rc=$?
if [ "${ch_rc:-1}" -eq 0 ] && printf '%s\n' "$ch_out" | grep -q "Dependency resolver helper available:"; then
    ok "check-helper reports the resolver helper"
else
    bad "check-helper reports the resolver helper" "rc=${ch_rc:-?} out=$ch_out"
fi
rc=0
ch_out="$(SPM_RESOLVE_HELPER=/nonexistent/spm-resolve SPM_FSYNC_HELPER="$TEST_TMP/spm-fsync" sh "$SPM_BIN" check-helper 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$ch_out" | grep -q "dependency resolver helper 'spm-resolve' not found"; then
    ok "check-helper fails closed when resolver helper is unavailable"
else
    bad "check-helper fails closed when resolver helper is unavailable" "rc=$rc out=$ch_out"
fi

# Builder regressions: generated manifests stay within reader limits, epoch
# changes never silently overwrite, and temporary helpers/legal dirs clean up.
bdir="$TEST_TMP/builder"
mkdir -p "$bdir/src/x/usr/bin" "$bdir/src/.META" "$bdir/out" "$bdir/tmpdir"
printf 'payload\n' > "$bdir/src/x/usr/bin/hello"
printf 'name=btest\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$bdir/src/.META/package"
: > "$bdir/src/.META/depends"
rc=0
TMPDIR="$bdir/tmpdir" bash "$REPO_ROOT/scripts/build-package.sh" \
    --source "$bdir/src" --output "$bdir/out" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$bdir/out/btest-1.0-1-x86_64.spm.tar.xz" ] && \
   [ -z "$(find "$bdir/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
    ok "builder cleans legal staging on success"
else
    bad "builder cleanup on success" "rc=$rc leftovers=$(find "$bdir/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)"
fi
old_sha="$(sha256sum "$bdir/out/btest-1.0-1-x86_64.spm.tar.xz" | cut -d' ' -f1)"
printf 'name=btest\nversion=1.0\nrelease=1\nepoch=1\narch=x86_64\ndescription=d\nbase=false\n' > "$bdir/src/.META/package"
rc=0
TMPDIR="$bdir/tmpdir" bash "$REPO_ROOT/scripts/build-package.sh" \
    --source "$bdir/src" --output "$bdir/out" >/dev/null 2>&1 || rc=$?
new_sha="$(sha256sum "$bdir/out/btest-1.0-1-x86_64.spm.tar.xz" | cut -d' ' -f1)"
if [ "$rc" -ne 0 ] && [ "$old_sha" = "$new_sha" ] && \
   [ -z "$(find "$bdir/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
    ok "builder refuses to overwrite an existing archive with a different epoch identity"
else
    bad "builder epoch overwrite guard" "rc=$rc old=$old_sha new=$new_sha"
fi
mkdir -p "$bdir/over/src/x/usr/bin" "$bdir/over/src/.META" "$bdir/over/out"
printf 'payload\n' > "$bdir/over/src/x/usr/bin/hello"
for i in $(seq -w 0 149); do printf 'dep%s\n' "$i"; done > "$bdir/over/src/.META/depends"
printf 'name=overdep\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$bdir/over/src/.META/package"
rc=0
TMPDIR="$bdir/tmpdir" bash "$REPO_ROOT/scripts/build-package.sh" \
    --source "$bdir/over/src" --output "$bdir/over/out" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -z "$(ls -A "$bdir/over/out" 2>/dev/null)" ]; then
    ok "builder rejects a generated manifest that exceeds the 1024-byte line limit"
else
    bad "builder rejects oversized generated manifest" "rc=$rc out=$(ls -A "$bdir/over/out" 2>/dev/null)"
fi
printf 'name=btest\nversion=bad!!\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$bdir/src/.META/package"
rc=0
TMPDIR="$bdir/tmpdir" bash "$REPO_ROOT/scripts/build-package.sh" \
    --source "$bdir/src" --output "$bdir/out" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -z "$(find "$bdir/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
    ok "builder leaves no temporary artifacts on early validation failure"
else
    bad "builder cleanup on early failure" "rc=$rc leftovers=$(find "$bdir/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)"
fi

# -----------------------------------------------------------------------------
# 6. Follow-up review regressions
# -----------------------------------------------------------------------------
# Candidate diagnostic formatting stays bounded for many candidates.
python3 - > "$TEST_TMP/manycand.in" <<'PY'
print("arch\tx86_64")
print("policy\tinstall")
print("request\tpkg=999.0-1")
for i in range(1, 700):
    print(f"candidate\tpkg\t0\t{i}.0\t1\tx86_64\tsrc/p{i}\th{i}\tok")
PY
rc=0
"$RESOLVE" resolve < "$TEST_TMP/manycand.in" > "$TEST_TMP/manycand.out" 2> "$TEST_TMP/manycand.err" || rc=$?
if [ "$rc" -eq 1 ] && grep -q "^candidates: " "$TEST_TMP/manycand.err"; then
    ok "candidate list diagnostic is bounded for many candidates"
else
    bad "candidate list diagnostic is bounded for many candidates" "rc=$rc"
fi

# Pre-existing kept cycle: descendants of the cycle keep dependency-first order.
kept_cycle_in="arch${tab}x86_64
policy${tab}install
request${tab}a
installed${tab}y${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}y${tab}z
installed${tab}z${tab}0${tab}1.0${tab}1${tab}x86_64
idep${tab}z${tab}y
candidate${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/a${tab}ha${tab}ok
cdep${tab}a${tab}0${tab}1.0${tab}1${tab}x86_64${tab}b
candidate${tab}b${tab}0${tab}1.0${tab}1${tab}x86_64${tab}src/b${tab}hb${tab}ok
cdep${tab}b${tab}0${tab}1.0${tab}1${tab}x86_64${tab}y
"
plan_out=""
plan_rc=0
plan_out="$(printf '%s' "$kept_cycle_in" | "$RESOLVE" resolve 2>&1)" || plan_rc=$?
b_line="$(printf '%s\n' "$plan_out" | grep -n "^install${tab}b${tab}" | cut -d: -f1 | head -n 1)"
a_line="$(printf '%s\n' "$plan_out" | grep -n "^install${tab}a${tab}" | cut -d: -f1 | head -n 1)"
if [ "$plan_rc" -eq 0 ] && [ -n "$b_line" ] && [ -n "$a_line" ] && [ "$b_line" -lt "$a_line" ]; then
    ok "plan emits descendants of a kept cycle in dependency-first order"
else
    bad "plan descendants of kept cycle" "rc=$plan_rc out=$plan_out"
fi

# Installed-package health reports self-dependencies.
rm -rf "$TEST_TMP/selfdb"
mkdir -p "$TEST_TMP/selfdb/selfy"
printf 'name=selfy\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$TEST_TMP/selfdb/selfy/package"
printf 'selfy>=1.0-1\n' > "$TEST_TMP/selfdb/selfy/depends"
self_out=""
self_rc=0
self_out="$("$RESOLVE" check-installed "$TEST_TMP/selfdb" selfy 2>&1)" || self_rc=$?
if [ "$self_rc" -eq 1 ] && printf '%s\n' "$self_out" | grep -q "SELF_DEPENDENCY"; then
    ok "installed health check reports SELF_DEPENDENCY"
else
    bad "installed health check reports SELF_DEPENDENCY" "rc=$self_rc out=$self_out"
fi

# Builder accepts and canonicalizes unsorted constrained source dependencies.
udir="$TEST_TMP/unsorted"
mkdir -p "$udir/src/x/usr/bin" "$udir/src/.META" "$udir/out" "$udir/tmpdir"
printf 'payload\n' > "$udir/src/x/usr/bin/tool"
printf 'name=unsorted\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$udir/src/.META/package"
printf 'z>=1.0-1\na>=1.0-1\n' > "$udir/src/.META/depends"
rc=0
TMPDIR="$udir/tmpdir" bash "$REPO_ROOT/scripts/build-package.sh" \
    --source "$udir/src" --output "$udir/out" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$udir/out/unsorted-1.0-1-x86_64.spm.tar.xz" ] && \
   [ "$(tar -xOf "$udir/out/unsorted-1.0-1-x86_64.spm.tar.xz" ./.META/depends)" = "$(printf 'a>=1.0-1\nz>=1.0-1')" ] && \
   tar -xOf "$udir/out/unsorted-1.0-1-x86_64.spm.tar.xz" ./.META/package | grep -qx 'dependencies=a>=1.0-1,z>=1.0-1'; then
    ok "builder canonicalizes unsorted constrained .META/depends"
else
    bad "builder canonicalizes unsorted constrained .META/depends" "rc=$rc"
fi

# Non-regular .META/depends entries are rejected in source and archive paths.
nfdir="$TEST_TMP/nonfile"
mkdir -p "$nfdir/src/x/usr/bin" "$nfdir/src/.META/depends"
printf 'payload\n' > "$nfdir/src/x/usr/bin/tool"
printf 'name=nf\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' > "$nfdir/src/.META/package"
err=""
err="$(sh "$SPM_BIN" validate-source "$nfdir/src" 2>&1)" || true
if printf '%s\n' "$err" | grep -q "must be a regular file"; then
    ok "validate-source rejects non-file .META/depends entry"
else
    bad "validate-source rejects non-file .META/depends entry" "err=$err"
fi
python3 - "$TEST_TMP/dir-depends.spm.tar.xz" <<'PY'
import io, sys, tarfile, hashlib
buf = io.BytesIO()
pkg = "name=dirpkg\nversion=1.0\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n"
files_txt = "usr/\nusr/bin/\nusr/bin/dirpkg\n"
payload = b"x\n"
sha = hashlib.sha256(payload).hexdigest() + "  usr/bin/dirpkg\n"
with tarfile.open(fileobj=buf, mode="w:xz") as tf:
    for name, data in [("./.META/", None), ("./.META/package", pkg.encode()),
                        ("./.META/depends/", None), ("./.META/files", files_txt.encode()),
                        ("./.META/sha256", sha.encode()),
                        ("./x/", None), ("./x/usr/", None), ("./x/usr/bin/", None)]:
        ti = tarfile.TarInfo(name)
        if data is None:
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            tf.addfile(ti)
        else:
            ti.size = len(data)
            ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(data))
    ti = tarfile.TarInfo("./x/usr/bin/dirpkg")
    ti.size = len(payload)
    ti.mode = 0o755
    tf.addfile(ti, io.BytesIO(payload))
open(sys.argv[1], "wb").write(buf.getvalue())
PY
nfroot="$TEST_TMP/nonfile/root"
run_spm init --root "$nfroot" >/dev/null 2>&1 || bad "init nonfile root" "failed"
err=""
err="$(run_spm install "$TEST_TMP/dir-depends.spm.tar.xz" --root "$nfroot" 2>&1)" || true
if printf '%s\n' "$err" | grep -q "Archive .META/depends must be a regular file"; then
    ok "install rejects archive .META/depends directory entry"
else
    bad "install rejects archive .META/depends directory entry" "err=$err"
fi

# Install applies the private archive copy that was inspected, even if the
# original archive path is replaced after verification.
rdir="$TEST_TMP/race"
mkdir -p "$rdir"
mkpkg "$rdir/racepkg-1.0-1-x86_64.spm.tar.xz" racepkg 1.0 1 x86_64 false "race v1" ""
mkpkg "$rdir/racepkg-2.0-1-x86_64.spm.tar.xz" racepkg 2.0 1 x86_64 false "race v2" ""
cat > "$rdir/resolve-wrapper" <<EOF
#!/bin/sh
if [ "\$1" = "package-identity" ] && [ "\$2" = "1.0" ]; then
    count=0
    [ -f "$rdir/count" ] && count="\$(cat "$rdir/count")"
    count=\$((count + 1))
    printf '%s\n' "\$count" > "$rdir/count"
    if [ "\$count" -eq 2 ]; then
        cp -f "$rdir/racepkg-2.0-1-x86_64.spm.tar.xz" "$rdir/racepkg-1.0-1-x86_64.spm.tar.xz"
    fi
fi
exec "$RESOLVE" "\$@"
EOF
chmod +x "$rdir/resolve-wrapper"
raced_root="$rdir/root"
run_spm init --root "$raced_root" >/dev/null 2>&1 || bad "init race root" "failed"
rc=0
SPM_RESOLVE_HELPER="$rdir/resolve-wrapper" run_spm install \
    "$rdir/racepkg-1.0-1-x86_64.spm.tar.xz" --root "$raced_root" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$raced_root/var/lib/spm/installed/racepkg/version" 2>/dev/null)" = "1.0-1" ] && \
   [ "$(grep '^version=' "$raced_root/var/lib/spm/installed/racepkg/package" 2>/dev/null)" = "version=1.0" ] && \
   [ "$(tar -xOf "$rdir/racepkg-1.0-1-x86_64.spm.tar.xz" ./.META/package | grep '^version=')" = "version=2.0" ]; then
    ok "install uses the private archive copy that was inspected"
else
    bad "install uses the private archive copy" "rc=$rc version=$(cat "$raced_root/var/lib/spm/installed/racepkg/version" 2>/dev/null)"
fi

# Isolated unbuilt source tree: resolver fallback compilation succeeds, is
# reused, prefers a static build, and its temporary directory is removed after
# both success and early failure.
auto="$TEST_TMP/autotree"
mkdir -p "$auto/scripts" "$auto/packages/spm" "$auto/tmpdir" "$auto/root"
cp "$SPM_BIN" "$auto/scripts/spm"
cp "$REPO_ROOT/packages/spm/spm-resolve.c" "$auto/packages/spm/spm-resolve.c"
real_cc="$(command -v "${CC:-cc}")"
cat > "$auto/cc-log" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$auto/cc.log"
exec "$real_cc" "\$@"
EOF
chmod +x "$auto/cc-log"
rm -f "$auto/cc.log"
rc=0
SPM_RESOLVE_HELPER= SPM_RESOLVE= TMPDIR="$auto/tmpdir" CC="$auto/cc-log" \
    SPM_FSYNC_HELPER="$TEST_TMP/spm-fsync" \
    sh "$auto/scripts/spm" list --root "$auto/root" >/dev/null 2>&1 || rc=$?
auto_helper="$(awk '{ for (i=1;i<=NF;i++) if ($i=="-o") { print $(i+1); exit } }' "$auto/cc.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ -n "$auto_helper" ] && \
   grep -q -- '-static' "$auto/cc.log" && \
   [ ! -e "$auto_helper" ] && \
   [ -z "$(find "$auto/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
    ok "source-tree auto-built resolver is cleaned after successful run"
else
    bad "source-tree auto-built resolver cleanup (success)" "rc=$rc helper=$auto_helper log=$(cat "$auto/cc.log" 2>/dev/null)"
fi

printf 'name=badauto\nversion=bad!!\nrelease=1\narch=x86_64\ndescription=d\nbase=false\n' \
    > "$auto/bad.manifest"
mkdir -p "$auto/badsrc/x/usr/bin" "$auto/badsrc/.META"
printf 'payload\n' > "$auto/badsrc/x/usr/bin/tool"
cp "$auto/bad.manifest" "$auto/badsrc/.META/package"
: > "$auto/badsrc/.META/depends"
rm -f "$auto/cc.log"
rc=0
SPM_RESOLVE_HELPER= SPM_RESOLVE= TMPDIR="$auto/tmpdir" CC="$auto/cc-log" \
    sh "$auto/scripts/spm" validate-source "$auto/badsrc" >/dev/null 2>&1 || rc=$?
auto_helper="$(awk '{ for (i=1;i<=NF;i++) if ($i=="-o") { print $(i+1); exit } }' "$auto/cc.log" 2>/dev/null)"
if [ "$rc" -ne 0 ] && [ -n "$auto_helper" ] && \
   [ ! -e "$auto_helper" ] && \
   [ -z "$(find "$auto/tmpdir" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
    ok "source-tree auto-built resolver is cleaned after early failure"
else
    bad "source-tree auto-built resolver cleanup (early failure)" "rc=$rc helper=$auto_helper"
fi

printf '\nSPM dependency test summary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
