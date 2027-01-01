#!/usr/bin/env bash
# scripts/test-sane-base-selfupgrade.sh
#
# Role-based self-upgrade fixture reuse (test.txt "Dipakai ulang untuk
# self-upgrade"). Dummy packages stand in for:
#   role-spm   : the executable that performs the upgrade
#   role-shell : the interpreter that runs scripts
#   role-libc  : the library used by the new executable
# Later (#108) the dummies are replaced by real spm, BusyBox and musl and the
# same matrix runs again. Assertions:
#   - old process keeps running from the old inode
#   - a process invoked at every crash phase never executes a half-written
#     binary (always a complete old or new version)
#   - a new invocation after commit uses the new version
#   - the pinned helpers do not change in the middle of a transaction
#   - new shell and libc pass smoke tests before the generation is complete
set -u

SANE_BASE_SUITE_NAME="Sane-base self-upgrade role suite"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

section() { printf '\n---- %s ----\n' "$1"; }

printf 'NOTE: role-spm/role-shell/role-libc are DUMMY fixture packages.\n'
printf '      This suite proves the self-upgrade harness/matrix is ready; it does\n'
printf '      NOT prove that real spm, BusyBox or musl are safe to replace.\n'
printf '      #108 remains open and its upgrade gate must still block those names.\n'

kill_tree() {
    local parent="$1" child
    for child in $(pgrep -P "$parent" 2>/dev/null || true); do
        kill_tree "$child"
    done
    kill -KILL "$parent" 2>/dev/null || true
}

ROLE_DIR="$SB_TMP/role-fixture"
ROLE_SPEC="$ROLE_DIR/spec.json"
python3 - "$ROLE_DIR" <<'PYEOF' || { echo "cannot build role fixture" >&2; exit 1; }
import hashlib
import io
import json
import lzma
import os
import sys
import tarfile

out_dir = sys.argv[1]
MTIME = 1700000000


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def build_pkg(name, version, release, depends, payload, ptype="package",
               base="false", generation=None, description=None):
    full = f"{version}-{release}"
    if description is None:
        description = f"{name} role fixture {full}"
    dirs = set()
    for p in payload:
        parts = p.split("/")
        for i in range(1, len(parts)):
            dirs.add("/".join(parts[:i]) + "/")
    files = {}
    for p, (mode, data) in payload.items():
        if isinstance(data, str):
            data = data.encode()
        files[p] = {"type": "file", "mode": f"{mode:o}",
                     "sha256": sha256(data), "size": len(data)}
    manifest_entries = sorted(list(dirs) + list(files.keys()))

    files_txt = "".join(e + "\n" for e in manifest_entries)
    sha_txt = "".join(f"{files[p]['sha256']}  {p}\n" for p in sorted(files))
    depends_txt = "".join(d + "\n" for d in depends)
    pkg_lines = [
        f"name={name}", f"version={version}", f"release={release}",
        "arch=x86_64", f"description={description}", f"type={ptype}",
    ]
    if generation is not None:
        pkg_lines.append(f"generation={generation}")
    if depends:
        pkg_lines.append("dependencies=" + ",".join(depends))
    pkg_lines.append(f"base={base}")
    pkg_txt = "\n".join(pkg_lines) + "\n"

    archive_name = f"{name}-{version}-{release}-x86_64.spm.tar.xz"
    buf = io.BytesIO()
    with lzma.open(buf, "wb", preset=6) as xz:
        with tarfile.open(fileobj=xz, mode="w", format=tarfile.GNU_FORMAT) as tf:
            def add_meta(path, text):
                b = text.encode()
                ti = tarfile.TarInfo(path)
                ti.size = len(b); ti.mode = 0o644; ti.mtime = MTIME
                tf.addfile(ti, io.BytesIO(b))
            add_meta("./.META/package", pkg_txt)
            add_meta("./.META/files", files_txt)
            add_meta("./.META/depends", depends_txt)
            add_meta("./.META/sha256", sha_txt)
            ti = tarfile.TarInfo("./x")
            ti.type = tarfile.DIRTYPE; ti.mode = 0o755; ti.mtime = MTIME
            tf.addfile(ti)
            for d in sorted(dirs):
                ti = tarfile.TarInfo("./x/" + d.rstrip("/"))
                ti.type = tarfile.DIRTYPE; ti.mode = 0o755; ti.mtime = MTIME
                tf.addfile(ti)
            for p in sorted(payload):
                mode, data = payload[p]
                if isinstance(data, str):
                    data = data.encode()
                ti = tarfile.TarInfo("./x/" + p)
                ti.size = len(data); ti.mode = mode; ti.mtime = MTIME
                tf.addfile(ti, io.BytesIO(data))
    data = buf.getvalue()
    with open(os.path.join(out_dir, archive_name), "wb") as f:
        f.write(data)
    return {
        "name": name, "version": version, "release": release,
        "full": full, "epoch": "0", "arch": "x86_64", "type": ptype,
        "base": base, "depends": list(depends), "description": description,
        "generation": generation, "archive": archive_name,
        "archive_sha256": sha256(data),
        "files": files, "dirs": sorted(dirs),
        "executables": [p for p in sorted(files)
                         if p.startswith("usr/bin/") and files[p]["mode"] == "755"
                         and not p.endswith("-smoke")],
    }


