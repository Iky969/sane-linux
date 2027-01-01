#!/usr/bin/env bash
# scripts/test-sane-base.sh -- issue #124 sane-base manifest, meta-package,
# world root-only, persisted plan/upgrade/resume, adoption, downgrade,
# orphan classification, base-claim and publish-gate tests.
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SPM_BIN="$REPO_ROOT/scripts/spm"
TEST_TMP="$(mktemp -d /data/tmp/sane-base-test-XXXXXX 2>/dev/null || mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT INT TERM

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s: %s\n' "$1" "${2:-assertion failed}" >&2; }

CC="${CC:-cc}"
"$CC" -O2 -Wall -Wextra -Werror -std=c11 \
    "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$TEST_TMP/spm-resolve" || exit 1
"$CC" -O2 -Wall -Wextra -Werror -std=c11 \
    "$REPO_ROOT/packages/spm/spm-fsync.c" -o "$TEST_TMP/spm-fsync" || exit 1
export SPM_RESOLVE_HELPER="$TEST_TMP/spm-resolve"
export SPM_FSYNC_HELPER="$TEST_TMP/spm-fsync"

run_spm() { sh "$SPM_BIN" "$@"; }

# Crash hooks exist only in a generated test copy, never in production
# scripts/spm (the hook environment variables must be inert there).
SPM_CRASH_BIN="$TEST_TMP/spm-instrumented"
python3 "$REPO_ROOT/scripts/test-sane-base-instrument.py" --src "$SPM_BIN" \
    --out "$SPM_CRASH_BIN" >/dev/null || exit 1
run_spm_crash() { sh "$SPM_CRASH_BIN" "$@"; }

cat > "$TEST_TMP/mkpkg.py" <<'PYEOF'
import sys, os, io, tarfile, lzma, hashlib, json

out, name, version, release, arch, base, desc, deps_raw, pkgtype, generation = sys.argv[1:11]
payload = {}
if pkgtype != "meta" or os.environ.get("ALLOW_META_PAYLOAD") == "1":
    if os.environ.get("EMPTY_PAYLOAD") != "1":
        payload[f"usr/bin/{name}"] = f"{name} {version}-{release}\n"
extra = os.environ.get("EXTRA_PAYLOAD")
if extra:
    payload.update(json.loads(extra))
if os.environ.get("REMOVE_DEFAULT_PAYLOAD") == "1":
    payload.pop(f"usr/bin/{name}", None)

dirs = set()
for p in payload:
    parts = p.split('/')
    for i in range(1, len(parts)):
        dirs.add('/'.join(parts[:i]) + '/')
files_txt = "".join(p + "\n" for p in sorted(dirs | set(payload)))
sha_txt = "".join(
    f"{hashlib.sha256(v.encode() if isinstance(v, str) else v).hexdigest()}  {p}\n"
    for p, v in sorted(payload.items()))
if os.environ.get("BAD_SHA") == "1" and payload:
    first = sorted(payload)[0]
    sha_txt = f"{'0'*64}  {first}\n"
deps = [d for d in deps_raw.splitlines() if d.strip() != ""]
pkg_txt = f"name={name}\nversion={version}\nrelease={release}\narch={arch}\ndescription={desc}\n"
if pkgtype:
    pkg_txt += f"type={pkgtype}\n"
if generation:
    pkg_txt += f"generation={generation}\n"
if deps:
    pkg_txt += "dependencies=" + ",".join(deps) + "\n"
pkg_txt += f"base={base}\n"
depends_txt = "".join(d + "\n" for d in deps)
buf = io.BytesIO()
with lzma.open(buf, "wb", preset=6) as xz:
    with tarfile.open(fileobj=xz, mode="w") as tf:
        for n, c in [("./.META/package", pkg_txt), ("./.META/files", files_txt),
                      ("./.META/depends", depends_txt), ("./.META/sha256", sha_txt)]:
            b = c.encode()
            ti = tarfile.TarInfo(n); ti.size = len(b); ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
        ti = tarfile.TarInfo("./x"); ti.type = tarfile.DIRTYPE; ti.mode = 0o755
        tf.addfile(ti)
        for d in sorted(dirs):
            ti = tarfile.TarInfo("./x/" + d.rstrip('/')); ti.type = tarfile.DIRTYPE; ti.mode = 0o755
            tf.addfile(ti)
        for p, v in sorted(payload.items()):
            b = v.encode() if isinstance(v, str) else v
            ti = tarfile.TarInfo("./x/" + p); ti.size = len(b)
            if "bin/" in p:
                ti.mode = 0o755
            elif os.environ.get("SERVICE_0755") == "1" and p.startswith("usr/share/ninit/services/"):
                ti.mode = 0o755
            else:
                ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
with open(out, "wb") as f:
    f.write(buf.getvalue())
PYEOF
mkpkg() { python3 "$TEST_TMP/mkpkg.py" "$@"; }

make_gen1() {
    local dir="$1"
    mkdir -p "$dir"
    mkpkg "$dir/kernel-1.0-1-x86_64.spm.tar.xz" kernel 1.0 1 x86_64 false "kernel fixture" "" package ""
    mkpkg "$dir/libx-1.0-1-x86_64.spm.tar.xz" libx 1.0 1 x86_64 false "libx fixture" "" package ""
    mkpkg "$dir/appa-1.0-1-x86_64.spm.tar.xz" appa 1.0 1 x86_64 false "appa fixture" $'libx>=1.0-1' package ""
    mkpkg "$dir/appb-1.0-1-x86_64.spm.tar.xz" appb 1.0 1 x86_64 false "appb fixture" "" package ""
    mkpkg "$dir/leave1-1.0-1-x86_64.spm.tar.xz" leave1 1.0 1 x86_64 false "leave1 fixture" "" package ""
    mkpkg "$dir/leave2-1.0-1-x86_64.spm.tar.xz" leave2 1.0 1 x86_64 false "leave2 fixture" "" package ""
    mkpkg "$dir/leave3-1.0-1-x86_64.spm.tar.xz" leave3 1.0 1 x86_64 false "leave3 fixture" "" package ""
    mkpkg "$dir/allpkg-1.0-1-all.spm.tar.xz" allpkg 1.0 1 all false "allpkg fixture" "" package ""
    mkpkg "$dir/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true "sane-base fixture gen1" \
$'allpkg=1.0-1\nappa=1.0-1\nappb=1.0-1\nkernel=1.0-1\nleave1=1.0-1\nleave2=1.0-1\nleave3=1.0-1\nlibx=1.0-1' meta 1
}

make_gen2() {
    local dir="$1"
    mkdir -p "$dir"
    mkpkg "$dir/kernel-2.0-1-x86_64.spm.tar.xz" kernel 2.0 1 x86_64 false "kernel fixture" "" package ""
    mkpkg "$dir/libx-2.0-1-x86_64.spm.tar.xz" libx 2.0 1 x86_64 false "libx fixture" "" package ""
    mkpkg "$dir/liby-1.0-1-x86_64.spm.tar.xz" liby 1.0 1 x86_64 false "liby fixture" "" package ""
    mkpkg "$dir/appa-2.0-1-x86_64.spm.tar.xz" appa 2.0 1 x86_64 false "appa fixture" $'libx>=2.0-1' package ""
    mkpkg "$dir/allpkg-1.0-1-all.spm.tar.xz" allpkg 1.0 1 all false "allpkg fixture" "" package ""
    mkpkg "$dir/sane-base-2-1-x86_64.spm.tar.xz" sane-base 2 1 x86_64 true "sane-base fixture gen2" \
$'allpkg=1.0-1\nappa=2.0-1\nkernel=2.0-1\nlibx=2.0-1\nliby=1.0-1' meta 2
}

archives_of() {
    local dir="$1"
    local f
    for f in "$dir"/*.spm.tar.xz; do
        [ -f "$f" ] || continue
        printf '%s\n' "$f"
    done
}

install_gen() {
    local root="$1" dir="$2"
    local rc=0
    local f
    for f in "$dir"/*.spm.tar.xz; do
        [ -f "$f" ] || continue
        set -- "$@" "$f"
    done
    # shellcheck disable=SC2086
    run_spm --root "$root" upgrade "$@" > "$dir/upgrade.out" 2> "$dir/upgrade.err" || rc=$?
    return "$rc"
}

GEN1="$TEST_TMP/gen1"
GEN2="$TEST_TMP/gen2"
make_gen1 "$GEN1"
make_gen2 "$GEN2"

# -----------------------------------------------------------------------------
# 0. Snapshot selection: highest generation default and explicit --sane-base
# -----------------------------------------------------------------------------
snapmulti="$TEST_TMP/snapmulti"
mkdir -p "$snapmulti"
cp "$GEN1"/*.spm.tar.xz "$snapmulti/"
cp -f "$GEN2"/*.spm.tar.xz "$snapmulti/"
rc=0
run_spm snapshot-archives "$snapmulti" > "$TEST_TMP/snap-highest" 2> "$TEST_TMP/snap-highest.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(wc -l < "$TEST_TMP/snap-highest" | tr -d ' ')" -eq 6 ] && \
   grep -q 'kernel-2.0-1-x86_64.spm.tar.xz$' "$TEST_TMP/snap-highest" && \
   ! grep -q 'appb-' "$TEST_TMP/snap-highest" && \
   tail -n1 "$TEST_TMP/snap-highest" | grep -q 'sane-base-2-1-x86_64.spm.tar.xz$'; then
    ok "snapshot-archives selects the highest sane-base generation by default"
else
    bad "snapshot-archives selects the highest sane-base generation by default" "rc=$rc out=$(cat "$TEST_TMP/snap-highest" 2>/dev/null) err=$(cat "$TEST_TMP/snap-highest.err")"
fi
rc=0
run_spm snapshot-archives --sane-base "$snapmulti/sane-base-1-1-x86_64.spm.tar.xz" "$snapmulti" \
    > "$TEST_TMP/snap-older" 2> "$TEST_TMP/snap-older.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(wc -l < "$TEST_TMP/snap-older" | tr -d ' ')" -eq 9 ] && \
   grep -q 'appb-1.0-1-x86_64.spm.tar.xz$' "$TEST_TMP/snap-older" && \
   tail -n1 "$TEST_TMP/snap-older" | grep -q 'sane-base-1-1-x86_64.spm.tar.xz$'; then
    ok "snapshot-archives --sane-base selects an explicit older generation"
else
    bad "snapshot-archives --sane-base selects an explicit older generation" "rc=$rc out=$(cat "$TEST_TMP/snap-older" 2>/dev/null) err=$(cat "$TEST_TMP/snap-older.err")"
fi

# -----------------------------------------------------------------------------
# 1. Fresh planner install: meta payload, world root-only, rdeps/providers, reboot
# -----------------------------------------------------------------------------
root1="$TEST_TMP/root1"
mkdir -p "$root1"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
run_spm --root "$root1" upgrade "$@" > "$TEST_TMP/up1.out" 2> "$TEST_TMP/up1.err" || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$root1/var/lib/spm/installed/sane-base/package" ]; then
    ok "fresh sane-base generation installs through persisted planner"
else
    bad "fresh sane-base generation installs through persisted planner" "rc=$rc err=$(cat "$TEST_TMP/up1.err")"
fi
if [ "$(cat "$root1/var/lib/spm/world" 2>/dev/null)" = "sane-base" ]; then
    ok "fresh install world contains only sane-base"
else
    bad "fresh install world contains only sane-base" "world=$(cat "$root1/var/lib/spm/world" 2>/dev/null)"
fi
if [ -z "$(grep -F $'\tsane-base' "$root1/var/lib/spm/providers" 2>/dev/null || true)" ] && \
   grep -qx "$(printf 'libx\tsane-base')" "$root1/var/lib/spm/rdeps/libx" && \
   grep -qx "$(printf 'kernel\tsane-base')" "$root1/var/lib/spm/rdeps/kernel"; then
    ok "meta package leaves providers empty and populates rdeps from its depends"
else
    bad "meta package leaves providers empty and populates rdeps from its depends" "providers-head=$(head -5 "$root1/var/lib/spm/providers" 2>/dev/null)"
fi
if [ -f "$root1/usr/bin/allpkg" ] && [ -f "$root1/usr/bin/libx" ] && \
   grep -q "^kernel$(printf '\t')1.0-1" "$root1/var/lib/spm/reboot-required" 2>/dev/null; then
    ok "arch=all dependency accepted and reboot-required recorded for kernel"
else
    bad "arch=all dependency accepted and reboot-required recorded for kernel" "reboot=$(cat "$root1/var/lib/spm/reboot-required" 2>/dev/null)"
fi
if [ ! -d "$root1/var/lib/spm/plan" ] && \
   run_spm --root "$root1" status 2>/dev/null | grep -q '^Sane-base: 1-1 (generation 1)$'; then
    ok "plan is finalized and status reports sane-base generation 1"
else
    bad "plan is finalized and status reports sane-base generation 1" "$(run_spm --root "$root1" status 2>&1 | head -5)"
fi
rc=0
err="$(run_spm --root "$root1" remove appb 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'required by dependent package(s): sane-base'; then
    ok "remove member is blocked by installed sane-base constraint and names sane-base"
else
    bad "remove member is blocked by installed sane-base constraint and names sane-base" "rc=$rc err=$err"
fi

# -----------------------------------------------------------------------------
# 2. Preview is read-only and computes removed member classification
# -----------------------------------------------------------------------------
mkpkg "$TEST_TMP/consumer-1.0-1-x86_64.spm.tar.xz" consumer 1.0 1 x86_64 false "consumer fixture" $'leave2>=1.0-1' package ""
run_spm --root "$root1" world add leave1 >/dev/null 2>&1 || bad "world add leave1" "failed"
run_spm --root "$root1" install "$TEST_TMP/consumer-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || bad "install consumer" "failed"
if grep -qx 'consumer' "$root1/var/lib/spm/world" && grep -qx 'leave1' "$root1/var/lib/spm/world" && \
   grep -qx 'sane-base' "$root1/var/lib/spm/world"; then
    ok "explicit user world entries are preserved alongside sane-base"
else
    bad "explicit user world entries are preserved alongside sane-base" "world=$(cat "$root1/var/lib/spm/world")"
fi
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
run_spm --root "$root1" plan "$@" > "$TEST_TMP/plan2.out" 2> "$TEST_TMP/plan2.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'old: 1-1 (generation 1)' "$TEST_TMP/plan2.out" && \
   grep -q 'target: 2-1 (generation 2)' "$TEST_TMP/plan2.out" && \
   grep -q 'install   liby 1.0-1' "$TEST_TMP/plan2.out" && \
   grep -q 'leave3 1.0-1 -> orphan-candidate' "$TEST_TMP/plan2.out" && \
   grep -q 'leave1 1.0-1 -> retained' "$TEST_TMP/plan2.out" && \
   grep -q 'leave2 1.0-1 -> retained' "$TEST_TMP/plan2.out" && \
   [ ! -e "$root1/var/lib/spm/plan/state" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/kernel/version")" = "1.0-1" ]; then
    ok "spm plan preview is read-only and classifies removed members (world/dependent/orphan)"
else
    bad "spm plan preview is read-only and classifies removed members" "rc=$rc out=$(head -40 "$TEST_TMP/plan2.out") err=$(cat "$TEST_TMP/plan2.err")"
fi

# -----------------------------------------------------------------------------
# 3. Crash during upgrade -> mixed generation, pending guards -> resume
# -----------------------------------------------------------------------------
cat > "$TEST_TMP/index-gen2.json" <<'EOF'
{
"schema":2,
"channel":"stable",
"epoch":7,
"generation":42,
"sane_generation":2,
"expires":"2099-01-01T00:00:00Z",
"generated":"2026-12-31T00:00:00Z",
"packages":[
]
}
EOF
sed 's/"sane_generation":2/"sane_generation":99/' "$TEST_TMP/index-gen2.json" > "$TEST_TMP/index-bad.json"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
err="$(run_spm --root "$root1" plan --index "$TEST_TMP/index-bad.json" "$@" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'does not match target sane-base generation'; then
    ok "index sane_generation must match target sane-base generation"
else
    bad "index sane_generation must match target sane-base generation" "rc=$rc err=$err"
fi
# Collision with existing providers checked in section 9b; here use a valid
# paired index to verify persisted plan index identity.
touch "$root1/.spm-test-root"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
SPM_TEST_CRASH_AT=upgrade-after-libx SPM_TEST_CRASH_MODE=exit \
    run_spm_crash --root "$root1" upgrade --index "$TEST_TMP/index-gen2.json" "$@" > "$TEST_TMP/crash.out" 2> "$TEST_TMP/crash.err" || rc=$?
if [ "$rc" -eq 137 ] && [ -f "$root1/var/lib/spm/plan/state" ] && \
   grep -q '^phase=applying$' "$root1/var/lib/spm/plan/state" && \
   [ "$(cat "$root1/var/lib/spm/installed/libx/version")" = "2.0-1" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/sane-base/version")" = "1-1" ]; then
    ok "crash mid-upgrade leaves persisted target plan and old sane-base record"
else
    bad "crash mid-upgrade leaves persisted target plan and old sane-base record" "rc=$rc err=$(cat "$TEST_TMP/crash.err")"
fi
last_action="$(awk -F'\t' '{last=$2} END {print last}' "$root1/var/lib/spm/plan/actions.tsv" 2>/dev/null)"
if [ "$last_action" = "sane-base" ] && grep -q '^target_sane_base=2-1$' "$root1/var/lib/spm/plan/state" && \
   grep -q '^target_sane_generation=2$' "$root1/var/lib/spm/plan/state" && \
   grep -q '^index_epoch=7$' "$root1/var/lib/spm/plan/state" && \
   grep -q '^index_generation=42$' "$root1/var/lib/spm/plan/state" && \
   grep -q '^index_sane_generation=2$' "$root1/var/lib/spm/plan/state" && \
   [ -s "$root1/var/lib/spm/plan/target-closure.tsv" ]; then
    ok "persisted plan records target generation, closure and sane-base last"
else
    bad "persisted plan records target generation, closure and sane-base last" "last=$last_action state=$(cat "$root1/var/lib/spm/plan/state" 2>/dev/null)"
fi
st_out="$(run_spm --root "$root1" status 2>&1 || true)"
if printf '%s\n' "$st_out" | grep -q 'State: MIXED GENERATION' && \
   printf '%s\n' "$st_out" | grep -q 'target=2-1'; then
    ok "status reports MIXED GENERATION while a target plan is incomplete"
else
    bad "status reports MIXED GENERATION while a target plan is incomplete" "$st_out"
fi
rc=0
err="$(run_spm --root "$root1" install "$TEST_TMP/consumer-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'Unfinished upgrade plan'; then
    ok "unrelated install is refused while an upgrade plan is unfinished"
else
    bad "unrelated install is refused while an upgrade plan is unfinished" "rc=$rc err=$err"
fi
rc=0
err="$(run_spm --root "$root1" remove leave3 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'Unfinished upgrade plan'; then
    ok "unrelated remove is refused while an upgrade plan is unfinished"
else
    bad "unrelated remove is refused while an upgrade plan is unfinished" "rc=$rc err=$err"
fi
libx_id_before="$(stat -c '%i:%Y' "$root1/usr/bin/libx" 2>/dev/null || true)"
sleep 1
rc=0
run_spm --root "$root1" upgrade --resume > "$TEST_TMP/resume.out" 2> "$TEST_TMP/resume.err" || rc=$?
libx_id_after="$(stat -c '%i:%Y' "$root1/usr/bin/libx" 2>/dev/null || true)"
if [ "$rc" -eq 0 ] && [ "$libx_id_before" = "$libx_id_after" ] && \
   grep -q "already at target 2.0-1; skipping reinstall" "$TEST_TMP/resume.out" && \
   [ "$(cat "$root1/var/lib/spm/installed/sane-base/version")" = "2-1" ] && \
   [ ! -d "$root1/var/lib/spm/plan" ]; then
    ok "upgrade --resume converges to the saved target without reinstalling exact packages"
else
    bad "upgrade --resume converges to the saved target without reinstalling exact packages" "rc=$rc out=$(cat "$TEST_TMP/resume.out" 2>/dev/null | tail -30) err=$(cat "$TEST_TMP/resume.err")"
fi
if [ "$(cat "$root1/var/lib/spm/installed/kernel/version")" = "2.0-1" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/appa/version")" = "2.0-1" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/liby/version")" = "1.0-1" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/appb/version")" = "1.0-1" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/leave3/version")" = "1.0-1" ]; then
    ok "upgrade installs/upgrades target members and does not auto-remove old members"
else
    bad "upgrade installs/upgrades target members and does not auto-remove old members" "failed"
fi
if printf '%s\n' "$(cat "$root1/var/lib/spm/world")" | grep -qx 'leave1' && \
   printf '%s\n' "$(cat "$root1/var/lib/spm/world")" | grep -qx 'consumer' && \
   printf '%s\n' "$(cat "$root1/var/lib/spm/world")" | grep -qx 'sane-base'; then
    ok "upgrade preserves existing user world entries"
else
    bad "upgrade preserves existing user world entries" "world=$(cat "$root1/var/lib/spm/world")"
fi
orphan_out="$(run_spm --root "$root1" world report 2>&1 || true)"
orphan_lines="$(printf '%s\n' "$orphan_out" | awk '/^Orphan candidates:/ { f = 1; next } f')"
if printf '%s\n' "$orphan_lines" | grep -q '^  appb$' && \
   printf '%s\n' "$orphan_lines" | grep -q '^  leave3$' && \
   ! printf '%s\n' "$orphan_lines" | grep -q '^  leave1$' && \
   ! printf '%s\n' "$orphan_lines" | grep -q '^  leave2$' && \
   ! printf '%s\n' "$orphan_lines" | grep -q '^  consumer$'; then
    ok "orphan candidates exclude world roots, needed packages and target closure"
else
    bad "orphan candidates exclude world roots, needed packages and target closure" "$orphan_out"
fi
# Reboot-required persistence: same boot id keeps it; new boot id without
# marker keeps it; new boot id plus marker clears it.
rb_out="$(run_spm --root "$root1" status 2>&1 || true)"
if printf '%s\n' "$rb_out" | grep -q 'kernel 2.0-1' && \
   printf '%s\n' "$rb_out" | grep -q 'Reboot required:'; then
    ok "reboot-required is persisted for a changed boot/runtime member"
else
    bad "reboot-required is persisted for a changed boot/runtime member" "$rb_out"
fi
mkdir -p "$root1/proc/sys/kernel/random" "$root1/run"
printf 'new-boot-id\n' > "$root1/proc/sys/kernel/random/boot_id"
rb_out2="$(run_spm --root "$root1" status 2>&1 || true)"
if [ -f "$root1/var/lib/spm/reboot-required" ] && \
   printf '%s\n' "$rb_out2" | grep -q 'boot success marker'; then
    ok "reboot-required is retained after boot-id change without boot success marker"
else
    bad "reboot-required is retained after boot-id change without boot success marker" "$rb_out2"
fi
printf 'ok\n' > "$root1/run/sane-boot-success"
rb_out3="$(run_spm --root "$root1" status 2>&1 || true)"
if [ ! -f "$root1/var/lib/spm/reboot-required" ] && \
   printf '%s\n' "$rb_out3" | grep -q 'Reboot required: no'; then
    ok "reboot-required clears only after boot-id change and boot success marker"
else
    bad "reboot-required clears only after boot-id change and boot success marker" "$rb_out3"
fi
# Explicit world cleanup mechanism.
run_spm --root "$root1" world remove leave1 >/dev/null 2>&1 || bad "world remove" "failed"
if ! grep -qx 'leave1' "$root1/var/lib/spm/world" && [ -f "$root1/usr/bin/leave1" ] && \
   run_spm --root "$root1" world report 2>&1 | grep -q '^  leave1$'; then
    ok "spm world remove preserves the installed file and exposes an orphan candidate"
else
    bad "spm world remove preserves the installed file and exposes an orphan candidate" "$(cat "$root1/var/lib/spm/world")"
fi

# -----------------------------------------------------------------------------
# 4. Fresh spm install path is root-only for sane-base closure and preserves world
# -----------------------------------------------------------------------------
rootB="$TEST_TMP/rootB"
run_spm --root "$rootB" init >/dev/null 2>&1 || bad "init rootB" "failed"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
run_spm --root "$rootB" install "$@" > "$TEST_TMP/instB.out" 2> "$TEST_TMP/instB.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$rootB/var/lib/spm/world" 2>/dev/null)" = "sane-base" ] && \
   [ -f "$rootB/var/lib/spm/installed/appb/package" ]; then
    ok "multi-archive spm install of sane-base snapshot adds only sane-base to world"
else
    bad "multi-archive spm install of sane-base snapshot adds only sane-base to world" "rc=$rc world=$(cat "$rootB/var/lib/spm/world" 2>/dev/null) err=$(cat "$TEST_TMP/instB.err")"
fi
rootC="$TEST_TMP/rootC"
run_spm --root "$rootC" init >/dev/null 2>&1 || bad "init rootC" "failed"
printf 'leave3\n' > "$rootC/var/lib/spm/world"
rc=0
run_spm --root "$rootC" install "$@" > "$TEST_TMP/instC.out" 2> "$TEST_TMP/instC.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'leave3' "$rootC/var/lib/spm/world" && \
   grep -qx 'sane-base' "$rootC/var/lib/spm/world" && \
   grep -q "Existing explicit world entry 'leave3'" "$TEST_TMP/instC.err" && \
   [ "$(wc -l < "$rootC/var/lib/spm/world" | tr -d ' ')" -eq 2 ]; then
    ok "sane-base install preserves existing explicit world entries and reports them"
else
    bad "sane-base install preserves existing explicit world entries and reports them" "rc=$rc world=$(cat "$rootC/var/lib/spm/world" 2>/dev/null) err=$(cat "$TEST_TMP/instC.err")"
fi
rc=0
run_spm --root "$rootB" remove --force sane-base > "$TEST_TMP/frem.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$rootB/var/lib/spm/installed/sane-base" ] && \
   [ -d "$rootB/var/lib/spm/installed/appb" ] && [ -f "$rootB/usr/bin/appb" ]; then
    ok "force remove sane-base removes only the meta-package without cascading"
else
    bad "force remove sane-base removes only the meta-package without cascading" "rc=$rc out=$(cat "$TEST_TMP/frem.out")"
fi

# -----------------------------------------------------------------------------
# 5. Adoption of existing exact root: keep all members, install only meta, keep world
# -----------------------------------------------------------------------------
rootD="$TEST_TMP/rootD"
run_spm --root "$rootD" init >/dev/null 2>&1 || bad "init rootD" "failed"
set --
for f in "$GEN1"/*.spm.tar.xz; do
    case "${f##*/}" in sane-base-*) continue ;; esac
    set -- "$@" "$f"