def role_spm(full):
    return (
        "#!/bin/sh\n"
        f'VERSION="role-spm {full}"\n'
        'case "${1:-}" in\n'
        '  --daemon)\n'
        '    echo "role-spm-daemon start $VERSION pid=$$ inode=$(stat -c "%i" "$0" 2>/dev/null)"\n'
        '    exec sleep 300\n'
        '    ;;\n'
        '  --inode)\n'
        '    stat -c "%i" "$0"\n'
        '    ;;\n'
        '  *)\n'
        '    echo "$VERSION"\n'
        '    ;;\n'
        'esac\n')


def role_shell(full):
    return (
        "#!/bin/sh\n"
        f'VERSION="role-shell {full}"\n'
        'if [ "${1:-}" = "-c" ]; then\n'
        '    shift\n'
        '    exec /bin/sh -c "$*"\n'
        'fi\n'
        'echo "$VERSION"\n')


def role_libc_smoke(full):
    return (
        "#!/bin/sh\n"
        'lib="$(dirname "$0")/../lib/role-libc.so.1"\n'
        'ver="$(cat "$lib" 2>/dev/null)"\n'
        'echo "role-libc-smoke: $ver"\n')


os.makedirs(out_dir, exist_ok=True)
spec = {"fixture_version": 1, "generations": {}, "packages": {}}

GENERATIONS = {
    "1": {
        "role-libc": "1-1", "role-shell": "1-1", "role-spm": "1-1",
    },
    "2": {
        "role-libc": "2-1", "role-shell": "2-1", "role-spm": "2-1",
    },
}

for gen_s, members in GENERATIONS.items():
    ver = gen_s
    for name, full in sorted(members.items()):
        version = full.split("-")[0]
        release = full.split("-")[1]
        if name == "role-spm":
            payload = {"usr/bin/role-spm": (0o755, role_spm(full))}
        elif name == "role-shell":
            payload = {"usr/bin/role-shell": (0o755, role_shell(full))}
        else:
            payload = {
                "usr/bin/role-libc-smoke": (0o755, role_libc_smoke(full)),
                "usr/lib/role-libc.so.1": (0o644, f"role-libc {full}\n"),
            }
        entry = build_pkg(name, version, release, [], payload)
        spec["packages"].setdefault(name, {})[full] = entry
    pins = [f"{n}={members[n]}" for n in sorted(members)]
    sb_entry = build_pkg("sane-base", gen_s, "1", pins, {},
                          ptype="meta", base="true", generation=gen_s,
                          description=f"S.A.N.E sane-base generation {gen_s} role closure")
    spec["packages"].setdefault("sane-base", {})[f"{gen_s}-1"] = sb_entry
    gen_archives = [spec["packages"][n][v]["archive"] for n, v in sorted(members.items())]
    gen_archives.append(sb_entry["archive"])
    spec["generations"][gen_s] = {
        "generation": int(gen_s), "sane_base": f"{gen_s}-1",
        "members": dict(sorted(members.items())),
        "archives": sorted(gen_archives),
    }