done
run_spm --root "$rootD" install "$@" > "$TEST_TMP/rootD-install.out" 2>&1 || \
    bad "install rootD components" "$(tail -20 "$TEST_TMP/rootD-install.out")"
appa_before="$(stat -c '%i:%Y' "$rootD/usr/bin/appa" 2>/dev/null || true)"
world_before="$(LC_ALL=C sort "$rootD/var/lib/spm/world")"
rc=0
adopt_dup_err="$(run_spm --root "$rootD" upgrade "$GEN1"/sane-base-1-1-x86_64.spm.tar.xz "$GEN1"/sane-base-1-1-x86_64.spm.tar.xz "$@" 2>&1 >/dev/null)" || rc=$?
# The command above intentionally duplicates sane-base to prove duplicate input
# rejection; then run the real adoption below.
if [ "$rc" -ne 0 ] && printf '%s\n' "$adopt_dup_err" | grep -q 'exactly one sane-base archive'; then
    ok "duplicate archive names in a sane-base snapshot are rejected"
else
    bad "duplicate archive names in a sane-base snapshot are rejected" "rc=$rc err=$adopt_dup_err"
fi
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
run_spm --root "$rootD" upgrade "$@" > "$TEST_TMP/adopt.out" 2> "$TEST_TMP/adopt.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(stat -c '%i:%Y' "$rootD/usr/bin/appa" 2>/dev/null || true)" = "$appa_before" ] && \
   grep -q "keep" "$TEST_TMP/adopt.out" && \
   [ "$(cat "$rootD/var/lib/spm/world")" = "$(printf '%s\nsane-base' "$world_before")" ] && \
   grep -q "Existing explicit world entry" "$TEST_TMP/adopt.err" && \
   [ -f "$rootD/var/lib/spm/installed/sane-base/package" ]; then
    ok "adoption keeps exact members, installs only sane-base and does not prune world"