with open(os.path.join(out_dir, "spec.json"), "w") as f:
    json.dump(spec, f, indent=1, sort_keys=True)
    f.write("\n")

# Also build real gate-name fixtures (spm/busybox/musl/ninit) to prove that
# the production #108 guard still blocks replacing those real components; the
# dummy role matrix above is only harness readiness.
role_out_dir = out_dir
for gated in ("spm", "busybox", "musl", "ninit"):
    for gen_s, gver in (("1", "1.0"), ("2", "2.0")):
        gdir = os.path.join(role_out_dir, "gate", gated, f"gen{gen_s}")
        os.makedirs(gdir, exist_ok=True)
        out_dir = gdir
        build_pkg(gated, gver, "1", [],
                  {f"usr/share/gate-{gated}/payload": (0o644, f"{gated} {gver}-1\n")})
        build_pkg("sane-base", gen_s, "1", [f"{gated}={gver}-1"], {},
                  ptype="meta", base="true", generation=gen_s,
                  description=f"S.A.N.E sane-base generation {gen_s} {gated} gate fixture")
PYEOF

role_g1="$ROLE_DIR/gen1"
role_g2="$ROLE_DIR/gen2"
mkdir -p "$role_g1" "$role_g2"
cp "$ROLE_DIR"/role-libc-1-1-x86_64.spm.tar.xz "$ROLE_DIR"/role-shell-1-1-x86_64.spm.tar.xz \
   "$ROLE_DIR"/role-spm-1-1-x86_64.spm.tar.xz "$ROLE_DIR"/sane-base-1-1-x86_64.spm.tar.xz "$role_g1/"
cp "$ROLE_DIR"/role-libc-2-1-x86_64.spm.tar.xz "$ROLE_DIR"/role-shell-2-1-x86_64.spm.tar.xz \
   "$ROLE_DIR"/role-spm-2-1-x86_64.spm.tar.xz "$ROLE_DIR"/sane-base-2-1-x86_64.spm.tar.xz "$role_g2/"
mapfile -t r_g1 < <(ls "$role_g1"/*.spm.tar.xz | LC_ALL=C sort)
mapfile -t r_g2 < <(ls "$role_g2"/*.spm.tar.xz | LC_ALL=C sort)

SB_ORACLE_SPEC="$ROLE_SPEC"
role_oracle() {
    python3 "$SANE_BASE_HARNESS" oracle \
        --root "$1" --spec "$ROLE_SPEC" \
        --resolve-helper "$SPM_RESOLVE_HELPER" \
        --fsync-helper "$SPM_FSYNC_HELPER" \
        --spm "$SPM_BIN" --check-status \
        "${@:2}"
}

role_oracle_check() {
    local label="$1"
    shift
    local out rc=0
    out="$(role_oracle "$@" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        sb_ok "$label"
    else
        sb_bad "$label" "$(printf '%s\n' "$out" | tail -n 20)"
    fi
}

# -----------------------------------------------------------------------------
# 1. Install G1 role fixture and smoke test
# -----------------------------------------------------------------------------
section "1. Role fixture generation 1"
root="$SB_TMP/role-root"
rc=0
sb_spm --root "$root" upgrade "${r_g1[@]}" > "$SB_TMP/role-g1.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ]; then
    sb_ok "role fixture generation 1 installs"
else
    sb_bad "role fixture generation 1 installs" "rc=$rc out=$(tail -5 "$SB_TMP/role-g1.out")"
fi
role_oracle_check "oracle passes on role fixture generation 1" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
smoke_spm="$("$root/usr/bin/role-spm" 2>&1 || true)"
smoke_shell="$("$root/usr/bin/role-shell" -c 'echo shell-smoke-ok' 2>&1 || true)"
smoke_libc="$("$root/usr/bin/role-libc-smoke" 2>&1 || true)"
if [ "$smoke_spm" = "role-spm 1-1" ] && [ "$smoke_shell" = "shell-smoke-ok" ] && \
   [ "$smoke_libc" = "role-libc-smoke: role-libc 1-1" ]; then
    sb_ok "role-spm, role-shell and role-libc smoke tests pass at generation 1"
else
    sb_bad "role-spm, role-shell and role-libc smoke tests pass at generation 1" \
        "spm=$smoke_spm shell=$smoke_shell libc=$smoke_libc"
fi

# -----------------------------------------------------------------------------
# 2. Old process runs from the old inode; new invocation uses the new version
# -----------------------------------------------------------------------------
section "2. Old inode stays running, new invocation uses new version"
old_inode="$(stat -c '%i' "$root/usr/bin/role-spm")"
daemon_out="$SB_TMP/role-daemon.out"
rm -f "$daemon_out"
"$root/usr/bin/role-spm" --daemon > "$daemon_out" 2>&1 &
daemon_pid=$!
i=0
while [ ! -s "$daemon_out" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
if grep -q "role-spm-daemon start role-spm 1-1" "$daemon_out" && \
   grep -q "inode=$old_inode" "$daemon_out"; then
    sb_ok "old role-spm daemon started from the generation 1 inode"
else
    sb_bad "old role-spm daemon started from the generation 1 inode" \
        "inode=$old_inode out=$(cat "$daemon_out" 2>/dev/null)"
fi
rc=0
sb_spm --root "$root" upgrade "${r_g2[@]}" > "$SB_TMP/role-g2.out" 2>&1 || rc=$?
new_inode="$(stat -c '%i' "$root/usr/bin/role-spm" 2>/dev/null || true)"
new_out="$("$root/usr/bin/role-spm" 2>&1 || true)"
if [ "$rc" -eq 0 ] && kill -0 "$daemon_pid" 2>/dev/null && \
   grep -q "role-spm-daemon start role-spm 1-1" "$daemon_out" && \
   [ "$new_inode" != "$old_inode" ] && [ "$new_out" = "role-spm 2-1" ]; then
    sb_ok "old process keeps running from the old inode while new invocation uses role-spm 2-1"
else
    sb_bad "old process keeps running from the old inode while new invocation uses role-spm 2-1" \
        "rc=$rc alive=$(kill -0 "$daemon_pid" 2>/dev/null && echo yes || echo no) old_inode=$old_inode new_inode=$new_inode new_out=$new_out"
fi
kill "$daemon_pid" 2>/dev/null || true
wait "$daemon_pid" 2>/dev/null || true
role_oracle_check "oracle passes on role fixture generation 2" \
    "$root" --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
smoke_spm="$("$root/usr/bin/role-spm" 2>&1 || true)"
smoke_shell="$("$root/usr/bin/role-shell" -c 'echo shell-smoke-ok' 2>&1 || true)"
smoke_libc="$("$root/usr/bin/role-libc-smoke" 2>&1 || true)"
if [ "$smoke_spm" = "role-spm 2-1" ] && [ "$smoke_shell" = "shell-smoke-ok" ] && \
   [ "$smoke_libc" = "role-libc-smoke: role-libc 2-1" ]; then
    sb_ok "new role-shell and role-libc pass smoke tests after generation 2 completes"
else
    sb_bad "new role-shell and role-libc pass smoke tests after generation 2 completes" \
        "spm=$smoke_spm shell=$smoke_shell libc=$smoke_libc"
fi

# -----------------------------------------------------------------------------
# 3. Crash at each phase: never a half-written binary; recovery converges
# -----------------------------------------------------------------------------
section "3. Crash phases never execute half-written binaries"
base_role="$SB_TMP/role-base-g1"
rm -rf "$base_role"
sb_spm --root "$base_role" upgrade "${r_g1[@]}" > /dev/null 2>&1 || {
    echo "cannot prepare role base G1" >&2
    exit 1
}
touch "$base_role/.spm-test-root"

role_crash_points=(
    "file-role-libc-1|apply-file-role-libc-1"
    "file-role-shell-1|apply-file-role-shell-1"
    "file-role-spm-1|apply-file-role-spm-1"
    "installed-record|post-installed-record"
    "providers|post-providers"
    "post-db|post-db"
    "commit-marker|commit-marker"
    "commit-sentinel|commit-sentinel"
    "before-sane-base|upgrade-before-sane-base"
    "after-sane-base|upgrade-after-sane-base"
    "phase-done|upgrade-phase-done"
)
for entry in "${role_crash_points[@]}"; do
    id="${entry%%|*}"
    hook="${entry#*|}"
    croot="$SB_TMP/role-crash-$id"
    rm -rf "$croot"
    cp -a "$base_role" "$croot"
    find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    rc=0
    env SPM_TEST_CRASH_AT="$hook" SPM_TEST_CRASH_MODE=kill \
        sh "$SPM_CRASH_BIN" --root "$croot" upgrade "${r_g2[@]}" \
        > "$SB_TMP/role-crash-$id.out" 2>&1 || rc=$?
    detail=""
    [ "$rc" -eq 137 ] || detail="${detail}crash rc=$rc expected 137; "
    out_spm="$("$croot/usr/bin/role-spm" 2>&1 || true)"
    out_shell="$("$croot/usr/bin/role-shell" 2>&1 || true)"
    out_run="$("$croot/usr/bin/role-shell" -c 'echo smoke-ok' 2>&1 || true)"
    out_libc="$("$croot/usr/bin/role-libc-smoke" 2>&1 || true)"
    case "$out_spm" in "role-spm 1-1"|"role-spm 2-1") ;; *) detail="${detail}role-spm output '$out_spm'; " ;; esac
    case "$out_shell" in "role-shell 1-1"|"role-shell 2-1") ;; *) detail="${detail}role-shell output '$out_shell'; " ;; esac
    case "$out_libc" in "role-libc-smoke: role-libc 1-1"|"role-libc-smoke: role-libc 2-1") ;; *) detail="${detail}role-libc output '$out_libc'; " ;; esac
    [ "$out_run" = "smoke-ok" ] || detail="${detail}role-shell -c did not run ('$out_run'); "
    rec=0
    sb_spm --root "$croot" recover > "$SB_TMP/role-crash-$id.rec" 2>&1 || rec=$?
    res=0
    sb_spm --root "$croot" upgrade --resume > "$SB_TMP/role-crash-$id.resume" 2>&1 || res=$?
    orc=0
    orc_out="$(role_oracle "$croot" --expect-generation 2 --expect-world sane-base --expect-plan none 2>&1)" || orc=$?
    if [ "$rec" -ne 0 ]; then detail="${detail}recover rc=$rec $(tail -2 "$SB_TMP/role-crash-$id.rec" | tr '\n' ' '); "; fi
    if [ "$res" -ne 0 ]; then detail="${detail}resume rc=$res $(tail -2 "$SB_TMP/role-crash-$id.resume" | tr '\n' ' '); "; fi
    if [ "$orc" -ne 0 ]; then detail="${detail}oracle rc=$orc $(printf '%s\n' "$orc_out" | tail -3 | tr '\n' ' '); "; fi
    if [ -z "$detail" ]; then
        sb_ok "crash at $id: role-spm/shell/libc always complete, recover + resume converge with oracle passing"
    else
        sb_bad "crash at $id: role-spm/shell/libc always complete, recover + resume converge with oracle passing" "$detail"
    fi
    find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
done

# -----------------------------------------------------------------------------
# 4. Pinned helpers do not change in the middle of a transaction
# -----------------------------------------------------------------------------
section "4. Pinned helpers stay identical mid-transaction"
real_tar="$(command -v tar)"
slowbin="$SB_TMP/slowbin"
mkdir -p "$slowbin"
cat > "$slowbin/tar" <<EOF
#!/bin/sh
if [ "\${SPM_TEST_SLOW_TAR:-0}" = "1" ]; then
    extracting=0
    for a in "\$@"; do
        [ "\$a" = "-xf" ] && extracting=1
    done
    if [ "\$extracting" = 1 ]; then
        "$real_tar" "\$@" ./.META/package ./.META/files ./.META/depends ./.META/sha256 \
            ./x/usr/bin/helperhold >/dev/null 2>&1
        : > "\$SPM_TEST_SLOW_TAR_MARKER"
        exec sleep 60
    fi
fi
exec "$real_tar" "\$@"
EOF
chmod +x "$slowbin/tar"
holdpkg="$SB_TMP/helperhold-1.0-1-x86_64.spm.tar.xz"
python3 "$SANE_BASE_HARNESS" build-payload-package --out "$holdpkg" \
    --name helperhold --version 1.0 --release 1 --files 0 >/dev/null 2>&1 || \
    sb_bad "build helperhold package" "failed"
hold_root="$SB_TMP/helperhold-root"
rm -rf "$hold_root"
cp -a "$base_role" "$hold_root"
hold_marker="$SB_TMP/helperhold.marker"
rm -f "$hold_marker"
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
env SANE_BASE_SPM_PATH_PREFIX="$slowbin" PATH="$slowbin:$PATH" SPM_TEST_SLOW_TAR=1 \
    SPM_TEST_SLOW_TAR_MARKER="$hold_marker" \
    sh "$SPM_BIN" --root "$hold_root" install "$holdpkg" \
    > "$SB_TMP/helperhold.out" 2>&1 &
hold_pid=$!
i=0
while [ ! -f "$hold_marker" ] && [ "$i" -lt 600 ]; do i=$((i + 1)); sleep 0.05; done
pinned_resolve="$(find "$SB_HOST_TMP" -maxdepth 2 -type f -path '*/spm-plan.*/spm-resolve' 2>/dev/null | head -n1 || true)"
pinned_fsync="$(find "$SB_HOST_TMP" -maxdepth 2 -type f -path '*/spm-helper.*/spm-fsync' 2>/dev/null | head -n1 || true)"
sha_resolve=""
sha_fsync=""
[ -n "$pinned_resolve" ] && sha_resolve="$(sha256sum "$pinned_resolve" | cut -d' ' -f1)"
[ -n "$pinned_fsync" ] && sha_fsync="$(sha256sum "$pinned_fsync" | cut -d' ' -f1)"
want_resolve="$(sha256sum "$SPM_RESOLVE_HELPER" | cut -d' ' -f1)"
want_fsync="$(sha256sum "$SPM_FSYNC_HELPER" | cut -d' ' -f1)"
kill_tree "$hold_pid"
wait "$hold_pid" 2>/dev/null || true
if [ -f "$hold_marker" ] && [ -n "$pinned_resolve" ] && [ -n "$pinned_fsync" ] && \
   [ "$sha_resolve" = "$want_resolve" ] && [ "$sha_fsync" = "$want_fsync" ]; then
    sb_ok "pinned spm-resolve and spm-fsync in the transaction temp dir match the host helpers mid-transaction"
else
    sb_bad "pinned spm-resolve and spm-fsync in the transaction temp dir match the host helpers mid-transaction" \
        "marker=$([ -f "$hold_marker" ] && echo yes || echo no) resolve=[$pinned_resolve] fsync=[$pinned_fsync] sha_resolve=$sha_resolve want=$want_resolve sha_fsync=$sha_fsync want=$want_fsync"
fi
find "$SB_HOST_TMP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

# -----------------------------------------------------------------------------
# 5. Dummy role success is not #108 completion: real component names stay gated
# -----------------------------------------------------------------------------
section "5. Real component names remain blocked by #108"
gate_failed=""
for gated in spm busybox musl ninit; do
    groot="$SB_TMP/gate-$gated"
    rm -rf "$groot"
    gin_rc=0
    sb_spm --root "$groot" upgrade "$ROLE_DIR/gate/$gated/gen1"/*.spm.tar.xz \
        > "$SB_TMP/gate-$gated-gen1.out" 2>&1 || gin_rc=$?
    grc=0
    gout="$(sb_spm --root "$groot" upgrade "$ROLE_DIR/gate/$gated/gen2"/*.spm.tar.xz 2>&1)" || grc=$?
    gver="$(cat "$groot/var/lib/spm/installed/$gated/version" 2>/dev/null || true)"
    if [ "$gin_rc" -eq 0 ] && [ "$grc" -ne 0 ] && \
       printf '%s\n' "$gout" | grep -q 'blocked by #108' && \
       [ "$gver" = "1.0-1" ]; then
        sb_ok "real component name '$gated' is still blocked by #108 (dummy role fixture is not self-upgrade safety)"
    else
        sb_bad "real component name '$gated' is still blocked by #108 (dummy role fixture is not self-upgrade safety)" \
            "gen1_rc=$gin_rc gen2_rc=$grc version=$gver out=$(printf '%s\n' "$gout" | tail -2 | tr '\n' ' ')"
        gate_failed="${gate_failed}$gated "
    fi
done

sb_summary