else
    bad "adoption keeps exact members, installs only sane-base and does not prune world" "rc=$rc world=$(cat "$rootD/var/lib/spm/world" 2>/dev/null) err=$(cat "$TEST_TMP/adopt.err") out=$(head -40 "$TEST_TMP/adopt.out")"
fi

# -----------------------------------------------------------------------------
# 6. Downgrade requires explicit --allow-downgrade
# -----------------------------------------------------------------------------
rootE="$TEST_TMP/rootE"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
run_spm --root "$rootE" upgrade "$@" >/dev/null 2>&1 || bad "install gen2 rootE" "failed"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
err="$(run_spm --root "$rootE" upgrade "$@" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'requires --allow-downgrade' && \
   [ "$(cat "$rootE/var/lib/spm/installed/kernel/version")" = "2.0-1" ]; then
    ok "target generation downgrade rejected without --allow-downgrade"
else
    bad "target generation downgrade rejected without --allow-downgrade" "rc=$rc err=$err"
fi
rc=0
run_spm --root "$rootE" --allow-downgrade upgrade "$@" > "$TEST_TMP/down.out" 2> "$TEST_TMP/down.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$rootE/var/lib/spm/installed/kernel/version")" = "1.0-1" ] && \
   [ "$(cat "$rootE/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ -f "$rootE/usr/bin/liby" ]; then
    ok "explicit --allow-downgrade restores target generation without auto-removing old members"
else
    bad "explicit --allow-downgrade restores target generation without auto-removing old members" "rc=$rc err=$(cat "$TEST_TMP/down.err")"
fi

# -----------------------------------------------------------------------------
# 7. #108 self-upgrade gates for spm, busybox, musl and ninit
# -----------------------------------------------------------------------------
for gated in spm busybox musl ninit; do
    gdir="$TEST_TMP/gate-$gated"
    mkdir -p "$gdir/g1" "$gdir/g2"
    mkpkg "$gdir/g1/$gated-1.0-1-x86_64.spm.tar.xz" "$gated" 1.0 1 x86_64 true "$gated fixture" "" package ""
    mkpkg "$gdir/g1/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true "gen1" "$gated=1.0-1" meta 1
    mkpkg "$gdir/g2/$gated-2.0-1-x86_64.spm.tar.xz" "$gated" 2.0 1 x86_64 true "$gated fixture" "" package ""
    mkpkg "$gdir/g2/sane-base-2-1-x86_64.spm.tar.xz" sane-base 2 1 x86_64 true "gen2" "$gated=2.0-1" meta 2
    groot="$gdir/root"
    set --
    for f in "$gdir/g1"/*.spm.tar.xz; do set -- "$@" "$f"; done
    run_spm --root "$groot" upgrade "$@" >/dev/null 2>&1 || bad "#108 baseline $gated" "failed"
    set --
    for f in "$gdir/g2"/*.spm.tar.xz; do set -- "$@" "$f"; done
    rc=0
    err="$(run_spm --root "$groot" upgrade "$@" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'blocked by #108' && \
       [ "$(cat "$groot/var/lib/spm/installed/$gated/version")" = "1.0-1" ]; then
        ok "self-upgrade gate #108 blocks $gated upgrade"
    else
        bad "self-upgrade gate #108 blocks $gated upgrade" "rc=$rc err=$err"
    fi
done

# ---------------------------------------------------------------------------
# 8. base=true unowned-file claim is strict; base=false cannot claim; owned never overwritten
# ---------------------------------------------------------------------------
claim_dir="$TEST_TMP/claim"
mkdir -p "$claim_dir"
EMPTY_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/bin/claimfile":"exact\n"}' \
    mkpkg "$claim_dir/claimer-1.0-1-x86_64.spm.tar.xz" claimer 1.0 1 x86_64 true "claimer" "" package ""
EMPTY_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/bin/claimfile":"exact\n"}' \
    mkpkg "$claim_dir/nonclaimer-1.0-1-x86_64.spm.tar.xz" nonclaimer 1.0 1 x86_64 false "nonclaimer" "" package ""
EMPTY_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/bin/claimfile":"owned\n"}' \
    mkpkg "$claim_dir/owner-1.0-1-x86_64.spm.tar.xz" owner 1.0 1 x86_64 false "owner" "" package ""
claim_ok="$TEST_TMP/claim-ok"
mkdir -p "$claim_ok/usr/bin"
printf 'exact\n' > "$claim_ok/usr/bin/claimfile"; chmod 0755 "$claim_ok/usr/bin/claimfile"
rc=0
run_spm --root "$claim_ok" install "$claim_dir/claimer-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$claim_ok/usr/bin/claimfile")" = "exact" ] && \
   grep -qx "$(printf '/usr/bin/claimfile\tclaimer')" "$claim_ok/var/lib/spm/providers"; then
    ok "base=true may claim a matching unowned pre-existing file and records providers"
else
    bad "base=true may claim a matching unowned pre-existing file and records providers" "rc=$rc"
fi
claim_bad="$TEST_TMP/claim-bad"
mkdir -p "$claim_bad/usr/bin"
printf 'different\n' > "$claim_bad/usr/bin/claimfile"; chmod 0755 "$claim_bad/usr/bin/claimfile"
rc=0
err="$(run_spm --root "$claim_bad" install "$claim_dir/claimer-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'content/hash mismatch' && \
   [ "$(cat "$claim_bad/usr/bin/claimfile")" = "different" ] && \
   [ ! -d "$claim_bad/var/lib/spm/installed/claimer" ]; then
    ok "base=true cannot claim a differing unowned file (content unchanged)"
else
    bad "base=true cannot claim a differing unowned file (content unchanged)" "rc=$rc err=$err"
fi
claim_mode="$TEST_TMP/claim-mode"
mkdir -p "$claim_mode/usr/bin"
printf 'exact\n' > "$claim_mode/usr/bin/claimfile"; chmod 0644 "$claim_mode/usr/bin/claimfile"
rc=0
err="$(run_spm --root "$claim_mode" install "$claim_dir/claimer-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'mode mismatch' && \
   [ "$(stat -c '%a' "$claim_mode/usr/bin/claimfile")" = "644" ] && \
   [ ! -d "$claim_mode/var/lib/spm/installed/claimer" ]; then
    ok "base=true cannot claim an unowned file with different mode"
else
    bad "base=true cannot claim an unowned file with different mode" "rc=$rc err=$err"
fi
claim_nonbase="$TEST_TMP/claim-nonbase"
mkdir -p "$claim_nonbase/usr/bin"
printf 'exact\n' > "$claim_nonbase/usr/bin/claimfile"; chmod 0755 "$claim_nonbase/usr/bin/claimfile"
rc=0
err="$(run_spm --root "$claim_nonbase" install "$claim_dir/nonclaimer-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'unowned' && \
   [ ! -d "$claim_nonbase/var/lib/spm/installed/nonclaimer" ]; then
    ok "base=false cannot claim an unowned pre-existing file"
else
    bad "base=false cannot claim an unowned pre-existing file" "rc=$rc err=$err"
fi
claim_owned="$TEST_TMP/claim-owned"
run_spm --root "$claim_owned" install "$claim_dir/owner-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || bad "install owner" "failed"
rc=0
err="$(run_spm --root "$claim_owned" install "$claim_dir/claimer-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q "already owned by package 'owner'" && \
   [ "$(cat "$claim_owned/usr/bin/claimfile")" = "owned" ]; then
    ok "base=true never overwrites a file owned by another package"
else
    bad "base=true never overwrites a file owned by another package" "rc=$rc err=$err"
fi

# -----------------------------------------------------------------------------
# 8b. Explicit install of an already-installed package records world intent.
# -----------------------------------------------------------------------------
rootW="$TEST_TMP/rootW"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
run_spm --root "$rootW" upgrade "$@" >/dev/null 2>&1 || bad "install rootW gen1" "failed"
# Re-planning the same exact generation keeps all dependency members and must
# keep world root-only.
rc=0
run_spm --root "$rootW" upgrade "$@" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$rootW/var/lib/spm/world" 2>/dev/null)" = "sane-base" ]; then
    ok "dependency-only keep actions do not enter world"
else
    bad "dependency-only keep actions do not enter world" "rc=$rc world=$(cat "$rootW/var/lib/spm/world" 2>/dev/null)"
fi
rc=0
keep_out="$(run_spm --root "$rootW" install "$GEN1/libx-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$keep_out" | grep -q "already installed; keeping it" && \
   grep -qx 'libx' "$rootW/var/lib/spm/world" && \
   grep -qx 'sane-base' "$rootW/var/lib/spm/world"; then
    ok "explicitly installing an already-installed package records it as a world root"
else
    bad "explicitly installing an already-installed package records it as a world root" "rc=$rc out=$keep_out world=$(cat "$rootW/var/lib/spm/world" 2>/dev/null)"
fi

# -----------------------------------------------------------------------------
# 8c. Live destination/base-claim and file-vs-directory preflight before plan
# -----------------------------------------------------------------------------
pre_dir="$TEST_TMP/preflight"
mkdir -p "$pre_dir"
mkpkg "$pre_dir/aaa-1.0-1-x86_64.spm.tar.xz" aaa 1.0 1 x86_64 false "aaa" "" package ""
mkpkg "$pre_dir/bbb-1.0-1-x86_64.spm.tar.xz" bbb 1.0 1 x86_64 true "bbb" $'aaa>=1.0-1' package ""
mkpkg "$pre_dir/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true "preflight" $'aaa=1.0-1\nbbb=1.0-1' meta 1
root_pre="$TEST_TMP/rootPre"
run_spm --root "$root_pre" init >/dev/null 2>&1 || bad "init rootPre" "failed"
mkdir -p "$root_pre/usr/bin"
printf 'different\n' > "$root_pre/usr/bin/bbb"
chmod 0755 "$root_pre/usr/bin/bbb"
rc=0
err="$(run_spm --root "$root_pre" upgrade "$pre_dir"/aaa-1.0-1-x86_64.spm.tar.xz \
    "$pre_dir"/bbb-1.0-1-x86_64.spm.tar.xz \
    "$pre_dir"/sane-base-1-1-x86_64.spm.tar.xz 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'content/hash mismatch' && \
   [ ! -d "$root_pre/var/lib/spm/installed/aaa" ] && \
   [ ! -d "$root_pre/var/lib/spm/plan" ] && \
   [ "$(cat "$root_pre/usr/bin/bbb")" = "different" ]; then
    ok "planner preflights base-claim mismatches before activating any plan member"
else
    bad "planner preflights base-claim mismatches before activating any plan member" "rc=$rc err=$err"
fi
# Same check for a file-versus-directory conflict across target members.
fd_dir="$TEST_TMP/fdconflict"
mkdir -p "$fd_dir"
EMPTY_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/share/node":"node file\n"}' \
    mkpkg "$fd_dir/aaa-1.0-1-x86_64.spm.tar.xz" aaa 1.0 1 x86_64 false "aaa" "" package ""
EMPTY_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/share/node/item":"child file\n"}' \
    mkpkg "$fd_dir/bbb-1.0-1-x86_64.spm.tar.xz" bbb 1.0 1 x86_64 false "bbb" "" package ""
mkpkg "$fd_dir/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true "fd" $'aaa=1.0-1\nbbb=1.0-1' meta 1
root_fd="$TEST_TMP/rootFd"
run_spm --root "$root_fd" init >/dev/null 2>&1 || bad "init rootFd" "failed"
rc=0
err="$(run_spm --root "$root_fd" upgrade "$fd_dir"/aaa-1.0-1-x86_64.spm.tar.xz \
    "$fd_dir"/bbb-1.0-1-x86_64.spm.tar.xz \
    "$fd_dir"/sane-base-1-1-x86_64.spm.tar.xz 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'file/directory conflict' && \
   [ ! -d "$root_fd/var/lib/spm/installed/aaa" ] && \
   [ ! -d "$root_fd/var/lib/spm/plan" ] && \
   [ ! -e "$root_fd/usr/share/node" ]; then
    ok "planner rejects file-versus-directory conflicts before activating the plan"
else
    bad "planner rejects file-versus-directory conflicts before activating the plan" "rc=$rc err=$err"
fi

# Service snippets are normalized to 0644 before base-claim mode comparisons
# during live preflight, matching the apply path.
svc_dir="$TEST_TMP/svcpreflight"
mkdir -p "$svc_dir"
SERVICE_0755=1 REMOVE_DEFAULT_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/share/ninit/services/demo.service":"demo:once:/bin/true\n"}' \
    mkpkg "$svc_dir/svcpkg-1.0-1-x86_64.spm.tar.xz" svcpkg 1.0 1 x86_64 true "svcpkg" "" package ""
mkpkg "$svc_dir/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true "svc preflight" $'svcpkg=1.0-1' meta 1
root_svc="$TEST_TMP/rootSvc"
mkdir -p "$root_svc/usr/share/ninit/services"
printf 'demo:once:/bin/true\n' > "$root_svc/usr/share/ninit/services/demo.service"
chmod 0644 "$root_svc/usr/share/ninit/services/demo.service"
rc=0
err="$(run_spm --root "$root_svc" upgrade "$svc_dir"/svcpkg-1.0-1-x86_64.spm.tar.xz \
    "$svc_dir"/sane-base-1-1-x86_64.spm.tar.xz 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$root_svc/var/lib/spm/installed/svcpkg/package" ] && \
   [ "$(stat -c '%a' "$root_svc/usr/share/ninit/services/demo.service")" = "644" ]; then
    ok "planner preflight normalizes service snippet modes before base-claim comparison"
else
    bad "planner preflight normalizes service snippet modes before base-claim comparison" "rc=$rc err=$err"
fi

# -----------------------------------------------------------------------------
# 9. Meta-package negative cases: empty regular package and non-empty meta payload
# -----------------------------------------------------------------------------
EMPTY_PAYLOAD=1 mkpkg "$TEST_TMP/regempty-1.0-1-x86_64.spm.tar.xz" regempty 1.0 1 x86_64 false "empty regular" "" package ""
rc=0
err="$(run_spm --root "$TEST_TMP/meta-neg" install "$TEST_TMP/regempty-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'files is empty' && \
   [ ! -d "$TEST_TMP/meta-neg/var/lib/spm/installed/regempty" ]; then
    ok "regular package with empty payload is rejected"
else
    bad "regular package with empty payload is rejected" "rc=$rc err=$err"
fi
ALLOW_META_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/bin/badmeta":"x\n"}' \
    mkpkg "$TEST_TMP/badmeta-1.0-1-x86_64.spm.tar.xz" badmeta 1.0 1 x86_64 false "bad meta" "" meta ""
rc=0
err="$(run_spm --root "$TEST_TMP/meta-neg" install "$TEST_TMP/badmeta-1.0-1-x86_64.spm.tar.xz" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'type=meta' && \
   [ ! -d "$TEST_TMP/meta-neg/var/lib/spm/installed/badmeta" ]; then
    ok "meta package with non-empty payload is rejected"
else
    bad "meta package with non-empty payload is rejected" "rc=$rc err=$err"
fi

# -----------------------------------------------------------------------------
# 9b. Crash after the sane-base record, planner collision preflight, meta recovery
# -----------------------------------------------------------------------------
rootF="$TEST_TMP/rootF"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
run_spm --root "$rootF" upgrade "$@" >/dev/null 2>&1 || bad "install rootF gen1" "failed"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
touch "$rootF/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=upgrade-after-sane-base SPM_TEST_CRASH_MODE=exit \
    run_spm_crash --root "$rootF" upgrade "$@" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 137 ] && [ "$(cat "$rootF/var/lib/spm/installed/sane-base/version")" = "2-1" ] && \
   [ -f "$rootF/var/lib/spm/plan/state" ] && \
   run_spm --root "$rootF" status 2>&1 | grep -q 'applying target generation'; then
    ok "crash after sane-base record is recognized as unfinalized target"
else
    bad "crash after sane-base record is recognized as unfinalized target" "rc=$rc state=$(cat "$rootF/var/lib/spm/plan/state" 2>/dev/null)"
fi
rc=0
run_spm --root "$rootF" upgrade > "$TEST_TMP/resumeF.out" 2> "$TEST_TMP/resumeF.err" || rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$rootF/var/lib/spm/plan" ] && \
   grep -q "Unfinished upgrade plan detected" "$TEST_TMP/resumeF.err" && \
   grep -q "already at target 2-1; skipping reinstall" "$TEST_TMP/resumeF.out" && \
   [ "$(cat "$rootF/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    ok "resume after sane-base record finalizes idempotently"
else
    bad "resume after sane-base record finalizes idempotently" "rc=$rc out=$(cat "$TEST_TMP/resumeF.out" 2>/dev/null) err=$(cat "$TEST_TMP/resumeF.err")"
fi

# A successful reboot clears reboot notices for an unfinished plan; resuming
# and finalizing that plan must not recreate a second reboot notice.
rootRF="$TEST_TMP/rootRF"
mkdir -p "$rootRF/proc/sys/kernel/random" "$rootRF/run"
printf 'old-boot-id\n' > "$rootRF/proc/sys/kernel/random/boot_id"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
run_spm --root "$rootRF" upgrade "$@" >/dev/null 2>&1 || bad "install rootRF gen1" "failed"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
touch "$rootRF/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=upgrade-after-sane-base SPM_TEST_CRASH_MODE=exit \
    run_spm_crash --root "$rootRF" upgrade "$@" >/dev/null 2>&1 || rc=$?
printf 'new-boot-id\n' > "$rootRF/proc/sys/kernel/random/boot_id"
printf 'ok\n' > "$rootRF/run/sane-boot-success"
run_spm --root "$rootRF" status > "$TEST_TMP/rootRF-status.out" 2>&1 || true
cleared_before_resume=1
[ ! -f "$rootRF/var/lib/spm/reboot-required" ] || cleared_before_resume=0
rc2=0
run_spm --root "$rootRF" upgrade --resume > "$TEST_TMP/rootRF-resume.out" 2> "$TEST_TMP/rootRF-resume.err" || rc2=$?
after_status="$(run_spm --root "$rootRF" status 2>&1 || true)"
if [ "$rc" -eq 137 ] && [ "$cleared_before_resume" -eq 1 ] && [ "$rc2" -eq 0 ] && \
   [ ! -f "$rootRF/var/lib/spm/reboot-required" ] && \
   [ ! -d "$rootRF/var/lib/spm/plan" ] && \
   printf '%s\n' "$after_status" | grep -q 'Reboot required: no'; then
    ok "finalizing an interrupted plan does not recreate reboot-required cleared by boot success"
else
    bad "finalizing an interrupted plan does not recreate reboot-required cleared by boot success" \
        "crash_rc=$rc cleared=$cleared_before_resume resume_rc=$rc2 status=$after_status out=$(cat "$TEST_TMP/rootRF-resume.out" 2>/dev/null)"
fi

# File-ownership collision against an unrelated installed package fails during
# planning, before any mutation.
rootG="$TEST_TMP/rootG"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
run_spm --root "$rootG" upgrade "$@" >/dev/null 2>&1 || bad "install rootG gen1" "failed"
REMOVE_DEFAULT_PAYLOAD=1 EXTRA_PAYLOAD='{"usr/bin/liby":"taken\n"}' \
    mkpkg "$TEST_TMP/taker-1.0-1-x86_64.spm.tar.xz" taker 1.0 1 x86_64 false "taker" "" package ""
run_spm --root "$rootG" install "$TEST_TMP/taker-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || \
    bad "install taker" "failed"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
err="$(run_spm --root "$rootG" upgrade "$@" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'file collision' && \
   [ "$(cat "$rootG/var/lib/spm/installed/kernel/version")" = "1.0-1" ] && \
   [ ! -d "$rootG/var/lib/spm/plan" ]; then
    ok "planner rejects file-ownership collision before any mutation"
else
    bad "planner rejects file-ownership collision before any mutation" "rc=$rc err=$err"
fi

# Meta package journal rollback through the normal recovery path.
mkpkg "$TEST_TMP/metatest-1.0-1-x86_64.spm.tar.xz" metatest 1.0 1 x86_64 false "meta test" "" meta ""
rootM="$TEST_TMP/rootM"
mkdir -p "$rootM"
touch "$rootM/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=exit \
    run_spm_crash --root "$rootM" install "$TEST_TMP/metatest-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || rc=$?
rc2=0
run_spm --root "$rootM" recover > "$TEST_TMP/recoverM.out" 2>&1 || rc2=$?
if [ "$rc" -eq 137 ] && [ "$rc2" -eq 0 ] && \
   [ ! -d "$rootM/var/lib/spm/installed/metatest" ] && \
   [ ! -s "$rootM/var/lib/spm/providers" ] && \
   [ ! -s "$rootM/var/lib/spm/world" ]; then
    ok "crash during meta install is rolled back by recovery with no residue"
else
    bad "crash during meta install is rolled back by recovery with no residue" "crash_rc=$rc recover_rc=$rc2 out=$(cat "$TEST_TMP/recoverM.out" 2>/dev/null)"
fi

# build-package.sh supports a real type=meta package with an empty x/ payload.
metasrc="$TEST_TMP/metasrc"
mkdir -p "$metasrc/.META" "$metasrc/x"
printf 'name=metabuild\nversion=1.0\nrelease=1\narch=x86_64\ndescription=meta build test\ntype=meta\nbase=false\n' \
    > "$metasrc/.META/package"
rc=0
bash "$REPO_ROOT/scripts/build-package.sh" --source "$metasrc" --output "$TEST_TMP/metaout" \
    > "$TEST_TMP/metabuild.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$TEST_TMP/metaout/metabuild-1.0-1-x86_64.spm.tar.xz" ] && \
   [ -z "$(tar -xOf "$TEST_TMP/metaout/metabuild-1.0-1-x86_64.spm.tar.xz" ./.META/files)" ] && \
   [ -z "$(tar -xOf "$TEST_TMP/metaout/metabuild-1.0-1-x86_64.spm.tar.xz" ./.META/sha256)" ] && \
   tar -xOf "$TEST_TMP/metaout/metabuild-1.0-1-x86_64.spm.tar.xz" ./.META/package | grep -qx 'type=meta'; then
    ok "build-package.sh builds type=meta package with empty payload"
else
    bad "build-package.sh builds type=meta package with empty payload" "rc=$rc out=$(tail -20 "$TEST_TMP/metabuild.out")"
fi

# -----------------------------------------------------------------------------
# 9c. Preview purity, abort, pre-activation payload validation, closure
#     completeness and reboot-intent replay
# -----------------------------------------------------------------------------
# spm plan must not run mutating recovery: after an interrupted install it
# refuses instead of restoring the interrupted package behind the caller's back.
mkpkg "$TEST_TMP/interrupted-1.0-1-x86_64.spm.tar.xz" interrupted 1.0 1 x86_64 false "interrupted" "" package ""
rootP="$TEST_TMP/rootP"
mkdir -p "$rootP"
touch "$rootP/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=kill \
    run_spm_crash --root "$rootP" install "$TEST_TMP/interrupted-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || rc=$?
pending_count=0
for d in "$rootP/var/lib/spm/staging"/tx-*; do
    [ -d "$d" ] && pending_count=$((pending_count + 1))
done
interrupted_before="$(cat "$rootP/usr/bin/interrupted" 2>/dev/null || true)"
staging_before="$(find "$rootP/var/lib/spm/staging" -mindepth 1 -print 2>/dev/null | LC_ALL=C sort)"
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
plan_err="$(run_spm --root "$rootP" plan "$@" 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -ne 0 ] && [ "$pending_count" -ge 1 ] && \
   printf '%s\n' "$plan_err" | grep -q 'unfinished spm transaction' && \
   [ ! -d "$rootP/var/lib/spm/installed/interrupted" ] && \
   [ -f "$rootP/usr/bin/interrupted" ] && \
   [ "$(cat "$rootP/usr/bin/interrupted" 2>/dev/null || true)" = "$interrupted_before" ] && \
   [ "$(find "$rootP/var/lib/spm/staging" -mindepth 1 -print 2>/dev/null | LC_ALL=C sort)" = "$staging_before" ]; then
    ok "spm plan refuses pending transactions instead of running recovery"
else
    bad "spm plan refuses pending transactions instead of running recovery" "rc=$rc pending=$pending_count err=$plan_err"
fi
rc2=0
run_spm --root "$rootP" recover > "$TEST_TMP/recoverP.out" 2>&1 || rc2=$?
[ "$rc2" -eq 0 ] || bad "recover clears pending transactions for rootP" "$(cat "$TEST_TMP/recoverP.out")"

# upgrade --abort: allowed in phase planned, refused once actions may have
# committed, and absent plans report cleanly.
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
abort_err="$(run_spm --root "$rootP" upgrade --abort 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$abort_err" | grep -q 'No pending upgrade plan to abort'; then
    ok "upgrade --abort reports cleanly without a plan"
else
    bad "upgrade --abort reports cleanly without a plan" "rc=$rc err=$abort_err"
fi
set --
for f in "$GEN1"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
run_spm --root "$rootP" plan "$@" >/dev/null 2>&1 || bad "plan rootP gen1" "failed"
run_spm --root "$rootP" upgrade "$@" >/dev/null 2>&1 || bad "upgrade rootP gen1" "failed"
set --
for f in "$GEN2"/*.spm.tar.xz; do set -- "$@" "$f"; done
run_spm --root "$rootP" plan "$@" >/dev/null 2>&1 || bad "plan rootP gen2" "failed"
# Crash between persisting the plan (phase=planned) and the first apply step.
rc=0
SPM_TEST_CRASH_AT=upgrade-planned SPM_TEST_CRASH_MODE=exit \
    run_spm_crash --root "$rootP" upgrade "$@" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 137 ] && [ -f "$rootP/var/lib/spm/plan/state" ] && \
   grep -q '^phase=planned$' "$rootP/var/lib/spm/plan/state"; then
    :
else
    bad "crash before apply leaves a planned plan" "rc=$rc state=$(cat "$rootP/var/lib/spm/plan/state" 2>/dev/null)"
fi
rc=0
abort_err="$(run_spm --root "$rootP" upgrade --abort 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$rootP/var/lib/spm/plan" ] && \
   printf '%s\n' "$abort_err" | grep -q 'aborted before any action was committed'; then
    ok "upgrade --abort discards a plan in phase planned"
else
    bad "upgrade --abort discards a plan in phase planned" "rc=$rc err=$abort_err"
fi
rc=0
SPM_TEST_CRASH_AT=upgrade-after-libx SPM_TEST_CRASH_MODE=exit \
    run_spm_crash --root "$rootP" upgrade "$@" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 137 ] || bad "crash mid-upgrade rootP" "rc=$rc"
rc=0
abort_err="$(run_spm --root "$rootP" upgrade --abort 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$abort_err" | grep -q "Cannot abort an upgrade plan in phase 'applying'" && \
   [ -f "$rootP/var/lib/spm/plan/state" ]; then
    ok "upgrade --abort is refused once actions may have committed"
else
    bad "upgrade --abort is refused once actions may have committed" "rc=$rc err=$abort_err"
fi
run_spm --root "$rootP" upgrade --resume >/dev/null 2>&1 || bad "resume rootP" "failed"

# A corrupted payload is rejected during planning, before any plan is persisted.
cp "$GEN2/kernel-2.0-1-x86_64.spm.tar.xz" "$TEST_TMP/corrupt-kernel.spm.tar.xz"
python3 - "$TEST_TMP/corrupt-kernel.spm.tar.xz" <<'PYEOF'
import sys, io, tarfile, lzma, hashlib
path = sys.argv[1]
with lzma.open(path, "rb") as xz:
    raw = xz.read()
buf = io.BytesIO(raw)
tf = tarfile.open(fileobj=buf, mode="r:")
entries = []
for m in tf:
    if m.name == "./x/usr/bin/kernel":
        m2 = tarfile.TarInfo(m.name)
        m2.size = 6
        entries.append((m2, b"evil\n" + b"x" * 10))
    else:
        entries.append((m, tf.extractfile(m).read() if m.isreg() else None))
out = io.BytesIO()
with lzma.open(out, "wb", preset=6) as xz:
    with tarfile.open(fileobj=xz, mode="w") as w:
        for meta, data in entries:
            if data is None:
                w.addfile(meta)
            else:
                w.addfile(meta, io.BytesIO(data))
open(path, "wb").write(out.getvalue())
PYEOF
set --
for f in "$GEN2"/*.spm.tar.xz; do
    case "${f##*/}" in kernel-*) continue ;; esac
    set -- "$@" "$f"
done
set -- "$@" "$TEST_TMP/corrupt-kernel.spm.tar.xz"
rootC2="$TEST_TMP/rootC2"
run_spm --root "$rootC2" upgrade "$GEN1"/*.spm.tar.xz >/dev/null 2>&1 || bad "install rootC2 gen1" "failed"
rc=0
corrupt_err="$(run_spm --root "$rootC2" upgrade "$@" 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$corrupt_err" | grep -q 'Target archive payload failed verification' && \
   [ ! -d "$rootC2/var/lib/spm/plan" ] && \
   [ "$(cat "$rootC2/var/lib/spm/installed/kernel/version" 2>/dev/null)" = "1.0-1" ]; then
    ok "corrupt target payload is rejected before plan activation"
else
    bad "corrupt target payload is rejected before plan activation" "rc=$rc err=$corrupt_err"
fi

# Closure completeness: a member depending on an unpinned package is rejected.
incomplete_dir="$TEST_TMP/incomplete"
mkdir -p "$incomplete_dir"
mkpkg "$incomplete_dir/lonely-1.0-1-x86_64.spm.tar.xz" lonely 1.0 1 x86_64 false "lonely" $'ghost>=1.0-1' package ""
mkpkg "$incomplete_dir/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true "incomplete" $'lonely=1.0-1' meta 1
rootI="$TEST_TMP/rootI"
run_spm --root "$rootI" init >/dev/null 2>&1 || bad "init rootI" "failed"
set --
for f in "$incomplete_dir"/*.spm.tar.xz; do set -- "$@" "$f"; done
rc=0
incomplete_err="$(run_spm --root "$rootI" plan "$@" 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$incomplete_err" | grep -q "requires 'ghost' but it is not pinned"; then
    ok "planner rejects a target closure with unpinned dependencies"
else
    bad "planner rejects a target closure with unpinned dependencies" "rc=$rc err=$incomplete_err"
fi

# Reboot intent survives a crash at the commit sentinel: recovery keeps the
# committed install and records reboot-required from the persisted intent.
rootR="$TEST_TMP/rootR"
run_spm --root "$rootR" init >/dev/null 2>&1 || bad "init rootR" "failed"
touch "$rootR/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=commit-sentinel SPM_TEST_CRASH_MODE=kill \
    run_spm_crash --root "$rootR" install "$GEN1/kernel-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || rc=$?
rc2=0
run_spm --root "$rootR" recover > "$TEST_TMP/recoverR.out" 2>&1 || rc2=$?
if [ "$rc" -eq 137 ] && [ "$rc2" -eq 0 ] && \
   [ "$(cat "$rootR/var/lib/spm/installed/kernel/version" 2>/dev/null)" = "1.0-1" ] && \
   grep -q "^kernel$(printf '\t')1.0-1" "$rootR/var/lib/spm/reboot-required" 2>/dev/null; then
    ok "reboot intent is replayed by recovery after a commit-sentinel crash"
else
    bad "reboot intent is replayed by recovery after a commit-sentinel crash" \
        "crash_rc=$rc recover_rc=$rc2 reboot=$(cat "$rootR/var/lib/spm/reboot-required" 2>/dev/null)"
fi

# If reboot-required recording fails during recovery, the committed staging
# tree (the only copy of .reboot-intent) is retained for a later retry.
rootR2="$TEST_TMP/rootR2"
run_spm --root "$rootR2" init >/dev/null 2>&1 || bad "init rootR2" "failed"
touch "$rootR2/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=commit-sentinel SPM_TEST_CRASH_MODE=kill \
    run_spm_crash --root "$rootR2" install "$GEN1/kernel-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || rc=$?
mkdir -p "$rootR2/var/lib/spm/reboot-required"
rc2=0
run_spm --root "$rootR2" recover > "$TEST_TMP/recoverR2a.out" 2>&1 || rc2=$?
intent_left="$(find "$rootR2/var/lib/spm/staging" -name '.reboot-intent' 2>/dev/null | head -n1)"
if [ "$rc" -eq 137 ] && [ "$rc2" -ne 0 ] && [ -n "$intent_left" ] && \
   [ "$(cat "$rootR2/var/lib/spm/installed/kernel/version" 2>/dev/null)" = "1.0-1" ]; then
    ok "failed reboot-required replay retains the committed staging intent"
else
    bad "failed reboot-required replay retains the committed staging intent" \
        "crash_rc=$rc recover_rc=$rc2 intent=$intent_left out=$(cat "$TEST_TMP/recoverR2a.out" 2>/dev/null)"
fi
rm -rf "$rootR2/var/lib/spm/reboot-required"
rc3=0
run_spm --root "$rootR2" recover > "$TEST_TMP/recoverR2b.out" 2>&1 || rc3=$?
if [ "$rc3" -eq 0 ] && \
   grep -q "^kernel$(printf '\t')1.0-1" "$rootR2/var/lib/spm/reboot-required" 2>/dev/null && \
   [ -z "$(find "$rootR2/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    ok "recovery retries the retained reboot intent and cleans staging"
else
    bad "recovery retries the retained reboot intent and cleans staging" \
        "recover_rc=$rc3 out=$(cat "$TEST_TMP/recoverR2b.out" 2>/dev/null) reboot=$(cat "$rootR2/var/lib/spm/reboot-required" 2>/dev/null)"
fi

# Plain install/remove also retain staging when post-commit reboot-required
# recording fails, instead of deleting the intent during cleanup.
rootQ="$TEST_TMP/rootQ"
run_spm --root "$rootQ" init >/dev/null 2>&1 || bad "init rootQ" "failed"
mkdir -p "$rootQ/var/lib/spm/reboot-required"
rc=0
run_spm --root "$rootQ" install "$GEN1/kernel-1.0-1-x86_64.spm.tar.xz" > "$TEST_TMP/instQ.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   [ "$(cat "$rootQ/var/lib/spm/installed/kernel/version" 2>/dev/null)" = "1.0-1" ] && \
   [ -n "$(find "$rootQ/var/lib/spm/staging" -name '.reboot-intent' 2>/dev/null | head -n1)" ]; then
    ok "plain install retains committed staging when reboot-required cannot be recorded"
else
    bad "plain install retains committed staging when reboot-required cannot be recorded" "rc=$rc out=$(cat "$TEST_TMP/instQ.out")"
fi
rm -rf "$rootQ/var/lib/spm/reboot-required"
run_spm --root "$rootQ" recover >/dev/null 2>&1 || bad "recover rootQ" "failed"
# Standalone kernel package removal with a failing reboot-required path.
rootQ2="$TEST_TMP/rootQ2"
run_spm --root "$rootQ2" init >/dev/null 2>&1 || bad "init rootQ2" "failed"
run_spm --root "$rootQ2" install "$GEN1/kernel-1.0-1-x86_64.spm.tar.xz" >/dev/null 2>&1 || bad "install rootQ2 kernel" "failed"
rm -f "$rootQ2/var/lib/spm/reboot-required"
mkdir -p "$rootQ2/var/lib/spm/reboot-required"
rc=0
run_spm --root "$rootQ2" remove kernel > "$TEST_TMP/remQ2.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ ! -d "$rootQ2/var/lib/spm/installed/kernel" ] && \
   [ -n "$(find "$rootQ2/var/lib/spm/staging" -name '.reboot-intent' 2>/dev/null | head -n1)" ]; then
    ok "removal retains committed staging when reboot-required cannot be recorded"
else
    bad "removal retains committed staging when reboot-required cannot be recorded" "rc=$rc out=$(cat "$TEST_TMP/remQ2.out")"
fi
rm -rf "$rootQ2/var/lib/spm/reboot-required"
run_spm --root "$rootQ2" recover >/dev/null 2>&1 || bad "recover rootQ2" "failed"

# -----------------------------------------------------------------------------
# 10. Manifest generator: closure, provenance, stale output and validation failures
# -----------------------------------------------------------------------------
gpack="$TEST_TMP/genpack"
gout="$TEST_TMP/genout"
mkdir -p "$gpack"
mkpkg "$gpack/lib-1.0-1-x86_64.spm.tar.xz" lib 1.0 1 x86_64 false "lib" "" package ""
mkpkg "$gpack/app-1.0-1-x86_64.spm.tar.xz" app 1.0 1 x86_64 false "app" "lib>=1.0-1" package ""
mkpkg "$gpack/extra-1.0-1-all.spm.tar.xz" extra 1.0 1 all false "extra" "" package ""
mkpkg "$gpack/newdep-1.0-1-x86_64.spm.tar.xz" newdep 1.0 1 x86_64 false "newdep" "" package ""
cat > "$TEST_TMP/gmanifest" <<'EOF'
generation=1
arch=x86_64
member|app|1.0-1|shell-core|app reason
member|extra|1.0-1|network-download|extra reason
EOF
rc=0
bash "$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$gpack" --manifest "$TEST_TMP/gmanifest" --out "$gout" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'app=1.0-1' "$gout/depends" && \
   grep -qx 'lib=1.0-1' "$gout/depends" && grep -qx 'extra=1.0-1' "$gout/depends" && \
   grep -qF "$(printf 'direct\tapp\t1.0-1\tshell-core\tapp reason')" "$gout/closure" && \
   grep -qF "$(printf 'transitive\tlib\t1.0-1\tvia=app')" "$gout/closure" && \
   bash "$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$gpack" --manifest "$TEST_TMP/gmanifest" --out "$gout" --check >/dev/null 2>&1; then
    ok "sane-base generator emits flattened exact closure and direct/transitive provenance"
else
    bad "sane-base generator emits flattened exact closure and direct/transitive provenance" "rc=$rc closure=$(cat "$gout/closure" 2>/dev/null)"
fi
rc=0
printf '\n' >> "$gout/package"
err="$(bash "$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$gpack" --manifest "$TEST_TMP/gmanifest" --out "$gout" --check 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'stale generated metadata'; then
    ok "sane-base generator --check rejects stale generated metadata"
else
    bad "sane-base generator --check rejects stale generated metadata" "rc=$rc err=$err"
fi
# Restore generated output for the remaining baseline comparisons; a restore
# failure must fail the run instead of silently comparing stale output.
bash "$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$gpack" --manifest "$TEST_TMP/gmanifest" --out "$gout" >/dev/null 2>&1 || \
    { bad "sane-base generator baseline restore" "regeneration failed"; }
gen_expect_fail() {
    local label="$1" manifest_content="$2" pattern="$3" dir="${4:-$gpack}" out_dir="${5:-$TEST_TMP/genout-bad}"
    printf '%s\n' "$manifest_content" > "$TEST_TMP/badmanifest"
    local rc=0 out=""
    out="$(bash "$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$dir" --manifest "$TEST_TMP/badmanifest" --out "$out_dir" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "$pattern"; then
        ok "sane-base generator rejects $label"
    else
        bad "sane-base generator rejects $label" "rc=$rc out=$out"
    fi
}
gen_expect_fail "duplicate member" $'generation=1\narch=x86_64\nmember|app|1.0-1|shell-core|r1\nmember|app|1.0-1|shell-core|r2' 'duplicate member'
gen_expect_fail "unknown package" $'generation=1\narch=x86_64\nmember|ghost|1.0-1|shell-core|r' 'not available'
gen_expect_fail "missing exact version" $'generation=1\narch=x86_64\nmember|app|2.0-1|shell-core|r' 'not available'
gen_expect_fail "member without reason" $'generation=1\narch=x86_64\nmember|app|1.0-1|shell-core|' 'missing reason'
gen_expect_fail "extra empty manifest field" $'generation=1\narch=x86_64\nmember|app|1.0-1|shell-core|app reason|' '5 fields'
gcyc="$TEST_TMP/gencycle"
mkdir -p "$gcyc"
mkpkg "$gcyc/cyca-1.0-1-x86_64.spm.tar.xz" cyca 1.0 1 x86_64 false "cyca" "cycb" package ""
mkpkg "$gcyc/cycb-1.0-1-x86_64.spm.tar.xz" cycb 1.0 1 x86_64 false "cycb" "cyca" package ""
gen_expect_fail "cycle" $'generation=1\narch=x86_64\nmember|cyca|1.0-1|boot|r' 'closure resolution failed' "$gcyc"
garm="$TEST_TMP/genarm"
mkdir -p "$garm"
mkpkg "$garm/armpkg-1.0-1-arm64.spm.tar.xz" armpkg 1.0 1 arm64 false "arm" "" package ""
gen_expect_fail "arch mismatch" $'generation=1\narch=x86_64\nmember|armpkg|1.0-1|boot|r' 'invalid arch' "$garm"
gen_expect_fail "duplicate generation after empty value" $'generation=\ngeneration=1\narch=x86_64\nmember|app|1.0-1|shell-core|r' 'duplicate generation'
gen_expect_fail "duplicate arch after empty value" $'generation=1\narch=\narch=x86_64\nmember|app|1.0-1|shell-core|r' 'duplicate arch'
g_link_parent="$TEST_TMP/gen-link-parent"
g_link_real="$TEST_TMP/gen-link-real"
mkdir -p "$g_link_parent" "$g_link_real/sub"
ln -s "$g_link_real/sub" "$g_link_parent/out"
rc=0
err="$(bash "$REPO_ROOT/scripts/sane-base-gen.sh" --packages "$gpack" --manifest "$TEST_TMP/gmanifest" --out "$g_link_parent/out" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$err" | grep -q 'must not be a symlink' && \
   [ ! -e "$g_link_real/x" ] && [ ! -e "$g_link_parent/x" ]; then
    ok "sane-base generator rejects a symlinked output before creating directories"
else
    bad "sane-base generator rejects a symlinked output before creating directories" "rc=$rc err=$err"
fi
# Closure change without bumping generation.
gen_expect_fail "closure change without generation bump" \
$'generation=1\narch=x86_64\nmember|app|1.0-1|shell-core|app reason\nmember|extra|1.0-1|network-download|extra reason\nmember|newdep|1.0-1|runtime|new reason' \
'closure changed without a generation bump' "$gpack" "$gout"

# Repo fixture itself must be in sync when a built local snapshot is present.
if [ -d "$REPO_ROOT/distro/packages" ] && ls "$REPO_ROOT/distro/packages"/*.spm.tar.xz >/dev/null 2>&1; then
    if bash "$REPO_ROOT/scripts/sane-base-gen.sh" --check >/dev/null 2>&1; then
        ok "repository sane-base metadata matches manifest and local snapshot"
    else
        bad "repository sane-base metadata matches manifest and local snapshot" "sane-base-gen --check failed"
    fi
    bb_archive="$(sh "$SPM_BIN" snapshot-archives "$REPO_ROOT/distro/packages" 2>/dev/null | grep '/busybox-' | head -n1 || true)"
    mkdir -p "$TEST_TMP/bbcheck"
    if [ -n "$bb_archive" ] && \
       tar -xOf "$bb_archive" ./x/bin/busybox > "$TEST_TMP/bbcheck/busybox" 2>/dev/null && \
       chmod +x "$TEST_TMP/bbcheck/busybox" && \
       "$TEST_TMP/bbcheck/busybox" --list 2>/dev/null | grep -qx flock; then
        ok "local snapshot BusyBox includes the flock applet required by SPM"
    else
        bad "local snapshot BusyBox includes the flock applet required by SPM" "archive=$bb_archive"
    fi
else
    bad "repository snapshot check requires built distro/packages" \
        "run: bash scripts/test-sane-base-setup.sh (or make sane-base-test-setup)"
fi

printf '\nSane-base test summary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
