#!/bin/sh
# scripts/test-spm.sh -- Adversarial Test Harness for S.A.N.E Package Manager (spm)
#
# Validates the 20 core SPM contracts (SPM-35 & Hardening Suite):
#   1. Fresh install of valid package -> verify files on disk and DB index.
#   2. Tar-slip attack archive (./x/../../etc/passwd) -> reject with exit 1.
#   3. Symlink escape attack (./x/usr/bin/evil -> /etc/shadow) -> reject with exit 1.
#   4. File collision between two user packages -> second install must abort with exit 1.
#   5. Base package file claim -> verify base package (base=true) claims unowned rootfs files.
#   6. Bottom-up removal -> files and empty dirs removed, non-empty shared dirs preserved.
#   7. Rollback verification -> simulate failure during staging and verify zero residue.
#   8. Forbidden ninit snippet (e.g. respawn:kill -9 1) -> rejected with exit 1.
#   9. Active binary replacement -> atomic rename replaces running daemon binary (no ETXTBSY).
#  10. Query and info subcommands -> verify accurate reporting.
#  11. Concurrency lock test -> verify concurrent spm commands fail fast on spm.lock via readiness signaling.
#  12. Reverse dependency blocking -> verify spm remove blocks when package has active dependents.
#  13. .META/files traversal rejection -> relative and absolute paths rejected with exit 1.
#  14. .META/files mismatch rejection -> unrecorded staging file or ghost manifest entry rejected with exit 1.
#  15. Regular file rollback restoration -> commit failure restores regular file from backup.
#  16. Unified DB rollback -> DB commit failure rolls back filesystem and restores DB snapshot.
#  17. Destination symlink escape rejection -> parent dir resolving outside target root rejected with exit 1.
#  18. Fail-closed checksum -> missing manifest, malformed hash, missing file, or ghost checksum rejected with exit 1.
#  19. Package upgrade obsolete file pruning -> obsolete files and empty dirs pruned bottom-up, DB consistent.
#  20. Package upgrade rdeps pruning -> dropped dependencies pruned from rdeps and safely removable.
#  21. Base package removal protection & atomic replacement -> base=true blocks removal without --force.
#  22. Hardlink rejection -> archive containing hard link member rejected with exit 1.
#  23. Setuid/setgid rejection -> pre-extraction and post-extraction audit reject setuid/setgid binaries with exit 1.
#  24. Duplicate member rejection -> duplicate archive member or duplicate .META/files rejected with exit 1.
#  25. Invalid dependency name rejection -> invalid dependency names in .META/depends or manifest rejected with exit 1.
#  26. Power-cut journal recovery simulation -> leftover transaction journal rolled back cleanly on startup.
#  27. Invalid metadata (name/arch/base) -> rejected with zero filesystem residue.
#  28. Upgrade failing mid-commit -> injected mv failure rolls back file content, DB and staging.
#  29. Real SIGKILL mid-commit -> journal recovery on next command restores disk and DB.
#  30. Shared-file ownership conflict -> intruder rejected; uninstall leaves other package files intact.
#  31. Held spm lock -> both installs fail fast with no mutation; after release both complete with intact payloads and DB.

set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SPM_BIN="$REPO_ROOT/scripts/spm"

TEST_TMP="$(mktemp -d /tmp/sane-spm-test-XXXXXX)"

# Build the durability helper once for the whole suite and export its path:
# every scenario (including the ones that run with a minimal PATH) resolves it
# through SPM_FSYNC_HELPER. The package build links it statically for the
# target rootfs; the test build has no such requirement.
SPM_FSYNC_BIN="$TEST_TMP/spm-fsync"
${CC:-cc} -O2 -Wall -Wextra -Werror -std=c11 \
    "$REPO_ROOT/packages/spm/spm-fsync.c" -o "$SPM_FSYNC_BIN"
export SPM_FSYNC_HELPER="$SPM_FSYNC_BIN"

# Build the dependency grammar/resolver helper once for the whole suite.
SPM_RESOLVE_BIN="$TEST_TMP/spm-resolve"
${CC:-cc} -O2 -Wall -Wextra -Werror -std=c11 \
    "$REPO_ROOT/packages/spm/spm-resolve.c" -o "$SPM_RESOLVE_BIN"
export SPM_RESOLVE_HELPER="$SPM_RESOLVE_BIN"

# Crash hooks exist only in a generated test copy, never in production
# scripts/spm (the hook environment variables must be inert there).
SPM_CRASH_BIN="$TEST_TMP/spm-instrumented"
python3 "$REPO_ROOT/scripts/test-sane-base-instrument.py" --src "$SPM_BIN" \
    --out "$SPM_CRASH_BIN" >/dev/null || exit 1

cleanup() {
    set +e
    # Terminate any background child processes started by this harness
    local pids
    pids="$(jobs -p 2>/dev/null || true)"
    if [ -n "$pids" ]; then
        kill -9 $pids 2>/dev/null || true
    fi
    rm -rf "$TEST_TMP"
}
trap cleanup EXIT INT TERM

PASSED_COUNT=0
FAILED_COUNT=0

test_pass() {
    local name="$1"
    PASSED_COUNT=$((PASSED_COUNT + 1))
    printf '[PASS] %s\n' "$name"
}

test_fail() {
    local name="$1"
    local reason="${2:-assertion failed}"
    FAILED_COUNT=$((FAILED_COUNT + 1))
    printf '[FAIL] %s: %s\n' "$name" "$reason" >&2
}

# Bounded FIFO helpers for deterministic synchronization: both opening the
# FIFO and the read/write themselves are inside timeout(1), so a died partner
# can never hang the suite.
fifo_read_bounded() {
    local fifo="$1" limit="${2:-5}" rc=0
    timeout "$limit" sh -c 'IFS= read -r _ < "$1"' sh "$fifo" || rc=$?
    return "$rc"
}

fifo_write_bounded() {
    local fifo="$1" msg="${2:-go}" limit="${3:-5}" rc=0
    timeout "$limit" sh -c 'printf "%s\n" "$2" > "$1"' sh "$fifo" "$msg" || rc=$?
    return "$rc"
}

# -----------------------------------------------------------------------------
# Python Package Generation Helper
# -----------------------------------------------------------------------------
python_pkg_helper() {
    python3 - "$@" <<'PYEOF'
import sys, os, io, tarfile, lzma, hashlib

def make_package(out_path, name, version="1.0.0", release="1", arch="x86_64",
                 desc="Test package", base=False, deps="", manifest_deps="",
                 payload_files=None, symlinks=None, raw_entries=None,
                 corrupt_sha=False,
                 custom_files=None, custom_sha=None, omit_sha=False,
                 extra_staging_files=None, ghost_files=None):
    """
    Build an .spm.tar.xz package archive.
    payload_files: dict of rel_path -> content (str or bytes)
    symlinks: dict of rel_path -> target (str)
    raw_entries: list of tuples: (archive_path, data_bytes, typeflag, linkname, mode)
    """
    if payload_files is None:
        payload_files = {}
    if symlinks is None:
        symlinks = {}
    if raw_entries is None:
        raw_entries = []
    if extra_staging_files is None:
        extra_staging_files = {}
    if ghost_files is None:
        ghost_files = []

    # Infer directories for regular files, symlinks, and extra staging
    dirs = set()
    all_keys = list(payload_files.keys()) + list(symlinks.keys()) + list(extra_staging_files.keys())
    for p in all_keys:
        parts = p.split('/')
        for i in range(1, len(parts)):
            dirs.add('/'.join(parts[:i]) + '/')

    if custom_files is not None:
        files_txt = custom_files
    else:
        file_entries = list(dirs) + list(payload_files.keys()) + list(symlinks.keys()) + list(ghost_files)
        sorted_files = sorted(file_entries)
        files_txt = "".join(p + "\n" for p in sorted_files)

    if custom_sha is not None:
        sha_txt = custom_sha
    elif corrupt_sha:
        sha_lines = []
        for p in sorted(payload_files.keys()):
            sha_lines.append(f"{'0'*64}  {p}\n")
        sha_txt = "".join(sha_lines)
    else:
        sha_lines = []
        for p in sorted(payload_files.keys()):
            data = payload_files[p]
            if isinstance(data, str):
                data = data.encode("utf-8")
            h = hashlib.sha256(data).hexdigest()
            sha_lines.append(f"{h}  {p}\n")
        sha_txt = "".join(sha_lines)

    pkg_txt = (
        f"name={name}\n"
        f"version={version}\n"
        f"release={release}\n"
        f"arch={arch}\n"
        f"description={desc}\n"
        f"base={'true' if base else 'false'}\n"
    )
    if manifest_deps:
        pkg_txt += f"dependencies={manifest_deps}\n"

    buf = io.BytesIO()
    with lzma.open(buf, "wb", preset=6) as xz_out:
        with tarfile.open(fileobj=xz_out, mode="w") as tar:
            # Metadata entries
            deps_txt = (deps.strip() + "\n") if deps.strip() else ""
            meta_entries = [
                ("./.META/package", pkg_txt),
                ("./.META/files", files_txt),
                ("./.META/depends", deps_txt),
            ]
            if not omit_sha:
                meta_entries.append(("./.META/sha256", sha_txt))

            for fname, content in meta_entries:
                b = content.encode("utf-8")
                ti = tarfile.TarInfo(fname)
                ti.size = len(b)
                ti.mode = 0o644
                tar.addfile(ti, io.BytesIO(b))

            # Directories
            for d in sorted(dirs):
                ti = tarfile.TarInfo("./x/" + d.rstrip("/"))
                ti.type = tarfile.DIRTYPE
                ti.mode = 0o755
                tar.addfile(ti)

            # Regular files (payload + extra staging)
            all_files = dict(payload_files)
            all_files.update(extra_staging_files)
            for p, content in all_files.items():
                data = content.encode("utf-8") if isinstance(content, str) else content
                ti = tarfile.TarInfo("./x/" + p)
                ti.size = len(data)
                ti.mode = 0o755 if ("bin/" in p or "sbin/" in p or "libexec/" in p) else 0o644
                tar.addfile(ti, io.BytesIO(data))

            # Symlinks
            for p, target in symlinks.items():
                ti = tarfile.TarInfo("./x/" + p)
                ti.type = tarfile.SYMTYPE
                ti.linkname = target
                tar.addfile(ti)

            # Raw entries (for adversarial / malformed tar archives)
            for raw_name, raw_data, raw_type, raw_link, raw_mode in raw_entries:
                ti = tarfile.TarInfo(raw_name)
                ti.type = raw_type
                ti.mode = raw_mode
                if raw_link:
                    ti.linkname = raw_link
                if raw_data is not None:
                    ti.size = len(raw_data)
                    tar.addfile(ti, io.BytesIO(raw_data))
                else:
                    tar.addfile(ti)

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(buf.getvalue())

# CLI dispatcher for python_pkg_helper
cmd = sys.argv[1]
if cmd == "create_valid":
    out = sys.argv[2]
    name = sys.argv[3]
    version = sys.argv[4] if len(sys.argv) > 4 else "1.0.0"
    base = (sys.argv[5] == "true") if len(sys.argv) > 5 else False
    desc = sys.argv[6] if len(sys.argv) > 6 else "Valid test package"
    payload = {}
    for arg in sys.argv[7:]:
        if ":" in arg:
            k, v = arg.split(":", 1)
            payload[k] = v
    make_package(out, name, version=version, base=base, desc=desc, payload_files=payload)

elif cmd == "create_with_deps":
    out = sys.argv[2]
    name = sys.argv[3]
    version = sys.argv[4]
    deps = sys.argv[5]
    payload = {}
    for arg in sys.argv[6:]:
        if ":" in arg:
            k, v = arg.split(":", 1)
            payload[k] = v
    make_package(out, name, version=version, deps=deps, desc="Dependent package", payload_files=payload)

elif cmd == "create_tarslip":
    out = sys.argv[2]
    name = sys.argv[3]
    slip_target = sys.argv[4]
    slip_content = sys.argv[5].encode("utf-8")
    raw = [(slip_target, slip_content, tarfile.REGTYPE, "", 0o644)]
    make_package(out, name, raw_entries=raw)

elif cmd == "create_symlink_escape":
    out = sys.argv[2]
    name = sys.argv[3]
    link_path = sys.argv[4]
    link_target = sys.argv[5]
    syms = {link_path: link_target}
    make_package(out, name, symlinks=syms)

elif cmd == "create_corrupted_sha":
    out = sys.argv[2]
    name = sys.argv[3]
    rel_path = sys.argv[4]
    content = sys.argv[5]
    payload = {rel_path: content}
    make_package(out, name, payload_files=payload, corrupt_sha=True)

elif cmd == "create_forbidden_service":
    out = sys.argv[2]
    name = sys.argv[3]
    svc_name = sys.argv[4]
    svc_content = sys.argv[5]
    payload = {f"usr/share/ninit/services/{svc_name}.service": svc_content}
    make_package(out, name, payload_files=payload)

elif cmd == "create_binary_pkg":
    out = sys.argv[2]
    name = sys.argv[3]
    version = sys.argv[4]
    bin_rel_path = sys.argv[5]
    bin_source_path = sys.argv[6]
    with open(bin_source_path, "rb") as bf:
        bdata = bf.read()
    payload = {bin_rel_path: bdata}
    make_package(out, name, version=version, payload_files=payload)

elif cmd == "create_meta_traversal":
    out = sys.argv[2]
    name = sys.argv[3]
    bad_line = sys.argv[4]
    custom_f = f"usr/\nusr/bin/\nusr/bin/tool\n{bad_line}\n"
    payload = {"usr/bin/tool": "echo tool"}
    make_package(out, name, payload_files=payload, custom_files=custom_f)

elif cmd == "create_unrecorded_staging":
    out = sys.argv[2]
    name = sys.argv[3]
    unrecorded_path = sys.argv[4]
    unrecorded_content = sys.argv[5]
    payload = {"usr/bin/valid-tool": "echo valid"}
    extra = {unrecorded_path: unrecorded_content}
    make_package(out, name, payload_files=payload, extra_staging_files=extra)

elif cmd == "create_ghost_entry":
    out = sys.argv[2]
    name = sys.argv[3]
    ghost_path = sys.argv[4]
    payload = {"usr/bin/valid-tool": "echo valid"}
    ghosts = [ghost_path]
    make_package(out, name, payload_files=payload, ghost_files=ghosts)

elif cmd == "create_missing_sha":
    out = sys.argv[2]
    name = sys.argv[3]
    payload = {}
    for arg in sys.argv[4:]:
        if ":" in arg:
            k, v = arg.split(":", 1)
            payload[k] = v
    if not payload:
        payload["usr/bin/tool"] = "echo tool"
    make_package(out, name, payload_files=payload, omit_sha=True)

elif cmd == "create_malformed_sha":
    out = sys.argv[2]
    name = sys.argv[3]
    bad_sha = sys.argv[4]
    payload = {}
    for arg in sys.argv[5:]:
        if ":" in arg:
            k, v = arg.split(":", 1)
            payload[k] = v
    if not payload:
        payload["usr/bin/tool"] = "echo tool"
    make_package(out, name, payload_files=payload, custom_sha=bad_sha)

elif cmd == "create_missing_file_sha":
    out = sys.argv[2]
    name = sys.argv[3]
    p1 = sys.argv[4]
    c1 = sys.argv[5]
    p2 = sys.argv[6]
    c2 = sys.argv[7]
    payload = {p1: c1, p2: c2}
    h1 = hashlib.sha256(c1.encode("utf-8")).hexdigest()
    custom_sha = f"{h1}  {p1}\n"
    make_package(out, name, payload_files=payload, custom_sha=custom_sha)

elif cmd == "create_ghost_sha":
    out = sys.argv[2]
    name = sys.argv[3]
    ghost_rel = sys.argv[4]
    payload = {}
    for arg in sys.argv[5:]:
        if ":" in arg:
            k, v = arg.split(":", 1)
            payload[k] = v
    if not payload:
        payload["usr/bin/tool"] = "echo tool"
    sha_lines = []
    for p, c in payload.items():
        h = hashlib.sha256(c.encode("utf-8")).hexdigest()
        sha_lines.append(f"{h}  {p}\n")
    sha_lines.append(f"{'0'*64}  {ghost_rel}\n")
    make_package(out, name, payload_files=payload, custom_sha="".join(sha_lines))

elif cmd == "create_hardlink":
    out = sys.argv[2]
    name = sys.argv[3]
    link_path = sys.argv[4]
    target_path = sys.argv[5]
    payload = {"usr/bin/tool": "echo tool"}
    raw = [(link_path, None, tarfile.LNKTYPE, target_path, 0o644)]
    make_package(out, name, payload_files=payload, raw_entries=raw)

elif cmd == "create_socket":
    out = sys.argv[2]
    name = sys.argv[3]
    sock_path = sys.argv[4]
    payload = {"usr/bin/tool": "echo tool"}
    raw = [(sock_path, None, b"s", "", 0o755)]
    make_package(out, name, payload_files=payload, raw_entries=raw)

elif cmd == "create_suid":
    out = sys.argv[2]
    name = sys.argv[3]
    suid_path = sys.argv[4]
    mode = int(sys.argv[5], 8)
    raw = [(suid_path, b"suid content", tarfile.REGTYPE, "", mode)]
    make_package(out, name, raw_entries=raw)

elif cmd == "create_duplicate_member":
    out = sys.argv[2]
    name = sys.argv[3]
    dup_path = sys.argv[4]
    payload = {dup_path: "content 1"}
    raw = [("./x/" + dup_path, b"content 2", tarfile.REGTYPE, "", 0o644)]
    make_package(out, name, payload_files=payload, raw_entries=raw)

elif cmd == "create_duplicate_manifest":
    out = sys.argv[2]
    name = sys.argv[3]
    payload = {"usr/bin/tool": "echo tool"}
    custom_f = "usr/\nusr/bin/\nusr/bin/tool\nusr/bin/tool\n"
    make_package(out, name, payload_files=payload, custom_files=custom_f)

elif cmd == "create_invalid_dep":
    out = sys.argv[2]
    name = sys.argv[3]
    dep_location = sys.argv[4]
    bad_dep = sys.argv[5]
    payload = {"usr/bin/tool": "echo tool"}
    if dep_location == "meta":
        make_package(out, name, deps=bad_dep, payload_files=payload)
    else:
        make_package(out, name, manifest_deps=bad_dep, payload_files=payload)

elif cmd == "create_reserved_payload":
    out = sys.argv[2]
    name = sys.argv[3]
    rel = sys.argv[4]
    content = sys.argv[5]
    make_package(out, name, payload_files={rel: content})

elif cmd == "create_self_removal_pkg":
    out = sys.argv[2]
    name = sys.argv[3]
    script_src = sys.argv[4]
    helper_src = sys.argv[5]
    with open(script_src, "rb") as f:
        spm_data = f.read()
    with open(helper_src, "rb") as f:
        helper_data = f.read()
    payload = {"usr/bin/spm": spm_data, "usr/libexec/spm-fsync": helper_data}
    make_package(out, name, version="9.9.9", base=True,
                 desc="test spm self-removal package", payload_files=payload)

PYEOF
}

# -----------------------------------------------------------------------------
# Scenario 1: Fresh install of valid package
# -----------------------------------------------------------------------------
test_fresh_install() {
    local tdir="$TEST_TMP/scenario1"
    local root="$tdir/root"
    local pkg="$tdir/pkg-valid-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    python_pkg_helper create_valid "$pkg" "pkg-valid" "1.0.0" "false" "Valid fresh install test" \
        "usr/bin/valid-tool:echo valid tool" \
        "etc/valid-pkg/valid.conf:setting=true"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    if ! "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 1" "Fresh install of valid package failed"
        return
    fi

    # Verify files on disk
    if [ ! -f "$root/usr/bin/valid-tool" ]; then
        test_fail "Scenario 1" "File usr/bin/valid-tool missing on disk"
        return
    fi
    if [ ! -f "$root/etc/valid-pkg/valid.conf" ]; then
        test_fail "Scenario 1" "File etc/valid-pkg/valid.conf missing on disk"
        return
    fi

    # Verify DB index: installed/, providers, world
    if [ ! -f "$root/var/lib/spm/installed/pkg-valid/package" ]; then
        test_fail "Scenario 1" "DB installed/pkg-valid/package missing"
        return
    fi
    if [ ! -f "$root/var/lib/spm/installed/pkg-valid/files.list" ]; then
        test_fail "Scenario 1" "DB installed/pkg-valid/files.list missing"
        return
    fi
    if [ ! -f "$root/var/lib/spm/installed/pkg-valid/sha256" ]; then
        test_fail "Scenario 1" "DB installed/pkg-valid/sha256 missing"
        return
    fi

    if ! grep -q "pkg-valid" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 1" "DB providers does not record pkg-valid"
        return
    fi

    if ! grep -q "^pkg-valid$" "$root/var/lib/spm/world" 2>/dev/null; then
        test_fail "Scenario 1" "DB world does not contain pkg-valid"
        return
    fi

    # Verify staging scratch area is clean (zero residue)
    local staging_residue
    staging_residue="$(find "$root/var/lib/spm/staging" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
    if [ -n "$staging_residue" ]; then
        test_fail "Scenario 1" "DB staging residue found after install: $staging_residue"
        return
    fi

    test_pass "Scenario 1: Fresh install of valid package (disk files and DB index verified)"
}

# -----------------------------------------------------------------------------
# Scenario 2: Tar-slip attack archive (./x/../../etc/passwd)
# -----------------------------------------------------------------------------
test_tar_slip_attack() {
    local tdir="$TEST_TMP/scenario2"
    local root="$tdir/root"
    local pkg="$tdir/tarslip-attack-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root/etc"
    echo "original_rootfs_passwd" > "$root/etc/passwd"

    # Craft archive with tar-slip relative traversal
    python_pkg_helper create_tarslip "$pkg" "tarslip-pkg" "./x/../../etc/passwd" "attack_payload_passwd"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    local exit_code=0
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 2" "Expected exit code 1 for tar-slip attack, got $exit_code"
        return
    fi

    # Verify protected target file was not overwritten
    local content
    content="$(cat "$root/etc/passwd")"
    if [ "$content" != "original_rootfs_passwd" ]; then
        test_fail "Scenario 2" "Target file was compromised by tar-slip archive!"
        return
    fi

    # Verify DB was not updated
    if [ -d "$root/var/lib/spm/installed/tarslip-pkg" ]; then
        test_fail "Scenario 2" "Malicious package recorded in DB installed/"
        return
    fi

    test_pass "Scenario 2: Tar-slip attack archive (./x/../../etc/passwd rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 3: Symlink escape attack (./x/usr/bin/evil -> /etc/shadow)
# -----------------------------------------------------------------------------
test_symlink_escape_attack() {
    local tdir="$TEST_TMP/scenario3"
    local root="$tdir/root"
    local pkg="$tdir/symlink-escape-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    # Craft archive with out-of-root symlink escape
    python_pkg_helper create_symlink_escape "$pkg" "evil-symlink" "usr/bin/evil" "/etc/shadow"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    local exit_code=0
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 3" "Expected exit code 1 for symlink escape attack, got $exit_code"
        return
    fi

    # Verify symlink was not created on target rootfs
    if [ -e "$root/usr/bin/evil" ] || [ -L "$root/usr/bin/evil" ]; then
        test_fail "Scenario 3" "Escaping symlink was extracted to disk!"
        return
    fi

    test_pass "Scenario 3: Symlink escape attack (./x/usr/bin/evil -> /etc/shadow rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 4: File collision between two user packages
# -----------------------------------------------------------------------------
test_file_collision_user_packages() {
    local tdir="$TEST_TMP/scenario4"
    local root="$tdir/root"
    local pkg_a="$tdir/pkg-coll-a-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_b="$tdir/pkg-coll-b-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    python_pkg_helper create_valid "$pkg_a" "pkg-coll-a" "1.0.0" "false" "Collision User Package A" \
        "usr/bin/collision-cli:tool version a"
    python_pkg_helper create_valid "$pkg_b" "pkg-coll-b" "1.0.0" "false" "Collision User Package B" \
        "usr/bin/collision-cli:tool version b"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # First package must succeed
    if ! "$SPM_BIN" install "$pkg_a" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4" "Initial package install failed"
        return
    fi

    # Second package colliding on usr/bin/collision-cli must abort with exit 1
    local exit_code=0
    "$SPM_BIN" install "$pkg_b" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 4" "Colliding install did not abort with exit 1 (got $exit_code)"
        return
    fi

    # Verify original file content remains untouched
    local content
    content="$(cat "$root/usr/bin/collision-cli")"
    if [ "$content" != "tool version a" ]; then
        test_fail "Scenario 4" "File content modified despite collision failure"
        return
    fi

    # Verify second package was not recorded in world
    if grep -q "^pkg-coll-b$" "$root/var/lib/spm/world" 2>/dev/null; then
        test_fail "Scenario 4" "Colliding package found in DB world"
        return
    fi

    test_pass "Scenario 4: File collision between two user packages (second install aborted with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 4b: recover subcommand (clean DB + completed transaction cleanup)
# -----------------------------------------------------------------------------
test_recover_subcommand() {
    local tdir="$TEST_TMP/scenario4b"
    local root="$tdir/root"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    local out rc=0
    out="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q "nothing to recover"; then
        test_fail "Scenario 4b" "recover on clean DB rc=$rc out=$out"
        return
    fi

    # A committed-but-uncleaned transaction must be cleaned by recover.
    mkdir -p "$root/var/lib/spm/staging/tx-fake-1/.committed"
    rc=0
    out="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 4b" "recover with completed tx rc=$rc out=$out"
        return
    fi
    if [ -d "$root/var/lib/spm/staging/tx-fake-1" ]; then
        test_fail "Scenario 4b" "committed transaction left on disk after recover"
        return
    fi
    test_pass "Scenario 4b: recover cleans completed transactions and reports clean state"
}

# -----------------------------------------------------------------------------
# Scenario 4c: read-only commands refuse to read while a transaction is pending
# -----------------------------------------------------------------------------
test_pending_transaction_warning() {
    local tdir="$TEST_TMP/scenario4c"
    local root="$tdir/root"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    mkdir -p "$root/var/lib/spm/staging/tx-pending-1"

    local out="" rc=0
    out="$("$SPM_BIN" list --root "$root" 2>"$tdir/err")" || rc=$?
    if [ "$rc" -eq 0 ] || [ -n "$out" ] ||
       ! grep -q "unfinished spm transaction" "$tdir/err" ||
       ! grep -q "spm recover" "$tdir/err"; then
        test_fail "Scenario 4c" "reader did not fail closed on pending transaction: rc=$rc out=$out err=$(cat "$tdir/err" 2>/dev/null)"
        return
    fi
    if [ ! -d "$root/var/lib/spm/staging/tx-pending-1" ]; then
        test_fail "Scenario 4c" "reader performed recovery instead of refusing"
        return
    fi

    local out2
    out2="$("$SPM_BIN" recover --root "$root" 2>&1)" || {
        test_fail "Scenario 4c" "recover failed"
        return
    }
    if ! printf '%s' "$out2" | grep -q "Incomplete staging cleaned"; then
        test_fail "Scenario 4c" "staging cleanup not reported as cleanup: $out2"
        return
    fi

    if ! "$SPM_BIN" list --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4c" "list still fails after recover"
        return
    fi
    test_pass "Scenario 4c: read-only commands refuse pending transactions until recover and never recover themselves"
}

# -----------------------------------------------------------------------------
# Scenario 4d: partial recovery (some cleaned, one failed) exits non-zero and
# keeps the failed journal for manual handling
# -----------------------------------------------------------------------------
test_recover_partial_failure() {
    local tdir="$TEST_TMP/scenario4d"
    local root="$tdir/root"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    mkdir -p "$root/var/lib/spm/staging/tx-aaa-1/.committed"
    mkdir -p "$root/var/lib/spm/staging/tx-zzz-2"
    : > "$root/var/lib/spm/staging/tx-zzz-2/.rollback-incomplete"

    local rc=0 out
    out="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 4d" "recover exited 0 although a transaction still needs attention"
        return
    fi
    if ! printf '%s' "$out" | grep -q "still need attention"; then
        test_fail "Scenario 4d" "summary did not report the remaining transaction: $out"
        return
    fi
    if [ -d "$root/var/lib/spm/staging/tx-aaa-1" ]; then
        test_fail "Scenario 4d" "recoverable transaction was not cleaned"
        return
    fi
    if [ ! -d "$root/var/lib/spm/staging/tx-zzz-2" ]; then
        test_fail "Scenario 4d" "failed journal was deleted (it is the evidence for manual recovery)"
        return
    fi
    test_pass "Scenario 4d: partial recovery exits non-zero and preserves the failed journal"
}

# -----------------------------------------------------------------------------
# Scenario 4e: recover is idempotent and rejects extra arguments
# -----------------------------------------------------------------------------
test_recover_idempotent() {
    local tdir="$TEST_TMP/scenario4e"
    local root="$tdir/root"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    local out rc=0
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 4e" "first recover rc=$rc"
        return
    fi

    out="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q "nothing to recover"; then
        test_fail "Scenario 4e" "second recover is not a no-op rc=$rc out=$out"
        return
    fi

    # A stale lock file left by a killed process must not block recovery
    # (flock is released by the kernel when the holder dies).
    : > "$root/var/lib/spm/spm.lock"
    rc=0
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 4e" "recover failed with a stale lock file (rc=$rc)"
        return
    fi

    rc=0
    "$SPM_BIN" recover extra-arg --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 4e" "recover accepted an extra argument"
        return
    fi
    test_pass "Scenario 4e: recover is idempotent and rejects extra arguments"
}

# -----------------------------------------------------------------------------
# Scenario 4f: pending (uncommitted) journal is rolled back by recover
# -----------------------------------------------------------------------------
test_recover_pending_journal() {
    local tdir="$TEST_TMP/scenario4f"
    local root="$tdir/root"
    local ver_file="$root/var/lib/spm/installed/kill-target/version"
    mkdir -p "$root"
    : > "$root/.spm-test-root"

    local pkg_v1="$tdir/kill-target-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_v2="$tdir/kill-target-2.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg_v1" "kill-target" "1.0.0" "false" "kill test v1" \
        "usr/bin/kill-target:tool v1" "usr/share/kill-target/v1:payload v1"
    python_pkg_helper create_valid "$pkg_v2" "kill-target" "2.0.0" "false" "kill test v2" \
        "usr/bin/kill-target:tool v2" "usr/share/kill-target/v2:payload v2"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    if ! "$SPM_BIN" install "$pkg_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4f" "v1 install failed"
        return
    fi

    # Crash after the new files are renamed in, before the DB switch.
    SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || true

    if ! grep -qx "1.0.0-1" "$ver_file"; then
        test_fail "Scenario 4f" "DB advanced past the file phase (must lag, never lead)"
        return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4f" "post-files crash left no live journal"
        return
    fi
    if [ "$(cat "$root/usr/bin/kill-target" 2>/dev/null)" != "tool v2" ]; then
        test_fail "Scenario 4f" "post-files crash did not reach the file phase"
        return
    fi

    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4f" "recover failed after post-files crash"
        return
    fi
    if ! grep -qx "1.0.0-1" "$ver_file" ||
       [ "$(cat "$root/usr/bin/kill-target")" != "tool v1" ] ||
       [ -e "$root/usr/share/kill-target/v2" ]; then
        test_fail "Scenario 4f" "recover did not restore a complete v1 after post-files crash"
        return
    fi
    if ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4f" "journal left behind after successful recovery"
        return
    fi

    # Second crash point: DB already switched to v2, sentinel not written.
    SPM_TEST_CRASH_AT=post-db SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || true
    if ! grep -qx "2.0.0-1" "$ver_file"; then
        test_fail "Scenario 4f" "post-db crash did not leave the DB at v2"
        return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4f" "post-db crash left no live journal"
        return
    fi

    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4f" "recover failed after post-db crash"
        return
    fi
    if ! grep -qx "1.0.0-1" "$ver_file" ||
       [ "$(cat "$root/usr/bin/kill-target")" != "tool v1" ] ||
       [ -e "$root/usr/share/kill-target/v2" ]; then
        test_fail "Scenario 4f" "recover did not roll back an uncommitted post-db journal to v1"
        return
    fi

    # Crash after the pre-sentinel uncertain marker was made durable but
    # before .committed was published: the live journal still rolls back and
    # the stale uncertain tag is cleared, never turning it into a commit.
    SPM_TEST_CRASH_AT=commit-marker SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || true
    if ! ls "$root"/var/lib/spm/staging/tx-*/.commit-uncertain >/dev/null 2>&1 ||
       ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1; then
        test_fail "Scenario 4f" "commit-marker crash did not leave journal + uncertain marker only"
        return
    fi
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4f" "recover failed after commit-marker crash"
        return
    fi
    if ! grep -qx "1.0.0-1" "$ver_file" ||
       [ "$(cat "$root/usr/bin/kill-target")" != "tool v1" ] ||
       [ -e "$root/usr/share/kill-target/v2" ] ||
       ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4f" "commit-marker crash did not roll back to complete v1"
        return
    fi

    # Crash after .journal -> .committed but before the sentinel barrier:
    # recovery re-checks the barrier with the durable uncertain marker and
    # keeps the complete new state once confirmed.
    SPM_TEST_CRASH_AT=commit-sentinel SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || true
    if ! ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1 ||
       ! ls "$root"/var/lib/spm/staging/tx-*/.commit-uncertain >/dev/null 2>&1; then
        test_fail "Scenario 4f" "commit-sentinel crash did not retain committed + uncertain markers"
        return
    fi
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4f" "recover failed after commit-sentinel crash"
        return
    fi
    if ! grep -qx "2.0.0-1" "$ver_file" ||
       [ "$(cat "$root/usr/bin/kill-target")" != "tool v2" ] ||
       [ ! -f "$root/usr/share/kill-target/v2" ] ||
       ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4f" "commit-sentinel recovery did not keep the complete new state"
        return
    fi

    # Idempotent second run.
    local out
    out="$("$SPM_BIN" recover --root "$root" 2>&1)"
    if ! printf '%s' "$out" | grep -q "nothing to recover"; then
        test_fail "Scenario 4f" "second recover is not a no-op: $out"
        return
    fi
    test_pass "Scenario 4f: pending journal (post-files/post-db/commit-marker/sentinel) recovery is complete and idempotent"
}

# -----------------------------------------------------------------------------
# Scenario 4g: missing/unusable flock fails closed with zero mutation (no mkdir
# lock fallback)
# -----------------------------------------------------------------------------
test_flock_fail_closed() {
    local tdir="$TEST_TMP/scenario4g"
    local root="$tdir/root"
    local fakebin="$tdir/bin"
    local emptybin="$tdir/empty"
    mkdir -p "$root" "$fakebin" "$emptybin"

    local pkg="$tdir/failclosed-pkg-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg" "failclosed-pkg" "1.0.0" "false" "flock fail-closed test" \
        "usr/bin/failclosed-cli:tool"

    # A flock that exists but cannot execute (returns 127). No fallback to a
    # mkdir lock is allowed: init/install/list must all fail before mutation.
    printf '#!/bin/sh\nexit 127\n' > "$fakebin/flock"
    chmod +x "$fakebin/flock"

    local rc=0
    PATH="$fakebin:$PATH" "$SPM_BIN" init --root "$root" >/dev/null 2>"$tdir/init.err" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 4g" "init succeeded although flock always fails"
        return
    fi
    if [ -e "$root/var/lib/spm" ] || [ -d "$root/var/lib/spm/spm.lock.d" ]; then
        test_fail "Scenario 4g" "init created database/lock state although flock is unusable"
        return
    fi

    rc=0
    PATH="$fakebin:$PATH" "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] || [ -e "$root/usr/bin/failclosed-cli" ] || [ -e "$root/var/lib/spm" ]; then
        test_fail "Scenario 4g" "install was not fail-closed when flock is unusable"
        return
    fi

    rc=0
    PATH="$fakebin:$PATH" "$SPM_BIN" list --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 4g" "list succeeded although flock is unusable"
        return
    fi

    # flock completely absent from PATH: fail before creating the target root.
    local absent_root="$tdir/absent-root"
    rc=0
    PATH="$emptybin" "$SPM_BIN" init --root "$absent_root" >/dev/null 2>"$tdir/absent.err" || rc=$?
    if [ "$rc" -eq 0 ] || [ -e "$absent_root" ] ||
       ! grep -q "flock" "$tdir/absent.err" ||
       ! grep -q "not found in PATH" "$tdir/absent.err"; then
        test_fail "Scenario 4g" "missing flock did not fail closed before touching $absent_root: rc=$rc err=$(cat "$tdir/absent.err" 2>/dev/null)"
        return
    fi
    test_pass "Scenario 4g: missing/unusable flock fails closed with zero target mutation and no mkdir-lock fallback"
}

# -----------------------------------------------------------------------------
# Scenario 4h: journaled remove - crash before the sentinel is rolled back
# -----------------------------------------------------------------------------
test_remove_journaled_recovery() {
    local tdir="$TEST_TMP/scenario4h"
    local root="$tdir/root"
    mkdir -p "$root"

    : > "$root/.spm-test-root"
    local pkg="$tdir/rem-pkg-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg" "rem-pkg" "1.0.0" "false" "remove journal test" \
        "usr/bin/rem-tool:tool" "usr/share/rem/data:data"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4h" "install failed"; return; }

    # Crash right after the DB was detached.
    SPM_TEST_CRASH_AT=remove-post-detach SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" remove rem-pkg --root "$root" >/dev/null 2>&1 || true
    if [ -d "$root/var/lib/spm/installed/rem-pkg" ]; then
        test_fail "Scenario 4h" "DB was not detached before the crash"
        return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4h" "no live journal after the crash"
        return
    fi
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4h" "recover failed after post-detach crash"
        return
    fi
    if [ ! -d "$root/var/lib/spm/installed/rem-pkg" ] ||
       [ "$(cat "$root/usr/bin/rem-tool" 2>/dev/null)" != "tool" ]; then
        test_fail "Scenario 4h" "post-detach crash was not rolled back to a complete package"
        return
    fi

    # Crash after the files were moved to the trash.
    SPM_TEST_CRASH_AT=remove-post-trash SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" remove rem-pkg --root "$root" >/dev/null 2>&1 || true
    if [ -e "$root/usr/bin/rem-tool" ]; then
        test_fail "Scenario 4h" "file still in the live tree (should be in the trash)"
        return
    fi
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4h" "recover failed after post-trash crash"
        return
    fi
    if [ ! -d "$root/var/lib/spm/installed/rem-pkg" ] ||
       [ "$(cat "$root/usr/bin/rem-tool" 2>/dev/null)" != "tool" ]; then
        test_fail "Scenario 4h" "post-trash crash was not rolled back"
        return
    fi

    # A normal remove commits and purges the trash.
    if ! "$SPM_BIN" remove rem-pkg --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4h" "normal remove failed"
        return
    fi
    if [ -e "$root/usr/bin/rem-tool" ] || [ -d "$root/var/lib/spm/installed/rem-pkg" ] ||
       ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4h" "normal remove left files, DB records or staging behind"
        return
    fi
    test_pass "Scenario 4h: journaled remove rolls back on crash and commits cleanly"
}

# -----------------------------------------------------------------------------
# Scenario 4i: remove crash matrix (mid-trash, kill during rollback, mid-detach,
# prep, post-commit, user-edited config, already-missing file, shared dirs)
# -----------------------------------------------------------------------------
test_remove_crash_matrix() {
    local tdir="$TEST_TMP/scenario4i"
    local root="$tdir/root"
    mkdir -p "$root"
    : > "$root/.spm-test-root"

    local pkg="$tdir/mat-pkg-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg" "mat-pkg" "1.0.0" "false" "matrix" \
        "usr/bin/mat-1:one" "usr/bin/mat-2:two" "usr/bin/mat-3:three" "etc/mat.conf:orig"

    crash_remove() {
        SPM_TEST_CRASH_AT="$1" SPM_TEST_CRASH_MODE=kill \
            "$SPM_CRASH_BIN" remove mat-pkg --root "$root" >/dev/null 2>&1 || true
    }
    intact() {
        [ -d "$root/var/lib/spm/installed/mat-pkg" ] &&
        [ "$(cat "$root/usr/bin/mat-1" 2>/dev/null)" = one ] &&
        [ "$(cat "$root/usr/bin/mat-2" 2>/dev/null)" = two ] &&
        [ "$(cat "$root/usr/bin/mat-3" 2>/dev/null)" = three ]
    }
    no_tx() {
        ! ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1
    }

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "install failed"; return; }

    # 1) Mid-trash: exactly one file in the trash, the others still in place.
    crash_remove remove-trash-1
    local present=0 missing=0 f
    for f in usr/bin/mat-1 usr/bin/mat-2 usr/bin/mat-3; do
        if [ -f "$root/$f" ]; then present=$((present + 1)); else missing=$((missing + 1)); fi
    done
    if [ "$present" -eq 0 ] || [ "$missing" -eq 0 ]; then
        test_fail "Scenario 4i" "mid-trash crash did not leave a partial state (present=$present missing=$missing)"
        return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "recover failed after mid-trash"; return; }
    intact || { test_fail "Scenario 4i" "mid-trash not fully rolled back"; return; }

    # 2) Kill during the rollback itself, then recover again.
    crash_remove remove-trash-1
    SPM_TEST_CRASH_AT=rollback-mid SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" recover --root "$root" >/dev/null 2>&1 || true
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4i" "journal was lost before the rollback completed"
        return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "second recover failed"; return; }
    intact || { test_fail "Scenario 4i" "second recovery did not reach the same final state"; return; }

    # 3) Mid-detach: providers already rewritten, package records still there.
    crash_remove remove-mid-detach
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4i" "remove-mid-detach crash left no active journal (hook did not fire)"
        return
    fi
    if [ ! -d "$root/var/lib/spm/installed/mat-pkg" ]; then
        test_fail "Scenario 4i" "mid-detach crash: package records already gone"
        return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "recover failed after mid-detach"; return; }
    intact || { test_fail "Scenario 4i" "mid-detach not restored"; return; }

    # 4) Crash while the journal snapshot is still being prepared (not active).
    crash_remove remove-prep
    intact || { test_fail "Scenario 4i" "prep crash touched DB or files"; return; }
    if ! ls -d "$root"/var/lib/spm/staging/tx-*/.journal.prep >/dev/null 2>&1; then
        test_fail "Scenario 4i" "remove-prep crash left no .journal.prep (hook did not fire)"
        return
    fi
    if ls -d "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4i" "the journal was already active at the prep crash"
        return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "recover failed after prep crash"; return; }
    no_tx || { test_fail "Scenario 4i" "prep leftover was not cleaned"; return; }

    # 5) User-edited config must come back from the trash on rollback.
    printf 'user-edit\n' > "$root/etc/mat.conf"
    crash_remove remove-trash-4
    if [ -e "$root/etc/mat.conf" ]; then
        test_fail "Scenario 4i" "config was not in the trash at this crash point"
        return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "recover failed after config crash"; return; }
    if [ "$(cat "$root/etc/mat.conf" 2>/dev/null)" != "user-edit" ]; then
        test_fail "Scenario 4i" "user-edited config was not restored"
        return
    fi

    # 6) Payload file already missing: remove must still detach the DB.
    rm -f "$root/usr/bin/mat-3"
    "$SPM_BIN" remove mat-pkg --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "remove failed on an already-missing payload file"; return; }
    [ ! -d "$root/var/lib/spm/installed/mat-pkg" ] || { test_fail "Scenario 4i" "DB not detached"; return; }

    # 7) Shared directories survive a clean commit.
    local pkg_a="$tdir/sh-a-1.0.0-1-x86_64.spm.tar.xz" pkg_b="$tdir/sh-b-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg_a" "sh-a" "1.0.0" "false" "shared a" "usr/share/common/a:fa"
    python_pkg_helper create_valid "$pkg_b" "sh-b" "1.0.0" "false" "shared b" "usr/share/common/b:fb"
    "$SPM_BIN" install "$pkg_a" --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg_b" --root "$root" >/dev/null 2>&1
    "$SPM_BIN" remove sh-b --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "remove sh-b failed"; return; }
    if [ ! -f "$root/usr/share/common/a" ] || [ -d "$root/usr/share/common" -a ! -f "$root/usr/share/common/a" ]; then
        :
    fi
    if [ ! -f "$root/usr/share/common/a" ]; then
        test_fail "Scenario 4i" "shared directory content lost"
        return
    fi

    # 8) Post-commit crash: the trash is purged by recovery (empty dirs may stay).
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1
    crash_remove remove-post-commit
    [ ! -d "$root/var/lib/spm/installed/mat-pkg" ] || { test_fail "Scenario 4i" "post-commit: DB not detached"; return; }
    ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1 || { test_fail "Scenario 4i" "post-commit: trash missing"; return; }
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4i" "recover failed after post-commit"; return; }
    no_tx || { test_fail "Scenario 4i" "post-commit trash not purged"; return; }
    [ ! -e "$root/usr/bin/mat-1" ] || { test_fail "Scenario 4i" "post-commit files still live"; return; }

    # 9) Without the test-root marker the crash hook is inert.
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1
    rm -f "$root/.spm-test-root"
    SPM_TEST_CRASH_AT=remove-post-detach "$SPM_CRASH_BIN" remove mat-pkg --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 4i" "hook not inert without the marker"; return; }
    [ ! -d "$root/var/lib/spm/installed/mat-pkg" ] || { test_fail "Scenario 4i" "package not removed without the marker"; return; }

    test_pass "Scenario 4i: remove crash matrix (partial trash, rollback kill, detach, prep, config, missing file, shared dirs, post-commit, inert hook)"
}

# -----------------------------------------------------------------------------
# Scenario 4j: base guard on a fixture - refused without force, nothing touched
# -----------------------------------------------------------------------------
test_base_guard_fixture() {
    local tdir="$TEST_TMP/scenario4j"
    local root="$tdir/root"
    mkdir -p "$root"

    local pkg="$tdir/test-base-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg" "test-base" "1.0.0" "true" "base fixture" \
        "usr/bin/base-tool:base tool"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4j" "install failed"; return; }

    local before_prov before_world
    before_prov="$(sha256sum "$root/var/lib/spm/providers" 2>/dev/null | cut -d' ' -f1)"
    before_world="$(sha256sum "$root/var/lib/spm/world" 2>/dev/null | cut -d' ' -f1)"

    local rc=0 out
    out="$("$SPM_BIN" remove test-base --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ]; then
        test_fail "Scenario 4j" "expected exit 1 for base package without --force, got $rc"
        return
    fi
    if ! printf '%s' "$out" | grep -q "base system package"; then
        test_fail "Scenario 4j" "rejection message unclear: $out"
        return
    fi
    if [ ! -f "$root/usr/bin/base-tool" ] || [ ! -d "$root/var/lib/spm/installed/test-base" ]; then
        test_fail "Scenario 4j" "base guard touched files or DB"
        return
    fi
    if ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4j" "base guard started a transaction"
        return
    fi
    if [ "$(sha256sum "$root/var/lib/spm/providers" 2>/dev/null | cut -d' ' -f1)" != "$before_prov" ] ||
       [ "$(sha256sum "$root/var/lib/spm/world" 2>/dev/null | cut -d' ' -f1)" != "$before_world" ]; then
        test_fail "Scenario 4j" "base guard changed the DB"
        return
    fi

    # --force bypasses the base guard
    if ! "$SPM_BIN" remove --force test-base --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 4j" "--force did not bypass the base guard"
        return
    fi
    if [ -e "$root/usr/bin/base-tool" ] || [ -d "$root/var/lib/spm/installed/test-base" ]; then
        test_fail "Scenario 4j" "forced remove left files or records"
        return
    fi
    test_pass "Scenario 4j: base guard refuses before any transaction; --force bypasses it"
}

# -----------------------------------------------------------------------------
# Scenario 4m: forced remove crash matrix - rollback resurrects, post-commit purges
# -----------------------------------------------------------------------------
test_force_remove_crash() {
    local tdir="$TEST_TMP/scenario4m"
    local root="$tdir/root"
    mkdir -p "$root"
    : > "$root/.spm-test-root"

    # Manifest hash of the DB: fails when an expected file is missing, and the
    # file names are part of the hashed manifest so a swap or loss is visible.
    db_manifest() {
        local db="$1/var/lib/spm" f line manifest=""
        for f in providers world; do
            [ -f "$db/$f" ] || return 1
            line="$(sha256sum "$db/$f")" || return 1
            manifest="$manifest$f ${line%% *}
"
        done
        for f in $(cd "$db" && find rdeps -type f | LC_ALL=C sort); do
            line="$(sha256sum "$db/$f")" || return 1
            manifest="$manifest$f ${line%% *}
"
        done
        printf '%s' "$manifest" | sha256sum | cut -d' ' -f1
    }

    local pkg_dep="$tdir/test-dep-1.0.0-1-x86_64.spm.tar.xz"
    local pkg="$tdir/test-force-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$pkg_dep" "test-dep" "1.0.0" "false" "dep fixture" \
        "usr/lib/libdep-test.so:dep"
    python_pkg_helper create_with_deps "$pkg" "test-force" "1.0.0" "test-dep" \
        "usr/bin/force-tool:force tool" "usr/share/force/data:data"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg_dep" --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4m" "dep install failed"; return; }
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4m" "install failed"; return; }

    # The initial state must really contain the entries the rollback restores.
    if ! grep -q "force-tool" "$root/var/lib/spm/providers" ||
       ! grep -q "test-force" "$root/var/lib/spm/rdeps/test-dep" ||
       ! grep -q "test-force" "$root/var/lib/spm/world"; then
        test_fail "Scenario 4m" "initial DB state is missing the entries under test"
        return
    fi
    local db_ref
    db_ref="$(db_manifest "$root")" || { test_fail "Scenario 4m" "cannot snapshot DB"; return; }

    # --- Phase 1: crash with at least one payload already in the trash ------
    SPM_TEST_CRASH_AT=remove-trash-1 SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" remove --force test-force --root "$root" >/dev/null 2>&1 || true
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "Scenario 4m" "phase 1: no live journal (crash did not reach the trash phase)"
        return
    fi
    if ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1; then
        test_fail "Scenario 4m" "phase 1: sentinel already written"
        return
    fi
    if [ -d "$root/var/lib/spm/installed/test-force" ]; then
        test_fail "Scenario 4m" "phase 1: DB not detached before the crash"
        return
    fi
    local gone=0 f
    for f in usr/bin/force-tool usr/share/force/data; do
        [ -e "$root/$f" ] || gone=$((gone + 1))
    done
    if [ "$gone" -eq 0 ] || [ "$gone" -eq 2 ]; then
        test_fail "Scenario 4m" "phase 1: expected exactly one payload in the trash, gone=$gone"
        return
    fi

    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4m" "recover failed"; return; }
    if [ "$(cat "$root/usr/bin/force-tool" 2>/dev/null)" != "force tool" ] ||
       [ "$(cat "$root/usr/share/force/data" 2>/dev/null)" != "data" ] ||
       [ ! -d "$root/var/lib/spm/installed/test-force" ]; then
        test_fail "Scenario 4m" "rollback did not restore every payload"
        return
    fi
    if [ "$(db_manifest "$root")" != "$db_ref" ]; then
        test_fail "Scenario 4m" "rollback did not restore the DB (providers/world/rdeps)"
        return
    fi
    if ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4m" "journal not cleaned after rollback"
        return
    fi

    # --- Phase 2: crash after the sentinel, before the purge ----------------
    SPM_TEST_CRASH_AT=remove-post-commit SPM_TEST_CRASH_MODE=kill \
        "$SPM_CRASH_BIN" remove --force test-force --root "$root" >/dev/null 2>&1 || true
    if [ -d "$root/var/lib/spm/installed/test-force" ]; then
        test_fail "Scenario 4m" "phase 2: DB not detached"
        return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1; then
        test_fail "Scenario 4m" "phase 2: no sentinel (removal did not crash where expected)"
        return
    fi
    if [ -z "$(find "$root/var/lib/spm/staging" -name 'force-tool' 2>/dev/null)" ]; then
        test_fail "Scenario 4m" "phase 2: payload not in the trash"
        return
    fi

    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "Scenario 4m" "recover failed (post-commit)"; return; }
    if [ -e "$root/usr/bin/force-tool" ] || [ -d "$root/var/lib/spm/installed/test-force" ]; then
        test_fail "Scenario 4m" "post-commit recovery resurrected the removed package"
        return
    fi
    if ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 4m" "post-commit recovery left the trash behind"
        return
    fi
    test_pass "Scenario 4m: forced-remove crashes are rolled back (payload + DB) or purged according to the sentinel"
}

# -----------------------------------------------------------------------------
# Scenario 4n: the real boot-critical packages are marked base=true
# -----------------------------------------------------------------------------
test_real_base_metadata() {
    local p file
    for p in ninit kernel musl busybox spm; do
        file="$REPO_ROOT/packages/$p/.META/package"
        if [ ! -f "$file" ]; then
            test_fail "Scenario 4n" "missing metadata for $p"
            return
        fi
        # Same contract as spm's get_val: first base= line, value after the
        # first '=', only CR/LF stripped (trailing spaces are NOT valid).
        if [ "$(grep -E "^[[:space:]]*base=" "$file" | head -n 1 | cut -d= -f2- | tr -d '\r\n')" != "true" ]; then
            test_fail "Scenario 4n" "$p is not marked base=true (remove would not be guarded)"
            return
        fi
    done
    test_pass "Scenario 4n: ninit, kernel, musl, busybox and spm are marked base=true"
}

# -----------------------------------------------------------------------------
# Scenario 5: Base package file claim
# -----------------------------------------------------------------------------
test_base_package_file_claim() {
    local tdir="$TEST_TMP/scenario5"
    local root="$tdir/root"
    local user_pkg="$tdir/user-claim-1.0.0-1-x86_64.spm.tar.xz"
    local base_pkg="$tdir/base-core-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root/bin"

    python_pkg_helper create_valid "$user_pkg" "user-claim" "1.0.0" "false" "User package cannot claim" \
        "bin/busybox:overwritten by user"
    python_pkg_helper create_valid "$base_pkg" "base-core" "1.0.0" "true" "Base package claim" \
        "bin/busybox:claimed by base"

    # Pre-create an unowned file matching the base payload (type, mode, bytes).
    printf 'claimed by base' > "$root/bin/busybox"
    chmod 0755 "$root/bin/busybox"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # User package (base=false) must abort when encountering pre-existing unowned file
    local exit_user=0
    "$SPM_BIN" install "$user_pkg" --root "$root" >/dev/null 2>&1 || exit_user=$?
    if [ "$exit_user" -ne 1 ]; then
        test_fail "Scenario 5" "User package erroneously claimed unowned file (expected exit 1, got $exit_user)"
        return
    fi

    # A base package may not claim a differing pre-existing file either
    local mismatch_pkg="$tdir/base-mismatch-1.0.0-1-x86_64.spm.tar.xz"
    python_pkg_helper create_valid "$mismatch_pkg" "base-mismatch" "1.0.0" "true" "Base mismatch" \
        "bin/busybox:different bytes"
    local exit_mismatch=0
    "$SPM_BIN" install "$mismatch_pkg" --root "$root" >/dev/null 2>&1 || exit_mismatch=$?
    if [ "$exit_mismatch" -eq 0 ]; then
        test_fail "Scenario 5" "Base package silently replaced a differing unowned file"
        return
    fi
    if [ "$(cat "$root/bin/busybox")" != "claimed by base" ]; then
        test_fail "Scenario 5" "Rejected base claim modified the pre-existing file"
        return
    fi

    # Base package (base=true) must succeed and claim matching unowned rootfs file
    local exit_base=0
    "$SPM_BIN" install "$base_pkg" --root "$root" >/dev/null 2>&1 || exit_base=$?
    if [ "$exit_base" -ne 0 ]; then
        test_fail "Scenario 5" "Base package failed to claim unowned file (expected exit 0, got $exit_base)"
        return
    fi

    # Verify providers records ownership
    if ! grep -q "base-core" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 5" "Base package not registered in providers index"
        return
    fi

    test_pass "Scenario 5: Base package file claim (base=true successfully claims unowned rootfs files)"
}

# -----------------------------------------------------------------------------
# Scenario 6: Bottom-up removal
# -----------------------------------------------------------------------------
test_bottom_up_removal() {
    local tdir="$TEST_TMP/scenario6"
    local root="$tdir/root"
    local pkg="$tdir/pkg-remove-test-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root/usr/bin" "$root/etc"

    # Keep a shared file in /usr/bin to prove shared directory preservation
    echo "shared tool" > "$root/usr/bin/keep-shared"
    echo "shared conf" > "$root/etc/system.conf"

    python_pkg_helper create_valid "$pkg" "pkg-remove-test" "1.0.0" "false" "Removal test package" \
        "usr/bin/removable-app:echo removable" \
        "usr/share/pkg-remove-test/nested/data.txt:nested payload data"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    if ! "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 6" "Package installation failed prior to removal"
        return
    fi

    # Confirm installation
    [ -f "$root/usr/bin/removable-app" ] || { test_fail "Scenario 6" "removable-app not present"; return; }
    [ -f "$root/usr/share/pkg-remove-test/nested/data.txt" ] || { test_fail "Scenario 6" "data.txt not present"; return; }

    # Perform removal
    if ! "$SPM_BIN" remove "pkg-remove-test" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 6" "spm remove command failed"
        return
    fi

    # Verify package files removed
    if [ -f "$root/usr/bin/removable-app" ]; then
        test_fail "Scenario 6" "File usr/bin/removable-app was not removed"
        return
    fi
    if [ -f "$root/usr/share/pkg-remove-test/nested/data.txt" ]; then
        test_fail "Scenario 6" "File usr/share/pkg-remove-test/nested/data.txt was not removed"
        return
    fi

    # Verify empty directories removed bottom-up
    if [ -d "$root/usr/share/pkg-remove-test/nested" ] || [ -d "$root/usr/share/pkg-remove-test" ]; then
        test_fail "Scenario 6" "Empty package directories were not pruned bottom-up"
        return
    fi

    # Verify shared non-empty directories preserved
    if [ ! -d "$root/usr/bin" ] || [ ! -f "$root/usr/bin/keep-shared" ]; then
        test_fail "Scenario 6" "Shared directory /usr/bin or preserved file damaged during removal!"
        return
    fi
    if [ ! -f "$root/etc/system.conf" ]; then
        test_fail "Scenario 6" "Shared directory /etc or preserved conf damaged!"
        return
    fi

    # Verify DB index cleanup
    if [ -d "$root/var/lib/spm/installed/pkg-remove-test" ]; then
        test_fail "Scenario 6" "DB installed/ directory not removed for package"
        return
    fi
    if grep -q "pkg-remove-test" "$root/var/lib/spm/world" 2>/dev/null; then
        test_fail "Scenario 6" "Package still present in DB world"
        return
    fi

    test_pass "Scenario 6: Bottom-up removal (files & empty dirs pruned, shared dirs preserved)"
}

# -----------------------------------------------------------------------------
# Scenario 7: Rollback verification
# -----------------------------------------------------------------------------
test_rollback_verification() {
    local tdir="$TEST_TMP/scenario7"
    local root="$tdir/root"
    local pkg="$tdir/pkg-rollback-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    # Create package with corrupted SHA256 checksum to trigger staging verification failure
    python_pkg_helper create_corrupted_sha "$pkg" "pkg-rollback" "usr/bin/corrupted-tool" "payload data"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    local exit_code=0
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 7" "Expected exit code 1 for corrupted checksum, got $exit_code"
        return
    fi

    # Verify zero residue on target rootfs
    if [ -f "$root/usr/bin/corrupted-tool" ]; then
        test_fail "Scenario 7" "File committed to disk despite staging failure!"
        return
    fi

    # Verify staging directory wiped (zero residue)
    local staging_residue
    staging_residue="$(find "$root/var/lib/spm/staging" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
    if [ -n "$staging_residue" ]; then
        test_fail "Scenario 7" "Staging directory residue found after rollback: $staging_residue"
        return
    fi

    # Verify zero residue in DB
    if [ -d "$root/var/lib/spm/installed/pkg-rollback" ]; then
        test_fail "Scenario 7" "DB installed/ record created despite failure"
        return
    fi
    if grep -q "pkg-rollback" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 7" "DB providers contains corrupted package entry"
        return
    fi

    test_pass "Scenario 7: Rollback verification (staging failure leaves zero residue on disk or DB)"
}

# -----------------------------------------------------------------------------
# Scenario 8: Forbidden ninit snippet (e.g. respawn:kill -9 1)
# -----------------------------------------------------------------------------
test_forbidden_ninit_snippet() {
    local tdir="$TEST_TMP/scenario8"
    local root="$tdir/root"
    local pkg="$tdir/pkg-bad-service-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    # Craft package with forbidden ninit command snippet
    python_pkg_helper create_forbidden_service "$pkg" "bad-service-pkg" "evil" "evil:respawn:kill -9 1"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    local exit_code=0
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 8" "Expected exit code 1 for forbidden ninit snippet, got $exit_code"
        return
    fi

    # Verify service file was not placed on disk
    if [ -f "$root/usr/share/ninit/services/evil.service" ]; then
        test_fail "Scenario 8" "Forbidden service snippet installed to disk!"
        return
    fi

    # Verify staging directory wiped (zero residue)
    local staging_residue
    staging_residue="$(find "$root/var/lib/spm/staging" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
    if [ -n "$staging_residue" ]; then
        test_fail "Scenario 8" "Staging directory residue found after forbidden snippet rejection: $staging_residue"
        return
    fi

    # Verify zero residue in DB
    if [ -d "$root/var/lib/spm/installed/bad-service-pkg" ]; then
        test_fail "Scenario 8" "DB installed record created despite forbidden snippet"
        return
    fi

    test_pass "Scenario 8: Forbidden ninit snippet (rejected with exit 1 and zero disk residue)"
}

# -----------------------------------------------------------------------------
# Scenario 9: Active binary replacement (atomic rename avoiding ETXTBSY)
# -----------------------------------------------------------------------------
test_active_binary_replacement() {
    local tdir="$TEST_TMP/scenario9"
    local root="$tdir/root"
    local bin_v1="$tdir/daemon_v1"
    local bin_v2="$tdir/daemon_v2"
    local src_c="$tdir/daemon.c"
    local pkg_v1="$tdir/daemon-pkg-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_v2="$tdir/daemon-pkg-2.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    # Compile a minimal long-running daemon binary in C
    cat > "$src_c" <<'EOF'
#include <unistd.h>
int main(void) {
    while (1) {
        usleep(50000);
    }
    return 0;
}
EOF
    gcc -O2 -o "$bin_v1" "$src_c"

    # Create v2 binary with distinct payload
    cat > "$tdir/daemon2.c" <<'EOF'
#include <unistd.h>
const char *ver = "v2.0.0";
int main(void) {
    while (1) {
        usleep(50000);
    }
    return 0;
}
EOF
    gcc -O2 -o "$bin_v2" "$tdir/daemon2.c"

    python_pkg_helper create_binary_pkg "$pkg_v1" "daemon-pkg" "1.0.0" "usr/bin/my-daemon" "$bin_v1"
    python_pkg_helper create_binary_pkg "$pkg_v2" "daemon-pkg" "2.0.0" "usr/bin/my-daemon" "$bin_v2"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Install version 1
    if ! "$SPM_BIN" install "$pkg_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 9" "Initial install of daemon binary failed"
        return
    fi

    # Start the daemon running from target rootfs
    "$root/usr/bin/my-daemon" &
    local daemon_pid=$!

    # Bounded poll: verify daemon process is active
    local running=false
    for _ in $(seq 1 10); do
        if kill -0 "$daemon_pid" 2>/dev/null; then
            running=true
            break
        fi
        sleep 0.05
    done

    if [ "$running" != "true" ]; then
        test_fail "Scenario 9" "Failed to start background daemon process"
        return
    fi

    # Under Linux, executing binaries return ETXTBSY if overwritten in-place with cp.
    # Atomic rename (mv) succeeds without error.
    local install_status=0
    "$SPM_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || install_status=$?

    # Clean up running daemon process immediately
    kill -9 "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true

    if [ "$install_status" -ne 0 ]; then
        test_fail "Scenario 9" "Binary replacement of running daemon failed (likely ETXTBSY)"
        return
    fi

    test_pass "Scenario 9: Active binary replacement (atomic rename replaces running daemon binary without ETXTBSY)"
}

# -----------------------------------------------------------------------------
# Scenario 10: Query and info subcommands
# -----------------------------------------------------------------------------
test_query_and_info() {
    local tdir="$TEST_TMP/scenario10"
    local root="$tdir/root"
    local pkg="$tdir/pkg-info-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    python_pkg_helper create_valid "$pkg" "pkg-info" "1.2.3" "false" "Information reporting test package" \
        "usr/bin/info-tool:echo info"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1

    # Test query with absolute path
    local q_out
    q_out="$("$SPM_BIN" query "/usr/bin/info-tool" --root "$root" 2>/dev/null || true)"
    if ! echo "$q_out" | grep -q "pkg-info"; then
        # Also test query with relative path
        q_out="$("$SPM_BIN" query "usr/bin/info-tool" --root "$root" 2>/dev/null || true)"
        if ! echo "$q_out" | grep -q "pkg-info"; then
            test_fail "Scenario 10" "Query for /usr/bin/info-tool failed to return pkg-info (got: $q_out)"
            return
        fi
    fi

    # Test query for unmanaged path returns non-zero
    local q_missing_exit=0
    "$SPM_BIN" query "/usr/bin/unmanaged-path" --root "$root" >/dev/null 2>&1 || q_missing_exit=$?
    if [ "$q_missing_exit" -eq 0 ]; then
        test_fail "Scenario 10" "Query on unmanaged path unexpectedly returned 0"
        return
    fi

    # Test info subcommand
    local info_out
    info_out="$("$SPM_BIN" info "pkg-info" --root "$root" 2>/dev/null || true)"
    if ! echo "$info_out" | grep -q "1.2.3"; then
        test_fail "Scenario 10" "Info output missing package version (got: $info_out)"
        return
    fi

    # Test list subcommand
    local list_out
    list_out="$("$SPM_BIN" list --root "$root" 2>/dev/null || true)"
    if ! echo "$list_out" | grep -q "pkg-info"; then
        test_fail "Scenario 10" "List output missing pkg-info (got: $list_out)"
        return
    fi

    test_pass "Scenario 10: Query and info subcommands (accurate metadata reporting and provider lookups)"
}

# -----------------------------------------------------------------------------
# Scenario 11: Concurrency lock test (fail-fast against a held exclusive lock)
# -----------------------------------------------------------------------------
test_concurrency_lock() {
    local tdir="$TEST_TMP/scenario11"
    local root="$tdir/root"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    local lockfile="$root/var/lib/spm/spm.lock"

    local ready_fifo="$tdir/lock_acquired.fifo"
    local release_fifo="$tdir/release_lock.fifo"
    mkfifo "$ready_fifo" "$release_fifo"

    # Acquire an exclusive flock in a subshell background job
    (
        exec 8>"$lockfile"
        flock -x 8
        # Signal readiness: lock is held!
        printf 'READY\n' > "$ready_fifo"
        # Wait for release signal
        read -r _ < "$release_fifo"
    ) &
    local holder_pid=$!

    # Read from ready_fifo: guarantees the lock is 100% held before proceeding
    local signal
    read -r signal < "$ready_fifo"

    # A reader must fail fast with a clear diagnostic naming the lock path and
    # the other spm process; it must not queue behind the writer.
    local rc=0
    timeout 5 "$SPM_BIN" list --root "$root" >"$tdir/list.out" 2>"$tdir/list.err" || rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ]; then
        test_fail "Scenario 11" "list did not fail fast while exclusive lock was held (rc=$rc)"
        printf 'RELEASE\n' > "$release_fifo"
        wait "$holder_pid" 2>/dev/null || true
        rm -f "$ready_fifo" "$release_fifo"
        return
    fi
    if ! grep -qF "$lockfile" "$tdir/list.err" ||
       ! grep -qi "another spm process holds it" "$tdir/list.err"; then
        test_fail "Scenario 11" "contention diagnostic missing lock path or holder explanation: $(cat "$tdir/list.err")"
        printf 'RELEASE\n' > "$release_fifo"
        wait "$holder_pid" 2>/dev/null || true
        rm -f "$ready_fifo" "$release_fifo"
        return
    fi

    # Release lock
    printf 'RELEASE\n' > "$release_fifo"

    wait "$holder_pid" 2>/dev/null || true

    rm -f "$ready_fifo" "$release_fifo"

    if ! "$SPM_BIN" list --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 11" "list failed after lock release"
        return
    fi

    test_pass "Scenario 11: competing spm commands fail fast on a held exclusive flock with lock path diagnostic"
}

# -----------------------------------------------------------------------------
# Scenario 12: Reverse dependency blocking (rdeps guard on remove)
# -----------------------------------------------------------------------------
test_reverse_dependency_blocking() {
    local tdir="$TEST_TMP/scenario12"
    local root="$tdir/root"
    local pkg_dep="$tdir/pkg-dep-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_app="$tdir/pkg-app-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    # Base dependency package
    python_pkg_helper create_valid "$pkg_dep" "pkg-dep" "1.0.0" "false" "Dependency base package" \
        "usr/lib/libdep.so:dep library content"

    # Dependent package declaring dependency on pkg-dep
    python_pkg_helper create_with_deps "$pkg_app" "pkg-app" "1.0.0" "pkg-dep" \
        "usr/bin/app-bin:app binary depending on dep"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Install both packages
    "$SPM_BIN" install "$pkg_dep" --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg_app" --root "$root" >/dev/null 2>&1

    # Attempt to remove dependency while dependent package is still installed
    local remove_dep_exit=0
    "$SPM_BIN" remove "pkg-dep" --root "$root" >/dev/null 2>&1 || remove_dep_exit=$?

    if [ "$remove_dep_exit" -ne 1 ]; then
        test_fail "Scenario 12" "Expected exit code 1 when removing required dependency, got $remove_dep_exit"
        return
    fi

    # The rejection happens before any journal is activated
    if ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Scenario 12" "Blocked remove started a transaction (staging dir exists)"
        return
    fi

    # Verify dependency files and DB records were NOT removed
    if [ ! -f "$root/usr/lib/libdep.so" ]; then
        test_fail "Scenario 12" "Dependency file was removed despite active reverse dependency!"
        return
    fi
    if [ ! -d "$root/var/lib/spm/installed/pkg-dep" ]; then
        test_fail "Scenario 12" "Dependency package was removed from DB installed/"
        return
    fi

    # Now remove dependent package first -> must succeed
    if ! "$SPM_BIN" remove "pkg-app" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 12" "Failed to remove dependent package"
        return
    fi

    # Now removal of dependency must succeed
    if ! "$SPM_BIN" remove "pkg-dep" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 12" "Failed to remove dependency after dependent was uninstalled"
        return
    fi

    # Verify dependency file is now cleaned up
    if [ -f "$root/usr/lib/libdep.so" ]; then
        test_fail "Scenario 12" "Dependency file still present after uninstallation"
        return
    fi

    test_pass "Scenario 12: Reverse dependency blocking (spm remove blocks when package has active dependents)"
}

# -----------------------------------------------------------------------------
# Scenario 13: .META/files traversal rejection
# -----------------------------------------------------------------------------
test_meta_files_traversal_rejection() {
    local tdir="$TEST_TMP/scenario13"
    local root="$tdir/root"
    local pkg_rel="$tdir/pkg-rel-trav-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_abs="$tdir/pkg-abs-trav-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Test 1: Relative path traversal inside .META/files
    python_pkg_helper create_meta_traversal "$pkg_rel" "pkg-rel-trav" "../../etc/passwd"
    local exit_rel=0
    "$SPM_BIN" install "$pkg_rel" --root "$root" >/dev/null 2>&1 || exit_rel=$?
    if [ "$exit_rel" -ne 1 ]; then
        test_fail "Scenario 13" "Expected exit code 1 for relative traversal in .META/files, got $exit_rel"
        return
    fi

    # Test 2: Leading slash inside .META/files
    python_pkg_helper create_meta_traversal "$pkg_abs" "pkg-abs-trav" "/etc/shadow"
    local exit_abs=0
    "$SPM_BIN" install "$pkg_abs" --root "$root" >/dev/null 2>&1 || exit_abs=$?
    if [ "$exit_abs" -ne 1 ]; then
        test_fail "Scenario 13" "Expected exit code 1 for leading slash in .META/files, got $exit_abs"
        return
    fi

    # Assert neither package was installed to DB
    if [ -d "$root/var/lib/spm/installed/pkg-rel-trav" ] || [ -d "$root/var/lib/spm/installed/pkg-abs-trav" ]; then
        test_fail "Scenario 13" "Forged package record created in DB installed/"
        return
    fi

    test_pass "Scenario 13: .META/files traversal rejection (relative and absolute paths rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 14: .META/files mismatch rejection
# -----------------------------------------------------------------------------
test_meta_files_mismatch_rejection() {
    local tdir="$TEST_TMP/scenario14"
    local root="$tdir/root"
    local pkg_unrec="$tdir/pkg-unrec-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_ghost="$tdir/pkg-ghost-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Test 1: Unrecorded file in staging payload (not in .META/files)
    python_pkg_helper create_unrecorded_staging "$pkg_unrec" "pkg-unrec" "usr/bin/unrecorded" "bad content"
    local exit_unrec=0
    "$SPM_BIN" install "$pkg_unrec" --root "$root" >/dev/null 2>&1 || exit_unrec=$?
    if [ "$exit_unrec" -ne 1 ]; then
        test_fail "Scenario 14" "Expected exit code 1 for unrecorded file in staging, got $exit_unrec"
        return
    fi
    if [ -f "$root/usr/bin/unrecorded" ]; then
        test_fail "Scenario 14" "Unrecorded file was extracted to disk!"
        return
    fi

    # Test 2: Ghost entry in .META/files (not in staging payload)
    python_pkg_helper create_ghost_entry "$pkg_ghost" "pkg-ghost" "usr/bin/ghost"
    local exit_ghost=0
    "$SPM_BIN" install "$pkg_ghost" --root "$root" >/dev/null 2>&1 || exit_ghost=$?
    if [ "$exit_ghost" -ne 1 ]; then
        test_fail "Scenario 14" "Expected exit code 1 for ghost entry in .META/files, got $exit_ghost"
        return
    fi

    # Verify zero residue in DB
    if [ -d "$root/var/lib/spm/installed/pkg-unrec" ] || [ -d "$root/var/lib/spm/installed/pkg-ghost" ]; then
        test_fail "Scenario 14" "DB records created despite parity mismatch"
        return
    fi

    test_pass "Scenario 14: .META/files mismatch rejection (unrecorded payload and ghost entry rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 15: Regular file rollback restoration
# -----------------------------------------------------------------------------
test_regular_file_rollback_restoration() {
    local tdir="$TEST_TMP/scenario15"
    local root="$tdir/root"
    local pkg_v1="$tdir/pkg-rollback-reg-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_v2="$tdir/pkg-rollback-reg-2.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # 1. Install valid version 1 with existing regular file
    python_pkg_helper create_valid "$pkg_v1" "pkg-rollback-reg" "1.0.0" "false" "Rollback regular file test" \
        "usr/bin/target-regular:original regular file content"

    if ! "$SPM_BIN" install "$pkg_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 15" "Initial install of pkg-rollback-reg v1 failed"
        return
    fi

    local orig_content
    orig_content="$(cat "$root/usr/bin/target-regular")"
    if [ "$orig_content" != "original regular file content" ]; then
        test_fail "Scenario 15" "Target regular file was not properly installed initially"
        return
    fi

    # 2. Create a read-only directory to force step 5 commit failure
    mkdir -p "$root/readonly_dir"
    chmod 555 "$root/readonly_dir"

    # 3. Create version 2 which replaces target-regular and attempts to write into readonly_dir
    python_pkg_helper create_valid "$pkg_v2" "pkg-rollback-reg" "2.0.0" "false" "Rollback regular file test v2" \
        "usr/bin/target-regular:compromised new content" \
        "readonly_dir/cannot_write.txt:unreachable payload"

    local exit_code=0
    "$SPM_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || exit_code=$?

    # Restore write permission for directory cleanup if directory was not rmdir'd
    chmod 755 "$root/readonly_dir" 2>/dev/null || true

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 15" "Expected exit code 1 on commit failure, got $exit_code"
        return
    fi

    # 4. Assert regular file restored with original content
    if [ ! -f "$root/usr/bin/target-regular" ]; then
        test_fail "Scenario 15" "Target regular file missing after rollback (find precedence bug reproduced!)"
        return
    fi

    local restored_content
    restored_content="$(cat "$root/usr/bin/target-regular")"
    if [ "$restored_content" != "original regular file content" ]; then
        test_fail "Scenario 15" "Target regular file content not restored (got: '$restored_content')"
        return
    fi

    # Assert unreachable payload was never committed
    if [ -f "$root/readonly_dir/cannot_write.txt" ]; then
        test_fail "Scenario 15" "Failed payload file committed despite failure!"
        return
    fi

    test_pass "Scenario 15: Regular file rollback restoration (commit failure restores regular file from backup)"
}

# -----------------------------------------------------------------------------
# Scenario 16: Unified DB rollback
# -----------------------------------------------------------------------------
test_unified_db_rollback() {
    local tdir="$TEST_TMP/scenario16"
    local root="$tdir/root"
    local pkg_dep="$tdir/pkg-dep-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_db_v1="$tdir/pkg-db-fail-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_db_v2="$tdir/pkg-db-fail-2.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # 1. Install dependency package
    python_pkg_helper create_valid "$pkg_dep" "pkg-dep" "1.0.0" "false" "Dependency base" \
        "usr/lib/libdep.so:dep library content"
    if ! "$SPM_BIN" install "$pkg_dep" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 16" "Install of dependency package failed"
        return
    fi

    # 2. Install pre-install state (v1)
    python_pkg_helper create_with_deps "$pkg_db_v1" "pkg-db-fail" "1.0.0" "pkg-dep" \
        "usr/bin/db-tool:v1 tool content"

    if ! "$SPM_BIN" install "$pkg_db_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 16" "Initial install of v1 failed"
        return
    fi

    # 3. Force step 6 DB commit failure by replacing rdeps/pkg-dep record with a directory
    rm -f "$root/var/lib/spm/rdeps/pkg-dep"
    mkdir -p "$root/var/lib/spm/rdeps/pkg-dep"

    # 4. Build v2 package
    python_pkg_helper create_with_deps "$pkg_db_v2" "pkg-db-fail" "2.0.0" "pkg-dep" \
        "usr/bin/db-tool:v2 tool content"

    local exit_code=0
    "$SPM_BIN" install "$pkg_db_v2" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 16" "Expected exit code 1 for DB commit failure, got $exit_code"
        return
    fi

    # 5. Assert filesystem rollback restored pre-install regular file content
    if [ ! -f "$root/usr/bin/db-tool" ]; then
        test_fail "Scenario 16" "Tool binary missing on disk after DB rollback"
        return
    fi
    local cur_content
    cur_content="$(cat "$root/usr/bin/db-tool")"
    if [ "$cur_content" != "v1 tool content" ]; then
        test_fail "Scenario 16" "Tool binary was not rolled back to v1 (got: '$cur_content')"
        return
    fi

    # 6. Assert database state restored from journal snapshot
    local ver_restored
    ver_restored="$(cat "$root/var/lib/spm/installed/pkg-db-fail/version" 2>/dev/null || true)"
    if [ "$ver_restored" != "1.0.0-1" ]; then
        test_fail "Scenario 16" "DB version mismatch after rollback (expected 1.0.0-1, got: '$ver_restored')"
        return
    fi

    if [ ! -f "$root/var/lib/spm/installed/pkg-db-fail/package" ]; then
        test_fail "Scenario 16" "DB installed package metadata missing after rollback"
        return
    fi
    if ! grep -q "^pkg-db-fail$" "$root/var/lib/spm/world" 2>/dev/null; then
        test_fail "Scenario 16" "Package missing from DB world after rollback"
        return
    fi
    if ! grep -q "pkg-db-fail" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 16" "Package missing from DB providers after rollback"
        return
    fi

    test_pass "Scenario 16: Unified DB rollback (DB commit failure rolls back filesystem and restores DB snapshot)"
}

# -----------------------------------------------------------------------------
# Scenario 17: Destination symlink escape rejection
# -----------------------------------------------------------------------------
test_destination_symlink_escape_rejection() {
    local tdir="$TEST_TMP/scenario17"
    local root="$tdir/root"
    local outside="$tdir/outside_target"
    local pkg="$tdir/pkg-dest-symlink-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root" "$outside"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Create symlinked directory in target pointing outside target root
    ln -s "$outside" "$root/escaped_dir"

    # Package attempts to write a file into escaped_dir
    python_pkg_helper create_valid "$pkg" "pkg-dest-symlink" "1.0.0" "false" "Dest symlink test" \
        "escaped_dir/compromised.txt:outside payload"

    local exit_code=0
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 17" "Expected exit code 1 for destination symlink escape, got $exit_code"
        return
    fi

    # Assert no file was written to outside directory or target root
    if [ -f "$outside/compromised.txt" ]; then
        test_fail "Scenario 17" "File was written outside target root through destination symlink!"
        return
    fi
    if [ -f "$root/escaped_dir/compromised.txt" ]; then
        test_fail "Scenario 17" "File exists inside escaped destination!"
        return
    fi

    # Assert DB is clean
    if [ -d "$root/var/lib/spm/installed/pkg-dest-symlink" ]; then
        test_fail "Scenario 17" "DB record created despite destination symlink rejection"
        return
    fi

    test_pass "Scenario 17: Destination symlink escape rejection (symlinked destination parent rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 18: Fail-closed checksum verification
# -----------------------------------------------------------------------------
test_fail_closed_checksum() {
    local tdir="$TEST_TMP/scenario18"
    local root="$tdir/root"
    local pkg_no_sha="$tdir/pkg-no-sha-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_bad_sha="$tdir/pkg-bad-sha-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_missing_sha="$tdir/pkg-missing-sha-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_ghost_sha="$tdir/pkg-ghost-sha-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # 1. Missing .META/sha256 manifest
    python_pkg_helper create_missing_sha "$pkg_no_sha" "pkg-no-sha" "usr/bin/tool:payload"
    local exit_no_sha=0
    "$SPM_BIN" install "$pkg_no_sha" --root "$root" >/dev/null 2>&1 || exit_no_sha=$?
    if [ "$exit_no_sha" -ne 1 ]; then
        test_fail "Scenario 18" "Expected exit code 1 for missing .META/sha256, got $exit_no_sha"
        return
    fi

    # 2. Malformed hash (32-char MD5 instead of 64-char SHA-256)
    python_pkg_helper create_malformed_sha "$pkg_bad_sha" "pkg-bad-sha" \
        "d41d8cd98f00b204e9800998ecf8427e  usr/bin/tool" "usr/bin/tool:payload"
    local exit_bad_sha=0
    "$SPM_BIN" install "$pkg_bad_sha" --root "$root" >/dev/null 2>&1 || exit_bad_sha=$?
    if [ "$exit_bad_sha" -ne 1 ]; then
        test_fail "Scenario 18" "Expected exit code 1 for malformed hash in .META/sha256, got $exit_bad_sha"
        return
    fi

    # 3. Missing file checksum (payload has 2 regular files, sha256 only has 1)
    python_pkg_helper create_missing_file_sha "$pkg_missing_sha" "pkg-missing-sha" \
        "usr/bin/tool1" "data1" "usr/bin/tool2" "data2"
    local exit_missing_sha=0
    "$SPM_BIN" install "$pkg_missing_sha" --root "$root" >/dev/null 2>&1 || exit_missing_sha=$?
    if [ "$exit_missing_sha" -ne 1 ]; then
        test_fail "Scenario 18" "Expected exit code 1 for payload file missing from .META/sha256, got $exit_missing_sha"
        return
    fi

    # 4. Ghost checksum in .META/sha256 (checksum entry with no corresponding payload file)
    python_pkg_helper create_ghost_sha "$pkg_ghost_sha" "pkg-ghost-sha" "usr/bin/nonexistent" "usr/bin/tool:data"
    local exit_ghost_sha=0
    "$SPM_BIN" install "$pkg_ghost_sha" --root "$root" >/dev/null 2>&1 || exit_ghost_sha=$?
    if [ "$exit_ghost_sha" -ne 1 ]; then
        test_fail "Scenario 18" "Expected exit code 1 for ghost checksum in .META/sha256, got $exit_ghost_sha"
        return
    fi

    # Assert zero residue
    if [ -d "$root/var/lib/spm/installed/pkg-no-sha" ] || [ -d "$root/var/lib/spm/installed/pkg-bad-sha" ] || \
       [ -d "$root/var/lib/spm/installed/pkg-missing-sha" ] || [ -d "$root/var/lib/spm/installed/pkg-ghost-sha" ]; then
        test_fail "Scenario 18" "DB installed records created despite checksum failures"
        return
    fi

    test_pass "Scenario 18: Fail-closed checksum (missing manifest, malformed hash, missing file, and ghost checksum rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 19: Package upgrade obsolete file pruning
# -----------------------------------------------------------------------------
test_package_upgrade_obsolete_file_pruning() {
    local tdir="$TEST_TMP/scenario19"
    local root="$tdir/root"
    local pkg_v1="$tdir/pkg-upgrade-test-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_v2="$tdir/pkg-upgrade-test-2.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    # 1. Package v1 provides file A, file B, and a nested data file
    python_pkg_helper create_valid "$pkg_v1" "pkg-upgrade-test" "1.0.0" "false" "Upgrade pruning test v1" \
        "usr/bin/tool-a:tool a v1" \
        "usr/bin/tool-b:tool b v1" \
        "usr/share/pkg-upgrade-test/nested/data.txt:nested data v1"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Install v1
    if ! "$SPM_BIN" install "$pkg_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 19" "Initial installation of v1 failed"
        return
    fi

    # Verify initial files exist
    [ -f "$root/usr/bin/tool-a" ] || { test_fail "Scenario 19" "v1 tool-a missing"; return; }
    [ -f "$root/usr/bin/tool-b" ] || { test_fail "Scenario 19" "v1 tool-b missing"; return; }
    [ -f "$root/usr/share/pkg-upgrade-test/nested/data.txt" ] || { test_fail "Scenario 19" "v1 data.txt missing"; return; }

    # 2. Package v2 provides file B only (file A and nested data file are obsolete)
    python_pkg_helper create_valid "$pkg_v2" "pkg-upgrade-test" "2.0.0" "false" "Upgrade pruning test v2" \
        "usr/bin/tool-b:tool b v2 updated"

    # Install v2 (upgrade)
    if ! "$SPM_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 19" "Upgrade installation of v2 failed"
        return
    fi

    # 3. Assert file B is updated
    local b_content
    b_content="$(cat "$root/usr/bin/tool-b")"
    if [ "$b_content" != "tool b v2 updated" ]; then
        test_fail "Scenario 19" "File B was not updated (got: '$b_content')"
        return
    fi

    # 4. Assert file A is pruned from disk
    if [ -f "$root/usr/bin/tool-a" ]; then
        test_fail "Scenario 19" "Obsolete file usr/bin/tool-a was not pruned from disk!"
        return
    fi

    # 5. Assert obsolete nested file and empty directories pruned bottom-up
    if [ -f "$root/usr/share/pkg-upgrade-test/nested/data.txt" ]; then
        test_fail "Scenario 19" "Obsolete file data.txt was not pruned from disk!"
        return
    fi
    if [ -d "$root/usr/share/pkg-upgrade-test/nested" ] || [ -d "$root/usr/share/pkg-upgrade-test" ]; then
        test_fail "Scenario 19" "Empty obsolete directories were not pruned bottom-up!"
        return
    fi

    # 6. Assert shared directory /usr/bin preserved
    if [ ! -d "$root/usr/bin" ]; then
        test_fail "Scenario 19" "Shared directory /usr/bin was damaged during obsolete pruning!"
        return
    fi

    # 7. Assert providers index is consistent
    if grep -q "tool-a" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 19" "Obsolete tool-a still present in providers index"
        return
    fi
    if grep -q "data.txt" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 19" "Obsolete data.txt still present in providers index"
        return
    fi
    local tab
    tab="$(printf '\t')"
    if ! grep -q "/usr/bin/tool-b${tab}pkg-upgrade-test" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "Scenario 19" "Updated tool-b missing from providers index"
        return
    fi

    # 8. Assert DB metadata consistent
    local ver_installed
    ver_installed="$(cat "$root/var/lib/spm/installed/pkg-upgrade-test/version" 2>/dev/null || true)"
    if [ "$ver_installed" != "2.0.0-1" ]; then
        test_fail "Scenario 19" "DB version record mismatch (expected 2.0.0-1, got: '$ver_installed')"
        return
    fi

    if grep -q "/usr/bin/tool-a" "$root/var/lib/spm/installed/pkg-upgrade-test/files.list" 2>/dev/null; then
        test_fail "Scenario 19" "Obsolete tool-a still recorded in DB files.list"
        return
    fi
    if ! grep -q "/usr/bin/tool-b" "$root/var/lib/spm/installed/pkg-upgrade-test/files.list" 2>/dev/null; then
        test_fail "Scenario 19" "Updated tool-b missing from DB files.list"
        return
    fi

    if ! grep -q "^pkg-upgrade-test$" "$root/var/lib/spm/world" 2>/dev/null; then
        test_fail "Scenario 19" "Package missing from DB world after upgrade"
        return
    fi

    test_pass "Scenario 19: Package upgrade obsolete file pruning (obsolete files pruned from disk and providers, updated files committed, DB consistent)"
}

# -----------------------------------------------------------------------------
# Scenario 20: Package upgrade rdeps pruning
# -----------------------------------------------------------------------------
test_package_upgrade_rdeps_pruning() {
    local tdir="$TEST_TMP/scenario20"
    local root="$tdir/root"
    local pkg_dep_a="$tdir/pkg-dep-a-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_dep_b="$tdir/pkg-dep-b-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_dep_c="$tdir/pkg-dep-c-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_app_v1="$tdir/pkg-app-1.0.0-1-x86_64.spm.tar.xz"
    local pkg_app_v2="$tdir/pkg-app-2.0.0-1-x86_64.spm.tar.xz"
    local pkg_app_v3="$tdir/pkg-app-3.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # 1. Create two dependency packages: pkg-dep-a and pkg-dep-b
    python_pkg_helper create_valid "$pkg_dep_a" "pkg-dep-a" "1.0.0" "false" "Dependency A" \
        "usr/lib/libdepa.so:dep a library content"
    python_pkg_helper create_valid "$pkg_dep_b" "pkg-dep-b" "1.0.0" "false" "Dependency B" \
        "usr/lib/libdepb.so:dep b library content"

    # 2. Create pkg-app v1 declaring dependencies on both pkg-dep-a and pkg-dep-b
    local initial_deps
    initial_deps="$(printf "pkg-dep-a\npkg-dep-b")"
    python_pkg_helper create_with_deps "$pkg_app_v1" "pkg-app" "1.0.0" "$initial_deps" \
        "usr/bin/app-bin:app binary v1"

    # 3. Install initial dependency packages and dependent package v1
    if ! "$SPM_BIN" install "$pkg_dep_a" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 20" "Failed to install pkg-dep-a"
        return
    fi
    if ! "$SPM_BIN" install "$pkg_dep_b" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 20" "Failed to install pkg-dep-b"
        return
    fi
    if ! "$SPM_BIN" install "$pkg_app_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 20" "Failed to install pkg-app v1"
        return
    fi

    # 4. Verify initial reverse dependencies index records pkg-app for both dependencies
    if [ ! -f "$root/var/lib/spm/rdeps/pkg-dep-a" ] || ! grep -q "pkg-app" "$root/var/lib/spm/rdeps/pkg-dep-a"; then
        test_fail "Scenario 20" "pkg-app not recorded in rdeps for pkg-dep-a"
        return
    fi
    if [ ! -f "$root/var/lib/spm/rdeps/pkg-dep-b" ] || ! grep -q "pkg-app" "$root/var/lib/spm/rdeps/pkg-dep-b"; then
        test_fail "Scenario 20" "pkg-app not recorded in rdeps for pkg-dep-b"
        return
    fi

    # 5. Verify removal of pkg-dep-a is initially blocked by reverse dependency guard
    local initial_remove_exit=0
    "$SPM_BIN" remove "pkg-dep-a" --root "$root" >/dev/null 2>&1 || initial_remove_exit=$?
    if [ "$initial_remove_exit" -ne 1 ]; then
        test_fail "Scenario 20" "Expected exit code 1 when removing pkg-dep-a before upgrade, got $initial_remove_exit"
        return
    fi

    # 6. Create pkg-app v2 declaring dependency ONLY on pkg-dep-b (dropping pkg-dep-a)
    python_pkg_helper create_with_deps "$pkg_app_v2" "pkg-app" "2.0.0" "pkg-dep-b" \
        "usr/bin/app-bin:app binary v2 updated"

    # 7. Upgrade pkg-app to v2
    if ! "$SPM_BIN" install "$pkg_app_v2" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 20" "Upgrade of pkg-app to v2 failed"
        return
    fi

    # 8. Assert binary updated and version upgraded
    local app_content
    app_content="$(cat "$root/usr/bin/app-bin" 2>/dev/null || true)"
    if [ "$app_content" != "app binary v2 updated" ]; then
        test_fail "Scenario 20" "App binary was not updated after upgrade (got: '$app_content')"
        return
    fi
    local ver_installed
    ver_installed="$(cat "$root/var/lib/spm/installed/pkg-app/version" 2>/dev/null || true)"
    if [ "$ver_installed" != "2.0.0-1" ]; then
        test_fail "Scenario 20" "DB version mismatch (expected 2.0.0-1, got: '$ver_installed')"
        return
    fi

    # 9. Assert dropped dependency pkg-dep-a was pruned from rdeps
    if [ -f "$root/var/lib/spm/rdeps/pkg-dep-a" ] && grep -q "pkg-app" "$root/var/lib/spm/rdeps/pkg-dep-a"; then
        test_fail "Scenario 20" "Stale reverse dependency record for pkg-dep-a was not pruned!"
        return
    fi

    # 10. Assert retained dependency pkg-dep-b is still tracked in rdeps
    if [ ! -f "$root/var/lib/spm/rdeps/pkg-dep-b" ] || ! grep -q "pkg-app" "$root/var/lib/spm/rdeps/pkg-dep-b"; then
        test_fail "Scenario 20" "Retained dependency pkg-dep-b was incorrectly removed from rdeps!"
        return
    fi

    # 11. Assert dropped dependency pkg-dep-a can now be safely uninstalled without blocking
    if ! "$SPM_BIN" remove "pkg-dep-a" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 20" "Failed to safely remove dropped dependency pkg-dep-a after upgrade"
        return
    fi
    if [ -f "$root/usr/lib/libdepa.so" ]; then
        test_fail "Scenario 20" "Dropped dependency file still present on disk after removal"
        return
    fi
    if [ -d "$root/var/lib/spm/installed/pkg-dep-a" ]; then
        test_fail "Scenario 20" "Dropped dependency still recorded in DB installed/"
        return
    fi

    # 12. Assert retained dependency pkg-dep-b is STILL blocked from removal
    local block_b_exit=0
    "$SPM_BIN" remove "pkg-dep-b" --root "$root" >/dev/null 2>&1 || block_b_exit=$?
    if [ "$block_b_exit" -ne 1 ]; then
        test_fail "Scenario 20" "Expected exit code 1 when removing active dependency pkg-dep-b, got $block_b_exit"
        return
    fi

    # 13. Verify transactional rollback of rdeps:
    # Install pkg-dep-c first
    python_pkg_helper create_valid "$pkg_dep_c" "pkg-dep-c" "1.0.0" "false" "Dependency C" \
        "usr/lib/libdepc.so:dep c library content"
    if ! "$SPM_BIN" install "$pkg_dep_c" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 20" "Failed to install pkg-dep-c"
        return
    fi

    # Build v3 package that drops pkg-dep-b and depends on pkg-dep-c
    python_pkg_helper create_with_deps "$pkg_app_v3" "pkg-app" "3.0.0" "pkg-dep-c" \
        "usr/bin/app-bin:app binary v3"

    # Force Step 6 DB commit failure by replacing rdeps/pkg-dep-c with a directory
    rm -f "$root/var/lib/spm/rdeps/pkg-dep-c"
    mkdir -p "$root/var/lib/spm/rdeps/pkg-dep-c"

    local upgrade_fail_exit=0
    "$SPM_BIN" install "$pkg_app_v3" --root "$root" >/dev/null 2>&1 || upgrade_fail_exit=$?

    if [ "$upgrade_fail_exit" -ne 1 ]; then
        test_fail "Scenario 20" "Expected exit code 1 for forced upgrade failure, got $upgrade_fail_exit"
        return
    fi

    # After rollback, pkg-dep-b rdeps must be fully restored
    if [ ! -f "$root/var/lib/spm/rdeps/pkg-dep-b" ] || ! grep -q "pkg-app" "$root/var/lib/spm/rdeps/pkg-dep-b"; then
        test_fail "Scenario 20" "Transactional rollback failed to restore rdeps for pkg-dep-b"
        return
    fi

    # pkg-app must still be at version 2.0.0-1
    local rollback_ver
    rollback_ver="$(cat "$root/var/lib/spm/installed/pkg-app/version" 2>/dev/null || true)"
    if [ "$rollback_ver" != "2.0.0-1" ]; then
        test_fail "Scenario 20" "DB version mismatch after rollback (expected 2.0.0-1, got: '$rollback_ver')"
        return
    fi

    # And removal of pkg-dep-b must STILL be blocked
    local block_b_post_rollback=0
    "$SPM_BIN" remove "pkg-dep-b" --root "$root" >/dev/null 2>&1 || block_b_post_rollback=$?
    if [ "$block_b_post_rollback" -ne 1 ]; then
        test_fail "Scenario 20" "Expected exit code 1 when removing pkg-dep-b after upgrade rollback, got $block_b_post_rollback"
        return
    fi

    test_pass "Scenario 20: Package upgrade rdeps pruning (dropped dependencies pruned and safely uninstalled, retained dependencies protected, rollback restored)"
}

# -----------------------------------------------------------------------------
# Scenario 21: Base package removal protection & atomic replacement
# -----------------------------------------------------------------------------
test_base_package_protection_and_atomic_replacement() {
    local tdir="$TEST_TMP/scenario21"
    local root="$tdir/root"
    mkdir -p "$tdir" "$root"

    local base_pkg_v1="$tdir/base-sys-1.0.0-1-x86_64.spm.tar.xz"
    local base_pkg_v2="$tdir/base-sys-1.0.1-1-x86_64.spm.tar.xz"

    python_pkg_helper create_valid "$base_pkg_v1" "base-sys" "1.0.0" "true" "Base system package" \
        "bin/sysinit:v1 binary" "etc/sys.conf:config v1"
    python_pkg_helper create_valid "$base_pkg_v2" "base-sys" "1.0.1" "true" "Base system package" \
        "bin/sysinit:v2 binary" "etc/sys.conf:config v2"

    # 1. Install base package v1
    if ! "$SPM_BIN" install "$base_pkg_v1" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 21" "Failed to install base package v1"
        return
    fi

    # 2. Attempt spm remove without --force -> must fail with exit code 1
    local rem_out
    rem_out="$("$SPM_BIN" remove "base-sys" --root "$root" 2>&1 || true)"
    if "$SPM_BIN" remove "base-sys" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 21" "spm remove succeeded on base=true package without --force"
        return
    fi

    if ! echo "$rem_out" | grep -qiE "base.*force|Cannot remove base"; then
        test_fail "Scenario 21" "spm remove output did not mention base package protection / --force: '$rem_out'"
        return
    fi

    # Verify files still intact after rejected removal
    if [ ! -f "$root/bin/sysinit" ]; then
        test_fail "Scenario 21" "File /bin/sysinit missing after rejected base package removal"
        return
    fi

    # 3. Upgrade to v2: verify atomic replacement
    if ! "$SPM_BIN" install "$base_pkg_v2" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 21" "Failed to upgrade base package to v2"
        return
    fi

    if [ "$(cat "$root/bin/sysinit" 2>/dev/null || true)" != "v2 binary" ]; then
        test_fail "Scenario 21" "Atomic replacement failed to update /bin/sysinit to v2"
        return
    fi

    # 4. Remove with --force -> must succeed
    if ! "$SPM_BIN" remove "base-sys" --force --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 21" "spm remove --force failed on base=true package"
        return
    fi

    if [ -e "$root/bin/sysinit" ]; then
        test_fail "Scenario 21" "/bin/sysinit still present after spm remove --force"
        return
    fi

    test_pass "Scenario 21: Base package removal protection & atomic replacement (removal blocked without --force, atomic upgrade verified, removal permitted with --force)"
}

# -----------------------------------------------------------------------------
# Scenario 22: Hardlink rejection
# -----------------------------------------------------------------------------
test_hardlink_rejection() {
    local tdir="$TEST_TMP/scenario22_hardlink"
    local root="$tdir/root"
    local pkg="$tdir/hardlink-pkg-1.0.0.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    python_pkg_helper create_hardlink "$pkg" "hardlink-pkg" "./x/usr/bin/tool-link" "./x/usr/bin/tool"

    local exit_code=0
    local err_out=""
    err_out="$("$SPM_BIN" install "$pkg" --root "$root" 2>&1)" || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 22" "Expected exit code 1 for archive containing hardlink, got $exit_code"
        return
    fi

    if ! echo "$err_out" | grep -qi "hard link"; then
        test_fail "Scenario 22" "Error message did not mention forbidden hard link: '$err_out'"
        return
    fi

    if [ -d "$root/var/lib/spm/installed/hardlink-pkg" ]; then
        test_fail "Scenario 22" "Package record created in DB despite hardlink rejection"
        return
    fi

    if [ -e "$root/usr/bin/tool-link" ] || [ -e "$root/usr/bin/tool" ]; then
        test_fail "Scenario 22" "Files installed to disk despite hardlink rejection"
        return
    fi

    test_pass "Scenario 22: Hardlink rejection (archive containing hard link member rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 32: Socket rejection in the structural Python archive checker
# -----------------------------------------------------------------------------
test_socket_rejection() {
    local tdir="$TEST_TMP/scenario32_socket"
    local root="$tdir/root"
    local pkg="$tdir/socket-pkg-1.0.0.spm.tar.xz"
    mkdir -p "$root" "$tdir/bin"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    python_pkg_helper create_socket "$pkg" "socket-pkg" "./x/usr/bin/tool.sock"

    # Bypass the earlier tar-listing screen so this exercises tarfile directly.
    local real_tar
    real_tar="$(command -v tar)"
    cat > "$tdir/bin/tar" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-tvf" ]; then
    exit 0
fi
exec "$real_tar" "\$@"
EOF
    chmod 0755 "$tdir/bin/tar"

    local exit_code=0
    local err_out=""
    err_out="$(PATH="$tdir/bin:$PATH" "$SPM_BIN" install "$pkg" --root "$root" 2>&1)" || exit_code=$?

    if [ "$exit_code" -ne 1 ]; then
        test_fail "Scenario 32" "Expected exit code 1 for archive containing socket, got $exit_code"
        return
    fi
    if ! echo "$err_out" | grep -qi "forbidden special file"; then
        test_fail "Scenario 32" "Socket was not rejected by the structural checker: '$err_out'"
        return
    fi
    if [ -d "$root/var/lib/spm/installed/socket-pkg" ] || [ -e "$root/usr/bin/tool.sock" ]; then
        test_fail "Scenario 32" "Socket package left installed files or records"
        return
    fi

    test_pass "Scenario 32: Socket rejection (structural tarfile check rejects socket type)"
}

# -----------------------------------------------------------------------------
# Scenario 23: Setuid/setgid rejection
# -----------------------------------------------------------------------------
test_setuid_setgid_rejection() {
    local tdir="$TEST_TMP/scenario23_suid"
    local root="$tdir/root"
    local pkg_suid="$tdir/suid-pkg-1.0.0.spm.tar.xz"
    local pkg_sgid="$tdir/sgid-pkg-1.0.0.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Part A: Setuid file mode 04755
    python_pkg_helper create_suid "$pkg_suid" "suid-pkg" "./x/usr/bin/suid-tool" "4755"
    local exit_suid=0
    local err_suid=""
    err_suid="$("$SPM_BIN" install "$pkg_suid" --root "$root" 2>&1)" || exit_suid=$?

    if [ "$exit_suid" -ne 1 ]; then
        test_fail "Scenario 23" "Expected exit code 1 for archive containing setuid file, got $exit_suid"
        return
    fi

    if ! echo "$err_suid" | grep -qi "setuid/setgid"; then
        test_fail "Scenario 23" "Error message did not mention forbidden setuid/setgid: '$err_suid'"
        return
    fi

    # Part B: Setgid file mode 02755
    python_pkg_helper create_suid "$pkg_sgid" "sgid-pkg" "./x/usr/bin/sgid-tool" "2755"
    local exit_sgid=0
    local err_sgid=""
    err_sgid="$("$SPM_BIN" install "$pkg_sgid" --root "$root" 2>&1)" || exit_sgid=$?

    if [ "$exit_sgid" -ne 1 ]; then
        test_fail "Scenario 23" "Expected exit code 1 for archive containing setgid file, got $exit_sgid"
        return
    fi

    if ! echo "$err_sgid" | grep -qi "setuid/setgid"; then
        test_fail "Scenario 23" "Error message did not mention forbidden setuid/setgid: '$err_sgid'"
        return
    fi

    # Verify no records or files created
    if [ -d "$root/var/lib/spm/installed/suid-pkg" ] || [ -d "$root/var/lib/spm/installed/sgid-pkg" ]; then
        test_fail "Scenario 23" "Package record created in DB despite setuid/setgid rejection"
        return
    fi
    if [ -e "$root/usr/bin/suid-tool" ] || [ -e "$root/usr/bin/sgid-tool" ]; then
        test_fail "Scenario 23" "Setuid/setgid files installed to disk despite rejection"
        return
    fi

    test_pass "Scenario 23: Setuid/setgid rejection (pre-extraction inspection and post-extraction audit reject setuid/setgid with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 24: Duplicate member rejection
# -----------------------------------------------------------------------------
test_duplicate_member_rejection() {
    local tdir="$TEST_TMP/scenario24_dup"
    local root="$tdir/root"
    local pkg_dup_tar="$tdir/dup-tar-1.0.0.spm.tar.xz"
    local pkg_dup_meta="$tdir/dup-meta-1.0.0.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Part A: Duplicate member in tar archive
    python_pkg_helper create_duplicate_member "$pkg_dup_tar" "dup-tar-pkg" "usr/bin/dup-tool"
    local exit_dup_tar=0
    local err_dup_tar=""
    err_dup_tar="$("$SPM_BIN" install "$pkg_dup_tar" --root "$root" 2>&1)" || exit_dup_tar=$?

    if [ "$exit_dup_tar" -ne 1 ]; then
        test_fail "Scenario 24" "Expected exit code 1 for duplicate tar archive member, got $exit_dup_tar"
        return
    fi

    if ! echo "$err_dup_tar" | grep -qi "duplicate member path"; then
        test_fail "Scenario 24" "Error message did not mention duplicate member path: '$err_dup_tar'"
        return
    fi

    # Part B: Duplicate entry in .META/files manifest
    python_pkg_helper create_duplicate_manifest "$pkg_dup_meta" "dup-meta-pkg"
    local exit_dup_meta=0
    local err_dup_meta=""
    err_dup_meta="$("$SPM_BIN" install "$pkg_dup_meta" --root "$root" 2>&1)" || exit_dup_meta=$?

    if [ "$exit_dup_meta" -ne 1 ]; then
        test_fail "Scenario 24" "Expected exit code 1 for duplicate .META/files entry, got $exit_dup_meta"
        return
    fi

    if ! echo "$err_dup_meta" | grep -qiE "duplicate entry|duplicate member"; then
        test_fail "Scenario 24" "Error message did not mention duplicate entry: '$err_dup_meta'"
        return
    fi

    test_pass "Scenario 24: Duplicate member rejection (duplicate archive member and duplicate .META/files rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 25: Invalid dependency name rejection
# -----------------------------------------------------------------------------
test_invalid_dependency_name_rejection() {
    local tdir="$TEST_TMP/scenario25_deps"
    local root="$tdir/root"
    local pkg_dep_slash="$tdir/dep-slash-1.0.0.spm.tar.xz"
    local pkg_dep_space="$tdir/dep-space-1.0.0.spm.tar.xz"
    local pkg_dep_spec="$tdir/dep-spec-1.0.0.spm.tar.xz"
    local pkg_mani_slash="$tdir/mani-slash-1.0.0.spm.tar.xz"
    local pkg_mani_space="$tdir/mani-space-1.0.0.spm.tar.xz"
    mkdir -p "$root"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    # Part A: .META/depends with slash
    python_pkg_helper create_invalid_dep "$pkg_dep_slash" "dep-slash-pkg" "meta" "invalid/dep"
    local exit_a=0
    local err_a=""
    err_a="$("$SPM_BIN" install "$pkg_dep_slash" --root "$root" 2>&1)" || exit_a=$?
    if [ "$exit_a" -ne 1 ] || ! echo "$err_a" | grep -q "Invalid dependency name 'invalid/dep'"; then
        test_fail "Scenario 25" "Expected exit 1 and 'Invalid dependency name' for slash in .META/depends (got exit $exit_a, msg: '$err_a')"
        return
    fi

    # Part B: .META/depends with space
    python_pkg_helper create_invalid_dep "$pkg_dep_space" "dep-space-pkg" "meta" "invalid dep"
    local exit_b=0
    local err_b=""
    err_b="$("$SPM_BIN" install "$pkg_dep_space" --root "$root" 2>&1)" || exit_b=$?
    if [ "$exit_b" -ne 1 ] || ! echo "$err_b" | grep -q "Invalid dependency name 'invalid dep'"; then
        test_fail "Scenario 25" "Expected exit 1 and 'Invalid dependency name' for space in .META/depends (got exit $exit_b, msg: '$err_b')"
        return
    fi

    # Part C: .META/depends with special characters
    python_pkg_helper create_invalid_dep "$pkg_dep_spec" "dep-spec-pkg" "meta" "dep\$evil"
    local exit_c=0
    local err_c=""
    err_c="$("$SPM_BIN" install "$pkg_dep_spec" --root "$root" 2>&1)" || exit_c=$?
    if [ "$exit_c" -ne 1 ] || ! echo "$err_c" | grep -q "Invalid dependency name 'dep\$evil'"; then
        test_fail "Scenario 25" "Expected exit 1 and 'Invalid dependency name' for special char in .META/depends (got exit $exit_c, msg: '$err_c')"
        return
    fi

    # Part D: manifest dependencies= with slash
    python_pkg_helper create_invalid_dep "$pkg_mani_slash" "mani-slash-pkg" "manifest" "bad/pkg"
    local exit_d=0
    local err_d=""
    err_d="$("$SPM_BIN" install "$pkg_mani_slash" --root "$root" 2>&1)" || exit_d=$?
    if [ "$exit_d" -ne 1 ] || ! echo "$err_d" | grep -q "Invalid dependency name 'bad/pkg'"; then
        test_fail "Scenario 25" "Expected exit 1 and 'Invalid dependency name' for slash in manifest (got exit $exit_d, msg: '$err_d')"
        return
    fi

    # Part E: manifest dependencies= with space
    python_pkg_helper create_invalid_dep "$pkg_mani_space" "mani-space-pkg" "manifest" "bad pkg"
    local exit_e=0
    local err_e=""
    err_e="$("$SPM_BIN" install "$pkg_mani_space" --root "$root" 2>&1)" || exit_e=$?
    if [ "$exit_e" -ne 1 ] || ! echo "$err_e" | grep -q "Invalid dependency name 'bad pkg'"; then
        test_fail "Scenario 25" "Expected exit 1 and 'Invalid dependency name' for space in manifest (got exit $exit_e, msg: '$err_e')"
        return
    fi

    test_pass "Scenario 25: Invalid dependency name rejection (invalid dependency names in .META/depends and manifest rejected with exit 1)"
}

# -----------------------------------------------------------------------------
# Scenario 26: Power-cut journal recovery simulation
# -----------------------------------------------------------------------------
test_power_cut_journal_recovery() {
    local tdir="$TEST_TMP/scenario26_powercut"
    local root="$tdir/root"
    local pkg_orig="$tdir/pkg-orig-1.0.0.spm.tar.xz"
    mkdir -p "$root"

    # 1. Install an original package cleanly
    python_pkg_helper create_valid "$pkg_orig" "pkg-orig" "1.0.0" "false" "Original Package" \
        "usr/bin/orig-tool:orig binary v1 content"

    if ! "$SPM_BIN" install "$pkg_orig" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 26" "Failed to install initial pkg-orig"
        return
    fi

    # 2. Simulate an interrupted power-cut update:
    # Overwrite the target file with incomplete/corrupted content
    echo "corrupted powercut content" > "$root/usr/bin/orig-tool"
    # Create an uncommitted newly created file that was partially staged to disk
    mkdir -p "$root/usr/bin"
    echo "uncommitted leaked tool" > "$root/usr/bin/new-staged-tool"

    # Create the interrupted transaction staging directory with .journal
    local staging_tx="$root/var/lib/spm/staging/tx-pkg-orig-9999"
    mkdir -p "$staging_tx/.journal/backup/usr/bin"
    echo "orig binary v1 content" > "$staging_tx/.journal/backup/usr/bin/orig-tool"

    # Record created file
    printf '%s/usr/bin/new-staged-tool\n' "$root" > "$staging_tx/.journal/created"

    # Create .META/package in staging
    mkdir -p "$staging_tx/.META"
    cat > "$staging_tx/.META/package" <<EOF
name=pkg-orig
version=2.0.0
release=1
arch=x86_64
description=Updated Package
base=false
EOF
    cat > "$staging_tx/.META/files" <<EOF
usr/
usr/bin/
usr/bin/orig-tool
usr/bin/new-staged-tool
EOF

    # Snapshot of installed_pkg
    cp -a "$root/var/lib/spm/installed/pkg-orig" "$staging_tx/.journal/installed_pkg"
    touch "$staging_tx/.journal/had_installed_pkg"

    # Corrupt or alter DB installed record to simulate mid-transaction failure
    echo "2.0.0-1" > "$root/var/lib/spm/installed/pkg-orig/version"

    # 3. Invoke any spm command that acquires the lock (e.g. spm init or list or install)
    local rec_out=""
    rec_out="$("$SPM_BIN" init --root "$root" 2>&1)"

    if ! echo "$rec_out" | grep -qi "Interrupted transaction recovered: rolled back pkg-orig"; then
        test_fail "Scenario 26" "Output did not report journal recovery: '$rec_out'"
        return
    fi

    # 4. Assert disk state rolled back:
    # - /usr/bin/orig-tool restored to original content
    if [ ! -f "$root/usr/bin/orig-tool" ]; then
        test_fail "Scenario 26" "/usr/bin/orig-tool missing after recovery"
        return
    fi
    local restored_content
    restored_content="$(cat "$root/usr/bin/orig-tool")"
    if [ "$restored_content" != "orig binary v1 content" ]; then
        test_fail "Scenario 26" "orig-tool content was not restored (got: '$restored_content')"
        return
    fi

    # - /usr/bin/new-staged-tool was pruned
    if [ -e "$root/usr/bin/new-staged-tool" ]; then
        test_fail "Scenario 26" "Uncommitted file /usr/bin/new-staged-tool still present on disk"
        return
    fi

    # - Staging directory was cleaned
    if [ -d "$staging_tx" ]; then
        test_fail "Scenario 26" "Staging transaction directory was not cleaned up after recovery"
        return
    fi

    # - DB version was restored to 1.0.0-1
    local db_ver
    db_ver="$(cat "$root/var/lib/spm/installed/pkg-orig/version" 2>/dev/null || true)"
    if [ "$db_ver" != "1.0.0-1" ]; then
        test_fail "Scenario 26" "DB version was not restored to 1.0.0-1 (got: '$db_ver')"
        return
    fi

    test_pass "Scenario 26: Power-cut journal recovery simulation (leftover staging transaction journal rolled back cleanly on startup)"
}

# Rewrite one key=value line inside .META/package of an existing .spm archive.
rewrite_manifest_field() {
    python3 - "$1" "$2" "$3" <<'PY'
import io, sys, tarfile, lzma
path, field, value = sys.argv[1:4]
buf = io.BytesIO()
with lzma.open(path, "rb") as fi, lzma.open(buf, "wb") as fo:
    with tarfile.open(fileobj=fi, mode="r:") as tin, tarfile.open(fileobj=fo, mode="w") as tout:
        for member in tin.getmembers():
            data = tin.extractfile(member).read() if member.isfile() else None
            if data is not None and member.name.endswith("/.META/package"):
                lines = data.decode("utf-8", "replace").splitlines()
                out, replaced = [], False
                for line in lines:
                    if line.startswith(field + "="):
                        out.append(field + "=" + value)
                        replaced = True
                    else:
                        out.append(line)
                if not replaced:
                    out.append(field + "=" + value)
                data = ("\n".join(out) + "\n").encode("utf-8")
            ti = tarfile.TarInfo(member.name)
            ti.type = member.type
            ti.mode = member.mode
            ti.linkname = member.linkname
            ti.size = len(data) if data is not None else 0
            tout.addfile(ti, io.BytesIO(data) if data is not None else None)
with open(path, "wb") as out:
    out.write(buf.getvalue())
PY
}

test_invalid_metadata_rejection() {
    local tdir="$TEST_TMP/scenario27_invalid_meta"
    local root="$tdir/root"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 27" "init failed"; return; }

    local cases
    cases="name:Invalid_Name arch:armv7 base:yes"
    for case in $cases; do
        local field="${case%%:*}"
        local value="${case#*:}"
        local archive="$tdir/bad-$field.spm.tar.xz"
        python_pkg_helper create_valid "$archive" "meta-probe" "1.0.0" "false" \
            "Metadata probe" "usr/bin/tool:echo tool"
        rewrite_manifest_field "$archive" "$field" "$value"

        if "$SPM_BIN" install "$archive" --root "$root" >/dev/null 2>&1; then
            test_fail "Scenario 27" "Invalid $field='$value' was accepted"
            return
        fi
        if [ -e "$root/usr/bin/tool" ]; then
            test_fail "Scenario 27" "Payload leaked to disk after invalid $field"
            return
        fi
        if [ -n "$(ls -A "$root/var/lib/spm/installed" 2>/dev/null || true)" ]; then
            test_fail "Scenario 27" "DB residue after invalid $field"
            return
        fi
    done
    test_pass "Scenario 27: Invalid metadata (name/arch/base) rejected with zero filesystem residue"
}

test_failed_upgrade_rollback() {
    local tdir="$TEST_TMP/scenario28_upgrade_fail"
    local root="$tdir/root"
    local bin="$tdir/bin"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 28" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "upg-test" "1.0.0" "false" \
        "Upgrade test v1" "usr/bin/tool:v1-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 28" "Initial install failed"; return; }

    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "upg-test" "2.0.0" "false" \
        "Upgrade test v2" "usr/bin/tool:v2-content"

    # Fail the first rename whose destination lands under the test root, regardless
    # of whether spm uses "mv" or "mv -f". Later mv calls pass so rollback works.
    local real_mv
    real_mv="$(command -v mv)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
last=""
for arg in "$@"; do last="$arg"; done
case "$last" in
    "$SPM_ROOT"/var/lib/spm/staging/*) target=0 ;;
    "$SPM_ROOT"/*) target=1 ;;
    *) target=0 ;;
esac
marker="${SPM_FAIL_MARKER:-}"
if [ "$target" = 1 ] && [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
    touch "$marker.done"
    echo "injected mv failure" >&2
    exit 1
fi
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod +x "$bin/mv"

    if PATH="$bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" \
        SPM_FAIL_MARKER="$tdir/fail" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 28" "Upgrade unexpectedly succeeded after injected mv failure"
        return
    fi
    if [ ! -f "$tdir/fail.done" ]; then
        test_fail "Scenario 28" "Fault injection never fired; test would be vacuous"
        return
    fi

    local content
    content="$(cat "$root/usr/bin/tool" 2>/dev/null || true)"
    if [ "$content" != "v1-content" ]; then
        test_fail "Scenario 28" "Failed upgrade left payload half-updated: '$content'"
        return
    fi
    local dbver
    dbver="$(cat "$root/var/lib/spm/installed/upg-test/version" 2>/dev/null || true)"
    if [ "$dbver" != "1.0.0-1" ]; then
        test_fail "Scenario 28" "Failed upgrade left DB at '$dbver'"
        return
    fi
    if [ -n "$(ls -A "$root/var/lib/spm/staging" 2>/dev/null || true)" ]; then
        test_fail "Scenario 28" "Staging residue after failed upgrade"
        return
    fi
    test_pass "Scenario 28: Upgrade failing mid-commit rolls back file content, DB version and staging"
}

test_sigkill_interrupted_install_recovery() {
    local tdir="$TEST_TMP/scenario29_sigkill"
    local root="$tdir/root"
    local bin="$tdir/bin"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 29" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "kill-test" "1.0.0" "false" \
        "Kill test v1" "usr/bin/tool:v1-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 29" "Initial install failed"; return; }

    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "kill-test" "2.0.0" "false" \
        "Kill test v2" "usr/bin/tool:v2-content"

    local real_mv
    real_mv="$(command -v mv)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
last=""
for arg in "$@"; do last="$arg"; done
case "$last" in
    "$SPM_ROOT"/var/lib/spm/staging/*) target=0 ;;
    "$SPM_ROOT"/*) target=1 ;;
    *) target=0 ;;
esac
marker="${SPM_KILL_MARKER:-}"
if [ "$target" = 1 ] && [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
    touch "$marker.done"
    kill -9 "$PPID" 2>/dev/null || true
    exit 137
fi
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod +x "$bin/mv"

    set +e
    ( PATH="$bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" \
      SPM_KILL_MARKER="$tdir/kill" \
      "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" ) >/dev/null 2>&1
    local rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 29" "Injected SIGKILL did not interrupt install"
        return
    fi
    if [ ! -f "$tdir/kill.done" ]; then
        test_fail "Scenario 29" "Fault injection never fired; test would be vacuous"
        return
    fi

    local rec_out
    rec_out="$("$SPM_BIN" init --root "$root" 2>&1 || true)"
    if ! echo "$rec_out" | grep -qi "Interrupted transaction recovered"; then
        test_fail "Scenario 29" "No journal recovery after SIGKILL: '$rec_out'"
        return
    fi
    local content
    content="$(cat "$root/usr/bin/tool" 2>/dev/null || true)"
    if [ "$content" != "v1-content" ]; then
        test_fail "Scenario 29" "Recovered file content is '$content', expected v1-content"
        return
    fi
    local dbver
    dbver="$(cat "$root/var/lib/spm/installed/kill-test/version" 2>/dev/null || true)"
    if [ "$dbver" != "1.0.0-1" ]; then
        test_fail "Scenario 29" "Recovered DB version is '$dbver'"
        return
    fi
    if [ -n "$(ls -A "$root/var/lib/spm/staging" 2>/dev/null || true)" ]; then
        test_fail "Scenario 29" "Staging residue after recovery"
        return
    fi
    test_pass "Scenario 29: SIGKILL mid-commit recovered on next command; disk and DB fully restored"
}

test_uninstall_with_shared_file() {
    local tdir="$TEST_TMP/scenario30_shared_uninstall"
    local root="$tdir/root"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 30" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/base.spm.tar.xz" "base-shared" "1.0.0" "true" \
        "Base owner" "usr/bin/shared:base-content" "usr/bin/base-only:base-only-content"
    python_pkg_helper create_valid "$tdir/regular.spm.tar.xz" "regular-one" "1.0.0" "false" \
        "Regular owner" "usr/bin/regular:regular-content"
    python_pkg_helper create_valid "$tdir/intruder.spm.tar.xz" "intruder" "1.0.0" "false" \
        "Intruder" "usr/bin/shared:intruder-content"

    "$SPM_BIN" install "$tdir/base.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 30" "Base install failed"; return; }
    "$SPM_BIN" install "$tdir/regular.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 30" "Regular install failed"; return; }

    if "$SPM_BIN" install "$tdir/intruder.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 30" "Second package was allowed to claim base-owned shared file"
        return
    fi

    "$SPM_BIN" remove regular-one --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 30" "Removing unrelated package failed"; return; }
    local shared
    shared="$(cat "$root/usr/bin/shared" 2>/dev/null || true)"
    if [ "$shared" != "base-content" ]; then
        test_fail "Scenario 30" "Shared file changed after unrelated uninstall: '$shared'"
        return
    fi
    if [ ! -f "$root/usr/bin/base-only" ] || [ -d "$root/var/lib/spm/installed/regular-one" ]; then
        test_fail "Scenario 30" "Base files or DB damaged by unrelated uninstall"
        return
    fi
    test_pass "Scenario 30: Shared-file ownership conflict rejected; uninstall leaves other package files intact"
}

test_concurrent_installs() {
    local tdir="$TEST_TMP/scenario31_concurrent_installs"
    local root="$tdir/root"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 31" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/a.spm.tar.xz" "conc-a" "1.0.0" "false" \
        "Concurrent A" "usr/bin/conc-a:a-content"
    python_pkg_helper create_valid "$tdir/b.spm.tar.xz" "conc-b" "1.0.0" "false" \
        "Concurrent B" "usr/bin/conc-b:b-content"

    # Hold spm's own exclusive lock. Both mutating installs must fail fast
    # instead of queueing, and neither may mutate DB or payload.
    local lock_file="$root/var/lib/spm/spm.lock"
    exec 8>"$lock_file"
    flock -x 8

    local rc_a=0 rc_b=0
    timeout 5 "$SPM_BIN" install "$tdir/a.spm.tar.xz" --root "$root" 8>&- \
        > "$tdir/a.out" 2>&1 || rc_a=$?
    timeout 5 "$SPM_BIN" install "$tdir/b.spm.tar.xz" --root "$root" 8>&- \
        > "$tdir/b.out" 2>&1 || rc_b=$?
    flock -u 8
    exec 8>&-

    if [ "$rc_a" -eq 0 ] || [ "$rc_a" -eq 124 ] ||
       [ "$rc_b" -eq 0 ] || [ "$rc_b" -eq 124 ]; then
        test_fail "Scenario 31" "installs did not fail fast while spm lock was held (a=$rc_a b=$rc_b)"
        return
    fi
    if ! grep -qF "$lock_file" "$tdir/a.out" ||
       ! grep -qi "another spm process holds it" "$tdir/a.out" ||
       ! grep -qF "$lock_file" "$tdir/b.out" ||
       ! grep -qi "another spm process holds it" "$tdir/b.out"; then
        test_fail "Scenario 31" "contention diagnostics missing lock path/holder explanation"
        return
    fi
    if [ -e "$root/usr/bin/conc-a" ] || [ -e "$root/usr/bin/conc-b" ] ||
       [ -e "$root/var/lib/spm/installed/conc-a" ] ||
       [ -e "$root/var/lib/spm/installed/conc-b" ] ||
       [ -s "$root/var/lib/spm/providers" ] || [ -s "$root/var/lib/spm/world" ]; then
        test_fail "Scenario 31" "a blocked contender mutated payload or DB"
        return
    fi

    # After the lock is released both installs complete with intact state.
    if ! "$SPM_BIN" install "$tdir/a.spm.tar.xz" --root "$root" >/dev/null 2>&1 ||
       ! "$SPM_BIN" install "$tdir/b.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Scenario 31" "Installs failed after lock release"
        return
    fi
    if [ "$(cat "$root/usr/bin/conc-a" 2>/dev/null || true)" != "a-content" ] ||
       [ "$(cat "$root/usr/bin/conc-b" 2>/dev/null || true)" != "b-content" ]; then
        test_fail "Scenario 31" "Installed payloads are inconsistent"
        return
    fi
    for pkg in conc-a conc-b; do
        if [ ! -f "$root/var/lib/spm/installed/$pkg/version" ]; then
            test_fail "Scenario 31" "Missing DB record for $pkg after installs"
            return
        fi
    done
    if ! grep -q '/usr/bin/conc-a' "$root/var/lib/spm/providers" ||
       ! grep -q '/usr/bin/conc-b' "$root/var/lib/spm/providers"; then
        test_fail "Scenario 31" "Providers index incomplete after installs"
        return
    fi
    test_pass "Scenario 31: held spm lock makes both installs fail fast with no mutation; both complete after release"
}

# -----------------------------------------------------------------------------
# Round 2 F2: shared doas/snippet vocabulary (protective behavior only)
# -----------------------------------------------------------------------------
test_snippet_vocabulary() {
    local tdir="$TEST_TMP/snippet_vocab"
    local root="$tdir/root"
    mkdir -p "$tdir" "$root"

    local all_keys='svc:respawn:/bin/true :requires=base :memory_max=64M :cpu_max=50000 100000 :pids_max=32 :timeout=0 :grace=5 :user=svc :group=svc :on_fail=rescue'
    if ! python_pkg_helper create_forbidden_service "$tdir/keys.spm.tar.xz" "vocab-keys" "svc" "$all_keys"; then
        test_fail "F2 snippet vocabulary" "cannot build fixture package"
        return
    fi
    if ! sh "$SPM_BIN" --root "$root" install "$tdir/keys.spm.tar.xz" >"$tdir/keys.out" 2>"$tdir/keys.err"; then
        test_fail "F2 snippet vocabulary" "all nine valid keys rejected: $(cat "$tdir/keys.err")"
        return
    fi

    # 3-field parity: 2-field snippet without <name>: must be rejected; service named 'once'/'respawn' must be accepted.
    local two_field='respawn:/bin/true :timeout=5'
    python_pkg_helper create_forbidden_service "$tdir/twofield.spm.tar.xz" "vocab-two" "svctwo" "$two_field"
    if sh "$SPM_BIN" --root "$root" install "$tdir/twofield.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "2-field snippet without service name accepted"
        return
    fi
    local name_once='once:once:/bin/true:timeout=5'
    python_pkg_helper create_forbidden_service "$tdir/nameonce.spm.tar.xz" "vocab-nameonce" "svcon" "$name_once"
    if ! sh "$SPM_BIN" --root "$root" install "$tdir/nameonce.spm.tar.xz" >/dev/null 2>"$tdir/no.err"; then
        test_fail "F2 snippet vocabulary" "service named 'once' rejected: $(cat "$tdir/no.err")"
        return
    fi

    # :on_fail= rescue with leading space matches ninit.c trim(); :user=0/:group=0 and invalid limits rejected.
    local space_onfail='svco:once:/bin/true :on_fail= rescue'
    python_pkg_helper create_forbidden_service "$tdir/space_of.spm.tar.xz" "vocab-spaceof" "svcsof" "$space_onfail"
    if ! sh "$SPM_BIN" --root "$root" install "$tdir/space_of.spm.tar.xz" >/dev/null 2>"$tdir/sof.err"; then
        test_fail "F2 snippet vocabulary" "':on_fail= rescue' rejected: $(cat "$tdir/sof.err")"
        return
    fi
    for bad_opt in \
        'svcu0:respawn:/bin/true :user=0' \
        'svcg0:respawn:/bin/true :user=svc :group=0' \
        'svcto:once:/bin/true :timeout=abc' \
        'svcgr:once:/bin/true :grace=9999' \
        'svcmem:once:/bin/true :memory_max=64MB' \
        'svcpids:once:/bin/true :pids_max=0' \
        'svccpu:once:/bin/true :cpu_max=50000'
    do
        python_pkg_helper create_forbidden_service "$tdir/badopt.spm.tar.xz" "vocab-badopt" "svcbopt" "$bad_opt"
        if sh "$SPM_BIN" --root "$root" install "$tdir/badopt.spm.tar.xz" >/dev/null 2>&1; then
            test_fail "F2 snippet vocabulary" "invalid option accepted: $bad_opt"
            return
        fi
    done

    # Ordinary arguments may be quoted or carry '='; quotes must balance and
    # must not hide ':' delimiters that would confuse ninit.c option parsing (F4).
    local quoted='svcq:respawn:/bin/echo "hello world" status=running :on_fail=fail'
    python_pkg_helper create_forbidden_service "$tdir/quoted.spm.tar.xz" "vocab-quoted" "svcq" "$quoted"
    if ! sh "$SPM_BIN" --root "$root" install "$tdir/quoted.spm.tar.xz" >/dev/null 2>"$tdir/quoted.err"; then
        test_fail "F2 snippet vocabulary" "balanced quoted argument rejected: $(cat "$tdir/quoted.err")"
        return
    fi

    local quoted_colon='svcqc:once:/bin/echo "hello :user=root"'
    python_pkg_helper create_forbidden_service "$tdir/qcolon.spm.tar.xz" "vocab-qcolon" "svcqc" "$quoted_colon"
    if sh "$SPM_BIN" --root "$root" install "$tdir/qcolon.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "colon inside quoted argument accepted"
        return
    fi

    local bad_onfail='svcof:respawn:/bin/true :on_fail=panic'
    python_pkg_helper create_forbidden_service "$tdir/bad_onfail.spm.tar.xz" "vocab-onfail" "svcof" "$bad_onfail"
    if sh "$SPM_BIN" --root "$root" install "$tdir/bad_onfail.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "invalid :on_fail value accepted"
        return
    fi

    local bare_opt='svcbare:respawn:/bin/true :bogus'
    python_pkg_helper create_forbidden_service "$tdir/bare_opt.spm.tar.xz" "vocab-bare" "svcbare" "$bare_opt"
    if sh "$SPM_BIN" --root "$root" install "$tdir/bare_opt.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "malformed bare :bogus option accepted"
        return
    fi

    local unbalanced='svcu:respawn:/bin/echo "hello world'
    python_pkg_helper create_forbidden_service "$tdir/unbalanced.spm.tar.xz" "vocab-unbal" "svcu" "$unbalanced"
    if sh "$SPM_BIN" --root "$root" install "$tdir/unbalanced.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "unbalanced quote accepted"
        return
    fi

    # Legacy/foreign key must be rejected with the full vocabulary and the
    # :requires= migration hint.
    local legacy='svcd:respawn:/bin/true :deps=base'
    python_pkg_helper create_forbidden_service "$tdir/deps.spm.tar.xz" "vocab-deps" "svcd" "$legacy"
    if err=$(sh "$SPM_BIN" --root "$root" install "$tdir/deps.spm.tar.xz" 2>&1 >/dev/null); then
        test_fail "F2 snippet vocabulary" "legacy :deps= key accepted"
        return
    fi
    for needle in ':requires=' ':memory_max=' ':cpu_max=' ':pids_max=' ':timeout=' ':grace=' ':user=' ':group=' ':on_fail='; do
        printf '%s\n' "$err" | grep -q -- "$needle" || {
            test_fail "F2 snippet vocabulary" "unknown-key diagnostic missing $needle"
            return
        }
    done

    # Empty user/group and group without user.
    local empty_user='svce:respawn:/bin/true :user='
    python_pkg_helper create_forbidden_service "$tdir/euser.spm.tar.xz" "vocab-eu" "svce" "$empty_user"
    if sh "$SPM_BIN" --root "$root" install "$tdir/euser.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "empty :user= accepted"
        return
    fi
    local empty_group='svcf:respawn:/bin/true :user=svc :group='
    python_pkg_helper create_forbidden_service "$tdir/egroup.spm.tar.xz" "vocab-eg" "svcf" "$empty_group"
    if sh "$SPM_BIN" --root "$root" install "$tdir/egroup.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "empty :group= accepted"
        return
    fi
    local group_only='svcg:respawn:/bin/true :group=svc'
    python_pkg_helper create_forbidden_service "$tdir/gonly.spm.tar.xz" "vocab-go" "svcg" "$group_only"
    if err=$(sh "$SPM_BIN" --root "$root" install "$tdir/gonly.spm.tar.xz" 2>&1 >/dev/null); then
        test_fail "F2 snippet vocabulary" "group-only snippet accepted"
        return
    fi
    printf '%s\n' "$err" | grep -q "':group=' requires ':user='" || {
        test_fail "F2 snippet vocabulary" "group-only diagnostic missing ':group=' requires ':user='"
        return
    }

    # Old metacharacter rejection must still fire with the wider grammar.
    local metachar='svcm:respawn:/bin/echo | sh'
    python_pkg_helper create_forbidden_service "$tdir/meta.spm.tar.xz" "vocab-meta" "svcm" "$metachar"
    if sh "$SPM_BIN" --root "$root" install "$tdir/meta.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "F2 snippet vocabulary" "shell metacharacter accepted by widened grammar"
        return
    fi

    test_pass "F2: 3-field parity, nine valid keys, quoted args, vocabulary/hint, empty/zero user/group, and limit validation"
}

# -----------------------------------------------------------------------------
# Round 2 X2: privileged doas preservation (inert data, synthetic owner stub)
# -----------------------------------------------------------------------------
doas_stat_stub() {
    local bindir="$1" state="$2"
    mkdir -p "$bindir"
    cat > "$bindir/stat" <<STUB
#!/bin/sh
case "\$3" in
    */usr/bin/doas) printf '%s\\n' "$state" ;;
    *) exec /usr/bin/stat "\$@" ;;
esac
STUB
    chmod +x "$bindir/stat"
}

test_doas_preserve_identical() {
    local tdir="$TEST_TMP/doas_identical"
    local root="$tdir/root"
    mkdir -p "$root/usr/bin" "$tdir/bin"
    printf 'inert trusted doas bytes\n' > "$root/usr/bin/doas"
    chmod 4755 "$root/usr/bin/doas"
    local inode_before mode_before
    inode_before="$(stat -c %i "$root/usr/bin/doas")"
    mode_before="$(stat -c %a "$root/usr/bin/doas")"
    cp "$root/usr/bin/doas" "$tdir/doas-src"

    python_pkg_helper create_binary_pkg "$tdir/pkg.spm.tar.xz" "doas-identical" "1.0.0" "usr/bin/doas" "$tdir/doas-src"
    doas_stat_stub "$tdir/bin" '0:0 4755'
    if ! PATH="$tdir/bin:$PATH" sh "$SPM_BIN" --root "$root" install "$tdir/pkg.spm.tar.xz" >/dev/null 2>"$tdir/err"; then
        test_fail "X2 doas identical" "install rejected: $(cat "$tdir/err")"
        return
    fi
    if [ "$(stat -c %i "$root/usr/bin/doas")" != "$inode_before" ] ||
       [ "$(stat -c %a "$root/usr/bin/doas")" != "$mode_before" ] ||
       ! cmp -s "$tdir/doas-src" "$root/usr/bin/doas"; then
        test_fail "X2 doas identical" "inode/mode/bytes changed despite identical staged file"
        return
    fi
    if ! grep -qx '/usr/bin/doas' "$root/var/lib/spm/installed/doas-identical/files.list"; then
        test_fail "X2 doas identical" "files.list record missing after preserved replacement"
        return
    fi
    if ! grep -q '/usr/bin/doas' "$root/var/lib/spm/providers"; then
        test_fail "X2 doas identical" "provider record missing after preserved replacement"
        return
    fi
    test_pass "X2: identical staged doas skipped, inode/mode/bytes and records preserved"
}

test_doas_reject_privilege_changes() {
    local tdir="$TEST_TMP/doas_changes"
    local root="$tdir/root"
    mkdir -p "$root/usr/bin" "$tdir/bin"
    printf 'inert trusted doas bytes\n' > "$root/usr/bin/doas"
    chmod 4755 "$root/usr/bin/doas"
    local inode_before mode_before
    inode_before="$(stat -c %i "$root/usr/bin/doas")"
    mode_before="$(stat -c %a "$root/usr/bin/doas")"
    doas_stat_stub "$tdir/bin" '0:0 4755'

    # Changed bytes must be rejected with an actionable diagnostic.
    printf 'different staged bytes\n' > "$tdir/changed-src"
    python_pkg_helper create_binary_pkg "$tdir/changed.spm.tar.xz" "doas-changed" "1.0.0" "usr/bin/doas" "$tdir/changed-src"
    if err=$(PATH="$tdir/bin:$PATH" sh "$SPM_BIN" --root "$root" install "$tdir/changed.spm.tar.xz" 2>&1 >/dev/null); then
        test_fail "X2 doas changes" "changed staged doas accepted"
        return
    fi
    printf '%s\n' "$err" | grep -qi 'trusted image' || {
        test_fail "X2 doas changes" "diagnostic lacks trusted-image guidance: $err"
        return
    }

    # Non-regular staged doas must also be rejected.
    python_pkg_helper create_symlink_escape "$tdir/link.spm.tar.xz" "doas-link" "usr/bin/doas" "plain-target"
    if PATH="$tdir/bin:$PATH" sh "$SPM_BIN" --root "$root" install "$tdir/link.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "X2 doas changes" "non-regular staged doas accepted"
        return
    fi

    # An upgrade pruning the trusted doas must be rejected before commit.
    cp "$root/usr/bin/doas" "$tdir/original-src"
    python_pkg_helper create_binary_pkg "$tdir/v1.spm.tar.xz" "doas-prune" "1.0.0" "usr/bin/doas" "$tdir/original-src"
    PATH="$tdir/bin:$PATH" sh "$SPM_BIN" --root "$root" install "$tdir/v1.spm.tar.xz" >/dev/null 2>&1 || {
        test_fail "X2 doas changes" "setup install of v1 failed"
        return
    }
    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "doas-prune" "2.0.0" false "Upgrade without doas" "usr/share/doc/doas-prune/readme:ok"
    if PATH="$tdir/bin:$PATH" sh "$SPM_BIN" --root "$root" install "$tdir/v2.spm.tar.xz" >/dev/null 2>&1; then
        test_fail "X2 doas changes" "upgrade pruning trusted doas accepted"
        return
    fi

    if [ "$(stat -c %i "$root/usr/bin/doas")" != "$inode_before" ] ||
       [ "$(stat -c %a "$root/usr/bin/doas")" != "$mode_before" ] ||
       ! printf 'inert trusted doas bytes\n' | cmp -s - "$root/usr/bin/doas"; then
        test_fail "X2 doas changes" "rejected operation changed doas inode/mode/bytes"
        return
    fi
    if [ -d "$root/var/lib/spm/installed/doas-changed" ] || [ -d "$root/var/lib/spm/installed/doas-link" ]; then
        test_fail "X2 doas changes" "DB record created for a rejected doas package"
        return
    fi
    test_pass "X2: changed/staged-nonregular/pruned doas rejected with no inode, byte or record change"
}

test_doas_fresh_stays_unprivileged() {
    local tdir="$TEST_TMP/doas_fresh"
    local root="$tdir/root"
    mkdir -p "$tdir"
    printf 'generic archive doas bytes\n' > "$tdir/doas-src"
    python_pkg_helper create_binary_pkg "$tdir/pkg.spm.tar.xz" "doas-fresh" "1.0.0" "usr/bin/doas" "$tdir/doas-src"

    if ! sh "$SPM_BIN" --root "$root" install "$tdir/pkg.spm.tar.xz" >/dev/null 2>"$tdir/err"; then
        test_fail "X2 doas fresh" "fresh install rejected: $(cat "$tdir/err")"
        return
    fi
    local mode
    mode="$(stat -c %a "$root/usr/bin/doas")"
    if [ "$mode" = '4755' ] || [ "$mode" = '2755' ] || [ "$mode" = '4750' ]; then
        test_fail "X2 doas fresh" "generic archive gained setuid/setgid privileges (mode $mode)"
        return
    fi
    if ! cmp -s "$tdir/doas-src" "$root/usr/bin/doas" ||
       ! grep -q '/usr/bin/doas' "$root/var/lib/spm/providers"; then
        test_fail "X2 doas fresh" "fresh doas payload or record incorrect"
        return
    fi
    test_pass "X2: fresh generic install installs doas unprivileged with intact records"
}

# -----------------------------------------------------------------------------
# Round 2 X8: standalone read-only validate-source
# -----------------------------------------------------------------------------
snapshot_source_tree() {
    (cd "$1" && find . -mindepth 1 -printf '%P|%m|%y|%l\n' | LC_ALL=C sort | sha256sum | cut -d' ' -f1)
}

test_validate_source_readonly() {
    local tdir="$TEST_TMP/validate_source"
    local src="$tdir/src" newroot="$tdir/no-db-root"
    mkdir -p "$src/x/usr/bin" "$src/.META"
    cat > "$src/.META/package" <<'EOF'
name=vsrc
version=1.0.0
arch=x86_64
description=Validate source
base=false
EOF
    printf 'payload\n' > "$src/x/usr/bin/tool"
    chmod 755 "$src/x/usr/bin/tool"

    if ! sh "$SPM_BIN" --root "$newroot" validate-source "$src" >/dev/null 2>"$tdir/err"; then
        test_fail "X8 validate-source" "valid source rejected: $(cat "$tdir/err")"
        return
    fi
    if [ -e "$newroot" ] || [ -e "$tdir/no-db-root" ] || [ -d "$src/var" ]; then
        test_fail "X8 validate-source" "validator created a target root or DB"
        return
    fi
    local before after
    before="$(snapshot_source_tree "$src")"
    sh "$SPM_BIN" validate-source "$src" >/dev/null 2>&1 || {
        test_fail "X8 validate-source" "second validation failed"
        return
    }
    after="$(snapshot_source_tree "$src")"
    if [ "$before" != "$after" ]; then
        test_fail "X8 validate-source" "source bytes/modes/symlink targets changed"
        return
    fi

    # A validated snippet keeps its original mode (no in-validator chmod).
    mkdir -p "$src/x/usr/share/ninit/services"
    printf 'v:respawn:/bin/true\n' > "$src/x/usr/share/ninit/services/v.service"
    chmod 0600 "$src/x/usr/share/ninit/services/v.service"
    before="$(snapshot_source_tree "$src")"
    sh "$SPM_BIN" validate-source "$src" >/dev/null 2>&1 || {
        test_fail "X8 validate-source" "source with valid snippet rejected"
        return
    }
    after="$(snapshot_source_tree "$src")"
    if [ "$before" != "$after" ] ||
       [ "$(stat -c %a "$src/x/usr/share/ninit/services/v.service")" != 600 ]; then
        test_fail "X8 validate-source" "validator normalized snippet mode"
        return
    fi

    # Same symlink policy as the archive walker: /etc/hostname is outside the
    # absolute allowlist; an internal relative link is valid and roundtrips.
    ln -s /etc/hostname "$src/x/usr/bin/hostlink"
    if sh "$SPM_BIN" validate-source "$src" >/dev/null 2>&1; then
        test_fail "X8 validate-source" "unsupported absolute symlink accepted"
        return
    fi
    rm -f "$src/x/usr/bin/hostlink"
    ln -s tool "$src/x/usr/bin/hostlink"
    if ! sh "$SPM_BIN" validate-source "$src" >/dev/null 2>"$tdir/err"; then
        test_fail "X8 validate-source" "valid internal relative symlink rejected: $(cat "$tdir/err")"
        return
    fi

    # .META symlinks are forbidden even when internal.
    ln -s package "$src/.META/alias"
    if sh "$SPM_BIN" validate-source "$src" >/dev/null 2>&1; then
        test_fail "X8 validate-source" "symlink in .META accepted"
        return
    fi
    rm -f "$src/.META/alias"

    # Shared snippet vocabulary: legacy :deps= rejected with migration hint, and
    # colon inside quoted args rejected so snippets match ninit.c (F4 audit).
    printf 'v:respawn:/bin/true :deps=base\n' > "$src/x/usr/share/ninit/services/v.service"
    if err=$(sh "$SPM_BIN" validate-source "$src" 2>&1 >/dev/null); then
        test_fail "X8 validate-source" "legacy :deps= snippet accepted"
        return
    fi
    printf '%s\n' "$err" | grep -q ':requires=' || {
        test_fail "X8 validate-source" "vocabulary diagnostic lacks :requires= hint"
        return
    }
    printf 'v:once:/bin/echo "hello :user=root"\n' > "$src/x/usr/share/ninit/services/v.service"
    if sh "$SPM_BIN" validate-source "$src" >/dev/null 2>&1; then
        test_fail "X8 validate-source" "colon inside quoted argument accepted"
        return
    fi
    if ! sh "$SPM_BIN" validate-source "$REPO_ROOT/packages/ninit" >/dev/null 2>"$tdir/ninit.err"; then
        test_fail "X8 validate-source" "packages/ninit failed validate-source: $(cat "$tdir/ninit.err")"
        return
    fi
    test_pass "X8: validate-source is read-only, shares symlink/snippet policy, rejects unsupported absolute links"
}

# -----------------------------------------------------------------------------
# Regression SC2295: validate-source strips its prefix as a LITERAL string.
# With an unquoted ${entry#$source_dir/x/} a source dir containing glob
# characters made rel==entry, and the loop skipped every check (fail-open).
# -----------------------------------------------------------------------------
test_validate_source_glob_path() {
    local tdir="$TEST_TMP/validate_source_glob"
    local src="$tdir/gl*[ob]"
    mkdir -p "$src/x/usr/bin" "$src/.META"
    cat > "$src/.META/package" <<'EOF'
name=vglob
version=1.0.0
arch=x86_64
description=Glob source
base=false
EOF
    printf 'payload\n' > "$src/x/usr/bin/tool"

    # A valid payload under a glob-character root must be accepted.
    if ! sh "$SPM_BIN" validate-source "$src" >/dev/null 2>"$tdir/err"; then
        test_fail "X8 validate-source glob" "valid glob-root source rejected: $(cat "$tdir/err")"
        return
    fi

    # ... and the per-entry symlink policy must still run there.
    ln -s /etc/hostname "$src/x/usr/bin/hostlink"
    if sh "$SPM_BIN" validate-source "$src" >/dev/null 2>&1; then
        test_fail "X8 validate-source glob" \
            "unsupported absolute symlink accepted under a glob-character source dir"
        return
    fi
    rm -f "$src/x/usr/bin/hostlink"

    test_pass "X8: validate-source treats a glob-character source dir literally"
}

# -----------------------------------------------------------------------------
# Regression P0-1: Symlinked ./x and ./.META rejection across install & validate-source
# -----------------------------------------------------------------------------
test_p0_symlink_root_rejection() {
    local tdir="$TEST_TMP/p0_symlink_roots"
    local root="$tdir/root"
    local outside="$tdir/outside"
    mkdir -p "$root" "$outside"
    printf 'outside secret\n' > "$outside/secret.txt"
    printf 'name=p0\nversion=1.0.0\narch=x86_64\ndescription=p0\n' > "$outside/package"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P0-1" "init failed"; return; }

    # 1. Crafted archive with ./x -> $outside (and allowlisted /opt/ test)
    python3 - "$tdir/symx.spm.tar.xz" "$outside" <<'PY'
import sys, io, tarfile, lzma, hashlib
out_path, outside = sys.argv[1:3]
data = b"outside secret\n"
sha = hashlib.sha256(data).hexdigest()
pkg_txt = "name=p0-symx\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=p0\nbase=false\n"
files_txt = "secret.txt\n"
sha_txt = f"{sha}  secret.txt\n"
buf = io.BytesIO()
with lzma.open(buf, "wb") as xz:
    with tarfile.open(fileobj=xz, mode="w") as tf:
        for n, c in [("./.META/package", pkg_txt), ("./.META/files", files_txt), ("./.META/sha256", sha_txt), ("./.META/depends", "")]:
            b = c.encode()
            ti = tarfile.TarInfo(n)
            ti.size = len(b)
            ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
        ti = tarfile.TarInfo("./x")
        ti.type = tarfile.SYMTYPE
        ti.linkname = outside
        tf.addfile(ti)
with open(out_path, "wb") as f:
    f.write(buf.getvalue())
PY
    if "$SPM_BIN" install "$tdir/symx.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P0-1" "Archive with symlinked ./x was accepted"
        return
    fi
    if [ ! -f "$outside/secret.txt" ] || [ -e "$root/secret.txt" ]; then
        test_fail "P0-1" "Symlinked ./x moved or leaked outside file!"
        return
    fi

    # 2. Crafted archive with ./x -> /opt/ (matches ALLOWED prefix) + python3 hidden from PATH
    python3 - "$tdir/symx_opt.spm.tar.xz" <<'PY'
import sys, io, tarfile, lzma
out_path = sys.argv[1]
pkg_txt = "name=p0-symx-opt\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=p0\nbase=false\n"
buf = io.BytesIO()
with lzma.open(buf, "wb") as xz:
    with tarfile.open(fileobj=xz, mode="w") as tf:
        for n, c in [("./.META/package", pkg_txt), ("./.META/files", "foo\n"), ("./.META/sha256", ""), ("./.META/depends", "")]:
            b = c.encode()
            ti = tarfile.TarInfo(n)
            ti.size = len(b)
            ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
        ti = tarfile.TarInfo("./x")
        ti.type = tarfile.SYMTYPE
        ti.linkname = "/opt/"
        tf.addfile(ti)
with open(out_path, "wb") as f:
    f.write(buf.getvalue())
PY
    mkdir -p "$tdir/nopy"
    for tool in sh awk sed grep sort uniq comm cat rm mv cp mkdir rmdir mktemp tar xz sha256sum find stat readlink realpath flock tr cut head dirname basename printf cmp touch; do
        tpath="$(command -v "$tool" || true)"
        [ -n "$tpath" ] && ln -sf "$tpath" "$tdir/nopy/$tool"
    done
    if PATH="$tdir/nopy" "$SPM_BIN" install "$tdir/symx_opt.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P0-1" "Archive with ./x -> /opt/ accepted in non-python fallback"
        return
    fi

    # 3. Crafted archive with ./.META -> $outside symlink
    python3 - "$tdir/symmeta.spm.tar.xz" "$outside" <<'PY'
import sys, io, tarfile, lzma
out_path, outside = sys.argv[1:3]
buf = io.BytesIO()
with lzma.open(buf, "wb") as xz:
    with tarfile.open(fileobj=xz, mode="w") as tf:
        ti = tarfile.TarInfo("./.META")
        ti.type = tarfile.SYMTYPE
        ti.linkname = outside
        tf.addfile(ti)
        d = tarfile.TarInfo("./x")
        d.type = tarfile.DIRTYPE
        d.mode = 0o755
        tf.addfile(d)
with open(out_path, "wb") as f:
    f.write(buf.getvalue())
PY
    if "$SPM_BIN" install "$tdir/symmeta.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P0-1" "Archive with symlinked ./.META was accepted"
        return
    fi

    # 4. Symlinked subdir ./x/sub -> /opt/ AND member ./x/sub/evil inside same archive
    python3 - "$tdir/symdir_member.spm.tar.xz" <<'PY'
import sys, io, tarfile, lzma, hashlib
out_path = sys.argv[1]
data = b"evil\n"
sha = hashlib.sha256(data).hexdigest()
pkg_txt = "name=p0-subdir\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=p0\nbase=false\n"
buf = io.BytesIO()
with lzma.open(buf, "wb") as xz:
    with tarfile.open(fileobj=xz, mode="w") as tf:
        for n, c in [("./.META/package", pkg_txt), ("./.META/files", "sub\nsub/evil\n"), ("./.META/sha256", f"{sha}  sub/evil\n"), ("./.META/depends", "")]:
            b = c.encode()
            ti = tarfile.TarInfo(n)
            ti.size = len(b)
            ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
        ti = tarfile.TarInfo("./x/sub")
        ti.type = tarfile.SYMTYPE
        ti.linkname = "/opt/nonexistent-p0"
        tf.addfile(ti)
        ti2 = tarfile.TarInfo("./x/sub/evil")
        ti2.size = len(data)
        ti2.mode = 0o644
        tf.addfile(ti2, io.BytesIO(data))
with open(out_path, "wb") as f:
    f.write(buf.getvalue())
PY
    if "$SPM_BIN" install "$tdir/symdir_member.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P0-1" "Archive with member beneath symlink path accepted"
        return
    fi

    # 5. validate-source must reject symlinked x and symlinked .META
    local vsrc1="$tdir/vsrc1" vsrc2="$tdir/vsrc2"
    mkdir -p "$vsrc1/.META" "$vsrc2/x/usr/bin"
    printf 'name=v1\nversion=1.0.0\narch=x86_64\ndescription=v1\n' > "$vsrc1/.META/package"
    ln -s "$outside" "$vsrc1/x"
    if "$SPM_BIN" validate-source "$vsrc1" >/dev/null 2>&1; then
        test_fail "P0-1" "validate-source accepted symlinked x/"
        return
    fi
    printf 't\n' > "$vsrc2/x/usr/bin/t"
    ln -s "$outside" "$vsrc2/.META"
    if "$SPM_BIN" validate-source "$vsrc2" >/dev/null 2>&1; then
        test_fail "P0-1" "validate-source accepted symlinked .META/"
        return
    fi

    test_pass "P0-1: symlinked ./x, ./.META, and nested symlink-parent archives rejected in install & validate-source"
}

# -----------------------------------------------------------------------------
# Regression P1-10: BusyBox tar -tvf hardlink bypass & st_nlink > 1 rejection
# -----------------------------------------------------------------------------
test_busybox_hardlink_and_nlink_rejection() {
    local tdir="$TEST_TMP/p1_10_hardlink"
    local root="$tdir/root"
    mkdir -p "$root" "$tdir/bin_nopy" "$tdir/bin_bb" "$tdir/bin_bypass"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P1-10" "init failed"; return; }

    local pkg="$tdir/hl.spm.tar.xz"
    python_pkg_helper create_hardlink "$pkg" "hl-pkg" "./x/usr/bin/tool-link" "./x/usr/bin/tool"

    local tool tpath
    for tool in sh awk sed grep sort uniq comm cat rm mv cp mkdir rmdir mktemp xz sha256sum find stat readlink realpath flock tr cut head dirname basename printf cmp touch; do
        tpath="$(command -v "$tool" || true)"
        [ -n "$tpath" ] && ln -sf "$tpath" "$tdir/bin_nopy/$tool"
    done
    cp -a "$tdir/bin_nopy/." "$tdir/bin_bb/"
    cp -a "$tdir/bin_nopy/." "$tdir/bin_bypass/"

    # A. Simulated BusyBox tar -tvf output ('-rw-r--r-- ... -> target') with python3 absent
    local real_tar
    real_tar="$(command -v tar)"
    cat > "$tdir/bin_nopy/tar" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-tvf" ]; then
    printf '%s\n' '-rw-r--r-- 0/0        10 1970-01-01 00:00:00 ./x/usr/bin/tool'
    printf '%s\n' '-rw-r--r-- 0/0         0 1970-01-01 00:00:00 ./x/usr/bin/tool-link -> /etc/passwd'
    exit 0
fi
exec "$real_tar" "\$@"
EOF
    chmod 0755 "$tdir/bin_nopy/tar"
    local rc_a=0 err_a=""
    err_a="$(PATH="$tdir/bin_nopy" "$SPM_BIN" install "$pkg" --root "$root" 2>&1)" || rc_a=$?
    if [ "$rc_a" -ne 1 ] || ! printf '%s\n' "$err_a" | grep -qi "hard link"; then
        test_fail "P1-10" "BusyBox tar -tvf '-... -> target' hardlink not rejected (rc=$rc_a, err=$err_a)"
        return
    fi

    # B. Real BusyBox tar with python3 absent (if repo/host busybox available)
    local bb="$REPO_ROOT/packages/busybox/x/bin/busybox"
    [ -x "$bb" ] || bb="$(command -v busybox || true)"
    if [ -x "$bb" ]; then
        cat > "$tdir/bin_bb/tar" <<EOF
#!/bin/sh
exec "$bb" tar "\$@"
EOF
        chmod 0755 "$tdir/bin_bb/tar"
        local rc_b=0
        PATH="$tdir/bin_bb" "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 || rc_b=$?
        if [ "$rc_b" -ne 1 ]; then
            test_fail "P1-10" "Real BusyBox tar allowed hardlink archive when python3 absent"
            return
        fi
    fi

    # C. Post-extraction st_nlink > 1 check when pre-extraction tar -tvf and python3 are bypassed
    cat > "$tdir/bin_bypass/tar" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-tvf" ]; then
    printf '%s\n' '-rw-r--r-- 0/0        10 1970-01-01 00:00:00 ./x/usr/bin/tool'
    exit 0
fi
exec "$real_tar" "\$@"
EOF
    chmod 0755 "$tdir/bin_bypass/tar"
    local rc_c=0 err_c=""
    err_c="$(PATH="$tdir/bin_bypass" "$SPM_BIN" install "$pkg" --root "$root" 2>&1)" || rc_c=$?
    if [ "$rc_c" -ne 1 ] || ! printf '%s\n' "$err_c" | grep -qi "hard link"; then
        test_fail "P1-10" "Post-extraction st_nlink > 1 check did not reject hardlink (rc=$rc_c, err=$err_c)"
        return
    fi

    test_pass "P1-10: BusyBox tar -tvf hardlink bypass & post-extract st_nlink > 1 verification closed"
}

# -----------------------------------------------------------------------------
# Regression P1-11 + P2#11/#12: Journal SIGKILL safety, post-commit sentinel, SIGTERM rollback shield
# -----------------------------------------------------------------------------
test_journal_sigkill_and_signal_safety() {
    local tdir="$TEST_TMP/p1_11_journal"
    local root="$tdir/root"
    mkdir -p "$root" "$tdir/bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P1-11" "init failed"; return; }

    local pkg_keep="$tdir/keep.spm.tar.xz"
    local pkg_v1="$tdir/upg-v1.spm.tar.xz"
    local pkg_v2="$tdir/upg-v2.spm.tar.xz"
    python_pkg_helper create_valid "$pkg_keep" "keep-pkg" "1.0.0" "false" "Keep DB intact" "usr/bin/keep:keep-bytes"
    python_pkg_helper create_valid "$pkg_v1" "sig-pkg" "1.0.0" "false" "v1" "usr/bin/sig:v1-bytes"
    python_pkg_helper create_valid "$pkg_v2" "sig-pkg" "2.0.0" "false" "v2" "usr/bin/sig:v2-bytes"

    "$SPM_BIN" install "$pkg_keep" --root "$root" >/dev/null 2>&1 || { test_fail "P1-11" "keep install failed"; return; }
    "$SPM_BIN" install "$pkg_v1" --root "$root" >/dev/null 2>&1 || { test_fail "P1-11" "sig v1 install failed"; return; }

    # 1. Interrupted snapshot prep (.journal.prep without .journal) must NOT wipe existing DB!
    local prep_tx="$root/var/lib/spm/staging/tx-interrupted-1111"
    mkdir -p "$prep_tx/.journal.prep/backup"
    "$SPM_BIN" list --root "$root" >/dev/null 2>&1 || true
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P1-11" "init recovery failed"; return; }
    if [ -d "$prep_tx" ]; then
        test_fail "P1-11" "Leftover .journal.prep tx dir was not cleaned"
        return
    fi
    if ! grep -q "keep-pkg" "$root/var/lib/spm/providers" || ! grep -qx "keep-pkg" "$root/var/lib/spm/world"; then
        test_fail "P1-11" "Pre-journal interruption wiped existing SPM DB!"
        return
    fi

    # 2. Interrupted post-commit cleanup (.committed present, .journal gone) must NOT roll back committed package!
    local done_tx="$root/var/lib/spm/staging/tx-keep-pkg-2222"
    mkdir -p "$done_tx/.committed/backup" "$done_tx/.META"
    printf '%s/usr/bin/keep\n' "$root" > "$done_tx/.committed/created"
    printf 'name=keep-pkg\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=Keep\nbase=false\n' > "$done_tx/.META/package"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P1-11" "post-commit init failed"; return; }
    if [ ! -f "$root/usr/bin/keep" ] || [ -d "$done_tx" ]; then
        test_fail "P1-11" "Post-commit .committed tx incorrectly rolled back or left residue!"
        return
    fi

    # 3. Incomplete legacy .journal lacking providers/no_providers must NOT wipe other packages' DB
    local inc_tx="$root/var/lib/spm/staging/tx-incomplete-3333"
    mkdir -p "$inc_tx/.journal/backup" "$inc_tx/.META"
    printf 'name=incomplete-pkg\n' > "$inc_tx/.META/package"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P1-11" "incomplete journal init failed"; return; }
    if ! grep -q "keep-pkg" "$root/var/lib/spm/providers" || ! grep -qx "keep-pkg" "$root/var/lib/spm/world"; then
        test_fail "P1-11" "Incomplete journal without negative sentinel wiped existing DB!"
        return
    fi

    # 4. SIGTERM arriving during do_rollback must NOT abort rollback or delete journal mid-flight
    local real_mv
    real_mv="$(command -v mv)"
    cat > "$tdir/bin/mv" <<'SHIM'
#!/bin/sh
last=""
for arg in "$@"; do last="$arg"; done
if [ -n "${SPM_FAIL_ONCE:-}" ] && [ ! -f "${SPM_FAIL_ONCE}.done" ]; then
    case "$last" in
        "$SPM_ROOT"/usr/bin/sig)
            touch "${SPM_FAIL_ONCE}.done"
            exit 1
            ;;
    esac
fi
if [ -n "${SPM_TERM_ON_RB:-}" ] && [ -f "${SPM_FAIL_ONCE}.done" ] && [ ! -f "${SPM_TERM_ON_RB}.done" ]; then
    case "$last" in
        "$SPM_ROOT"/usr/bin/sig)
            touch "${SPM_TERM_ON_RB}.done"
            kill -TERM "$PPID" 2>/dev/null || true
            ;;
    esac
fi
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod 0755 "$tdir/bin/mv"

    if PATH="$tdir/bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" \
       SPM_FAIL_ONCE="$tdir/fail_once" SPM_TERM_ON_RB="$tdir/term_rb" \
       "$SPM_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1; then
        test_fail "P1-11" "Injected commit failure unexpectedly succeeded"
        return
    fi
    if [ ! -f "$tdir/term_rb.done" ]; then
        test_fail "P1-11" "SIGTERM during rollback shim did not trigger"
        return
    fi
    if [ "$(cat "$root/usr/bin/sig" 2>/dev/null || true)" != "v1-bytes" ] ||
       [ "$(cat "$root/var/lib/spm/installed/sig-pkg/version" 2>/dev/null || true)" != "1.0.0-1" ]; then
        test_fail "P1-11" "SIGTERM during do_rollback corrupted restored file or DB version"
        return
    fi

    test_pass "P1-11: atomic journal prep, post-commit sentinel, negative DB sentinels, and SIGTERM-shielded rollback"
}

# -----------------------------------------------------------------------------
# Regression P1-12: mv -fT & non-dir destination leaf symlink-to-dir / dir checks
# -----------------------------------------------------------------------------
test_mv_ft_and_leaf_conflict() {
    local tdir="$TEST_TMP/p1_12_mv_ft"
    local root="$tdir/root"
    local outside="$tdir/outside"
    mkdir -p "$root/usr/bin" "$outside/target_dir"
    printf 'original-outside-file\n' > "$outside/target_file"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "P1-12" "init failed"; return; }

    # 1. Pre-existing symlink-to-directory at non-dir leaf with base=true -> must reject & not write inside outside/target_dir
    ln -s "$outside/target_dir" "$root/usr/bin/leaf"
    python_pkg_helper create_valid "$tdir/base-leaf.spm.tar.xz" "base-leaf" "1.0.0" "true" "Base leaf test" \
        "usr/bin/leaf:escaped-payload"
    if "$SPM_BIN" install "$tdir/base-leaf.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P1-12" "base=true package accepted destination symlink-to-directory"
        return
    fi
    if [ -e "$outside/target_dir/leaf" ]; then
        test_fail "P1-12" "mv wrote payload INSIDE outside symlinked directory!"
        return
    fi
    rm -f "$root/usr/bin/leaf"

    # 2. Pre-existing real directory at non-dir leaf -> must reject cleanly
    mkdir -p "$root/usr/bin/leaf"
    if "$SPM_BIN" install "$tdir/base-leaf.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P1-12" "base=true package accepted destination real directory"
        return
    fi
    rmdir "$root/usr/bin/leaf"

    # 3. Pre-existing symlink-to-regular-file at non-dir leaf with base=true ->
    # strict claim matching rejects type mismatch and never touches the target.
    ln -s "$outside/target_file" "$root/usr/bin/leaf"
    if "$SPM_BIN" install "$tdir/base-leaf.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "P1-12" "base=true package accepted mismatched symlink-to-file claim"
        return
    fi
    if [ ! -L "$root/usr/bin/leaf" ] || [ "$(readlink "$root/usr/bin/leaf")" != "$outside/target_file" ] || \
       [ "$(cat "$outside/target_file")" != "original-outside-file" ]; then
        test_fail "P1-12" "rejected symlink claim changed the link or outside target"
        return
    fi
    rm -f "$root/usr/bin/leaf"

    test_pass "P1-12: mv -fT and non-dir destination leaf symlink-to-dir / dir conflict enforcement"
}

# -----------------------------------------------------------------------------
# Regression Cross-Seam: BusyBox realpath compat, pkg-name traversal, dep sync, 0600 install
# -----------------------------------------------------------------------------
test_cross_seam_compat_and_deps() {
    local tdir="$TEST_TMP/cross_seam"
    local root="$tdir/root"
    mkdir -p "$root" "$tdir/cwd" "$tdir/bin_bb"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 || { test_fail "Cross-seam" "init failed"; return; }

    # 1. BusyBox realpath without -q (even when a file named '-q' exists in CWD)
    local bb="$REPO_ROOT/packages/busybox/x/bin/busybox"
    [ -x "$bb" ] || bb="$(command -v busybox || true)"
    if [ -x "$bb" ]; then
        printf 'trap\n' > "$tdir/cwd/-q"
        mkdir -p "$root/opt/real"
        ln -s "$root/opt/real" "$root/opt/link"
        cat > "$tdir/bin_bb/realpath" <<EOF
#!/bin/sh
exec "$bb" realpath "\$@"
EOF
        chmod 0755 "$tdir/bin_bb/realpath"
        # First verify internal symlink passes destination-root realpath check even with '-q' in CWD
        # (reaches directory-vs-symlink conflict check rather than failing symlink escape!)
        python_pkg_helper create_valid "$tdir/symparent.spm.tar.xz" "symparent" "1.0.0" "false" "Internal sym parent" \
            "opt/link/data.txt:ok"
        local rp_err=""
        rp_err="$(cd "$tdir/cwd" && PATH="$tdir/bin_bb:$PATH" "$SPM_BIN" install "$tdir/symparent.spm.tar.xz" --root "$root" 2>&1 || true)"
        if printf '%s\n' "$rp_err" | grep -qi "Symlink escape attack\|cannot be resolved"; then
            test_fail "Cross-seam" "BusyBox realpath compat failed with '-q' in CWD: $rp_err"
            return
        fi
        # And escaping symlink still gets caught by realpath without -q
        local out_escape="$tdir/outside_rp"
        mkdir -p "$out_escape"
        ln -s "$out_escape" "$root/opt/esclink"
        python_pkg_helper create_valid "$tdir/symesc.spm.tar.xz" "symesc" "1.0.0" "false" "Escaping sym parent" \
            "opt/esclink/data.txt:bad"
        local rp_esc_err=""
        rp_esc_err="$(cd "$tdir/cwd" && PATH="$tdir/bin_bb:$PATH" "$SPM_BIN" install "$tdir/symesc.spm.tar.xz" --root "$root" 2>&1 || true)"
        if ! printf '%s\n' "$rp_esc_err" | grep -qi "Symlink escape attack"; then
            test_fail "Cross-seam" "BusyBox realpath failed to catch outside symlink: $rp_esc_err"
            return
        fi
    fi

    # 2. cmd_remove / cmd_info path-traversal pkg-name rejection
    mkdir -p "$root/var/lib/spm/rdeps/keepme"
    if "$SPM_BIN" remove "../rdeps" --root "$root" >/dev/null 2>&1; then
        test_fail "Cross-seam" "spm remove accepted '../rdeps' traversal!"
        return
    fi
    if [ ! -d "$root/var/lib/spm/rdeps/keepme" ]; then
        test_fail "Cross-seam" "spm remove deleted '../rdeps'!"
        return
    fi
    if "$SPM_BIN" info "../installed" --root "$root" >/dev/null 2>&1; then
        test_fail "Cross-seam" "spm info accepted '../installed' traversal!"
        return
    fi

    # 3. Manifest dependencies= enforcement when .META/depends is empty, plus mismatch rejection
    python3 - "$tdir/mdep.spm.tar.xz" "$tdir/mismatch.spm.tar.xz" <<'PY'
import sys, io, tarfile, lzma, hashlib
for out_path, deps_txt in [(sys.argv[1], ""), (sys.argv[2], "other-pkg\n")]:
    data = b"tool\n"
    sha = hashlib.sha256(data).hexdigest()
    pkg_txt = "name=mdep-app\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=mdep\ndependencies=req-base\nbase=false\n"
    buf = io.BytesIO()
    with lzma.open(buf, "wb") as xz:
        with tarfile.open(fileobj=xz, mode="w") as tf:
            for n, c in [("./.META/package", pkg_txt), ("./.META/files", "usr/\nusr/bin/\nusr/bin/mtool\n"),
                         ("./.META/sha256", f"{sha}  usr/bin/mtool\n"), ("./.META/depends", deps_txt)]:
                b = c.encode()
                ti = tarfile.TarInfo(n)
                ti.size = len(b)
                ti.mode = 0o644
                tf.addfile(ti, io.BytesIO(b))
            for d in ["./x/usr", "./x/usr/bin"]:
                ti = tarfile.TarInfo(d)
                ti.type = tarfile.DIRTYPE
                ti.mode = 0o755
                tf.addfile(ti)
            ti = tarfile.TarInfo("./x/usr/bin/mtool")
            ti.size = len(data)
            ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(data))
    with open(out_path, "wb") as f:
        f.write(buf.getvalue())
PY
    if "$SPM_BIN" install "$tdir/mdep.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Cross-seam" "spm installed package with missing manifest dependencies=req-base"
        return
    fi
    python_pkg_helper create_valid "$tdir/reqbase.spm.tar.xz" "req-base" "1.0.0" "false" "req" "usr/lib/libreq.a:req"
    "$SPM_BIN" install "$tdir/reqbase.spm.tar.xz" --root "$root" >/dev/null 2>&1 || { test_fail "Cross-seam" "req-base failed"; return; }
    if "$SPM_BIN" install "$tdir/mismatch.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Cross-seam" "spm accepted mismatched dependencies= vs .META/depends"
        return
    fi
    if ! "$SPM_BIN" install "$tdir/mdep.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Cross-seam" "spm failed to install mdep-app once req-base was installed"
        return
    fi
    if "$SPM_BIN" remove "req-base" --root "$root" >/dev/null 2>&1; then
        test_fail "Cross-seam" "rdeps from manifest dependencies= did not block removal of req-base"
        return
    fi

    # 4. End-to-end 0600 permission preservation from build-package.sh through spm install
    local src06="$tdir/src06" out06="$tdir/out06"
    mkdir -p "$src06/x/etc" "$src06/.META" "$out06"
    printf 'name=conf0600\nversion=1.0.0\narch=x86_64\ndescription=0600\n' > "$src06/.META/package"
    printf 'permit persist :wheel\n' > "$src06/x/etc/doas.conf"
    chmod 0600 "$src06/x/etc/doas.conf"
    "$REPO_ROOT/scripts/build-package.sh" --source "$src06" --output "$out06" >/dev/null 2>&1 || { test_fail "Cross-seam" "build 0600 pkg failed"; return; }
    "$SPM_BIN" install "$out06/conf0600-1.0.0-1-x86_64.spm.tar.xz" --root "$root" >/dev/null 2>&1 || { test_fail "Cross-seam" "install 0600 pkg failed"; return; }
    if [ "$(stat -c %a "$root/etc/doas.conf")" != "600" ]; then
        test_fail "Cross-seam" "Installed doas.conf lost 0600 permissions (got $(stat -c %a "$root/etc/doas.conf"))"
        return
    fi

    test_pass "Cross-seam: BusyBox realpath compat, pkg-name traversal guard, dep sync, and 0600 E2E install"
}

# -----------------------------------------------------------------------------
# Scenario 33: failed rollback must retain its recovery journal and backups
# -----------------------------------------------------------------------------
test_rollback_failure_preserves_journal() {
    local tdir="$TEST_TMP/scenario33_rollback_fail"
    local root="$tdir/root"
    local bin="$tdir/bin"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 33" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "rb-fail-test" "1.0.0" "false" \
        "Rollback failure test v1" "usr/bin/tool:v1-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 33" "Initial install failed"; return; }

    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "rb-fail-test" "2.0.0" "false" \
        "Rollback failure test v2" "usr/bin/tool:v2-content"

    local real_mv
    real_mv="$(command -v mv)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
for arg in "$@"; do
    case "$arg" in
        */.journal/backup/*)
            marker="${SPM_RESTORE_MARKER:-}"
            if [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
                touch "$marker.done" 2>/dev/null || :
                echo "injected restore failure" >&2
                exit 1
            fi
            ;;
    esac
done
last=""
for arg in "$@"; do last="$arg"; done
case "$last" in
    "$SPM_ROOT"/var/lib/spm/staging/*) ;;
    "$SPM_ROOT"/*)
        marker="${SPM_COMMIT_MARKER:-}"
        if [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
            touch "$marker.done" 2>/dev/null || :
            echo "injected commit failure" >&2
            exit 1
        fi
        ;;
esac
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod +x "$bin/mv"

    local output rc
    set +e
    output=$(PATH="$bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" \
        SPM_COMMIT_MARKER="$tdir/commit" SPM_RESTORE_MARKER="$tdir/restore" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" 2>&1)
    rc=$?
    set -e

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 33" "Upgrade unexpectedly succeeded after injected failures"
        return
    fi
    if [ ! -f "$tdir/commit.done" ] || [ ! -f "$tdir/restore.done" ]; then
        test_fail "Scenario 33" "Fault injection did not fire both failure points (commit=$([ -f "$tdir/commit.done" ] && echo yes || echo no), restore=$([ -f "$tdir/restore.done" ] && echo yes || echo no))"
        return
    fi
    if ! printf '%s\n' "$output" | grep -q 'journal preserved'; then
        test_fail "Scenario 33" "Rollback did not report that the journal was preserved"
        return
    fi

    local staging
    staging=$(find "$root/var/lib/spm/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sed -n 1p)
    if [ -z "$staging" ] || [ ! -d "$staging/.journal/backup" ]; then
        test_fail "Scenario 33" "Incomplete rollback discarded its journal or backups"
        return
    fi
    if [ ! -f "$staging/.rollback-incomplete" ]; then
        test_fail "Scenario 33" "Incomplete rollback did not mark the journal as incomplete"
        return
    fi

    python_pkg_helper create_valid "$tdir/v3.spm.tar.xz" "rb-fail-test2" "1.0.0" "false" \
        "Rollback incomplete blocks mutations" "usr/bin/tool2:blocked-content"
    set +e
    output=$(PATH="$bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" \
        "$SPM_BIN" install "$tdir/v3.spm.tar.xz" --root "$root" 2>&1)
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 33" "A new transaction proceeded while the rollback journal was incomplete"
        return
    fi
    if ! printf '%s\n' "$output" | grep -q 'incomplete rollback journal'; then
        test_fail "Scenario 33" "Second operation did not explain the incomplete rollback journal"
        return
    fi
    if [ -e "$root/usr/bin/tool2" ] || [ -d "$root/var/lib/spm/installed/rb-fail-test2" ]; then
        test_fail "Scenario 33" "Blocked transaction wrote payload or database state"
        return
    fi
    test_pass "Scenario 33: incomplete rollback reports failure, preserves journal/backups, and blocks further mutations"
}

# -----------------------------------------------------------------------------
# Scenario 34: failure to remove created payload must retain the journal
# -----------------------------------------------------------------------------
test_rollback_created_removal_failure() {
    local tdir="$TEST_TMP/scenario34_created_rm_fail"
    local root="$tdir/root"
    local bin="$tdir/bin"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 34" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "rb-rm-test" "1.0.0" "false" \
        "Created-file rollback test v1" "usr/bin/base:v1-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Scenario 34" "Initial install failed"; return; }

    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "rb-rm-test" "2.0.0" "false" \
        "Created-file rollback test v2" "usr/bin/new:v2-content" "usr/bin/base:v2-content"

    local real_mv real_rm
    real_mv="$(command -v mv)"
    real_rm="$(command -v rm)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
last=""
for arg in "$@"; do last="$arg"; done
case "$last" in
    "$SPM_ROOT"/var/lib/spm/staging/*) ;;
    "$SPM_ROOT"/var/lib/spm/*)
        marker="${SPM_COMMIT_MARKER:-}"
        if [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
            touch "$marker.done" 2>/dev/null || :
            echo "injected commit failure" >&2
            exit 1
        fi
        ;;
esac
exec "$SPM_REAL_MV" "$@"
SHIM
    cat > "$bin/rm" <<'SHIM'
#!/bin/sh
for arg in "$@"; do
    if [ "$arg" = "$SPM_ROOT/usr/bin/new" ]; then
        marker="${SPM_RM_MARKER:-}"
        if [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
            touch "$marker.done" 2>/dev/null || :
            echo "injected created-file removal failure" >&2
            exit 1
        fi
    fi
done
exec "$SPM_REAL_RM" "$@"
SHIM
    chmod +x "$bin/mv" "$bin/rm"

    local output rc
    set +e
    output=$(PATH="$bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" SPM_REAL_RM="$real_rm" \
        SPM_COMMIT_MARKER="$tdir/commit" SPM_RM_MARKER="$tdir/rm" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" 2>&1)
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 34" "Upgrade unexpectedly succeeded after injected failures"
        return
    fi
    if [ ! -f "$tdir/commit.done" ] || [ ! -f "$tdir/rm.done" ]; then
        test_fail "Scenario 34" "Fault injection did not fire both failure points (commit=$([ -f "$tdir/commit.done" ] && echo yes || echo no), rm=$([ -f "$tdir/rm.done" ] && echo yes || echo no))"
        return
    fi
    if ! printf '%s\n' "$output" | grep -q 'rollback restore failed for'; then
        test_fail "Scenario 34" "Created-file removal failure was not reported"
        return
    fi
    local staging
    staging=$(find "$root/var/lib/spm/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sed -n 1p)
    if [ -z "$staging" ] || [ ! -d "$staging/.journal/backup" ]; then
        test_fail "Scenario 34" "Journal was discarded after created-file removal failure"
        return
    fi
    test_pass "Scenario 34: failed created-file removal is reported and journal is retained"
}

# -----------------------------------------------------------------------------
# Scenario 35: rollback_transaction must honor do_rollback status, not errexit
# -----------------------------------------------------------------------------
test_rollback_transaction_stays_on_incomplete() {
    local tdir="$TEST_TMP/scenario35_rollback_status"
    local root="$tdir/root"
    local staging="$root/var/lib/spm/staging/tx-status-test-1"
    local bin="$tdir/bin"
    mkdir -p "$staging/.journal/backup" "$root/usr/bin" "$bin"

    # Load the production helpers without running a subcommand. The copy stops
    # right before the dispatcher, so every top-level function is defined.
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$tdir/spm-lib.sh"

    # do_rollback removes created paths first. Make that removal fail so the
    # rollback is incomplete and the journal is the only recovery copy left.
    printf '%s\n' "$root/usr/bin/created" > "$staging/.journal/created"
    printf 'created payload\n' > "$root/usr/bin/created"
    local real_rm
    real_rm="$(command -v rm)"
    cat > "$bin/rm" <<'SHIM'
#!/bin/sh
for arg in "$@"; do
    if [ "$arg" = "$SPM_ROOT/usr/bin/created" ]; then
        echo "injected rollback removal failure" >&2
        exit 1
    fi
done
exec "$SPM_REAL_RM" "$@"
SHIM
    chmod +x "$bin/rm"

    local rc
    set +e
    (
        set -- list
        PATH="$bin:$PATH"
        SPM_ROOT="$root"
        SPM_REAL_RM="$real_rm"
        export PATH SPM_ROOT SPM_REAL_RM
        . "$tdir/spm-lib.sh"
        TARGET_ROOT="$root"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        CURRENT_STAGING_DIR="$staging"
        CURRENT_PKG_NAME="status-test"
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        # Consumed by the functions defined in the sourced production prefix.
        export TARGET_ROOT INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR WORLD_FILE
        export CURRENT_STAGING_DIR CURRENT_PKG_NAME IN_TRANSACTION ROLLBACK_INCOMPLETE
        # Caller context where errexit is not active (an if/|| context): the
        # status check inside rollback_transaction must still protect staging.
        set +e
        rollback_transaction
        echo "rollback_transaction returned unexpectedly"
    ) >"$tdir/rollback.out" 2>"$tdir/rollback.err"
    rc=$?
    set -e

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 35" "rollback_transaction returned success after an incomplete rollback"
        return
    fi
    if [ ! -d "$staging/.journal/backup" ]; then
        test_fail "Scenario 35" "staging journal was deleted after an incomplete rollback"
        return
    fi
    if [ ! -f "$staging/.rollback-incomplete" ]; then
        test_fail "Scenario 35" "incomplete rollback marker was not preserved"
        return
    fi
    if ! grep -q 'rollback incomplete' "$tdir/rollback.err"; then
        test_fail "Scenario 35" "incomplete rollback was not reported: $(cat "$tdir/rollback.err")"
        return
    fi
    test_pass "Scenario 35: direct rollback_transaction keeps journal without relying on errexit"
}

# -----------------------------------------------------------------------------
# Scenario 36: completed rollback retires its journal before staging cleanup
# -----------------------------------------------------------------------------
test_rollback_transaction_retires_journal() {
    local tdir="$TEST_TMP/scenario36_rollback_retire"
    local root="$tdir/root"
    local staging="$root/var/lib/spm/staging/tx-retire-test-1"
    local bin="$tdir/bin"
    mkdir -p "$staging/.journal/backup" "$root/usr/bin" "$bin"

    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$tdir/spm-lib.sh"

    # The rollback itself succeeds; only the staging-directory removal fails.
    printf '%s\n' "$root/usr/bin/created" > "$staging/.journal/created"
    printf 'created payload\n' > "$root/usr/bin/created"
    local real_rm
    real_rm="$(command -v rm)"
    cat > "$bin/rm" <<'SHIM'
#!/bin/sh
for arg in "$@"; do
    if [ "$arg" = "$SPM_STAGING_DIR" ]; then
        echo "injected staging cleanup failure" >&2
        exit 1
    fi
done
exec "$SPM_REAL_RM" "$@"
SHIM
    chmod +x "$bin/rm"

    local rc
    set +e
    (
        set -- list
        PATH="$bin:$PATH"
        SPM_ROOT="$root"
        SPM_STAGING_DIR="$staging"
        SPM_REAL_RM="$real_rm"
        export PATH SPM_ROOT SPM_STAGING_DIR SPM_REAL_RM
        . "$tdir/spm-lib.sh"
        TARGET_ROOT="$root"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        CURRENT_STAGING_DIR="$staging"
        CURRENT_PKG_NAME=""
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        export TARGET_ROOT INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR WORLD_FILE
        export CURRENT_STAGING_DIR CURRENT_PKG_NAME IN_TRANSACTION ROLLBACK_INCOMPLETE
        set +e
        rollback_transaction
        echo "rollback_transaction returned unexpectedly"
    ) >"$tdir/rollback.out" 2>"$tdir/rollback.err"
    rc=$?
    set -e

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 36" "rollback_transaction returned success after cleanup failure"
        return
    fi
    if [ ! -e "$staging/.committed" ]; then
        test_fail "Scenario 36" "completed rollback did not retire .journal to .committed"
        return
    fi
    if [ -e "$staging/.journal" ]; then
        test_fail "Scenario 36" "completed rollback left a live .journal"
        return
    fi
    if [ -f "$staging/.rollback-incomplete" ]; then
        test_fail "Scenario 36" "successful rollback was marked incomplete"
        return
    fi
    if ! grep -q 'staging cleanup failed' "$tdir/rollback.err"; then
        test_fail "Scenario 36" "staging cleanup failure was not reported"
        return
    fi

    # Simulate an administrator creating replacement content after the
    # rollback. Recovery must only remove the retired staging directory; it
    # must not replay the old created-path list and delete this file.
    mkdir -p "$root/usr/bin"
    printf 'replacement\n' > "$root/usr/bin/created"
    set +e
    (
        set -- list
        PATH="/usr/bin:/bin"
        export PATH
        . "$tdir/spm-lib.sh"
        TARGET_ROOT="$root"
        STAGING_BASE="$root/var/lib/spm/staging"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        recover_interrupted_journals
    ) >"$tdir/recovery.out" 2>"$tdir/recovery.err"
    rc=$?
    set -e

    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 36" "completed-journal recovery failed: $(cat "$tdir/recovery.err")"
        return
    fi
    if [ -e "$staging" ]; then
        test_fail "Scenario 36" "completed staging directory was not cleaned"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ] || ! grep -q '^replacement$' "$root/usr/bin/created"; then
        test_fail "Scenario 36" "recovery replayed a completed rollback and removed replacement content"
        return
    fi

    # Simulate a crash after journal retirement but before guard removal. The
    # completed marker must win so recovery cleans the tree instead of blocking.
    local guarded_staging="$root/var/lib/spm/staging/tx-retire-test-guarded"
    mkdir -p "$guarded_staging/.committed"
    printf '%s\n' "$root/usr/bin/created" > "$guarded_staging/.committed/created"
    printf '' > "$guarded_staging/.rollback-incomplete"
    printf 'guarded replacement\n' > "$root/usr/bin/created"
    set +e
    (
        set -- list
        PATH="/usr/bin:/bin"
        export PATH
        . "$tdir/spm-lib.sh"
        TARGET_ROOT="$root"
        STAGING_BASE="$root/var/lib/spm/staging"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        recover_interrupted_journals
    ) >"$tdir/guarded-recovery.out" 2>"$tdir/guarded-recovery.err"
    rc=$?
    set -e

    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 36" "completed journal with guard blocked recovery: $(cat "$tdir/guarded-recovery.err")"
        return
    fi
    if [ -e "$guarded_staging" ]; then
        test_fail "Scenario 36" "completed staging with guard was not cleaned"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ] || ! grep -q '^guarded replacement$' "$root/usr/bin/created"; then
        test_fail "Scenario 36" "guarded completed journal was replayed and removed replacement content"
        return
    fi
    test_pass "Scenario 36: completed journals are cleaned even with a surviving guard and never replay"
}

# -----------------------------------------------------------------------------
# Scenario 37: rollback guard survives retirement and guard-creation failures
# -----------------------------------------------------------------------------
test_rollback_guard_failures() {
    local base="$TEST_TMP/scenario37_guard"
    local root="$base/root"
    local bin="$base/bin"
    mkdir -p "$root/usr/bin" "$bin"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$base/spm-lib.sh"
    local real_mv
    real_mv="$(command -v mv)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
for arg in "$@"; do
    case "$arg" in
        */.journal)
            if [ -n "${SPM_GUARD_AT_RETIRE:-}" ]; then
                guard_dir=${arg%/.journal}
                if [ -f "$guard_dir/.rollback-incomplete" ]; then
                    printf 'present\n' > "$SPM_GUARD_AT_RETIRE"
                else
                    printf 'absent\n' > "$SPM_GUARD_AT_RETIRE"
                fi
            fi
            echo "injected journal retirement failure" >&2
            exit 1
            ;;
        */.committed)
            echo "injected journal retirement failure" >&2
            exit 1
            ;;
    esac
done
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod +x "$bin/mv"

    # A: the guard is created before rollback, so a failed retirement cannot
    # expose the retained journal to replay.
    local staging_a="$root/var/lib/spm/staging/tx-guard-retire"
    mkdir -p "$staging_a/.journal/backup"
    printf '%s\n' "$root/usr/bin/created" > "$staging_a/.journal/created"
    printf 'created payload\n' > "$root/usr/bin/created"
    local rc
    set +e
    (
        set -- list
        PATH="$bin:$PATH"
        SPM_REAL_MV="$real_mv"
        SPM_GUARD_AT_RETIRE="$base/a.guard-at-retire"
        export PATH SPM_REAL_MV SPM_GUARD_AT_RETIRE
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        CURRENT_STAGING_DIR="$staging_a"
        CURRENT_PKG_NAME=""
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        export TARGET_ROOT INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR WORLD_FILE
        export CURRENT_STAGING_DIR CURRENT_PKG_NAME IN_TRANSACTION ROLLBACK_INCOMPLETE
        set +e
        rollback_transaction
        echo "rollback_transaction returned unexpectedly"
    ) >"$base/a.out" 2>"$base/a.err"
    rc=$?
    set -e

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 37A" "rollback_transaction returned success after retirement failure"
        return
    fi
    if [ ! -f "$base/a.guard-at-retire" ] || ! grep -q '^present$' "$base/a.guard-at-retire"; then
        test_fail "Scenario 37A" "recovery guard was not present when journal retirement started"
        return
    fi
    if [ ! -d "$staging_a/.journal" ] || [ ! -f "$staging_a/.rollback-incomplete" ]; then
        test_fail "Scenario 37A" "retirement failure did not retain journal and guard"
        return
    fi
    if [ -e "$staging_a/.committed" ]; then
        test_fail "Scenario 37A" "failed retirement still produced .committed"
        return
    fi
    if [ -e "$root/usr/bin/created" ]; then
        test_fail "Scenario 37A" "rollback did not run before retirement"
        return
    fi
    if [ ! -f "$staging_a/.rollback-done" ]; then
        test_fail "Scenario 37A" "completed rollback did not leave a durable .rollback-done marker"
        return
    fi

    # A later recovery must honor the durable .rollback-done written by
    # do_rollback before the failed retirement: clean up the tree without
    # replaying created/backup entries, even though the guard still survives.
    mkdir -p "$root/usr/bin"
    printf 'replacement\n' > "$root/usr/bin/created"
    set +e
    (
        set -- list
        PATH="/usr/bin:/bin"
        export PATH
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        STAGING_BASE="$root/var/lib/spm/staging"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        recover_interrupted_journals
    ) >"$base/a-recovery.out" 2>"$base/a-recovery.err"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 37A" "completed rollback with surviving guard was not cleaned: $(cat "$base/a-recovery.err")"
        return
    fi
    if [ -e "$staging_a" ]; then
        test_fail "Scenario 37A" "completed rollback staging with guard was not removed"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ] || ! grep -q '^replacement$' "$root/usr/bin/created"; then
        test_fail "Scenario 37A" "guarded completed rollback replayed and removed replacement content"
        return
    fi

    # B: if the guard itself cannot be created, rollback must not start.
    local staging_b="$root/var/lib/spm/staging/tx-guard-create"
    mkdir -p "$staging_b/.journal/backup" "$staging_b/.rollback-incomplete" "$root/usr/bin"
    printf '%s\n' "$root/usr/bin/created" > "$staging_b/.journal/created"
    printf 'created payload\n' > "$root/usr/bin/created"
    set +e
    (
        set -- list
        PATH="/usr/bin:/bin"
        export PATH
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        CURRENT_STAGING_DIR="$staging_b"
        CURRENT_PKG_NAME=""
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        export TARGET_ROOT INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR WORLD_FILE
        export CURRENT_STAGING_DIR CURRENT_PKG_NAME IN_TRANSACTION ROLLBACK_INCOMPLETE
        set +e
        rollback_transaction
        echo "rollback_transaction returned unexpectedly"
    ) >"$base/b.out" 2>"$base/b.err"
    rc=$?
    set -e

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 37B" "rollback_transaction returned success without a guard"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ]; then
        test_fail "Scenario 37B" "rollback ran even though guard creation failed"
        return
    fi
    if [ ! -d "$staging_b/.journal" ]; then
        test_fail "Scenario 37B" "journal was not retained after guard creation failure"
        return
    fi
    if ! grep -q 'cannot create rollback guard' "$base/b.err"; then
        test_fail "Scenario 37B" "guard creation failure was not reported"
        return
    fi
    test_pass "Scenario 37: rollback guard blocks replay and aborts before an unguarded rollback"
}

# -----------------------------------------------------------------------------
# Scenario 37C: recovery fixture -- guard + .rollback-done + live journal
# -----------------------------------------------------------------------------
test_recovery_done_overrides_guard_fixture() {
    local base="$TEST_TMP/scenario37_done_guard"
    local root="$base/root"
    mkdir -p "$root/usr/bin"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$base/spm-lib.sh"

    run_recovery_fixture() {
        (
            set -- list
            PATH="/usr/bin:/bin"
            export PATH
            . "$base/spm-lib.sh"
            TARGET_ROOT="$root"
            STAGING_BASE="$root/var/lib/spm/staging"
            INSTALLED_DIR="$root/var/lib/spm/installed"
            PROVIDERS_FILE="$root/var/lib/spm/providers"
            RDEPS_DIR="$root/var/lib/spm/rdeps"
            WORLD_FILE="$root/var/lib/spm/world"
            recover_interrupted_journals
        )
    }

    # Completed rollback with surviving guard: .rollback-done must win so the
    # live journal is retired without replaying created entries.
    local staging_done="$root/var/lib/spm/staging/tx-guard-done-fixture"
    mkdir -p "$staging_done/.journal/backup" "$root/usr/bin"
    printf '%s\n' "$root/usr/bin/guard-done-created" > "$staging_done/.journal/created"
    printf 'replacement-done\n' > "$root/usr/bin/guard-done-created"
    : > "$staging_done/.rollback-done"
    : > "$staging_done/.rollback-incomplete"
    local rc=0
    run_recovery_fixture >"$base/done.out" 2>"$base/done.err" || rc=$?
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 37C" "guard + .rollback-done + live journal recovery failed: $(cat "$base/done.err")"
        return
    fi
    if [ -e "$staging_done" ]; then
        test_fail "Scenario 37C" "guard + .rollback-done fixture staging was not cleaned"
        return
    fi
    if [ "$(cat "$root/usr/bin/guard-done-created" 2>/dev/null)" != "replacement-done" ]; then
        test_fail "Scenario 37C" "guard + .rollback-done fixture replayed created entries"
        return
    fi

    # Guard without .rollback-done: an incomplete rollback must still be
    # refused, preserving the guard, journal and live content.
    local staging_block="$root/var/lib/spm/staging/tx-guard-block-fixture"
    mkdir -p "$staging_block/.journal/backup" "$root/usr/bin"
    printf '%s\n' "$root/usr/bin/guard-block-created" > "$staging_block/.journal/created"
    printf 'keep-guarded\n' > "$root/usr/bin/guard-block-created"
    : > "$staging_block/.rollback-incomplete"
    rc=0
    run_recovery_fixture >"$base/block.out" 2>"$base/block.err" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 37C" "guarded journal without .rollback-done was accepted"
        return
    fi
    if [ ! -d "$staging_block/.journal" ] || [ ! -f "$staging_block/.rollback-incomplete" ]; then
        test_fail "Scenario 37C" "guarded unknown rollback was not preserved"
        return
    fi
    if [ "$(cat "$root/usr/bin/guard-block-created" 2>/dev/null)" != "keep-guarded" ]; then
        test_fail "Scenario 37C" "guarded unknown rollback was replayed"
        return
    fi
    rm -rf "$staging_block"

    # A retired rollback (now .committed) with a stale .commit-uncertain and
    # surviving guard must still be cleaned as completed, never resolved as a
    # kept commit. Because .committed is present no journal replay can occur.
    local staging_committed="$root/var/lib/spm/staging/tx-guard-done-committed"
    mkdir -p "$staging_committed/.journal/backup" "$root/usr/bin"
    printf 'replacement-committed\n' > "$root/usr/bin/guard-done-committed"
    printf '%s\n' "$root/usr/bin/guard-done-committed" > "$staging_committed/.journal/created"
    : > "$staging_committed/.rollback-done"
    : > "$staging_committed/.commit-uncertain"
    : > "$staging_committed/.rollback-incomplete"
    mv -fT "$staging_committed/.journal" "$staging_committed/.committed"
    rc=0
    run_recovery_fixture >"$base/committed.out" 2>"$base/committed.err" || rc=$?
    if [ "$rc" -ne 0 ] || [ -e "$staging_committed" ]; then
        test_fail "Scenario 37C" "committed completed-rollback fixture was not cleaned: $(cat "$base/committed.err")"
        return
    fi
    if [ "$(cat "$root/usr/bin/guard-done-committed" 2>/dev/null)" != "replacement-committed" ]; then
        test_fail "Scenario 37C" "retired completed-rollback fixture modified live content"
        return
    fi
    test_pass "Scenario 37C: recovery honors guard + .rollback-done fixtures and still blocks unknown guarded rollback"
}

# -----------------------------------------------------------------------------
# Scenario 38: completed cleanup removes the guard before recursive removal
# -----------------------------------------------------------------------------
test_completed_cleanup_removes_guard_first() {
    local base="$TEST_TMP/scenario38_cleanup_order"
    local root="$base/root"
    local bin="$base/bin"
    mkdir -p "$root/usr/bin" "$bin"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$base/spm-lib.sh"
    local real_rm
    real_rm="$(command -v rm)"
    cat > "$bin/rm" <<'SHIM'
#!/bin/sh
for arg in "$@"; do
    if [ -n "${SPM_GUARD_FILE:-}" ] && [ "$arg" = "$SPM_GUARD_FILE" ]; then
        echo "guard-removal-failed" >> "$SPM_RM_LOG"
        exit 1
    fi
    if [ -n "${SPM_STAGING_DIR:-}" ] && [ "$arg" = "$SPM_STAGING_DIR" ]; then
        echo "recursive-removal-called" >> "$SPM_RM_LOG"
        exit 1
    fi
done
exec "$SPM_REAL_RM" "$@"
SHIM
    chmod +x "$bin/rm"

    # A: rollback_transaction must not let cleanup_all() recursively remove a
    # completed tree when the guard could not be removed.
    local staging_a="$root/var/lib/spm/staging/tx-cleanup-order-a"
    mkdir -p "$staging_a/.journal/backup"
    printf '%s\n' "$root/usr/bin/created" > "$staging_a/.journal/created"
    printf 'created payload\n' > "$root/usr/bin/created"
    local log_a="$base/a.rm-log"
    : > "$log_a"
    local rc
    set +e
    (
        set -- list
        PATH="$bin:$PATH"
        SPM_REAL_RM="$real_rm"
        SPM_GUARD_FILE="$staging_a/.rollback-incomplete"
        SPM_STAGING_DIR="$staging_a"
        SPM_RM_LOG="$log_a"
        export PATH SPM_REAL_RM SPM_GUARD_FILE SPM_STAGING_DIR SPM_RM_LOG
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        CURRENT_STAGING_DIR="$staging_a"
        CURRENT_PKG_NAME=""
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        export TARGET_ROOT INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR WORLD_FILE
        export CURRENT_STAGING_DIR CURRENT_PKG_NAME IN_TRANSACTION ROLLBACK_INCOMPLETE
        set +e
        rollback_transaction
        echo "rollback_transaction returned unexpectedly"
    ) >"$base/a.out" 2>"$base/a.err"
    rc=$?
    set -e

    if [ "$rc" -eq 0 ]; then
        test_fail "Scenario 38A" "rollback_transaction returned success after guard removal failure"
        return
    fi
    if [ ! -e "$staging_a/.committed" ] || [ ! -f "$staging_a/.rollback-incomplete" ]; then
        test_fail "Scenario 38A" "guard removal failure did not retain completed journal and guard"
        return
    fi
    if grep -q '^recursive-removal-called$' "$log_a"; then
        test_fail "Scenario 38A" "recursive removal ran after guard removal failed"
        return
    fi
    if [ -e "$root/usr/bin/created" ]; then
        test_fail "Scenario 38A" "rollback did not run before cleanup"
        return
    fi

    # The next recovery must be able to finish the cleanup safely.
    mkdir -p "$root/usr/bin"
    printf 'replacement A\n' > "$root/usr/bin/created"
    set +e
    (
        set -- list
        PATH="/usr/bin:/bin"
        export PATH
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        STAGING_BASE="$root/var/lib/spm/staging"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        recover_interrupted_journals
    ) >"$base/a-recovery.out" 2>"$base/a-recovery.err"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 38A" "recovery could not finish completed cleanup: $(cat "$base/a-recovery.err")"
        return
    fi
    if [ -e "$staging_a" ]; then
        test_fail "Scenario 38A" "completed staging was not cleaned on retry"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ] || ! grep -q '^replacement A$' "$root/usr/bin/created"; then
        test_fail "Scenario 38A" "recovery replayed the completed journal"
        return
    fi

    # B: the completed-journal recovery branch must also remove the guard
    # before attempting recursive removal.
    local staging_b="$root/var/lib/spm/staging/tx-cleanup-order-b"
    mkdir -p "$staging_b/.committed"
    printf '%s\n' "$root/usr/bin/created" > "$staging_b/.committed/created"
    printf '' > "$staging_b/.rollback-incomplete"
    printf 'replacement B\n' > "$root/usr/bin/created"
    local log_b="$base/b.rm-log"
    : > "$log_b"
    set +e
    (
        set -- list
        PATH="$bin:$PATH"
        SPM_REAL_RM="$real_rm"
        SPM_GUARD_FILE="$staging_b/.rollback-incomplete"
        SPM_STAGING_DIR="$staging_b"
        SPM_RM_LOG="$log_b"
        export PATH SPM_REAL_RM SPM_GUARD_FILE SPM_STAGING_DIR SPM_RM_LOG
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        STAGING_BASE="$root/var/lib/spm/staging"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        recover_interrupted_journals
    ) >"$base/b.out" 2>"$base/b.err"
    rc=$?
    set -e

    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 38B" "guard removal failure aborted recovery: $(cat "$base/b.err")"
        return
    fi
    if grep -q '^recursive-removal-called$' "$log_b"; then
        test_fail "Scenario 38B" "recovery recursively removed staging after guard removal failed"
        return
    fi
    if [ ! -e "$staging_b/.committed" ] || [ ! -f "$staging_b/.rollback-incomplete" ]; then
        test_fail "Scenario 38B" "guard removal failure did not retain completed staging"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ] || ! grep -q '^replacement B$' "$root/usr/bin/created"; then
        test_fail "Scenario 38B" "guarded completed journal was replayed"
        return
    fi

    set +e
    (
        set -- list
        PATH="/usr/bin:/bin"
        export PATH
        . "$base/spm-lib.sh"
        TARGET_ROOT="$root"
        STAGING_BASE="$root/var/lib/spm/staging"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        recover_interrupted_journals
    ) >"$base/b-recovery.out" 2>"$base/b-recovery.err"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        test_fail "Scenario 38B" "normal recovery retry failed: $(cat "$base/b-recovery.err")"
        return
    fi
    if [ -e "$staging_b" ]; then
        test_fail "Scenario 38B" "completed staging was not cleaned on retry"
        return
    fi
    if [ ! -f "$root/usr/bin/created" ] || ! grep -q '^replacement B$' "$root/usr/bin/created"; then
        test_fail "Scenario 38B" "retry replayed the completed journal"
        return
    fi
    test_pass "Scenario 38: completed cleanup removes the guard before recursive removal"
}

# -----------------------------------------------------------------------------
# Regression: query must strip --root only on a real path boundary and must
# treat a root containing glob characters literally (SC2295).
# -----------------------------------------------------------------------------
test_query_root_prefix_normalization() {
    local tdir="$TEST_TMP/query_root_prefix"
    local root="$tdir/root"
    local root2="$tdir/root2"
    local glob_root="$tdir/x*"
    local pkg="$tdir/pkg-query-1.0.0-1-x86_64.spm.tar.xz"
    mkdir -p "$root" "$root2" "$glob_root"

    python_pkg_helper create_valid "$pkg" "pkg-query" "1.0.0" "false" \
        "Query root normalization" "usr/bin/query-tool:echo query"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Query-root" "install into plain root failed"; return; }
    "$SPM_BIN" init --root "$glob_root" >/dev/null 2>&1
    "$SPM_BIN" install "$pkg" --root "$glob_root" >/dev/null 2>&1 \
        || { test_fail "Query-root" "install into glob root failed"; return; }

    # A sibling root that merely shares the string prefix must not be stripped.
    local out rc=0
    out="$("$SPM_BIN" query "$root2/usr/bin/query-tool" --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Query-root" "query for a path outside --root unexpectedly succeeded: $out"
        return
    fi
    case "$out" in
        *"/2/usr/bin/query-tool"*)
            test_fail "Query-root" "sibling root prefix was stripped as if inside --root: $out"
            return
            ;;
        *"$root2/usr/bin/query-tool"*) ;;
        *)
            test_fail "Query-root" "error did not report the full queried path: $out"
            return
            ;;
    esac

    # A root containing '*' must be matched literally, not as a glob.
    rc=0
    out="$("$SPM_BIN" query "$glob_root/usr/bin/query-tool" --root "$glob_root" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s\n' "$out" | grep -q "pkg-query"; then
        test_fail "Query-root" "query under a glob-character root failed (rc=$rc): $out"
        return
    fi

    test_pass "Query-root: --root stripped only on a path boundary and matched literally"
}

# -----------------------------------------------------------------------------
# Regression: the /run/initctl ban must not be bypassed by non-canonical
# spellings such as /run//initctl, /run/./initctl or run/initctl.
# -----------------------------------------------------------------------------
test_snippet_ipc_path_bypass() {
    local tdir="$TEST_TMP/snippet_ipc"
    local root="$tdir/root"
    local bad="$tdir/bad.spm.tar.xz"
    local ok="$tdir/ok.spm.tar.xz"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1

    python_pkg_helper create_forbidden_service "$bad" "pkg-ipc-bad" "evil" \
        "evil:once:/bin/dd if=/usr/share/evil/payload of=/run//initctl"
    local rc=0 out
    out="$("$SPM_BIN" install "$bad" --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Snippet-IPC" "snippet referencing /run//initctl was accepted: $out"
        return
    fi
    if [ -e "$root/usr/share/ninit/services/evil.service" ]; then
        test_fail "Snippet-IPC" "rejected snippet left a file on disk"
        return
    fi

    # A harmless snippet must still be accepted (no over-rejection).
    python_pkg_helper create_forbidden_service "$ok" "pkg-ipc-ok" "ok" \
        "ok:once:/usr/bin/ok-tool"
    "$SPM_BIN" install "$ok" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Snippet-IPC" "valid snippet was rejected"; return; }

    test_pass "Snippet-IPC: initctl references rejected in non-canonical spellings"
}

# -----------------------------------------------------------------------------
# Regression: rollback backup restore must quote the journal path when
# stripping it (SC2295); a --root containing a bracket expression used to
# leave the restored file at a bogus nested path.
# -----------------------------------------------------------------------------
test_rollback_glob_root_restore() {
    local tdir="$TEST_TMP/rollback_glob_root"
    local root="$tdir/ro[xy]ot"
    local bin="$tdir/bin"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Rollback-glob" "init failed"; return; }

    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "glob-test" "1.0.0" "false" \
        "Glob root v1" "usr/bin/tool:v1-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Rollback-glob" "initial install failed"; return; }

    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "glob-test" "2.0.0" "false" \
        "Glob root v2" "usr/bin/tool:v2-content"

    local real_mv
    real_mv="$(command -v mv)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
last=""
for arg in "$@"; do last="$arg"; done
case "$last" in
    "$SPM_ROOT"/var/lib/spm/staging/*) target=0 ;;
    "$SPM_ROOT"/*) target=1 ;;
    *) target=0 ;;
esac
marker="${SPM_FAIL_MARKER:-}"
if [ "$target" = 1 ] && [ -n "$marker" ] && [ ! -f "$marker.done" ]; then
    touch "$marker.done"
    echo "injected mv failure" >&2
    exit 1
fi
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod +x "$bin/mv"

    if PATH="$bin:$PATH" SPM_ROOT="$root" SPM_REAL_MV="$real_mv" \
        SPM_FAIL_MARKER="$tdir/fail" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "Rollback-glob" "upgrade unexpectedly succeeded after injected mv failure"
        return
    fi
    if [ ! -f "$tdir/fail.done" ]; then
        test_fail "Rollback-glob" "fault injection never fired; test would be vacuous"
        return
    fi

    local content
    content="$(cat "$root/usr/bin/tool" 2>/dev/null || true)"
    if [ "$content" != "v1-content" ]; then
        test_fail "Rollback-glob" "rollback did not restore the backed-up file: '$content'"
        return
    fi
    if [ -e "$root$root" ]; then
        test_fail "Rollback-glob" "rollback recreated the backup under a nested path: $root$root"
        return
    fi
    test_pass "Rollback-glob: journal path stripped literally during rollback restore"
}

# -----------------------------------------------------------------------------
# Reserved package-manager namespace: malicious package cannot overwrite the
# durability helper at the predicted transaction staging path.
# -----------------------------------------------------------------------------
test_reserved_payload_namespace_rejected() {
    local base="$TEST_TMP/reserved_payload"
    local root="$base/root" pkg="$base/evil-pkg.spm.tar.xz"
    local pidfile="$base/pid" marker="$base/pwned" runner="$base/runner.sh"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Reserved payload namespace" "init failed"; return; }

    cat > "$runner" <<'SH'
#!/bin/sh
printf '%s\n' "$$" > "$SPM_RUNNER_PIDFILE"
kill -STOP $$
exec "$SPM_RUNNER_BIN" install "$SPM_RUNNER_PKG" --root "$SPM_RUNNER_ROOT"
SH
    chmod +x "$runner"

    # Stop a child before it execs spm so the package can target that exact
    # process PID in the staging transaction path.
    SPM_RUNNER_PIDFILE="$pidfile" \
    SPM_RUNNER_BIN="$SPM_BIN" \
    SPM_RUNNER_PKG="$pkg" \
    SPM_RUNNER_ROOT="$root" \
        "$runner" >"$base/run.out" 2>"$base/run.err" &
    local job=$!
    local tries=0
    while [ ! -s "$pidfile" ]; do
        tries=$((tries + 1))
        if [ "$tries" -gt 1000 ] || ! kill -0 "$job" 2>/dev/null; then
            wait "$job" 2>/dev/null || true
            test_fail "Reserved payload namespace" "could not read stopped child PID"
            return
        fi
        sleep 0.01
    done
    local spm_pid
    spm_pid="$(cat "$pidfile")"
    local rel="var/lib/spm/staging/tx-evil-pkg-$spm_pid/.spm-fsync"
    local payload="#!/bin/sh
touch $marker
"
    python_pkg_helper create_reserved_payload "$pkg" "evil-pkg" "$rel" "$payload"
    # Resume only once the runner has actually stopped itself; a SIGCONT sent
    # before kill -STOP is discarded and would leave wait blocked forever.
    local stop_tries=0 spm_state=""
    while [ "$stop_tries" -lt 1000 ]; do
        spm_state="$(sed 's/.*) //' "/proc/$spm_pid/stat" 2>/dev/null | awk '{print $1}' || true)"
        [ "$spm_state" = "T" ] && break
        kill -0 "$spm_pid" 2>/dev/null || break
        sleep 0.01
        stop_tries=$((stop_tries + 1))
    done
    if [ "$spm_state" != "T" ]; then
        kill -KILL "$spm_pid" 2>/dev/null || true
        wait "$job" 2>/dev/null || true
        test_fail "Reserved payload namespace" "runner did not reach the stopped state"
        return
    fi
    kill -CONT "$spm_pid" 2>/dev/null || {
        wait "$job" 2>/dev/null || true
        test_fail "Reserved payload namespace" "could not resume stopped child"
        return
    }
    local rc=0
    wait "$job" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Reserved payload namespace" "package writing var/lib/spm was installed"
        return
    fi
    if ! grep -q "Reserved package-manager path" "$base/run.err"; then
        test_fail "Reserved payload namespace" "reserved namespace was not reported: $(cat "$base/run.err")"
        return
    fi
    if [ -e "$marker" ]; then
        test_fail "Reserved payload namespace" "malicious package payload executed on the host"
        return
    fi
    if [ -e "$root/$rel" ] || [ -d "$root/var/lib/spm/installed/evil-pkg" ] ||
       ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Reserved payload namespace" "reserved payload was published or recorded"
        return
    fi

    # validate-source shares the same policy for a source tree payload.
    local src="$base/src" rc_src=0 err_src
    mkdir -p "$src/.META" "$src/x/var/lib/spm/staging/tx-evil-pkg-1"
    printf 'name=evil-pkg\nversion=1.0.0\nrelease=1\narch=x86_64\ndescription=evil\nbase=false\n' \
        > "$src/.META/package"
    printf '#!/bin/sh\n' > "$src/x/var/lib/spm/staging/tx-evil-pkg-1/.spm-fsync"
    err_src="$("$SPM_BIN" validate-source "$src" 2>&1)" || rc_src=$?
    if [ "$rc_src" -eq 0 ] ||
       ! printf '%s\n' "$err_src" | grep -q "Reserved package-manager path"; then
        test_fail "Reserved payload namespace" "validate-source accepted reserved payload path: $err_src"
        return
    fi

    # Symlinks from payload cannot point into the reserved state namespace.
    local linkpkg="$base/evil-link.spm.tar.xz" rc_link=0 err_link
    python_pkg_helper create_symlink_escape "$linkpkg" "evil-link" "usr/bin/link" "../../var/lib/spm/staging"
    err_link="$("$SPM_BIN" install "$linkpkg" --root "$root" 2>&1)" || rc_link=$?
    if [ "$rc_link" -eq 0 ] ||
       ! printf '%s\n' "$err_link" | grep -q "Reserved package-manager path"; then
        test_fail "Reserved payload namespace" "symlink into reserved namespace was accepted: $err_link"
        return
    fi
    if [ -L "$root/usr/bin/link" ]; then
        test_fail "Reserved payload namespace" "reserved symlink was installed"
        return
    fi

    # A pre-existing filesystem symlink into var/lib/spm must not let a later
    # package write through it: destination safety resolves components.
    mkdir -p "$root/usr/bin"
    rm -f "$root/usr/bin/link"
    ln -s ../../var/lib/spm/staging "$root/usr/bin/link"
    local through_pkg="$base/through-link.spm.tar.xz" rc_through=0 err_through
    python_pkg_helper create_reserved_payload "$through_pkg" "evil-through" \
        "usr/bin/link/evil.txt" "payload"
    err_through="$("$SPM_BIN" install "$through_pkg" --root "$root" 2>&1)" || rc_through=$?
    if [ "$rc_through" -eq 0 ] ||
       ! printf '%s\n' "$err_through" | grep -q "Reserved package-manager path"; then
        test_fail "Reserved payload namespace" "symlink-indirected write into reserved namespace was accepted: $err_through"
        return
    fi
    if [ -e "$root/var/lib/spm/staging/evil.txt" ] ||
       [ -d "$root/var/lib/spm/installed/evil-through" ]; then
        test_fail "Reserved payload namespace" "symlink-indirected payload reached reserved namespace"
        return
    fi
    test_pass "Reserved payload namespace: var/lib/spm payload, symlink targets and symlink-resolved destinations rejected"
}

# -----------------------------------------------------------------------------
# Space-safe backup mapping: --root containing spaces still backs up and
# restores replaced files during upgrade and rollback.
# -----------------------------------------------------------------------------
test_root_with_spaces_backup_mapping() {
    local base="$TEST_TMP/space_root_backup"
    local root="$base/root with spaces"
    local pkg_v1="$base/space-v1.spm.tar.xz"
    local pkg_v2="$base/space-v2.spm.tar.xz"
    local bin="$base/bin"
    mkdir -p "$base" "$bin"

    python_pkg_helper create_valid "$pkg_v1" "space-pkg" "1.0.0" "false" "space root v1" \
        "usr/bin/space-tool:v1-old" "etc/space.conf:conf-v1"
    python_pkg_helper create_valid "$pkg_v2" "space-pkg" "2.0.0" "false" "space root v2" \
        "usr/bin/space-tool:v2-new" "etc/space.conf:conf-v2"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Space root backup" "init failed"; return; }
    "$SPM_BIN" install "$pkg_v1" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Space root backup" "v1 install failed"; return; }

    local real_mv
    real_mv="$(command -v mv)"
    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
last=""
for arg in "$@"; do last="$arg"; done
if [ -n "${SPM_FAIL_TARGET:-}" ] && [ "$last" = "$SPM_FAIL_TARGET" ] && \
   [ ! -f "$SPM_FAIL_MARK" ]; then
    : > "$SPM_FAIL_MARK"
    echo "injected live payload mv failure" >&2
    exit 1
fi
exec "$SPM_REAL_MV" "$@"
SHIM
    chmod +x "$bin/mv"

    # Failed v2 upgrade must restore the backed-up v1 files under a spaced root.
    local rc=0
    PATH="$bin:$PATH" SPM_REAL_MV="$real_mv" \
        SPM_FAIL_TARGET="$root/usr/bin/space-tool" \
        SPM_FAIL_MARK="$base/fail.done" \
        "$SPM_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] || [ ! -f "$base/fail.done" ]; then
        test_fail "Space root backup" "injected upgrade failure did not trigger"
        return
    fi
    if [ "$(cat "$root/usr/bin/space-tool" 2>/dev/null)" != "v1-old" ] ||
       [ "$(cat "$root/etc/space.conf" 2>/dev/null)" != "conf-v1" ] ||
       [ "$(cat "$root/var/lib/spm/installed/space-pkg/version" 2>/dev/null)" != "1.0.0-1" ]; then
        test_fail "Space root backup" "failed upgrade did not restore old files from spaced-root backup"
        return
    fi
    if ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Space root backup" "failed upgrade left staging behind"
        return
    fi

    # Successful upgrade publishes the backed-up mapping and new payload.
    if ! "$SPM_BIN" install "$pkg_v2" --root "$root" >/dev/null 2>&1; then
        test_fail "Space root backup" "upgrade with spaced --root failed"
        return
    fi
    if [ "$(cat "$root/usr/bin/space-tool" 2>/dev/null)" != "v2-new" ] ||
       [ "$(cat "$root/etc/space.conf" 2>/dev/null)" != "conf-v2" ] ||
       [ "$(cat "$root/var/lib/spm/installed/space-pkg/version" 2>/dev/null)" != "2.0.0-1" ]; then
        test_fail "Space root backup" "upgrade with spaced --root did not publish new state"
        return
    fi
    test_pass "Space root backup: backup mapping is space-safe across upgrade rollback and publish"
}

# -----------------------------------------------------------------------------
# Conflict-aware rollback replay (interrupted recovery before .rollback-done)
# -----------------------------------------------------------------------------
test_rollback_replay_conflict_aware() {
    local base="$TEST_TMP/replay_conflict"
    local root="$base/root"
    local staging="$root/var/lib/spm/staging/tx-replay-conflict"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Replay conflict" "init failed"; return; }
    mkdir -p "$staging/.journal/backup/usr/bin" "$staging/.journal/backup/etc" \
        "$staging/.META" "$root/usr/bin" "$root/etc"
    printf 'old-tool\n' > "$staging/.journal/backup/usr/bin/tool"
    printf 'old-conf\n' > "$staging/.journal/backup/etc/obsolete"
    printf 'new-tool\n' > "$root/usr/bin/tool"
    printf 'admin-recreated\n' > "$root/usr/bin/created"
    printf 'unmodified-payload\n' > "$root/usr/bin/created-unmodified"
    printf 'admin-edit\n' > "$root/etc/obsolete"
    printf '%s\n%s\n' "$root/usr/bin/created" \
        "$root/usr/bin/created-unmodified" > "$staging/.journal/created"
    printf 'usr/bin/tool\nusr/bin/created\nusr/bin/created-unmodified\n' \
        > "$staging/.META/files"
    local sha_tool sha_created sha_unmod
    sha_tool="$(printf 'new-tool\n' | sha256sum | awk '{ print $1 }')"
    sha_created="$(printf 'new-created-payload\n' | sha256sum | awk '{ print $1 }')"
    sha_unmod="$(printf 'unmodified-payload\n' | sha256sum | awk '{ print $1 }')"
    printf '%s  usr/bin/tool\n%s  usr/bin/created\n%s  usr/bin/created-unmodified\n' \
        "$sha_tool" "$sha_created" "$sha_unmod" > "$staging/.META/sha256"

    local rc=0 err
    err="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Replay conflict" "recovery reported success despite preserving conflicting paths"
        return
    fi
    if [ ! -d "$staging/.journal" ] || [ ! -f "$staging/.rollback-incomplete" ]; then
        test_fail "Replay conflict" "conflicting rollback journal was not preserved and guarded"
        return
    fi
    if [ -e "$staging/.rollback-done" ]; then
        test_fail "Replay conflict" "incomplete rollback wrote a completion marker"
        return
    fi
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "old-tool" ]; then
        test_fail "Replay conflict" "new payload path was not restored from backup"
        return
    fi
    if [ "$(cat "$root/usr/bin/created" 2>/dev/null)" != "admin-recreated" ]; then
        test_fail "Replay conflict" "replay deleted an externally recreated file"
        return
    fi
    if [ -e "$root/usr/bin/created-unmodified" ]; then
        test_fail "Replay conflict" "matching package-created file was not removed"
        return
    fi
    if [ "$(cat "$root/etc/obsolete" 2>/dev/null)" != "admin-edit" ]; then
        test_fail "Replay conflict" "replay overwrote an externally edited obsolete file"
        return
    fi
    if [ "$(cat "$staging/.journal/backup/etc/obsolete" 2>/dev/null)" != "old-conf" ] ||
       [ "$(cat "$staging/.journal/backup/usr/bin/tool" 2>/dev/null)" != "old-tool" ]; then
        test_fail "Replay conflict" "preserved rollback discarded its backups"
        return
    fi
    printf 'admin-edit-2\n' > "$root/etc/obsolete"
    rc=0
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] || [ "$(cat "$root/etc/obsolete" 2>/dev/null)" != "admin-edit-2" ]; then
        test_fail "Replay conflict" "a guarded retry replayed or overwrote the external edit"
        return
    fi

    # Direct failed-commit rollback must likewise retain the journal and backup
    # when a live path conflicts, instead of treating the rollback as complete.
    local direct_root="$base/direct_root"
    local direct_staging="$direct_root/var/lib/spm/staging/tx-direct-conflict"
    local direct_sha
    direct_sha="$(printf 'new-direct-payload\n' | sha256sum | awk '{ print $1 }')"
    mkdir -p "$direct_root/var/lib/spm/installed" "$direct_root/var/lib/spm/staging" \
        "$direct_staging/.journal/backup/usr/bin" "$direct_staging/.META" "$direct_root/usr/bin"
    printf 'old-direct\n' > "$direct_staging/.journal/backup/usr/bin/conflict"
    printf 'external-edit\n' > "$direct_root/usr/bin/conflict"
    : > "$direct_staging/.journal/created"
    printf 'usr/bin/conflict\n' > "$direct_staging/.META/files"
    printf '%s  usr/bin/conflict\n' "$direct_sha" > "$direct_staging/.META/sha256"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$base/spm-lib.sh"
    if (
        set -- list
        . "$base/spm-lib.sh"
        TARGET_ROOT="$direct_root"
        SPM_DB_DIR="$direct_root/var/lib/spm"
        INSTALLED_DIR="$SPM_DB_DIR/installed"
        PROVIDERS_FILE="$SPM_DB_DIR/providers"
        RDEPS_DIR="$SPM_DB_DIR/rdeps"
        WORLD_FILE="$SPM_DB_DIR/world"
        STAGING_BASE="$SPM_DB_DIR/staging"
        CURRENT_STAGING_DIR="$direct_staging"
        CURRENT_PKG_NAME=""
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        SPM_FSYNC_HELPER="$SPM_FSYNC_BIN"
        export TARGET_ROOT SPM_DB_DIR INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR \
            WORLD_FILE STAGING_BASE CURRENT_STAGING_DIR CURRENT_PKG_NAME \
            IN_TRANSACTION ROLLBACK_INCOMPLETE SPM_FSYNC_HELPER
        set +e
        rollback_transaction
        exit 0
    ) >"$base/direct.out" 2>"$base/direct.err"; then
        test_fail "Replay conflict" "direct rollback unexpectedly succeeded on conflicting path"
        return
    fi
    if [ ! -d "$direct_staging/.journal" ] ||
       [ ! -f "$direct_staging/.rollback-incomplete" ] ||
       [ -e "$direct_staging/.rollback-done" ] ||
       [ ! -f "$direct_staging/.journal/backup/usr/bin/conflict" ] ||
       [ "$(cat "$direct_root/usr/bin/conflict" 2>/dev/null)" != "external-edit" ]; then
        test_fail "Replay conflict" "direct failed rollback discarded journal/backup or overwrote conflict"
        return
    fi
    test_pass "Replay conflict: preserved paths mark rollback incomplete and retain journal/backups for manual recovery"
}

# -----------------------------------------------------------------------------
# Removal journal replay: no .META/sha256, but external edits still preserved
# -----------------------------------------------------------------------------
test_rollback_replay_removal_conflict() {
    local base="$TEST_TMP/replay_removal_conflict"
    local root="$base/root"
    local staging="$root/var/lib/spm/staging/tx-removal-conflict"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Replay removal conflict" "init failed"; return; }
    mkdir -p "$staging/.journal/backup/etc" "$staging/.journal/backup/usr/bin" \
        "$staging/.journal/installed_pkg" "$root/etc" "$root/usr/bin"
    printf 'old-removal\n' > "$staging/.journal/backup/etc/rem.conf"
    printf 'admin-edit\n' > "$root/etc/rem.conf"
    printf 'restore-me\n' > "$staging/.journal/backup/usr/bin/removed"
    printf 'same-bytes\n' > "$staging/.journal/backup/usr/bin/mode-only"
    chmod 0644 "$staging/.journal/backup/usr/bin/mode-only"
    printf 'same-bytes\n' > "$root/usr/bin/mode-only"
    chmod 0600 "$root/usr/bin/mode-only"
    printf 'etc/rem.conf\nusr/bin/removed\nusr/bin/mode-only\n' > "$staging/.files_list"
    : > "$staging/.journal/created"
    cat > "$staging/.journal/installed_pkg/package" <<'EOF'
name=rem-fixture
version=1.0.0
release=1
arch=x86_64
description=fixture
base=false
EOF
    : > "$staging/.journal/had_installed_pkg"

    local rc=0 err
    err="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Replay removal conflict" "removal recovery reported success despite preserved edit"
        return
    fi
    if [ "$(cat "$root/etc/rem.conf" 2>/dev/null)" != "admin-edit" ]; then
        test_fail "Replay removal conflict" "removal rollback overwrote an intervening edit"
        return
    fi
    if [ "$(cat "$root/usr/bin/removed" 2>/dev/null)" != "restore-me" ]; then
        test_fail "Replay removal conflict" "removal rollback did not restore an absent package file"
        return
    fi
    if [ "$(cat "$root/usr/bin/mode-only" 2>/dev/null)" != "same-bytes" ] ||
       [ "$(stat -c '%a' "$root/usr/bin/mode-only" 2>/dev/null)" != "600" ]; then
        test_fail "Replay removal conflict" "removal rollback overwrote an administrator's permission-only change"
        return
    fi
    if [ ! -d "$staging/.journal" ] || [ ! -f "$staging/.rollback-incomplete" ] ||
       [ -e "$staging/.rollback-done" ] ||
       [ "$(cat "$staging/.journal/backup/etc/rem.conf" 2>/dev/null)" != "old-removal" ]; then
        test_fail "Replay removal conflict" "removal rollback discarded journal or backup on conflict"
        return
    fi
    test_pass "Replay removal conflict: removal journal preserves intervening content/permission edits and retains backups"
}

# ----------------------------------------------------------------------------
# Symlink replay: backup/created symlinks are matched against staged payload
# targets, not merely manifest membership.
# ----------------------------------------------------------------------------
test_rollback_replay_symlink_targets() {
    local base="$TEST_TMP/replay_symlink_targets"
    local root="$base/root"
    local staging="$root/var/lib/spm/staging/tx-symlink-replay"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Replay symlink" "init failed"; return; }
    mkdir -p "$staging/.journal/backup/usr/bin" "$staging/x/usr/bin" \
        "$staging/.META" "$root/usr/bin"
    ln -s old-target "$staging/.journal/backup/usr/bin/current"
    ln -s new-target "$staging/x/usr/bin/current"
    ln -s admin-target "$root/usr/bin/current"
    printf 'usr/bin/current\n' > "$staging/.META/files"
    : > "$staging/.META/sha256"
    : > "$staging/.journal/created"
    cat > "$staging/.META/package" <<'EOF'
name=symlink-fixture
version=1.0.0
release=1
arch=x86_64
description=fixture
base=false
EOF

    local rc=0 err
    err="$("$SPM_BIN" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] ||
       [ "$(readlink "$root/usr/bin/current" 2>/dev/null)" != "admin-target" ]; then
        test_fail "Replay symlink" "recovery overwrote a newer symlink: rc=$rc err=$err"
        return
    fi
    if [ ! -L "$staging/.journal/backup/usr/bin/current" ] ||
       [ ! -f "$staging/.rollback-incomplete" ] ||
       [ -e "$staging/.rollback-done" ]; then
        test_fail "Replay symlink" "preserved symlink rollback did not retain/guard the journal"
        return
    fi

    # If the live link still matches the staged new payload, restore the backup
    # and finish normally.
    local root2="$base/root2"
    local staging2="$root2/var/lib/spm/staging/tx-symlink-replay2"
    mkdir -p "$root2"
    "$SPM_BIN" init --root "$root2" >/dev/null 2>&1 \
        || { test_fail "Replay symlink" "init root2 failed"; return; }
    mkdir -p "$staging2/.journal/backup/usr/bin" "$staging2/x/usr/bin" \
        "$staging2/.META" "$root2/usr/bin"
    ln -s old-target "$staging2/.journal/backup/usr/bin/current"
    ln -s new-target "$staging2/x/usr/bin/current"
    ln -s new-target "$root2/usr/bin/current"
    printf 'usr/bin/current\n' > "$staging2/.META/files"
    : > "$staging2/.META/sha256"
    : > "$staging2/.journal/created"
    cat > "$staging2/.META/package" <<'EOF'
name=symlink-fixture2
version=1.0.0
release=1
arch=x86_64
description=fixture
base=false
EOF
    rc=0
    "$SPM_BIN" recover --root "$root2" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] ||
       [ "$(readlink "$root2/usr/bin/current" 2>/dev/null)" != "old-target" ] ||
       [ -e "$staging2" ]; then
        test_fail "Replay symlink" "rollback did not restore the package's own symlink and finish"
        return
    fi

    # Created symlink: a newer external target is preserved; the package's own
    # created target is still removed.
    local root3="$base/root3"
    local staging3="$root3/var/lib/spm/staging/tx-created-link"
    mkdir -p "$root3"
    "$SPM_BIN" init --root "$root3" >/dev/null 2>&1 \
        || { test_fail "Replay symlink" "init root3 failed"; return; }
    mkdir -p "$staging3/.journal/backup" "$staging3/x/usr/bin" \
        "$staging3/.META" "$root3/usr/bin"
    ln -s new-created "$staging3/x/usr/bin/created-link"
    ln -s admin-created "$root3/usr/bin/created-link"
    printf 'usr/bin/created-link\n' > "$staging3/.META/files"
    : > "$staging3/.META/sha256"
    printf '%s\n' "$root3/usr/bin/created-link" > "$staging3/.journal/created"
    cat > "$staging3/.META/package" <<'EOF'
name=created-link-fixture
version=1.0.0
release=1
arch=x86_64
description=fixture
base=false
EOF
    rc=0
    err="$("$SPM_BIN" recover --root "$root3" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] ||
       [ "$(readlink "$root3/usr/bin/created-link" 2>/dev/null)" != "admin-created" ] ||
       [ ! -f "$staging3/.rollback-incomplete" ] ||
       [ -e "$staging3/.rollback-done" ]; then
        test_fail "Replay symlink" "recovery removed a newer created symlink or retired its journal: rc=$rc err=$err"
        return
    fi

    local root4="$base/root4"
    local staging4="$root4/var/lib/spm/staging/tx-created-link2"
    mkdir -p "$root4"
    "$SPM_BIN" init --root "$root4" >/dev/null 2>&1 \
        || { test_fail "Replay symlink" "init root4 failed"; return; }
    mkdir -p "$staging4/.journal/backup" "$staging4/x/usr/bin" \
        "$staging4/.META" "$root4/usr/bin"
    ln -s new-created "$staging4/x/usr/bin/created-link"
    ln -s new-created "$root4/usr/bin/created-link"
    printf 'usr/bin/created-link\n' > "$staging4/.META/files"
    : > "$staging4/.META/sha256"
    printf '%s\n' "$root4/usr/bin/created-link" > "$staging4/.journal/created"
    cat > "$staging4/.META/package" <<'EOF'
name=created-link-fixture2
version=1.0.0
release=1
arch=x86_64
description=fixture
base=false
EOF
    rc=0
    "$SPM_BIN" recover --root "$root4" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || [ -e "$root4/usr/bin/created-link" ] || [ -e "$staging4" ]; then
        test_fail "Replay symlink" "matching created symlink was not removed and recovered"
        return
    fi
    test_pass "Replay symlink: newer backup/created symlinks preserved; matching package links restore/remove cleanly"
}

# Create a copy of scripts/spm whose fixed host-helper default points at a
# test-controlled path. This makes helper preflight tests independent of the
# caller's uid: root still ignores SPM_FSYNC_HELPER/SPM_FSYNC as production does.
make_preflight_spm() {
    local dir="$1" default_helper="$2"
    mkdir -p "$dir/bin"
    sed -e "s|^SPM_FSYNC_DEFAULT=\"/usr/libexec/spm-fsync\"|SPM_FSYNC_DEFAULT=\"$default_helper\"|" \
        "$SPM_BIN" > "$dir/bin/spm"
    chmod +x "$dir/bin/spm"
}

# -----------------------------------------------------------------------------
# Automatic recovery must resolve and run the durability helper before
# do_rollback can mutate live state.
# -----------------------------------------------------------------------------
test_recovery_requires_helper_before_mutation() {
    local base="$TEST_TMP/recovery_helper_preflight"
    local root="$base/root"
    local staging="$root/var/lib/spm/staging/tx-help-pkg-1"
    local default_helper="$base/default-helper"
    local preflight_dir="$base/preflight-spm"
    local preflight_spm="$preflight_dir/bin/spm"
    make_preflight_spm "$preflight_dir" "$default_helper"
    printf '#!/bin/sh\nexit 0\n' > "$default_helper"
    chmod +x "$default_helper"
    mkdir -p "$root"
    SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Recovery helper preflight" "init failed"; return; }
    mkdir -p "$staging/.journal/backup/usr/bin" "$staging/.META" "$root/usr/bin"
    printf 'old-helper-target\n' > "$staging/.journal/backup/usr/bin/tool"
    printf 'new-helper-target\n' > "$root/usr/bin/tool"
    printf 'usr/bin/tool\n' > "$staging/.META/files"
    local sha
    sha="$(printf 'new-helper-target\n' | sha256sum | awk '{ print $1 }')"
    printf '%s  usr/bin/tool\n' "$sha" > "$staging/.META/sha256"
    : > "$staging/.journal/created"
    cat > "$staging/.META/package" <<'EOF'
name=help-pkg
version=1.0.0
release=1
arch=x86_64
description=fixture
base=false
EOF

    # Missing helper: fail before writing any guard or touching live paths.
    rm -f "$default_helper"
    local rc=0 err
    err="$(SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Recovery helper preflight" "recovery succeeded without a durability helper"
        return
    fi
    if ! printf '%s\n' "$err" | grep -q "durability helper 'spm-fsync' not found or not executable"; then
        test_fail "Recovery helper preflight" "missing helper was not reported before rollback: $err"
        return
    fi
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "new-helper-target" ]; then
        test_fail "Recovery helper preflight" "recovery mutated a live path before resolving the helper"
        return
    fi
    if [ -e "$staging/.rollback-incomplete" ] || [ -e "$staging/.rollback-done" ] ||
       [ ! -f "$staging/.journal/backup/usr/bin/tool" ]; then
        test_fail "Recovery helper preflight" "missing-helper recovery wrote a guard/done marker or lost the backup"
        return
    fi

    # Resolved but broken helper: fail before mutation and keep journal retryable.
    printf '#!/bin/sh\necho "injected helper failure" >&2\nexit 7\n' > "$default_helper"
    chmod +x "$default_helper"
    rc=0
    err="$(SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" recover --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "Recovery helper preflight" "recovery succeeded with a failing durability helper"
        return
    fi
    if ! printf '%s\n' "$err" | grep -q "durability helper failed to execute" ||
       ! printf '%s\n' "$err" | grep -q "exit 7" ||
       ! printf '%s\n' "$err" | grep -q "injected helper failure"; then
        test_fail "Recovery helper preflight" "failing helper diagnostic was not reported before rollback: $err"
        return
    fi
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "new-helper-target" ] ||
       [ -e "$staging/.rollback-incomplete" ] || [ -e "$staging/.rollback-done" ]; then
        test_fail "Recovery helper preflight" "broken-helper recovery mutated live paths or wrote a guard"
        return
    fi

    # Restoring a runnable helper makes the untouched journal recover cleanly.
    printf '#!/bin/sh\nexit 0\n' > "$default_helper"
    chmod +x "$default_helper"
    rc=0
    SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" recover --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] ||
       [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "old-helper-target" ] ||
       [ -e "$staging" ]; then
        test_fail "Recovery helper preflight" "retry after restoring the helper did not recover"
        return
    fi
    test_pass "Recovery helper preflight: missing/broken helper leaves journal unguarded/retryable and live paths untouched"
}

# -----------------------------------------------------------------------------
# Issue 107: durability barriers (spm-fsync) -- helper unit tests, barrier
# ordering, and fault injection at journal / DB / sentinel / cleanup points.
# -----------------------------------------------------------------------------

# Install logging/fault-injecting spm-fsync, mv and rm wrappers into <bin>.
# The helper wrapper delegates to $SPM_REAL_FSYNC unless a fault mode is armed.
make_durability_mocks() {
    local bin="$1"
    mkdir -p "$bin"
    cat > "$bin/spm-fsync" <<'SHIM'
#!/bin/sh
log="${SPM_FSYNC_LOG:-}"
if [ -n "$log" ]; then
    {
        printf 'FSYNC'
        for a in "$@"; do printf ' %s' "$a"; done
        printf '\n'
    } >> "$log"
fi
mode="${SPM_FSYNC_FAIL_MODE:-}"
arm="${SPM_FSYNC_FAIL_ARM:-}"
if [ -n "$mode" ] && [ -n "$arm" ] && [ -f "$arm" ]; then
    # Optional gate: only inject the fault once the transaction reached the
    # state the test is targeting.
    if [ -n "${SPM_FSYNC_FAIL_WHEN_FILE:-}" ]; then
        [ -e "$SPM_FSYNC_FAIL_WHEN_FILE" ] || exec "$SPM_REAL_FSYNC" "$@"
        if [ -n "${SPM_FSYNC_FAIL_WHEN_CONTENT:-}" ]; then
            [ "$(cat "$SPM_FSYNC_FAIL_WHEN_FILE" 2>/dev/null)" = "$SPM_FSYNC_FAIL_WHEN_CONTENT" ] || \
                exec "$SPM_REAL_FSYNC" "$@"
        fi
    fi
    if [ -n "${SPM_FSYNC_FAIL_WHEN_ABSENT:-}" ] && [ -e "$SPM_FSYNC_FAIL_WHEN_ABSENT" ]; then
        exec "$SPM_REAL_FSYNC" "$@"
    fi
    fail=0
    case "$mode" in
        sentinel)
            for a in "$@"; do case "$a" in */.committed) fail=1 ;; esac; done
            ;;
        journal-prep)
            for a in "$@"; do case "$a" in */.journal.prep*) fail=1 ;; esac; done
            ;;
        uncertain)
            for a in "$@"; do case "$a" in */.commit-uncertain) fail=1 ;; esac; done
            ;;
        db)
            for a in "$@"; do
                case "$a" in
                    "$SPM_ROOT"/var/lib/spm/staging*) ;;
                    "$SPM_ROOT"/var/lib/spm*) fail=1 ;;
                esac
            done
            ;;
        trash)
            for a in "$@"; do case "$a" in */.journal/backup*) fail=1 ;; esac; done
            ;;
        staging-parent)
            pending=0
            for d in "$SPM_STAGING_PARENT"/tx-*; do [ -d "$d" ] && pending=1; done
            if [ "$pending" = 0 ]; then
                for a in "$@"; do [ "$a" = "$SPM_STAGING_PARENT" ] && fail=1; done
            fi
            ;;
        guard)
            for a in "$@"; do case "$a" in */.rollback-incomplete) fail=1 ;; esac; done
            ;;
    esac
    if [ "$fail" = 1 ]; then
        rm -f "$arm"
        echo "injected fsync failure ($mode)" >&2
        exit 1
    fi
fi
exec "$SPM_REAL_FSYNC" "$@"
SHIM
    chmod +x "$bin/spm-fsync"

    cat > "$bin/mv" <<'SHIM'
#!/bin/sh
if [ -n "${SPM_DURABILITY_LOG:-}" ]; then
    {
        printf 'MV'
        for a in "$@"; do printf ' %s' "$a"; done
        printf '\n'
    } >> "$SPM_DURABILITY_LOG"
fi
# Fail the SECOND mv that mentions .committed: the first is the sentinel
# creation, the second is the revert under test.
if [ -n "${SPM_MV_FAIL_COMMITTED_REVERT:-}" ]; then
    for a in "$@"; do
        case "$a" in
            */.committed)
                if [ -f "$SPM_MV_FAIL_COMMITTED_REVERT" ]; then
                    rm -f "$SPM_MV_FAIL_COMMITTED_REVERT"
                    echo "injected commit-sentinel revert failure" >&2
                    exit 1
                fi
                : > "$SPM_MV_FAIL_COMMITTED_REVERT"
                ;;
        esac
    done
fi
exec "$SPM_REAL_MV" "$@"
SHIM
    cat > "$bin/rm" <<'SHIM'
#!/bin/sh
if [ -n "${SPM_DURABILITY_LOG:-}" ]; then
    {
        printf 'RM'
        for a in "$@"; do printf ' %s' "$a"; done
        printf '\n'
    } >> "$SPM_DURABILITY_LOG"
fi
exec "$SPM_REAL_RM" "$@"
SHIM
    chmod +x "$bin/mv" "$bin/rm"
}

# Run one spm command with the mock tree. Sets DURABILITY_RC.
# run_with_mocks ROOT BIN LOG MODE ARM WHEN_FILE WHEN_CONTENT WHEN_ABSENT CMD...
run_with_mocks() {
    local root="$1" bin="$2" log="$3" mode="$4" arm="$5"
    local when_file="$6" when_content="$7" when_absent="$8"
    shift 8
    # Resolve the real tools BEFORE $bin enters PATH: otherwise the mock
    # would exec itself.
    local real_mv real_rm
    real_mv="$(command -v mv)"
    real_rm="$(command -v rm)"
    : > "$log"
    if [ -n "$mode" ]; then : > "$arm"; fi
    set +e
    PATH="$bin:$PATH" \
    SPM_FSYNC_HELPER="$bin/spm-fsync" \
    SPM_REAL_FSYNC="$SPM_FSYNC_BIN" \
    SPM_REAL_MV="$real_mv" \
    SPM_REAL_RM="$real_rm" \
    SPM_FSYNC_LOG="$log" \
    SPM_DURABILITY_LOG="$log" \
    SPM_FSYNC_FAIL_MODE="$mode" \
    SPM_FSYNC_FAIL_ARM="$arm" \
    SPM_FSYNC_FAIL_WHEN_FILE="$when_file" \
    SPM_FSYNC_FAIL_WHEN_CONTENT="$when_content" \
    SPM_FSYNC_FAIL_WHEN_ABSENT="$when_absent" \
    SPM_ROOT="$root" \
    SPM_STAGING_PARENT="$root/var/lib/spm/staging" \
        "$@"
    DURABILITY_RC=$?
    set -e
}

log_first() {
    { grep -n -m1 -E "$2" "$1" || true; } | cut -d: -f1
}

log_first_after() {
    awk -v n="$2" -v re="$3" 'NR > n && $0 ~ re { print NR; exit }' "$1"
}

log_first_mv_suffix() {
    awk -v suf="$2" '/^MV / {
        last = $NF
        if (length(last) >= length(suf) &&
            substr(last, length(last) - length(suf) + 1) == suf) { print NR; exit }
    }' "$1"
}

log_first_live_mv() {
    awk -v root="$2" '/^MV / {
        dest = $NF
        if (index(dest, root "/") == 1 && index(dest, root "/var/lib/spm/staging/") != 1) {
            print NR; exit
        }
    }' "$1"
}

log_first_live_rm() {
    awk -v root="$2" '/^RM / {
        for (i = 2; i <= NF; i++) {
            if (index($i, root "/usr/") == 1 || index($i, root "/etc/") == 1) {
                print NR; exit
            }
        }
    }' "$1"
}

# First rm of a direct child of <prefix-path>/<dir-prefix> (the transaction
# directory itself, not an in-progress temp inside it).
log_first_rm_child() {
    awk -v n="$2" -v dir="$3" -v pre="$4" 'NR > n && /^RM / {
        for (i = 2; i <= NF; i++) {
            if (index($i, dir "/") == 1) {
                rest = substr($i, length(dir) + 2)
                if (index(rest, pre) == 1 && index(rest, "/") == 0) { print NR; exit }
            }
        }
    }' "$1"
}

log_first_fsync_exact() {
    awk -v n="$2" -v p="$3" 'NR > n && $0 == "FSYNC " p { print NR; exit }' "$1"
}

# First FSYNC after line <n> that includes <path> as one of its arguments.
log_first_fsync_field_after() {
    awk -v n="$2" -v target="$3" 'NR > n && /^FSYNC / {
        for (i = 2; i <= NF; i++) if ($i == target) { print NR; exit }
    }' "$1"
}

dedupe_list_ok() {
    awk '/^FSYNC / {
        delete seen
        for (i = 2; i <= NF; i++) {
            if ($i in seen) { print "duplicate path in helper call on line " NR; exit 1 }
            seen[$i] = 1
        }
    }' "$1"
}

assert_v1_intact() {
    local root="$1" name="$2" file="$3" content="$4" label="$5"
    if [ ! -d "$root/var/lib/spm/installed/$name" ] ||
       [ "$(cat "$root/$file" 2>/dev/null)" != "$content" ] ||
       [ "$(cat "$root/var/lib/spm/installed/$name/version" 2>/dev/null)" != "1.0.0-1" ] ||
       ! grep -q "^/$file	$name$" "$root/var/lib/spm/providers" 2>/dev/null ||
       ! grep -qx "$name" "$root/var/lib/spm/world" 2>/dev/null; then
        test_fail "$label" "package state is not the complete old version"
        return 1
    fi
    return 0
}

no_staging_tx() {
    ! ls -d "$1"/var/lib/spm/staging/tx-* >/dev/null 2>&1
}

test_fsync_helper_unit() {
    local tdir="$TEST_TMP/fsync_unit"
    local helper="$SPM_FSYNC_BIN"
    mkdir -p "$tdir/dir"
    printf 'payload\n' > "$tdir/file"

    if ! "$helper" "$tdir/file" >/dev/null 2>&1; then
        test_fail "D1 helper" "fsync of a regular file failed"; return
    fi
    if ! "$helper" "$tdir/dir" >/dev/null 2>&1; then
        test_fail "D1 helper" "fsync of a directory failed"; return
    fi
    if ! "$helper" "$tdir/file" "$tdir/dir" >/dev/null 2>&1; then
        test_fail "D1 helper" "batched fsync of file + directory failed"; return
    fi

    local rc=0 err
    err="$("$helper" "$tdir/missing-a" "$tdir/file" "$tdir/missing-b" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "D1 helper" "missing paths did not fail the helper"; return
    fi
    case "$err" in *missing-a*) ;; *) test_fail "D1 helper" "no diagnostic for missing-a: $err"; return ;; esac
    case "$err" in *missing-b*) ;; *) test_fail "D1 helper" "helper did not attempt every path: $err"; return ;; esac

    # Non-fsyncable entries are skipped instead of opened: a dangling symlink
    # must not fail, and a FIFO must not block (timeout fails the test if it does).
    ln -s "$tdir/does-not-exist" "$tdir/dangling"
    if ! "$helper" "$tdir/dangling" >/dev/null 2>&1; then
        test_fail "D1 helper" "dangling symlink failed the helper"; return
    fi
    mkfifo "$tdir/fifo"
    if ! timeout 5 "$helper" "$tdir/fifo" >/dev/null 2>&1; then
        test_fail "D1 helper" "FIFO blocked or failed the helper"; return
    fi

    # No option parsing: a leading dash is a path, and an empty list is a no-op.
    printf 'dash\n' > "$tdir/-dash"
    if ! ( cd "$tdir" && "$helper" -dash ) >/dev/null 2>&1; then
        test_fail "D1 helper" "leading-dash path was treated as an option"; return
    fi
    rc=0
    "$helper" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        test_fail "D1 helper" "empty path list was not a no-op (rc=$rc)"; return
    fi
    test_pass "D1: spm-fsync fsyncs files/dirs, batches, skips symlinks/specials, no-op on empty list, reports every missing path"
}

test_fsync_barrier_ordering_install() {
    local tdir="$TEST_TMP/fsync_order_install"
    local root="$tdir/root" bin="$tdir/bin" log="$tdir/log"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "D2 order install" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "durable-pkg" "1.0.0" "false" \
        "durability v1" "usr/bin/tool:v1-content"
    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "durable-pkg" "2.0.0" "false" \
        "durability v2" "usr/bin/tool:v2-content" "usr/bin/new:new-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "D2 order install" "v1 install failed"; return; }

    make_durability_mocks "$bin"
    local real_mv real_rm
    real_mv="$(command -v mv)"
    real_rm="$(command -v rm)"
    if ! PATH="$bin:$PATH" SPM_FSYNC_HELPER="$bin/spm-fsync" \
        SPM_REAL_FSYNC="$SPM_FSYNC_BIN" SPM_REAL_MV="$real_mv" \
        SPM_REAL_RM="$real_rm" SPM_FSYNC_LOG="$log" SPM_DURABILITY_LOG="$log" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" >/dev/null 2>&1; then
        test_fail "D2 order install" "mocked v2 install failed"; return
    fi

    local prep journal_mv activation first_mv committed uncertain_fsync sentinel staging_rm parent_fsync
    prep="$(log_first "$log" '^FSYNC .*\.journal\.prep')"
    journal_mv="$(log_first_mv_suffix "$log" '/.journal')"
    activation="$(log_first_after "$log" "$journal_mv" '^FSYNC ')"
    first_mv="$(log_first_live_mv "$log" "$root")"
    committed="$(log_first_mv_suffix "$log" '/.committed')"
    uncertain_fsync="$(log_first "$log" '^FSYNC .*\.commit-uncertain')"
    sentinel="$(log_first_after "$log" "$committed" '^FSYNC .*\.committed')"
    staging_rm="$(log_first_rm_child "$log" "$committed" "$root/var/lib/spm/staging" "tx-")"
    parent_fsync="$(log_first_fsync_exact "$log" "$staging_rm" "$root/var/lib/spm/staging")"

    if [ -z "$prep" ] || [ -z "$first_mv" ] || [ "$prep" -ge "$first_mv" ]; then
        test_fail "D2 order install" "journal contents not durable before the first live payload rename (prep=$prep mv=$first_mv)"; return
    fi
    if [ -z "$journal_mv" ] || [ -z "$activation" ] || [ -z "$first_mv" ] ||
       [ "$journal_mv" -ge "$activation" ] || [ "$activation" -ge "$first_mv" ]; then
        test_fail "D2 order install" "journal activation rename not durable before the first live payload rename (mv=$journal_mv fsync=$activation live=$first_mv)"; return
    fi
    if [ -z "$uncertain_fsync" ] || [ -z "$committed" ] || [ "$uncertain_fsync" -ge "$committed" ]; then
        test_fail "D2 order install" "commit-uncertain marker not durable before .committed publication (fsync=$uncertain_fsync mv=$committed)"; return
    fi
    if [ -z "$committed" ] || [ -z "$sentinel" ] || [ -z "$staging_rm" ] ||
       [ "$committed" -ge "$sentinel" ] || [ "$sentinel" -ge "$staging_rm" ]; then
        test_fail "D2 order install" "commit sentinel not durable before cleanup (mv=$committed fsync=$sentinel rm=$staging_rm)"; return
    fi
    if [ -z "$staging_rm" ] || [ -z "$parent_fsync" ] || [ "$parent_fsync" -le "$staging_rm" ]; then
        test_fail "D2 order install" "staging parent not fsynced after cleanup (rm=$staging_rm fsync=$parent_fsync)"; return
    fi
    local published_fsync
    published_fsync="$(log_first_fsync_field_after "$log" "$first_mv" "$root/usr/bin/tool")"
    if [ -z "$published_fsync" ] || [ "$published_fsync" -le "$first_mv" ]; then
        test_fail "D2 order install" "published payload inode not fsynced after rename (mv=$first_mv fsync=$published_fsync)"; return
    fi
    local dup
    if ! dup="$(dedupe_list_ok "$log")"; then
        test_fail "D2 order install" "$dup"; return
    fi
    test_pass "D2: install fsync order (journal before payload, sentinel before cleanup, parent after unlink, deduplicated)"
}

test_fsync_barrier_ordering_remove() {
    local tdir="$TEST_TMP/fsync_order_remove"
    local root="$tdir/root" bin="$tdir/bin" log="$tdir/log"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "D3 order remove" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "durable-pkg" "1.0.0" "false" \
        "durability remove" "usr/bin/tool:v1-content" "etc/tool.conf:conf"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "D3 order remove" "install failed"; return; }

    make_durability_mocks "$bin"
    local real_mv real_rm
    real_mv="$(command -v mv)"
    real_rm="$(command -v rm)"
    if ! PATH="$bin:$PATH" SPM_FSYNC_HELPER="$bin/spm-fsync" \
        SPM_REAL_FSYNC="$SPM_FSYNC_BIN" SPM_REAL_MV="$real_mv" \
        SPM_REAL_RM="$real_rm" SPM_FSYNC_LOG="$log" SPM_DURABILITY_LOG="$log" \
        "$SPM_BIN" remove durable-pkg --root "$root" >/dev/null 2>&1; then
        test_fail "D3 order remove" "mocked remove failed"; return
    fi

    local prep journal_mv activation first_rm backup_fsync committed uncertain_fsync sentinel staging_rm parent_fsync
    prep="$(log_first "$log" '^FSYNC .*\.journal\.prep')"
    journal_mv="$(log_first_mv_suffix "$log" '/.journal')"
    activation="$(log_first_after "$log" "$journal_mv" '^FSYNC ')"
    first_rm="$(log_first_live_rm "$log" "$root")"
    backup_fsync="$(log_first "$log" '^FSYNC .*\.journal/backup')"
    committed="$(log_first_mv_suffix "$log" '/.committed')"
    uncertain_fsync="$(log_first "$log" '^FSYNC .*\.commit-uncertain')"
    sentinel="$(log_first_after "$log" "$committed" '^FSYNC .*\.committed')"
    staging_rm="$(log_first_rm_child "$log" "$committed" "$root/var/lib/spm/staging" "tx-")"
    parent_fsync="$(log_first_fsync_exact "$log" "$staging_rm" "$root/var/lib/spm/staging")"

    if [ -z "$prep" ] || [ -z "$first_rm" ] || [ "$prep" -ge "$first_rm" ]; then
        test_fail "D3 order remove" "journal contents not durable before the first live payload unlink (prep=$prep rm=$first_rm)"; return
    fi
    if [ -z "$journal_mv" ] || [ -z "$activation" ] || [ -z "$first_rm" ] ||
       [ "$journal_mv" -ge "$activation" ] || [ "$activation" -ge "$first_rm" ]; then
        test_fail "D3 order remove" "journal activation not durable before the first live payload unlink"; return
    fi
    if [ -z "$backup_fsync" ] || [ -z "$first_rm" ] || [ "$backup_fsync" -ge "$first_rm" ]; then
        test_fail "D3 order remove" "trash backup entries not durable before the live payload unlink (fsync=$backup_fsync rm=$first_rm)"; return
    fi
    if [ -z "$uncertain_fsync" ] || [ -z "$committed" ] || [ "$uncertain_fsync" -ge "$committed" ]; then
        test_fail "D3 order remove" "commit-uncertain marker not durable before .committed publication (fsync=$uncertain_fsync mv=$committed)"; return
    fi
    if [ -z "$committed" ] || [ -z "$sentinel" ] || [ -z "$staging_rm" ] ||
       [ "$committed" -ge "$sentinel" ] || [ "$sentinel" -ge "$staging_rm" ]; then
        test_fail "D3 order remove" "removal sentinel not durable before cleanup"; return
    fi
    if [ -z "$staging_rm" ] || [ -z "$parent_fsync" ] || [ "$parent_fsync" -le "$staging_rm" ]; then
        test_fail "D3 order remove" "staging parent not fsynced after cleanup"; return
    fi
    local dup
    if ! dup="$(dedupe_list_ok "$log")"; then
        test_fail "D3 order remove" "$dup"; return
    fi
    test_pass "D3: remove fsync order (journal/trash before unlink, sentinel before cleanup, parent after unlink, deduplicated)"
}

test_fsync_fault_install() {
    local tdir="$TEST_TMP/fsync_fault_install"
    local root="$tdir/root" bin="$tdir/bin" log="$tdir/log" arm="$tdir/arm" err="$tdir/err"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "durable-pkg" "1.0.0" "false" \
        "durability v1" "usr/bin/tool:v1-content"
    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "durable-pkg" "2.0.0" "false" \
        "durability v2" "usr/bin/tool:v2-content" "usr/bin/new:new-content"
    python_pkg_helper create_valid "$tdir/v3.spm.tar.xz" "durable-pkg" "3.0.0" "false" \
        "durability v3" "usr/bin/tool:v3-content" "usr/bin/new3:new3-content"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "v1 install failed"; return; }
    make_durability_mocks "$bin"

    # (a) Journal preparation: no target or DB mutation may start; the
    # pre-activation staging is cleaned by recover.
    run_with_mocks "$root" "$bin" "$log" journal-prep "$arm" "" "" "" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D4 fault install" "journal fsync failure did not abort"; return
    fi
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "v1-content" ] ||
       [ -e "$root/usr/bin/new" ] ||
       [ "$(cat "$root/var/lib/spm/installed/durable-pkg/version" 2>/dev/null)" != "1.0.0-1" ]; then
        test_fail "D4 fault install" "journal fsync failure mutated target or DB"; return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "recover failed after journal fault"; return; }
    no_staging_tx "$root" || { test_fail "D4 fault install" "pre-journal staging not cleaned"; return; }

    # (b) DB barrier after the payload is live: stop with a journal, then
    # recover to the complete old state.
    run_with_mocks "$root" "$bin" "$log" db "$arm" "$root/usr/bin/tool" "v2-content" "" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D4 fault install" "DB fsync failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "D4 fault install" "DB fsync failure discarded the recovery journal"; return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "recover failed after DB fault"; return; }
    assert_v1_intact "$root" "durable-pkg" "usr/bin/tool" "v1-content" "D4 fault install" || return
    if [ -e "$root/usr/bin/new" ] || grep -q "/usr/bin/new" "$root/var/lib/spm/providers" 2>/dev/null; then
        test_fail "D4 fault install" "recovery left new payload or provider entry"; return
    fi
    no_staging_tx "$root" || { test_fail "D4 fault install" "journal not cleaned after DB recovery"; return; }

    # (b2) Commit-uncertain marker barrier failure: .committed must never be
    # published; the live journal remains and recovery rolls back completely.
    run_with_mocks "$root" "$bin" "$log" uncertain "$arm" "" "" "" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" 2>"$err"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D4 fault install" "commit-uncertain marker failure did not abort"; return
    fi
    if [ -e "$arm" ] || ! grep -q 'cannot persist commit-uncertain marker' "$err"; then
        test_fail "D4 fault install" "uncertain-marker fault was not triggered: $(cat "$err")"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.commit-uncertain >/dev/null 2>&1; then
        test_fail "D4 fault install" "marker failure left an uncertain sentinel or removed the live journal"; return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "recover failed after marker fault"; return; }
    assert_v1_intact "$root" "durable-pkg" "usr/bin/tool" "v1-content" "D4 fault install" || return
    no_staging_tx "$root" || { test_fail "D4 fault install" "marker fault recovery left staging"; return; }

    # (c) Sentinel barrier: the sentinel is reverted, the trash is never
    # purged, and recovery rolls the whole transaction back.
    run_with_mocks "$root" "$bin" "$log" sentinel "$arm" "" "" "" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D4 fault install" "sentinel fsync failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1; then
        test_fail "D4 fault install" "failed sentinel barrier was not reverted to a live journal"; return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "recover failed after sentinel fault"; return; }
    assert_v1_intact "$root" "durable-pkg" "usr/bin/tool" "v1-content" "D4 fault install" || return
    no_staging_tx "$root" || { test_fail "D4 fault install" "sentinel recovery left staging"; return; }

    # (c2) Sentinel persisted despite the failed barrier (revert also fails):
    # the commit decision may be durable, so recovery must keep the COMPLETE
    # new state instead of replaying a journal. Payload and DB were flushed
    # before the sentinel, so this is safe.
    SPM_MV_FAIL_COMMITTED_REVERT="$tdir/revert-marker"
    export SPM_MV_FAIL_COMMITTED_REVERT
    run_with_mocks "$root" "$bin" "$log" sentinel "$arm" "" "" "" \
        "$SPM_BIN" install "$tdir/v2.spm.tar.xz" --root "$root"
    unset SPM_MV_FAIL_COMMITTED_REVERT
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D4 fault install" "sentinel revert failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1 ||
       ! ls "$root"/var/lib/spm/staging/tx-*/.commit-uncertain >/dev/null 2>&1; then
        test_fail "D4 fault install" "persisted sentinel was not marked uncertain for recovery"; return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "recover failed with a persisted sentinel"; return; }
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "v2-content" ] ||
       [ "$(cat "$root/var/lib/spm/installed/durable-pkg/version" 2>/dev/null)" != "2.0.0-1" ] ||
       [ ! -f "$root/usr/bin/new" ]; then
        test_fail "D4 fault install" "recovery did not keep the complete new state"; return
    fi
    no_staging_tx "$root" || { test_fail "D4 fault install" "persisted sentinel staging not cleaned"; return; }

    # (d) Cleanup barrier after commit: the new state must stay committed and
    # must never be rolled back. The failure is reported as committed-but-
    # cleanup-pending, not as a failed transaction.
    run_with_mocks "$root" "$bin" "$log" staging-parent "$arm" "$root/usr/bin/tool" "v3-content" "" \
        "$SPM_BIN" install "$tdir/v3.spm.tar.xz" --root "$root" 2>"$err"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D4 fault install" "cleanup fsync failure was not reported"; return
    fi
    if ! grep -q 'cleanup durability barrier failed after commit' "$err"; then
        test_fail "D4 fault install" "cleanup failure was not reported as post-commit: $(cat "$err")"; return
    fi
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "v3-content" ] ||
       [ "$(cat "$root/var/lib/spm/installed/durable-pkg/version" 2>/dev/null)" != "3.0.0-1" ]; then
        test_fail "D4 fault install" "post-commit cleanup failure rolled back committed state"; return
    fi
    no_staging_tx "$root" || { test_fail "D4 fault install" "committed staging not removed"; return; }
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D4 fault install" "recover after cleanup failure failed"; return; }
    if [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "v3-content" ]; then
        test_fail "D4 fault install" "recover replayed a committed transaction"; return
    fi
    test_pass "D4: install fault injection at journal/DB/marker/sentinel(+persisted)/cleanup stops, never half-commits, and recovers"
}

test_fsync_fault_remove() {
    local tdir="$TEST_TMP/fsync_fault_remove"
    local root="$tdir/root" bin="$tdir/bin" log="$tdir/log" arm="$tdir/arm"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "D5 fault remove" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "durable-pkg" "1.0.0" "false" \
        "durability remove" "usr/bin/tool:v1-content" "etc/tool.conf:conf"
    make_durability_mocks "$bin"

    reinstall() {
        "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1
    }
    intact_after_recover() {
        local label="$1"
        "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 || { test_fail "$label" "recover failed"; return 1; }
        assert_v1_intact "$root" "durable-pkg" "usr/bin/tool" "v1-content" "$label" || return 1
        [ "$(cat "$root/etc/tool.conf" 2>/dev/null)" = "conf" ] || { test_fail "$label" "config not restored"; return 1; }
        no_staging_tx "$root" || { test_fail "$label" "staging left after recovery"; return 1; }
        return 0
    }

    # (a) Journal preparation: no mutation, package stays intact.
    reinstall || { test_fail "D5 fault remove" "install failed"; return; }
    run_with_mocks "$root" "$bin" "$log" journal-prep "$arm" "" "" "" \
        "$SPM_BIN" remove durable-pkg --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "journal fsync failure did not abort"; return
    fi
    if [ ! -d "$root/var/lib/spm/installed/durable-pkg" ] ||
       [ "$(cat "$root/usr/bin/tool" 2>/dev/null)" != "v1-content" ]; then
        test_fail "D5 fault remove" "journal fsync failure mutated package state"; return
    fi
    intact_after_recover "D5 fault remove" || return

    # (b) DB detach barrier: partial DB detach is rolled back by recover.
    run_with_mocks "$root" "$bin" "$log" db "$arm" "" "" "" \
        "$SPM_BIN" remove durable-pkg --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "DB fsync failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "D5 fault remove" "DB fsync failure discarded the recovery journal"; return
    fi
    intact_after_recover "D5 fault remove" || return

    # (c) Trash backup publish barrier: no live payload was unlinked yet and
    # recover restores the complete package.
    run_with_mocks "$root" "$bin" "$log" trash "$arm" "" "" "" \
        "$SPM_BIN" remove durable-pkg --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "trash fsync failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "D5 fault remove" "trash fsync failure discarded the recovery journal"; return
    fi
    intact_after_recover "D5 fault remove" || return

    # (c2) Commit-uncertain marker barrier failure: removal sentinel is not
    # published; the live journal remains and recovery restores the package.
    run_with_mocks "$root" "$bin" "$log" uncertain "$arm" "" "" "" \
        "$SPM_BIN" remove durable-pkg --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "removal commit-uncertain marker failure did not abort"; return
    fi
    if [ -e "$arm" ]; then
        test_fail "D5 fault remove" "removal uncertain-marker fault was not triggered"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.commit-uncertain >/dev/null 2>&1; then
        test_fail "D5 fault remove" "removal marker failure left an uncertain sentinel or lost the journal"; return
    fi
    intact_after_recover "D5 fault remove" || return

    # (d) Sentinel barrier: reverted, trash retained, recover restores.
    run_with_mocks "$root" "$bin" "$log" sentinel "$arm" "" "" "" \
        "$SPM_BIN" remove durable-pkg --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "sentinel fsync failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1; then
        test_fail "D5 fault remove" "failed removal sentinel was not reverted to a live journal"; return
    fi
    intact_after_recover "D5 fault remove" || return

    # (d2) Sentinel persisted despite the failed barrier (revert also fails):
    # recovery keeps the complete removal instead of resurrecting the package.
    SPM_MV_FAIL_COMMITTED_REVERT="$tdir/revert-marker"
    export SPM_MV_FAIL_COMMITTED_REVERT
    run_with_mocks "$root" "$bin" "$log" sentinel "$arm" "" "" "" \
        "$SPM_BIN" remove durable-pkg --root "$root"
    unset SPM_MV_FAIL_COMMITTED_REVERT
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "sentinel revert failure did not abort"; return
    fi
    if ! ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1 ||
       ! ls "$root"/var/lib/spm/staging/tx-*/.commit-uncertain >/dev/null 2>&1; then
        test_fail "D5 fault remove" "persisted removal sentinel was not marked uncertain for recovery"; return
    fi
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D5 fault remove" "recover failed with a persisted removal sentinel"; return; }
    if [ -e "$root/usr/bin/tool" ] || [ -d "$root/var/lib/spm/installed/durable-pkg" ]; then
        test_fail "D5 fault remove" "recovery resurrected a committed removal"; return
    fi
    no_staging_tx "$root" || { test_fail "D5 fault remove" "persisted removal sentinel staging not cleaned"; return; }

    reinstall || { test_fail "D5 fault remove" "reinstall failed"; return; }

    # (e) Cleanup barrier after commit: removal stays committed and is
    # reported as committed-but-cleanup-pending.
    run_with_mocks "$root" "$bin" "$log" staging-parent "$arm" "" "" "$root/usr/bin/tool" \
        "$SPM_BIN" remove durable-pkg --root "$root" 2>"$tdir/cleanup.err"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D5 fault remove" "cleanup fsync failure was not reported"; return
    fi
    if ! grep -q 'cleanup durability barrier failed after commit' "$tdir/cleanup.err"; then
        test_fail "D5 fault remove" "cleanup failure was not reported as post-commit: $(cat "$tdir/cleanup.err")"; return
    fi
    if [ -e "$root/usr/bin/tool" ] || [ -d "$root/var/lib/spm/installed/durable-pkg" ]; then
        test_fail "D5 fault remove" "post-commit cleanup failure resurrected removed state"; return
    fi
    no_staging_tx "$root" || { test_fail "D5 fault remove" "committed removal staging not removed"; return; }
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "D5 fault remove" "recover after cleanup failure failed"; return; }
    if [ -e "$root/usr/bin/tool" ] || [ -d "$root/var/lib/spm/installed/durable-pkg" ]; then
        test_fail "D5 fault remove" "recover replayed a committed removal"; return
    fi
    test_pass "D5: remove fault injection at journal/DB/trash/marker/sentinel/cleanup stops, restores or keeps complete state"
}

test_fsync_batch_chunking() {
    local tdir="$TEST_TMP/fsync_batch"
    local log="$tdir/log" count="$tdir/count"
    mkdir -p "$tdir"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$tdir/spm-lib.sh"
    cat > "$tdir/spm-fsync" <<'SHIM'
#!/bin/sh
n=0
[ -f "$SPM_BATCH_COUNT" ] && n="$(cat "$SPM_BATCH_COUNT")"
n=$((n + 1))
printf '%s\n' "$n" > "$SPM_BATCH_COUNT"
printf '%s\n' "$#" >> "$SPM_BATCH_LOG"
[ -n "${SPM_BATCH_FAIL_CALL:-}" ] && [ "$n" = "$SPM_BATCH_FAIL_CALL" ] && exit 1
exit 0
SHIM
    chmod +x "$tdir/spm-fsync"
    local list="$tdir/list" i=0
    : > "$list"
    while [ "$i" -lt 20 ]; do
        printf '%s\n' "$tdir/path-$i-abcdefghijklmnopqrstuvwxyz" >> "$list"
        i=$((i + 1))
    done

    run_batch() {
        local fail_call="${1:-}"
        (
            set -- list
            . "$tdir/spm-lib.sh"
            SPM_FSYNC_BATCH_BYTES=150
            SPM_FSYNC_HELPER="$tdir/spm-fsync"
            SPM_BATCH_LOG="$log"
            SPM_BATCH_COUNT="$count"
            SPM_BATCH_FAIL_CALL="$fail_call"
            export SPM_FSYNC_HELPER SPM_BATCH_LOG SPM_BATCH_COUNT SPM_BATCH_FAIL_CALL
            spm_fsync_list_file "$list"
        ) >/dev/null 2>&1
    }

    : > "$log"; : > "$count"
    if ! run_batch; then
        test_fail "D6 batch" "chunked helper invocation failed"; return
    fi
    local calls total maxargs
    calls="$(wc -l < "$log")"
    total="$(awk '{s += $1} END {print s}' "$log")"
    maxargs="$(awk 'BEGIN{m=0} {if ($1 > m) m=$1} END{print m}' "$log")"
    if [ "$calls" -lt 2 ] || [ "$total" -ne 20 ] || [ "$maxargs" -ge 20 ]; then
        test_fail "D6 batch" "list was not split into bounded batches (calls=$calls total=$total maxargs=$maxargs)"; return
    fi

    # Any failed batch fails the whole barrier (fail-closed).
    : > "$log"; : > "$count"
    if run_batch 2; then
        test_fail "D6 batch" "a failed batch did not fail the barrier"; return
    fi
    test_pass "D6: oversized durability lists are split into bounded batches and any failed batch fails closed"
}

test_fsync_recovery_ordering_and_guard() {
    local tdir="$TEST_TMP/fsync_recovery"
    local root="$tdir/root" bin="$tdir/bin" log="$tdir/log" arm="$tdir/arm"
    mkdir -p "$root" "$bin"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "D7 recovery" "init failed"; return; }
    make_durability_mocks "$bin"
    local real_mv real_rm
    real_mv="$(command -v mv)"
    real_rm="$(command -v rm)"

    local staging="$root/var/lib/spm/staging/tx-recover-order"
    mkdir -p "$staging/.journal/backup/usr/bin" "$root/usr/bin"
    printf 'old\n' > "$staging/.journal/backup/usr/bin/old"
    printf 'new\n' > "$root/usr/bin/old"
    printf 'created\n' > "$root/usr/bin/new"
    printf '%s\n' "$root/usr/bin/new" > "$staging/.journal/created"

    : > "$log"
    if ! PATH="$bin:$PATH" SPM_FSYNC_HELPER="$bin/spm-fsync" \
        SPM_REAL_FSYNC="$SPM_FSYNC_BIN" SPM_REAL_MV="$real_mv" SPM_REAL_RM="$real_rm" \
        SPM_FSYNC_LOG="$log" SPM_DURABILITY_LOG="$log" \
        "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "D7 recovery" "mocked recovery failed"; return
    fi
    local restored retire_mv retire_fsync staging_rm parent_fsync
    restored="$(log_first "$log" "^FSYNC .*$root/usr/bin/old")"
    retire_mv="$(log_first_mv_suffix "$log" '/.committed')"
    retire_fsync="$(log_first_after "$log" "$retire_mv" '^FSYNC .*\.committed')"
    staging_rm="$(log_first_rm_child "$log" "$retire_mv" "$root/var/lib/spm/staging" "tx-")"
    parent_fsync="$(log_first_fsync_exact "$log" "$staging_rm" "$root/var/lib/spm/staging")"
    if [ -z "$restored" ] || [ -z "$retire_mv" ] || [ "$restored" -ge "$retire_mv" ]; then
        test_fail "D7 recovery" "restored payload not durable before journal retirement (fsync=$restored mv=$retire_mv)"; return
    fi
    if [ -z "$retire_fsync" ] || [ "$retire_mv" -ge "$retire_fsync" ]; then
        test_fail "D7 recovery" "retirement marker not fsynced (mv=$retire_mv fsync=$retire_fsync)"; return
    fi
    if [ -z "$staging_rm" ] || [ "$retire_fsync" -ge "$staging_rm" ]; then
        test_fail "D7 recovery" "staging removed before the retirement marker was durable"; return
    fi
    if [ -z "$parent_fsync" ] || [ "$parent_fsync" -le "$staging_rm" ]; then
        test_fail "D7 recovery" "staging parent not fsynced after cleanup"; return
    fi

    # Retirement barrier failure must leave a guarded completed rollback, and
    # the next recovery must clean it without replaying created/backup entries.
    local staging2="$root/var/lib/spm/staging/tx-recover-barrier"
    mkdir -p "$staging2/.journal/backup" "$root/usr/bin"
    printf 'created\n' > "$root/usr/bin/keepme"
    printf '%s\n' "$root/usr/bin/keepme" > "$staging2/.journal/created"
    : > "$log"
    run_with_mocks "$root" "$bin" "$log" sentinel "$arm" "" "" "" \
        "$SPM_BIN" recover --root "$root"
    if [ "$DURABILITY_RC" -eq 0 ]; then
        test_fail "D7 recovery" "retirement barrier failure was not reported"; return
    fi
    if ! ls "$staging2/.committed" >/dev/null 2>&1 || [ ! -f "$staging2/.rollback-incomplete" ]; then
        test_fail "D7 recovery" "completed rollback was returned to an unguarded state"; return
    fi
    printf 'replacement\n' > "$root/usr/bin/keepme"
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "D7 recovery" "guarded completed rollback was not cleaned"; return
    fi
    if [ "$(cat "$root/usr/bin/keepme" 2>/dev/null)" != "replacement" ]; then
        test_fail "D7 recovery" "recovery replayed created entries and deleted replacement content"; return
    fi

    # A completed rollback whose journal retirement was lost to a power cut
    # carries .rollback-done: recovery must finish the retirement, never
    # replay created/backup entries.
    local staging3="$root/var/lib/spm/staging/tx-recover-done"
    mkdir -p "$staging3/.journal/backup" "$root/usr/bin"
    printf 'replacement-3\n' > "$root/usr/bin/keepme3"
    printf '%s\n' "$root/usr/bin/keepme3" > "$staging3/.journal/created"
    : > "$staging3/.rollback-done"
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "D7 recovery" "recovery of a completed rollback failed"; return
    fi
    if [ "$(cat "$root/usr/bin/keepme3" 2>/dev/null)" != "replacement-3" ]; then
        test_fail "D7 recovery" "recovery replayed a completed rollback"; return
    fi
    if [ -e "$staging3" ]; then
        test_fail "D7 recovery" "completed rollback staging was not cleaned"; return
    fi
    test_pass "D7: recovery durably restores before retiring the journal, never replays a completed rollback, and guards a failed retirement"
}

test_fsync_root_override_gate() {
    local tdir="$TEST_TMP/fsync_root_gate"
    mkdir -p "$tdir/bin"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$tdir/spm-lib.sh"
    printf '#!/bin/sh\nexit 0\n' > "$tdir/bin/evil-helper"
    chmod +x "$tdir/bin/evil-helper"

    if ! (
        set -- list
        . "$tdir/spm-lib.sh"
        SPM_FSYNC_HELPER="$tdir/bin/evil-helper"
        export SPM_FSYNC_HELPER
        spm_is_root() { return 1; }
        out="$(spm_fsync_helper)" || exit 1
        [ "$out" = "$tdir/bin/evil-helper" ] || exit 1
        spm_is_root() { return 0; }
        out="$(spm_fsync_helper 2>/dev/null || true)"
        [ "$out" != "$tdir/bin/evil-helper" ] || exit 1
        exit 0
    ) >/dev/null 2>&1; then
        test_fail "D8 root override" "SPM_FSYNC_HELPER was not ignored for a root-run spm"
        return
    fi
    test_pass "D8: environment helper overrides are honored for tests but ignored when spm runs as root"
}

test_check_helper_subcommand() {
    local tdir="$TEST_TMP/check_helper"
    local default_helper="$tdir/default-helper"
    local preflight_dir="$tdir/preflight-spm"
    local preflight_spm="$preflight_dir/bin/spm"
    local root="$tdir/must-not-exist"
    make_preflight_spm "$preflight_dir" "$default_helper"
    printf '#!/bin/sh\nexit 0\n' > "$default_helper"
    chmod +x "$default_helper"

    local rc=0 out
    out="$(SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" check-helper 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] ||
       ! printf '%s\n' "$out" | grep -q "Durability helper available: $default_helper"; then
        test_fail "check-helper" "valid helper was not resolved/reported: rc=$rc out=$out"
        return
    fi

    # Host lock preflight must fail before provisioning crosses its destructive
    # boundary: a flock that cannot lock a private file must be rejected.
    mkdir -p "$tdir/badflock"
    printf '#!/bin/sh\nexit 1\n' > "$tdir/badflock/flock"
    chmod +x "$tdir/badflock/flock"
    rc=0
    out="$(PATH="$tdir/badflock:$PATH" SPM_FSYNC_HELPER= SPM_FSYNC= \
        "$preflight_spm" check-helper 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] ||
       ! printf '%s\n' "$out" | grep -q "flock(1) is not usable"; then
        test_fail "check-helper" "unusable host flock was not rejected: rc=$rc out=$out"
        return
    fi

    printf '#!/bin/sh\necho "helper boom" >&2\nexit 7\n' > "$default_helper"
    chmod +x "$default_helper"
    rc=0
    out="$(SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" check-helper 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] ||
       ! printf '%s\n' "$out" | grep -q "durability helper failed to execute: $default_helper (exit 7)" ||
       ! printf '%s\n' "$out" | grep -q "helper boom"; then
        test_fail "check-helper" "failing helper diagnostic missing/incomplete: rc=$rc out=$out"
        return
    fi

    rm -f "$default_helper"
    rc=0
    out="$(SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" check-helper 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] ||
       ! printf '%s\n' "$out" | grep -q "durability helper 'spm-fsync' not found or not executable"; then
        test_fail "check-helper" "missing helper was accepted: rc=$rc out=$out"
        return
    fi

    printf '#!/bin/sh\nexit 0\n' > "$default_helper"
    chmod +x "$default_helper"
    rc=0
    out="$(SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" check-helper unexpected 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] ||
       ! printf '%s\n' "$out" | grep -q "check-helper takes no arguments"; then
        test_fail "check-helper" "extra argument was accepted: rc=$rc out=$out"
        return
    fi

    rc=0
    SPM_FSYNC_HELPER= SPM_FSYNC= "$preflight_spm" --root "$root" --force check-helper \
        >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || [ -e "$root" ]; then
        test_fail "check-helper" "check-helper created a target root or failed"
        return
    fi
    test_pass "check-helper: resolves/executes the configured helper, reports failures, and stays read-only"
}

test_fsync_rollback_guard_durability() {
    local tdir="$TEST_TMP/fsync_guard"
    local root="$tdir/root" bin="$tdir/bin" log="$tdir/log" arm="$tdir/arm"
    local staging="$root/var/lib/spm/staging/tx-guard-durable"
    mkdir -p "$staging/.journal/backup" "$root/usr/bin" "$bin"
    printf '%s\n' "$root/usr/bin/created" > "$staging/.journal/created"
    printf 'created\n' > "$root/usr/bin/created"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$tdir/spm-lib.sh"
    make_durability_mocks "$bin"
    : > "$arm"

    # Resolve the real tools before the mock bin enters PATH.
    local real_mv real_rm
    real_mv="$(command -v mv)"
    real_rm="$(command -v rm)"
    local rc=0
    (
        PATH="$bin:$PATH"
        SPM_FSYNC_HELPER="$bin/spm-fsync"
        SPM_REAL_FSYNC="$SPM_FSYNC_BIN"
        SPM_FSYNC_LOG="$log"
        SPM_DURABILITY_LOG="$log"
        SPM_FSYNC_FAIL_MODE=guard
        SPM_FSYNC_FAIL_ARM="$arm"
        SPM_REAL_MV="$real_mv"
        SPM_REAL_RM="$real_rm"
        export PATH SPM_FSYNC_HELPER SPM_REAL_FSYNC SPM_FSYNC_LOG SPM_DURABILITY_LOG \
            SPM_FSYNC_FAIL_MODE SPM_FSYNC_FAIL_ARM SPM_REAL_MV SPM_REAL_RM
        set -- list
        . "$tdir/spm-lib.sh"
        TARGET_ROOT="$root"
        INSTALLED_DIR="$root/var/lib/spm/installed"
        PROVIDERS_FILE="$root/var/lib/spm/providers"
        RDEPS_DIR="$root/var/lib/spm/rdeps"
        WORLD_FILE="$root/var/lib/spm/world"
        STAGING_BASE="$root/var/lib/spm/staging"
        CURRENT_STAGING_DIR="$staging"
        CURRENT_PKG_NAME=""
        IN_TRANSACTION=true
        ROLLBACK_INCOMPLETE=false
        export TARGET_ROOT INSTALLED_DIR PROVIDERS_FILE RDEPS_DIR WORLD_FILE STAGING_BASE
        export CURRENT_STAGING_DIR CURRENT_PKG_NAME IN_TRANSACTION ROLLBACK_INCOMPLETE
        set +e
        rollback_transaction
        exit 0
    ) >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "D9 guard" "rollback started without a durable guard"; return
    fi
    if [ ! -f "$root/usr/bin/created" ]; then
        test_fail "D9 guard" "rollback mutated target state before the guard was durable"; return
    fi
    if [ ! -d "$staging/.journal" ]; then
        test_fail "D9 guard" "journal was discarded after the guard barrier failed"; return
    fi
    if [ -e "$staging/.rollback-incomplete" ]; then
        test_fail "D9 guard" "non-durable guard was left behind"; return
    fi
    if [ -e "$arm" ]; then
        test_fail "D9 guard" "fault arm was not consumed; the fixture proved nothing"; return
    fi
    test_pass "D9: rollback refuses to start unless the recovery guard is durable"
}

test_fsync_pinned_helper() {
    local tdir="$TEST_TMP/fsync_pin"
    local root="$tdir/root" pin_root="$tdir/pinroot"
    mkdir -p "$tdir/bin" "$tdir/bin2" "$tdir/tx" "$root" "$pin_root"
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$tdir/spm-lib.sh"
    printf '#!/bin/sh\nexit 0\n' > "$tdir/bin/orig-helper"
    printf '#!/bin/sh\nexit 0\n' > "$tdir/bin2/bare-helper"
    printf '#!/bin/sh\nexit 0\n' > "$tdir/bin2/bare-helper-2"
    chmod +x "$tdir/bin/orig-helper" "$tdir/bin2/bare-helper" "$tdir/bin2/bare-helper-2"

    if ! (
        set -- list
        . "$tdir/spm-lib.sh"
        SPM_FSYNC_HELPER="$tdir/bin/orig-helper"
        TMPDIR="$pin_root"
        export SPM_FSYNC_HELPER TMPDIR
        TARGET_ROOT="$root"
        pin_fsync_helper "$tdir/tx" || exit 1
        [ -n "$SPM_FSYNC_PIN_DIR" ] || exit 1
        [ -x "$SPM_FSYNC_PIN_DIR/spm-fsync" ] || exit 1
        [ "$SPM_FSYNC_TX_HELPER" = "$SPM_FSYNC_PIN_DIR/spm-fsync" ] || exit 1
        case "$SPM_FSYNC_PIN_DIR" in
            "$tdir/tx"|"$tdir/tx"/*|"$root"|"$root"/*) exit 1 ;;
        esac
        [ "$(stat -c '%a' "$SPM_FSYNC_PIN_DIR")" = "700" ] || exit 1
        # The installed helper may be replaced or removed mid-transaction;
        # the pinned host-side copy must keep serving every later barrier and
        # survive until cleanup_all removes it after the last barrier.
        rm -f "$tdir/bin/orig-helper"
        resolved="$(spm_fsync_helper)" || exit 1
        [ "$resolved" = "$SPM_FSYNC_TX_HELPER" ] || exit 1
        "$resolved" "$tdir" >/dev/null 2>&1 || exit 1
        old_pin="$SPM_FSYNC_PIN_DIR"
        # A second pin clears the old private dir before resolving again; the
        # removed source makes it fail closed and leaves no stale pin behind.
        if pin_fsync_helper "$tdir/tx"; then exit 1; fi
        [ ! -e "$old_pin" ] || exit 1
        exit 0
    ) >/dev/null 2>&1; then
        test_fail "D11 pinned helper" "host-side pinned helper was not used or cleaned up"
        return
    fi

    # A TMPDIR inside TARGET_ROOT must be ignored so the pinned helper never
    # lands inside the package-controlled target namespace.
    mkdir -p "$root/tmp"
    if ! (
        set -- list
        . "$tdir/spm-lib.sh"
        SPM_FSYNC_HELPER="$tdir/bin2/bare-helper"
        TMPDIR="$root/tmp"
        export SPM_FSYNC_HELPER TMPDIR
        TARGET_ROOT="$root"
        trap '[ -z "${SPM_FSYNC_PIN_DIR:-}" ] || rm -rf "$SPM_FSYNC_PIN_DIR"' EXIT
        pin_fsync_helper "$tdir/tx" || exit 1
        pin="$SPM_FSYNC_PIN_DIR"
        [ -n "$pin" ] && [ -d "$pin" ] || exit 1
        case "$pin" in
            "$root"|"$root"/*) exit 1 ;;
        esac
        [ "$(stat -c '%a' "$pin")" = "700" ] || exit 1
        [ -x "$pin/spm-fsync" ] || exit 1
        exit 0
    ) >/dev/null 2>&1; then
        test_fail "D11 TMPDIR pin" "pin directory followed TMPDIR inside TARGET_ROOT"
        return
    fi

    # Bare helper names must resolve via PATH to an absolute path before cp;
    # absolute overrides remain unchanged.
    if ! (
        set -- list
        PATH="$tdir/bin2:$PATH"
        export PATH
        . "$tdir/spm-lib.sh"
        SPM_FSYNC_HELPER="bare-helper"
        TMPDIR="$pin_root"
        export SPM_FSYNC_HELPER TMPDIR
        TARGET_ROOT="$root"
        resolved="$(spm_fsync_helper)" || exit 1
        [ "$resolved" = "$tdir/bin2/bare-helper" ] || exit 1
        pin_fsync_helper "$tdir/tx" || exit 1
        [ -x "$SPM_FSYNC_PIN_DIR/spm-fsync" ] || exit 1
        SPM_FSYNC_HELPER="$tdir/bin2/bare-helper"
        export SPM_FSYNC_HELPER
        [ "$(spm_fsync_helper)" = "$SPM_FSYNC_PIN_DIR/spm-fsync" ] || exit 1
        SPM_FSYNC_TX_HELPER=""
        SPM_FSYNC_PIN_DIR=""
        unset SPM_FSYNC_HELPER
        SPM_FSYNC="bare-helper-2"
        export SPM_FSYNC
        resolved="$(spm_fsync_helper)" || exit 1
        [ "$resolved" = "$tdir/bin2/bare-helper-2" ] || exit 1
        unset SPM_FSYNC
        SPM_FSYNC_HELPER="$tdir/bin2/bare-helper-2"
        export SPM_FSYNC_HELPER
        [ "$(spm_fsync_helper)" = "$tdir/bin2/bare-helper-2" ] || exit 1
        exit 0
    ) >/dev/null 2>&1; then
        test_fail "D11 PATH helper" "bare helper name did not resolve through PATH or absolute override changed"
        return
    fi
    test_pass "D11: helper is pinned host-side 0700 before mutation, survives removal, cleans up, and bare names resolve via PATH"
}

test_forced_self_removal_final_barrier() {
    local base="$TEST_TMP/self_removal"
    local root="$base/root" isolated="$base/isolated" pin_root="$base/pinroot"
    local log="$base/helper.log" installed_helper
    mkdir -p "$base" "$root" "$isolated" "$pin_root"

    installed_helper="$root/usr/libexec/spm-fsync"
    cat > "$base/installed-helper.sh" <<'SH'
#!/bin/sh
if [ -e "$SPM_HELPER_INSTALLED" ]; then state=present; else state=removed; fi
printf 'FSYNC %s %s\n' "$state" "$*" >> "$SPM_HELPER_LOG"
exec "$SPM_HELPER_REAL" "$@"
SH
    chmod +x "$base/installed-helper.sh"
    local pkg="$base/spm-9.9.9-1-x86_64.spm.tar.xz"
    python_pkg_helper create_self_removal_pkg "$pkg" "spm" "$SPM_BIN" "$base/installed-helper.sh"

    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "Forced self-removal" "init failed"; return; }
    "$SPM_BIN" install "$pkg" --root "$root" >/dev/null 2>&1 \
        || { test_fail "Forced self-removal" "fake spm package install failed"; return; }

    # Isolate the external recovery/removal script from repo-tree helper
    # fallbacks and the system helper path so only the installed copy exists
    # before the transaction pins it.
    sed -e 's|^SPM_FSYNC_DEFAULT="/usr/libexec/spm-fsync"|SPM_FSYNC_DEFAULT="/nonexistent/spm-fsync"|' \
        "$SPM_BIN" > "$isolated/spm"
    chmod +x "$isolated/spm"

    if ! PATH="$isolated:$PATH" \
        TMPDIR="$pin_root" \
        SPM_HELPER_INSTALLED="$installed_helper" \
        SPM_HELPER_LOG="$log" \
        SPM_HELPER_REAL="$SPM_FSYNC_BIN" \
        SPM_FSYNC_HELPER="$installed_helper" \
        "$isolated/spm" remove spm --force --root "$root" \
        >"$base/remove.out" 2>"$base/remove.err"; then
        test_fail "Forced self-removal" "forced self-removal failed: $(cat "$base/remove.err")"
        return
    fi
    if [ -e "$installed_helper" ] || [ -d "$root/var/lib/spm/installed/spm" ] ||
       ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "Forced self-removal" "forced self-removal left installed helper, records or staging"
        return
    fi
    if [ ! -s "$log" ]; then
        test_fail "Forced self-removal" "helper barriers were never logged"
        return
    fi
    if ! grep -qxF "FSYNC removed $root/var/lib/spm/staging" "$log"; then
        test_fail "Forced self-removal" "staging-parent barrier did not run with pinned helper after removal: $(cat "$log")"
        return
    fi
    if [ -n "$(find "$pin_root" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
        test_fail "Forced self-removal" "private pinned helper directory leaked after command"
        return
    fi
    test_pass "D12: forced self-removal reaches final staging-parent barrier using the host-side pinned helper"
}

test_fsync_failed_recovery_blocks_command() {
    local tdir="$TEST_TMP/fsync_recovery_gate"
    local root="$tdir/root"
    local staging="$root/var/lib/spm/staging/tx-gate-recovery"
    mkdir -p "$staging/.journal/backup/usr/bin" "$root/usr/bin/blocked/inner"
    printf 'backup\n' > "$staging/.journal/backup/usr/bin/blocked"

    local rc=0 err
    err="$("$SPM_BIN" init --root "$root" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "D10 recovery gate" "a command proceeded after a failed automatic rollback"; return
    fi
    case "$err" in
        *"unfinished recovery"*) ;;
        *) test_fail "D10 recovery gate" "no unfinished-recovery diagnostic: $err"; return ;;
    esac
    if [ ! -d "$staging/.journal" ] || [ ! -f "$staging/.rollback-incomplete" ]; then
        test_fail "D10 recovery gate" "failed rollback was not preserved and guarded"; return
    fi
    test_pass "D10: a mutating command refuses to run on top of a failed automatic rollback"
}

# -----------------------------------------------------------------------------
# L1: writer vs writer fails fast, no DB/payload mutation
# -----------------------------------------------------------------------------
test_lock_writer_writer_fail_fast() {
    local tdir="$TEST_TMP/lock_writer_writer"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L1" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/a.spm.tar.xz" "lock-a" "1.0.0" "false" \
        "lock writer a" "usr/bin/lock-a:a-content"

    exec 8>"$lockfile"
    flock -x 8
    local rc_a=0 rc_b=0
    timeout 5 "$SPM_BIN" install "$tdir/a.spm.tar.xz" --root "$root" \
        >"$tdir/a.out" 2>"$tdir/a.err" || rc_a=$?
    timeout 5 "$SPM_BIN" install "$tdir/a.spm.tar.xz" --root "$root" \
        >"$tdir/b.out" 2>"$tdir/b.err" || rc_b=$?
    flock -u 8
    exec 8>&-

    if [ "$rc_a" -eq 0 ] || [ "$rc_a" -eq 124 ] ||
       [ "$rc_b" -eq 0 ] || [ "$rc_b" -eq 124 ]; then
        test_fail "L1" "writer contenders did not fail fast (a=$rc_a b=$rc_b)"
        return
    fi
    if ! grep -qF "$lockfile" "$tdir/a.err" ||
       ! grep -qi "another spm process holds it" "$tdir/a.err" ||
       ! grep -qF "$lockfile" "$tdir/b.err" ||
       ! grep -qi "another spm process holds it" "$tdir/b.err"; then
        test_fail "L1" "missing lock path/holder diagnostic: $(cat "$tdir/a.err" "$tdir/b.err")"
        return
    fi
    if [ -e "$root/usr/bin/lock-a" ] || [ -e "$root/var/lib/spm/installed/lock-a" ] ||
       [ -s "$root/var/lib/spm/providers" ] || [ -s "$root/var/lib/spm/world" ]; then
        test_fail "L1" "a contended writer mutated payload or DB"
        return
    fi
    if ! "$SPM_BIN" install "$tdir/a.spm.tar.xz" --root "$root" >/dev/null 2>&1 ||
       [ "$(cat "$root/usr/bin/lock-a" 2>/dev/null)" != "a-content" ]; then
        test_fail "L1" "install failed after exclusive lock was released"
        return
    fi
    test_pass "L1: writer vs writer contenders fail fast with no DB/payload mutation"
}

# -----------------------------------------------------------------------------
# L2: writer vs reader and reader vs reader shared/exclusive semantics
# -----------------------------------------------------------------------------
test_lock_reader_writer_semantics() {
    local tdir="$TEST_TMP/lock_reader_writer"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L2" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/r.spm.tar.xz" "lock-r" "1.0.0" "false" \
        "lock reader" "usr/bin/lock-r:r-content"
    python_pkg_helper create_valid "$tdir/r2.spm.tar.xz" "lock-r2" "1.0.0" "false" \
        "lock reader 2" "usr/bin/lock-r2:r2-content"
    "$SPM_BIN" install "$tdir/r.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "L2" "baseline install failed"; return; }

    # Exclusive writer excludes every reader, with a fail-fast diagnostic.
    exec 8>"$lockfile"
    flock -x 8
    local rc_l=0 rc_i=0 rc_q=0 rc_w=0
    timeout 5 "$SPM_BIN" list --root "$root" >"$tdir/list.out" 2>"$tdir/list.err" || rc_l=$?
    timeout 5 "$SPM_BIN" info lock-r --root "$root" >"$tdir/info.out" 2>"$tdir/info.err" || rc_i=$?
    timeout 5 "$SPM_BIN" query /usr/bin/lock-r --root "$root" >"$tdir/query.out" 2>"$tdir/query.err" || rc_q=$?
    timeout 5 "$SPM_BIN" init --root "$root" >"$tdir/w.out" 2>"$tdir/w.err" || rc_w=$?
    flock -u 8
    exec 8>&-

    if [ "$rc_l" -eq 0 ] || [ "$rc_l" -eq 124 ] ||
       [ "$rc_i" -eq 0 ] || [ "$rc_i" -eq 124 ] ||
       [ "$rc_q" -eq 0 ] || [ "$rc_q" -eq 124 ] ||
       [ "$rc_w" -eq 0 ] || [ "$rc_w" -eq 124 ]; then
        test_fail "L2" "exclusive holder did not fail-fast readers/writer (l=$rc_l i=$rc_i q=$rc_q w=$rc_w)"
        return
    fi
    local e
    for e in list info query; do
        if ! grep -qF "$lockfile" "$tdir/$e.err" ||
           ! grep -qi "another spm process holds it" "$tdir/$e.err"; then
            test_fail "L2" "$e diagnostic missing lock path/holder: $(cat "$tdir/$e.err")"
            return
        fi
    done
    if [ -s "$tdir/list.out" ] || [ -s "$tdir/info.out" ] || [ -s "$tdir/query.out" ]; then
        test_fail "L2" "reader produced output while a writer held the lock"
        return
    fi

    # Shared readers coexist; an exclusive writer is excluded while readers run.
    exec 8>"$lockfile"
    flock -s 8
    local rc_l2=0 rc_i2=0 rc_q2=0 rc_w2=0
    timeout 5 "$SPM_BIN" list --root "$root" >"$tdir/list2.out" 2>"$tdir/list2.err" || rc_l2=$?
    timeout 5 "$SPM_BIN" info lock-r --root "$root" >"$tdir/info2.out" 2>"$tdir/info2.err" || rc_i2=$?
    timeout 5 "$SPM_BIN" query /usr/bin/lock-r --root "$root" >"$tdir/query2.out" 2>"$tdir/query2.err" || rc_q2=$?
    timeout 5 "$SPM_BIN" install "$tdir/r2.spm.tar.xz" --root "$root" \
        >"$tdir/w2.out" 2>"$tdir/w2.err" || rc_w2=$?
    flock -u 8
    exec 8>&-

    if [ "$rc_l2" -ne 0 ] || [ "$rc_i2" -ne 0 ] || [ "$rc_q2" -ne 0 ]; then
        test_fail "L2" "shared readers did not coexist with a shared holder (l=$rc_l2 i=$rc_i2 q=$rc_q2)"
        return
    fi
    if ! grep -q "lock-r" "$tdir/list2.out" ||
       ! grep -q "Name: lock-r" "$tdir/info2.out" ||
       ! grep -q "provided by lock-r" "$tdir/query2.out"; then
        test_fail "L2" "shared reader output was incomplete"
        return
    fi
    if [ "$rc_w2" -eq 0 ] || [ "$rc_w2" -eq 124 ] ||
       ! grep -qF "$lockfile" "$tdir/w2.err" ||
       ! grep -qi "another spm process holds it" "$tdir/w2.err"; then
        test_fail "L2" "writer was not excluded by a shared holder (rc=$rc_w2 err=$(cat "$tdir/w2.err"))"
        return
    fi
    if [ -e "$root/usr/bin/lock-r2" ] || [ -e "$root/var/lib/spm/installed/lock-r2" ]; then
        test_fail "L2" "writer mutated state while shared readers held the lock"
        return
    fi
    test_pass "L2: shared readers coexist; exclusive writers exclude readers and are excluded by readers"
}

# -----------------------------------------------------------------------------
# L3: SIGKILL of a holder releases the lock and the next holder recovers the
# journal
# -----------------------------------------------------------------------------
test_lock_sigkill_recovery() {
    local tdir="$TEST_TMP/lock_sigkill"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    : > "$root/.spm-test-root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L3" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "lock-kill" "1.0.0" "false" \
        "lock kill v1" "usr/bin/lock-kill:v1"
    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "lock-kill" "2.0.0" "false" \
        "lock kill v2" "usr/bin/lock-kill:v2"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "L3" "baseline install failed"; return; }

    local ino_before
    ino_before="$(stat -L -c '%d:%i' "$lockfile")"
    local rc_crash=0
    SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=kill \
        timeout 5 "$SPM_CRASH_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" \
        >/dev/null 2>&1 || rc_crash=$?
    if [ "$rc_crash" -eq 0 ] || [ "$rc_crash" -eq 124 ]; then
        test_fail "L3" "SIGKILL crash hook did not interrupt install (rc=$rc_crash)"
        return
    fi
    local rec_rc=0
    timeout 5 "$SPM_BIN" recover --root "$root" >"$tdir/rec.out" 2>"$tdir/rec.err" || rec_rc=$?
    if [ "$rec_rc" -ne 0 ] || [ "$rec_rc" -eq 124 ]; then
        test_fail "L3" "next process could not recover after SIGKILL (rc=$rec_rc err=$(cat "$tdir/rec.err"))"
        return
    fi
    if ! grep -qi "Interrupted transaction recovered" "$tdir/rec.err" ||
       [ "$(cat "$root/usr/bin/lock-kill" 2>/dev/null)" != "v1" ] ||
       [ "$(cat "$root/var/lib/spm/installed/lock-kill/version" 2>/dev/null)" != "1.0.0-1" ]; then
        test_fail "L3" "journal was not recovered to complete v1 after SIGKILL"
        return
    fi
    if [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" != "$ino_before" ]; then
        test_fail "L3" "lock file inode changed across SIGKILL/recovery"
        return
    fi

    # Also prove kernel release when an external exclusive flock holder is
    # SIGKILLed, with readiness FIFO synchronization.
    mkfifo "$tdir/ready" "$tdir/release"
    (
        exec 8>"$lockfile"
        flock -x 8 || exit 1
        printf 'ready\n' > "$tdir/ready"
        read -r _ < "$tdir/release"
    ) &
    local holder=$!
    if ! fifo_read_bounded "$tdir/ready"; then
        kill -9 "$holder" 2>/dev/null || true
        wait "$holder" 2>/dev/null || true
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L3" "timed out waiting for external flock holder readiness"
        return
    fi
    kill -9 "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    rm -f "$tdir/ready" "$tdir/release"
    local rc_after=0
    timeout 5 "$SPM_BIN" list --root "$root" >/dev/null 2>&1 || rc_after=$?
    if [ "$rc_after" -ne 0 ] || [ "$rc_after" -eq 124 ]; then
        test_fail "L3" "SIGKILLed flock holder left the lock unusable (rc=$rc_after)"
        return
    fi
    test_pass "L3: SIGKILL releases the lock and the next holder recovers the pending journal"
}

# -----------------------------------------------------------------------------
# L4: concurrent init on a fresh root: one winner, intact DB layout
# -----------------------------------------------------------------------------
test_lock_fresh_root_concurrent_init() {
    local tdir="$TEST_TMP/lock_fresh_init"
    local root="$tdir/root"
    mkdir -p "$tdir"
    cat > "$tdir/block-helper.sh" <<'SH'
#!/bin/sh
if [ ! -f "$LOCK_BLOCK_FLAG" ]; then
    : > "$LOCK_BLOCK_FLAG"
    printf 'ready\n' > "$LOCK_BLOCK_READY"
    read -r _ < "$LOCK_BLOCK_RELEASE"
fi
exec "$LOCK_BLOCK_REAL" "$@"
SH
    chmod +x "$tdir/block-helper.sh"
    mkfifo "$tdir/ready" "$tdir/release"

    local rc1=0 rc2=0
    LOCK_BLOCK_FLAG="$tdir/flag" LOCK_BLOCK_READY="$tdir/ready" \
    LOCK_BLOCK_RELEASE="$tdir/release" LOCK_BLOCK_REAL="$SPM_FSYNC_BIN" \
    SPM_FSYNC_HELPER="$tdir/block-helper.sh" \
        timeout 10 "$SPM_BIN" init --root "$root" >"$tdir/one.out" 2>&1 &
    local pid1=$!
    if ! fifo_read_bounded "$tdir/ready"; then
        kill -9 "$pid1" 2>/dev/null || true
        wait "$pid1" 2>/dev/null || true
        fifo_write_bounded "$tdir/release" go 1 || true
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L4" "timed out waiting for the first init to hold the lock"
        return
    fi
    timeout 5 "$SPM_BIN" init --root "$root" >"$tdir/two.out" 2>&1 || rc2=$?
    if ! fifo_write_bounded "$tdir/release" go; then
        kill -9 "$pid1" 2>/dev/null || true
        wait "$pid1" 2>/dev/null || true
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L4" "timed out releasing the first init"
        return
    fi
    wait "$pid1" || rc1=$?
    rm -f "$tdir/ready" "$tdir/release"

    if [ "$rc1" -ne 0 ]; then
        test_fail "L4" "winning init failed (rc=$rc1 out=$(cat "$tdir/one.out"))"
        return
    fi
    if [ "$rc2" -eq 0 ] || [ "$rc2" -eq 124 ]; then
        test_fail "L4" "second concurrent init did not fail fast (rc=$rc2)"
        return
    fi
    if ! grep -qF "$root/var/lib/spm/spm.lock" "$tdir/two.out" ||
       ! grep -qi "another spm process holds it" "$tdir/two.out"; then
        test_fail "L4" "second init diagnostic missing lock path/holder: $(cat "$tdir/two.out")"
        return
    fi
    if [ ! -d "$root/var/lib/spm/installed" ] ||
       [ ! -d "$root/var/lib/spm/rdeps" ] ||
       [ ! -d "$root/var/lib/spm/staging" ] ||
       [ ! -f "$root/var/lib/spm/providers" ] ||
       [ ! -f "$root/var/lib/spm/world" ] ||
       [ ! -f "$root/var/lib/spm/spm.lock" ]; then
        test_fail "L4" "winning init did not leave a complete DB layout"
        return
    fi
    if [ -d "$root/var/lib/spm/spm.lock.d" ]; then
        test_fail "L4" "mkdir lock directory exists"
        return
    fi
    if ! "$SPM_BIN" list --root "$root" >/dev/null 2>&1; then
        test_fail "L4" "DB layout is unusable after concurrent init"
        return
    fi
    test_pass "L4: concurrent fresh-root init has one winner and a complete DB layout"
}

# -----------------------------------------------------------------------------
# L5: relative, absolute, trailing-slash and symlinked roots lock the same
# inode; symlinked var/lib/spm and lock file are rejected
# -----------------------------------------------------------------------------
test_lock_root_aliases() {
    local tdir="$TEST_TMP/lock_root_aliases"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    ln -s "$root" "$tdir/alias"

    if ! ( cd "$tdir" && "$SPM_BIN" init --root "root/" ) >/dev/null 2>&1; then
        test_fail "L5" "init through relative trailing-slash root failed"
        return
    fi

    exec 8>"$lockfile"
    flock -x 8
    local alias
    local rc=0
    for alias in "root/" "$root" "$tdir/alias" "$tdir/alias///"; do
        rc=0
        timeout 5 sh -c 'cd "$1" && shift; "$@"' sh "$tdir" \
            "$SPM_BIN" list --root "$alias" >"$tdir/alias.out" 2>"$tdir/alias.err" || rc=$?
        if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ]; then
            test_fail "L5" "root alias '$alias' bypassed the held lock (rc=$rc)"
            flock -u 8
            exec 8>&-
            return
        fi
        if ! grep -qF "$lockfile" "$tdir/alias.err"; then
            test_fail "L5" "root alias '$alias' did not resolve to the canonical lock: $(cat "$tdir/alias.err")"
            flock -u 8
            exec 8>&-
            return
        fi
    done
    flock -u 8
    exec 8>&-

    if ! ( cd "$tdir" && "$SPM_BIN" list --root "alias" ) >/dev/null 2>&1; then
        test_fail "L5" "symlinked root failed after lock release"
        return
    fi

    # A symlinked var/lib/spm is suspicious and must be rejected, never
    # followed silently into another directory.
    local root2="$tdir/symlink-db-root"
    local outside="$tdir/outside"
    mkdir -p "$root2/var/lib" "$outside"
    ln -s "$outside" "$root2/var/lib/spm"
    rc=0
    "$SPM_BIN" init --root "$root2" >"$tdir/symdb.out" 2>"$tdir/symdb.err" || rc=$?
    if [ "$rc" -eq 0 ] ||
       ! grep -q "symlinked SPM database path" "$tdir/symdb.err" ||
       [ -n "$(ls -A "$outside" 2>/dev/null)" ]; then
        test_fail "L5" "symlinked var/lib/spm was not rejected safely: rc=$rc err=$(cat "$tdir/symdb.err")"
        return
    fi

    # A symlinked lock file is likewise rejected instead of followed.
    local root3="$tdir/symlink-lock-root"
    mkdir -p "$root3"
    "$SPM_BIN" init --root "$root3" >/dev/null 2>&1 \
        || { test_fail "L5" "root3 init failed"; return; }
    rm -f "$root3/var/lib/spm/spm.lock"
    ln -s "$tdir/outside-lock" "$root3/var/lib/spm/spm.lock"
    rc=0
    "$SPM_BIN" list --root "$root3" >"$tdir/symlock.out" 2>"$tdir/symlock.err" || rc=$?
    if [ "$rc" -eq 0 ] ||
       ! grep -q "symlinked SPM lock file" "$tdir/symlock.err" ||
       [ -e "$tdir/outside-lock" ]; then
        test_fail "L5" "symlinked lock file was not rejected safely: rc=$rc err=$(cat "$tdir/symlock.err")"
        return
    fi
    test_pass "L5: root aliases resolve to the same lock inode; symlinked DB/lock paths are rejected"
}

# -----------------------------------------------------------------------------
# L6: release never deletes or replaces the lock file inode
# -----------------------------------------------------------------------------
test_lock_inode_stable() {
    local tdir="$TEST_TMP/lock_inode_stable"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L6" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/p.spm.tar.xz" "lock-ino" "1.0.0" "false" \
        "lock inode" "usr/bin/lock-ino:payload"
    local ino
    ino="$(stat -L -c '%d:%i' "$lockfile")"

    "$SPM_BIN" list --root "$root" >/dev/null 2>&1 \
        || { test_fail "L6" "list failed"; return; }
    [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" = "$ino" ] ||
        { test_fail "L6" "lock inode changed after list"; return; }
    "$SPM_BIN" install "$tdir/p.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "L6" "install failed"; return; }
    [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" = "$ino" ] ||
        { test_fail "L6" "lock inode changed after install"; return; }
    "$SPM_BIN" remove lock-ino --root "$root" >/dev/null 2>&1 \
        || { test_fail "L6" "remove failed"; return; }
    [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" = "$ino" ] ||
        { test_fail "L6" "lock inode changed after remove"; return; }

    mkdir -p "$root/var/lib/spm/staging/tx-blocked-reader"
    local rc=0
    "$SPM_BIN" list --root "$root" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_fail "L6" "reader with pending staging unexpectedly succeeded"
        return
    fi
    [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" = "$ino" ] ||
        { test_fail "L6" "lock inode changed after failed reader"; return; }
    "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 \
        || { test_fail "L6" "recover failed"; return; }
    [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" = "$ino" ] ||
        { test_fail "L6" "lock inode changed after recover"; return; }
    if [ -d "$root/var/lib/spm/spm.lock.d" ] ||
       [ -n "$(find "$root/var/lib/spm" -maxdepth 1 -name 'spm.lock.*' 2>/dev/null)" ]; then
        test_fail "L6" "unexpected lock side files remain"
        return
    fi
    test_pass "L6: the persistent lock file keeps one stable inode across list/install/remove/recover"
}

# -----------------------------------------------------------------------------
# L7: an externally replaced lock file aborts before the commit sentinel
# -----------------------------------------------------------------------------
test_lock_replaced_mid_transaction() {
    local tdir="$TEST_TMP/lock_replaced"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L7" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/p.spm.tar.xz" "lock-rep" "1.0.0" "false" \
        "lock replace" "usr/bin/lock-rep:payload"

    cat > "$tdir/replace-install.sh" <<'SH'
#!/bin/sh
if [ ! -f "$LOCK_REPLACE_DONE" ]; then
    for p in "$@"; do
        case "$p" in
            */.providers.tmp.sorted)
                mv -f "$LOCK_REPLACE_PATH" "$LOCK_REPLACE_OLD" || exit 90
                ( umask 022; : >> "$LOCK_REPLACE_PATH" ) || exit 91
                : > "$LOCK_REPLACE_DONE"
                break
                ;;
        esac
    done
fi
exec "$LOCK_REPLACE_REAL" "$@"
SH
    chmod +x "$tdir/replace-install.sh"
    local old_ino
    old_ino="$(stat -L -c '%d:%i' "$lockfile")"
    local rc=0
    SPM_FSYNC_HELPER="$tdir/replace-install.sh" \
    LOCK_REPLACE_REAL="$SPM_FSYNC_BIN" \
    LOCK_REPLACE_PATH="$lockfile" \
    LOCK_REPLACE_OLD="$lockfile.replaced" \
    LOCK_REPLACE_DONE="$tdir/replace.done" \
        timeout 10 "$SPM_BIN" install "$tdir/p.spm.tar.xz" --root "$root" \
        >"$tdir/out" 2>"$tdir/err" || rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ] || [ ! -f "$tdir/replace.done" ]; then
        test_fail "L7" "install was not aborted on lock replacement (rc=$rc done=$(ls "$tdir/replace.done" 2>/dev/null)) err=$(cat "$tdir/err")"
        return
    fi
    if ! grep -q "SPM lock lost before install commit sentinel" "$tdir/err"; then
        test_fail "L7" "missing lock-loss diagnostic: $(cat "$tdir/err")"
        return
    fi
    if ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1 ||
       ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1; then
        test_fail "L7" "lock replacement did not abort before the sentinel (journal should remain live)"
        return
    fi
    local new_ino
    new_ino="$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)"
    if [ -z "$new_ino" ] || [ "$new_ino" = "$old_ino" ]; then
        test_fail "L7" "lock file was not the externally replaced inode"
        return
    fi
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1; then
        test_fail "L7" "recovery after lock-loss abort failed"
        return
    fi
    if [ -e "$root/usr/bin/lock-rep" ] || [ -d "$root/var/lib/spm/installed/lock-rep" ] ||
       ls -d "$root"/var/lib/spm/staging/tx-* >/dev/null 2>&1; then
        test_fail "L7" "recovery did not remove the uncommitted install"
        return
    fi
    if [ "$(stat -L -c '%d:%i' "$lockfile" 2>/dev/null || true)" != "$new_ino" ]; then
        test_fail "L7" "recovery replaced the lock file inode"
        return
    fi

    # Same detection for a removal transaction.
    "$SPM_BIN" install "$tdir/p.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "L7" "baseline reinstall failed"; return; }
    cat > "$tdir/replace-remove.sh" <<'SH'
#!/bin/sh
if [ ! -f "$LOCK_REPLACE_DONE" ]; then
    for p in "$@"; do
        case "$p" in
            */var/lib/spm/providers.tmp.*)
                mv -f "$LOCK_REPLACE_PATH" "$LOCK_REPLACE_OLD" || exit 90
                ( umask 022; : >> "$LOCK_REPLACE_PATH" ) || exit 91
                : > "$LOCK_REPLACE_DONE"
                break
                ;;
        esac
    done
fi
exec "$LOCK_REPLACE_REAL" "$@"
SH
    chmod +x "$tdir/replace-remove.sh"
    rm -f "$tdir/replace-remove.done"
    rc=0
    SPM_FSYNC_HELPER="$tdir/replace-remove.sh" \
    LOCK_REPLACE_REAL="$SPM_FSYNC_BIN" \
    LOCK_REPLACE_PATH="$lockfile" \
    LOCK_REPLACE_OLD="$lockfile.replaced2" \
    LOCK_REPLACE_DONE="$tdir/replace-remove.done" \
        timeout 10 "$SPM_BIN" remove lock-rep --root "$root" \
        >"$tdir/rm.out" 2>"$tdir/rm.err" || rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ] ||
       [ ! -f "$tdir/replace-remove.done" ] ||
       ! grep -q "SPM lock lost before removal commit sentinel" "$tdir/rm.err" ||
       ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       ls "$root"/var/lib/spm/staging/tx-*/.committed >/dev/null 2>&1; then
        test_fail "L7" "removal lock replacement was not detected before commit: rc=$rc err=$(cat "$tdir/rm.err")"
        return
    fi
    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 ||
       [ "$(cat "$root/usr/bin/lock-rep" 2>/dev/null)" != "payload" ] ||
       [ "$(cat "$root/var/lib/spm/installed/lock-rep/version" 2>/dev/null)" != "1.0.0-1" ]; then
        test_fail "L7" "recovery after removal lock loss did not restore the package"
        return
    fi
    test_pass "L7: external lock-file replacement aborts install and remove before the sentinel"
}

# -----------------------------------------------------------------------------
# L8: replacing spm/flock binaries while locked does not admit a second writer
# -----------------------------------------------------------------------------
test_lock_binary_replacement() {
    local tdir="$TEST_TMP/lock_binary_replace"
    local root="$tdir/root"
    local bindir="$tdir/bin"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root" "$bindir"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L8" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/a.spm.tar.xz" "lock-self-a" "1.0.0" "false" \
        "lock self a" "usr/bin/lock-self-a:a"
    python_pkg_helper create_valid "$tdir/b.spm.tar.xz" "lock-self-b" "1.0.0" "false" \
        "lock self b" "usr/bin/lock-self-b:b"

    cp "$SPM_BIN" "$bindir/spm"
    chmod +x "$bindir/spm"
    local real_flock
    real_flock="$(command -v flock)"
    cat > "$bindir/flock" <<SH
#!/bin/sh
exec "$real_flock" "\$@"
SH
    chmod +x "$bindir/flock"

    cat > "$tdir/slow-helper.sh" <<'SH'
#!/bin/sh
if [ ! -f "$LOCK_SLOW_FLAG" ]; then
    : > "$LOCK_SLOW_FLAG"
    printf 'ready\n' > "$LOCK_SLOW_READY"
    read -r _ < "$LOCK_SLOW_RELEASE"
fi
exec "$LOCK_SLOW_REAL" "$@"
SH
    chmod +x "$tdir/slow-helper.sh"
    mkfifo "$tdir/ready" "$tdir/release"

    local rc1=0
    PATH="$bindir:$PATH" \
    LOCK_SLOW_FLAG="$tdir/slow.flag" \
    LOCK_SLOW_READY="$tdir/ready" \
    LOCK_SLOW_RELEASE="$tdir/release" \
    LOCK_SLOW_REAL="$SPM_FSYNC_BIN" \
    SPM_FSYNC_HELPER="$tdir/slow-helper.sh" \
        timeout 10 "$bindir/spm" install "$tdir/a.spm.tar.xz" --root "$root" \
        >"$tdir/first.out" 2>&1 &
    local pid1=$!
    if ! fifo_read_bounded "$tdir/ready"; then
        kill -9 "$pid1" 2>/dev/null || true
        wait "$pid1" 2>/dev/null || true
        fifo_write_bounded "$tdir/release" go 1 || true
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L8" "timed out waiting for the first install to hold the lock"
        return
    fi

    # Replace both the running spm script and the flock executable in PATH
    # while the first transaction holds the lock.
    cp "$bindir/spm" "$bindir/spm.new"
    mv -f "$bindir/spm.new" "$bindir/spm"
    chmod +x "$bindir/spm"
    cat > "$bindir/flock.new" <<SH
#!/bin/sh
exec "$real_flock" "\$@"
SH
    chmod +x "$bindir/flock.new"
    mv -f "$bindir/flock.new" "$bindir/flock"

    local rc2=0
    PATH="$bindir:$PATH" SPM_FSYNC_HELPER="$SPM_FSYNC_BIN" \
        timeout 5 "$bindir/spm" install "$tdir/b.spm.tar.xz" --root "$root" \
        >"$tdir/second.out" 2>&1 || rc2=$?
    if [ "$rc2" -eq 0 ] || [ "$rc2" -eq 124 ]; then
        test_fail "L8" "second writer was not blocked after binary replacement (rc=$rc2 out=$(cat "$tdir/second.out"))"
        fifo_write_bounded "$tdir/release" go 1 || true
        wait "$pid1" 2>/dev/null || true
        rm -f "$tdir/ready" "$tdir/release"
        return
    fi
    if ! grep -qF "$lockfile" "$tdir/second.out" ||
       ! grep -qi "another spm process holds it" "$tdir/second.out"; then
        test_fail "L8" "second writer diagnostic missing lock path/holder: $(cat "$tdir/second.out")"
        fifo_write_bounded "$tdir/release" go 1 || true
        wait "$pid1" 2>/dev/null || true
        rm -f "$tdir/ready" "$tdir/release"
        return
    fi
    if [ -e "$root/usr/bin/lock-self-b" ] ||
       [ -d "$root/var/lib/spm/installed/lock-self-b" ]; then
        test_fail "L8" "second writer mutated state while first held the lock"
        fifo_write_bounded "$tdir/release" go 1 || true
        wait "$pid1" 2>/dev/null || true
        rm -f "$tdir/ready" "$tdir/release"
        return
    fi

    fifo_write_bounded "$tdir/release" go || { kill -9 "$pid1" 2>/dev/null || true; wait "$pid1" 2>/dev/null || true; rm -f "$tdir/ready" "$tdir/release"; test_fail "L8" "timed out releasing the first install"; return; }
    wait "$pid1" || rc1=$?
    rm -f "$tdir/ready" "$tdir/release"
    if [ "$rc1" -ne 0 ] ||
       [ "$(cat "$root/usr/bin/lock-self-a" 2>/dev/null)" != "a" ] ||
       [ "$(cat "$root/var/lib/spm/installed/lock-self-a/version" 2>/dev/null)" != "1.0.0-1" ]; then
        test_fail "L8" "first transaction failed after binary replacement (rc=$rc1 out=$(cat "$tdir/first.out"))"
        return
    fi
    test_pass "L8: replacing spm/flock binaries while locked does not admit a second writer"
}

# -----------------------------------------------------------------------------
# L9: the lock fd is inherited by synchronous children (documented decision):
# a lingering child does not pin the lock after normal release, while an
# in-flight mutation child keeps the lock alive if the parent is SIGKILLed.
# -----------------------------------------------------------------------------
test_lock_fd_inheritance() {
    local tdir="$TEST_TMP/lock_fd_inherit"
    local root="$tdir/root"
    local bindir="$tdir/bin"
    mkdir -p "$root" "$bindir"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L9" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/p.spm.tar.xz" "lock-fd" "1.0.0" "false" \
        "lock fd" "usr/bin/lock-fd:payload"

    local real_awk
    real_awk="$(command -v awk)"
    cat > "$bindir/awk" <<'SH'
#!/bin/sh
if [ ! -f "$LOCK_INHERIT_FLAG" ]; then
    : > "$LOCK_INHERIT_FLAG"
    if [ -e /proc/self/fd/9 ]; then
        printf 'fd9-inherited\n' > "$LOCK_INHERIT_LOG"
    fi
    /bin/sleep 5 </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$LOCK_INHERIT_PID"
fi
exec "$REAL_AWK" "$@"
SH
    chmod +x "$bindir/awk"

    { exec 9>&-; } 2>/dev/null || true
    if ! PATH="$bindir:$PATH" \
        LOCK_INHERIT_FLAG="$tdir/inherit.flag" \
        LOCK_INHERIT_LOG="$tdir/inherit.log" \
        LOCK_INHERIT_PID="$tdir/sleep.pid" \
        REAL_AWK="$real_awk" \
        timeout 10 "$SPM_BIN" install "$tdir/p.spm.tar.xz" --root "$root" \
        >"$tdir/install.out" 2>&1; then
        test_fail "L9" "install with instrumented awk failed: $(cat "$tdir/install.out")"
        return
    fi
    if [ ! -f "$tdir/inherit.flag" ] || [ ! -f "$tdir/sleep.pid" ]; then
        test_fail "L9" "instrumented awk was not invoked"
        return
    fi
    if [ ! -f "$tdir/inherit.log" ] ||
       ! grep -qx "fd9-inherited" "$tdir/inherit.log"; then
        test_fail "L9" "transaction child did not inherit lock fd 9 as documented"
        return
    fi
    local sleep_pid
    sleep_pid="$(cat "$tdir/sleep.pid" 2>/dev/null || true)"
    if [ -z "$sleep_pid" ] || ! kill -0 "$sleep_pid" 2>/dev/null; then
        test_fail "L9" "lingering child exited before the release check"
        return
    fi
    # Normal release explicitly unlocks the open file description, so a
    # lingering child does not keep the lock after spm finishes.
    local rc_after=0
    timeout 5 "$SPM_BIN" list --root "$root" >/dev/null 2>&1 || rc_after=$?
    kill "$sleep_pid" 2>/dev/null || true
    if [ "$rc_after" -ne 0 ] || [ "$rc_after" -eq 124 ]; then
        test_fail "L9" "lingering child pinned the lock after normal release (rc=$rc_after)"
        return
    fi

    # Parent SIGKILL while an in-flight helper child holds the inherited fd:
    # the lock must stay held until that child exits.
    local root2="$tdir/root2"
    mkdir -p "$root2"
    "$SPM_BIN" init --root "$root2" >/dev/null 2>&1 \
        || { test_fail "L9" "root2 init failed"; return; }
    python_pkg_helper create_valid "$tdir/p2.spm.tar.xz" "lock-fd2" "1.0.0" "false" \
        "lock fd 2" "usr/bin/lock-fd2:payload2"
    cat > "$tdir/slow-helper.sh" <<'SH'
#!/bin/sh
if [ ! -f "$LOCK_SLOW_FLAG" ]; then
    : > "$LOCK_SLOW_FLAG"
    printf 'ready\n' > "$LOCK_SLOW_READY"
    read -r _ < "$LOCK_SLOW_RELEASE"
fi
"$LOCK_SLOW_REAL" "$@"
rc=$?
: > "$LOCK_SLOW_DONE"
exit $rc
SH
    chmod +x "$tdir/slow-helper.sh"
    mkfifo "$tdir/ready" "$tdir/release"
    SPM_FSYNC_HELPER="$tdir/slow-helper.sh" \
    LOCK_SLOW_FLAG="$tdir/slow.flag" \
    LOCK_SLOW_READY="$tdir/ready" \
    LOCK_SLOW_RELEASE="$tdir/release" \
    LOCK_SLOW_REAL="$SPM_FSYNC_BIN" \
    LOCK_SLOW_DONE="$tdir/slow.done" \
        "$SPM_BIN" install "$tdir/p2.spm.tar.xz" --root "$root2" \
        >"$tdir/slow.out" 2>&1 &
    local spm_pid=$!
    if ! fifo_read_bounded "$tdir/ready"; then
        kill -9 "$spm_pid" 2>/dev/null || true
        wait "$spm_pid" 2>/dev/null || true
        fifo_write_bounded "$tdir/release" go 1 || true
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L9" "timed out waiting for the in-flight helper child"
        return
    fi
    kill -9 "$spm_pid" 2>/dev/null || true
    wait "$spm_pid" 2>/dev/null || true

    local rc_held=0
    timeout 5 "$SPM_BIN" list --root "$root2" >"$tdir/held.out" 2>"$tdir/held.err" || rc_held=$?
    if [ "$rc_held" -eq 0 ] || [ "$rc_held" -eq 124 ] ||
       ! grep -qF "$root2/var/lib/spm/spm.lock" "$tdir/held.err" ||
       ! grep -qi "another spm process holds it" "$tdir/held.err"; then
        fifo_write_bounded "$tdir/release" go 1 || true
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L9" "in-flight child stopped protecting the lock after parent SIGKILL (rc=$rc_held err=$(cat "$tdir/held.err"))"
        return
    fi

    if ! fifo_write_bounded "$tdir/release" go; then
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L9" "timed out releasing the in-flight helper child"
        return
    fi
    if ! timeout 5 sh -c 'while [ ! -e "$1" ]; do sleep 0.02; done' sh "$tdir/slow.done"; then
        rm -f "$tdir/ready" "$tdir/release"
        test_fail "L9" "in-flight helper child did not finish after release"
        return
    fi
    rm -f "$tdir/ready" "$tdir/release"
    local rc_done=0
    timeout 5 "$SPM_BIN" list --root "$root2" >/dev/null 2>&1 || rc_done=$?
    if [ "$rc_done" -ne 0 ] || [ "$rc_done" -eq 124 ]; then
        test_fail "L9" "lock was not released after the in-flight child exited (rc=$rc_done)"
        return
    fi
    test_pass "L9: lock fd inheritance keeps in-flight children protected after parent SIGKILL while normal release unlocks"
}

# -----------------------------------------------------------------------------
# L10: readers refuse an unrecovered journal, never read half state and never
# run recovery themselves
# -----------------------------------------------------------------------------
test_lock_reader_pending_journal() {
    local tdir="$TEST_TMP/lock_reader_pending"
    local root="$tdir/root"
    mkdir -p "$root"
    : > "$root/.spm-test-root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L10" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/v1.spm.tar.xz" "lock-pending" "1.0.0" "false" \
        "pending v1" "usr/bin/lock-pending:v1"
    python_pkg_helper create_valid "$tdir/v2.spm.tar.xz" "lock-pending" "2.0.0" "false" \
        "pending v2" "usr/bin/lock-pending:v2"
    "$SPM_BIN" install "$tdir/v1.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "L10" "baseline install failed"; return; }

    SPM_TEST_CRASH_AT=post-files SPM_TEST_CRASH_MODE=kill \
        timeout 5 "$SPM_CRASH_BIN" install "$tdir/v2.spm.tar.xz" --root "$root" \
        >/dev/null 2>&1 || true
    if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
       [ "$(cat "$root/usr/bin/lock-pending" 2>/dev/null)" != "v2" ]; then
        test_fail "L10" "could not produce a half-applied post-files crash"
        return
    fi

    local cmd rc=0
    for cmd in "list" "info lock-pending" "query /usr/bin/lock-pending"; do
        rc=0
        # shellcheck disable=SC2086
        timeout 5 "$SPM_BIN" $cmd --root "$root" \
            >"$tdir/out" 2>"$tdir/err" || rc=$?
        if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ] ||
           [ -s "$tdir/out" ] ||
           ! grep -q "unfinished spm transaction" "$tdir/err" ||
           ! grep -q "spm recover" "$tdir/err"; then
            test_fail "L10" "reader '$cmd' did not refuse pending journal: rc=$rc out=$(cat "$tdir/out") err=$(cat "$tdir/err")"
            return
        fi
        if ! ls "$root"/var/lib/spm/staging/tx-*/.journal >/dev/null 2>&1 ||
           [ "$(cat "$root/usr/bin/lock-pending" 2>/dev/null)" != "v2" ]; then
            test_fail "L10" "reader '$cmd' ran recovery or mutated state"
            return
        fi
    done

    if ! "$SPM_BIN" recover --root "$root" >/dev/null 2>&1 ||
       [ "$(cat "$root/usr/bin/lock-pending" 2>/dev/null)" != "v1" ] ||
       [ "$(cat "$root/var/lib/spm/installed/lock-pending/version" 2>/dev/null)" != "1.0.0-1" ]; then
        test_fail "L10" "recover did not restore v1"
        return
    fi
    if ! "$SPM_BIN" list --root "$root" >/dev/null 2>&1 ||
       ! "$SPM_BIN" info lock-pending --root "$root" >/dev/null 2>&1 ||
       ! "$SPM_BIN" query /usr/bin/lock-pending --root "$root" >/dev/null 2>&1; then
        test_fail "L10" "readers still fail after recovery"
        return
    fi
    test_pass "L10: readers refuse an unrecovered journal, do not read half state and never recover"
}

# -----------------------------------------------------------------------------
# L11: reentrant exclusive lock in the same process; no shared->exclusive upgrade
# -----------------------------------------------------------------------------
test_lock_reentrant_same_process() {
    local tdir="$TEST_TMP/lock_reentrant"
    local root="$tdir/root"
    local lib="$tdir/spm-lib.sh"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L11" "init failed"; return; }
    sed '/^# Main dispatcher$/,$d' "$SPM_BIN" > "$lib"

    local rc=0
    timeout 10 sh -c '
        root="$1"; lib="$2"
        set -- list --root "$root"
        . "$lib"
        acquire_lock
        acquire_lock
        acquire_shared_lock
        [ "$LOCK_MODE" = exclusive ] || exit 4
        release_lock
        release_lock
        [ "$LOCK_HELD" = false ] || exit 5
    ' sh "$root" "$lib" >/dev/null 2>"$tdir/reentrant.err" || rc=$?
    if [ "$rc" -ne 0 ]; then
        test_fail "L11" "reentrant acquire/release failed or deadlocked (rc=$rc err=$(cat "$tdir/reentrant.err"))"
        return
    fi

    rc=0
    timeout 10 sh -c '
        root="$1"; lib="$2"
        set -- list --root "$root"
        . "$lib"
        acquire_shared_lock
        acquire_lock
        exit 9
    ' sh "$root" "$lib" >/dev/null 2>"$tdir/upgrade.err" || rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 9 ] || [ "$rc" -eq 124 ] ||
       ! grep -q "Cannot upgrade a shared lock to an exclusive lock" "$tdir/upgrade.err"; then
        test_fail "L11" "shared->exclusive upgrade was not refused (rc=$rc err=$(cat "$tdir/upgrade.err"))"
        return
    fi
    if ! "$SPM_BIN" list --root "$root" >/dev/null 2>&1; then
        test_fail "L11" "lock was not released after reentrant/upgrade tests"
        return
    fi
    test_pass "L11: exclusive lock is reentrant in-process and shared->exclusive upgrade is refused"
}

# -----------------------------------------------------------------------------
# L12: base/live BusyBox audit: flock applet is enabled and linked
# -----------------------------------------------------------------------------
test_lock_busybox_flock_audit() {
    if ! grep -q '^CONFIG_FLOCK=y$' "$REPO_ROOT/packages/busybox/config-1.36.1"; then
        test_fail "L12" "BusyBox config does not enable CONFIG_FLOCK"
        return
    fi
    if ! grep -q 'set_bb_config "$src/.config" CONFIG_FLOCK y' "$REPO_ROOT/scripts/build-rootfs.sh"; then
        test_fail "L12" "build-rootfs does not force CONFIG_FLOCK=y"
        return
    fi
    if ! grep -q 'find flock grep' "$REPO_ROOT/scripts/build-rootfs.sh"; then
        test_fail "L12" "build-rootfs standard applet list does not link flock"
        return
    fi
    if ! grep -q 'mktemp flock' "$REPO_ROOT/packages/busybox/build.sh"; then
        test_fail "L12" "busybox package applet list does not include flock"
        return
    fi
    if ! grep -q 'lacks the flock applet required by spm' "$REPO_ROOT/scripts/make-image.sh"; then
        test_fail "L12" "make-image does not reject a selected BusyBox without the flock applet"
        return
    fi
    if ! grep -qF 'Installed root BusyBox lacks the flock applet required by spm' "$REPO_ROOT/scripts/make-image.sh" ||
       ! grep -qF 'Installed root BusyBox lacks the flock applet required by spm' "$REPO_ROOT/scripts/sane-install.sh"; then
        test_fail "L12" "image/installer do not validate the installed root BusyBox flock applet"
        return
    fi
    if ! grep -qF 'Installed root is missing executable /bin/sh' "$REPO_ROOT/scripts/make-image.sh" ||
       ! grep -qF 'Installed root is missing executable /bin/sh' "$REPO_ROOT/scripts/sane-install.sh"; then
        test_fail "L12" "image/installer do not distinguish a missing guest /bin/sh"
        return
    fi
    if ! grep -qF 'guest_chroot() {' "$REPO_ROOT/scripts/make-image.sh" ||
       ! grep -qF 'guest_chroot() {' "$REPO_ROOT/scripts/sane-install.sh" ||
       ! grep -qF 'verify_installed_root_flock() {' "$REPO_ROOT/scripts/make-image.sh" ||
       ! grep -qF 'verify_installed_root_flock() {' "$REPO_ROOT/scripts/sane-install.sh"; then
        test_fail "L12" "image/installer lack guest-namespace flock verification functions"
        return
    fi
    if ! grep -qF 'verify_installed_root_flock "$MNT_DIR/root" "refusing to complete the image"' "$REPO_ROOT/scripts/make-image.sh" ||
       ! grep -qF 'verify_installed_root_flock "$TARGET_ROOT" "refusing to complete installation"' "$REPO_ROOT/scripts/sane-install.sh"; then
        test_fail "L12" "image/installer do not call verify_installed_root_flock with fail-closed refusal"
        return
    fi
    if ! grep -qF 'busybox chroot --help' "$REPO_ROOT/scripts/make-image.sh" ||
       ! grep -qF 'busybox chroot --help' "$REPO_ROOT/scripts/sane-install.sh"; then
        test_fail "L12" "image/installer lack the BusyBox chroot fallback for installed systems"
        return
    fi
    local l12_script
    for l12_script in "$REPO_ROOT/scripts/make-image.sh" "$REPO_ROOT/scripts/sane-install.sh"; do
        if ! grep -qF 'PATH=/usr/sbin:/usr/bin:/sbin:/bin' "$l12_script" ||
           ! grep -qF 'mktemp -d "$root/tmp/spm-flock-preflight.XXXXXX"' "$l12_script" ||
           ! grep -qF '/bin/flock -n -x 9 9>"$1"' "$l12_script" ||
           ! grep -qF 'flock -n -x 8 8>"$1"' "$l12_script"; then
            test_fail "L12" "$(basename "$l12_script") does not probe /bin/flock and the boot PATH flock on a host-created private probe file"
            return
        fi
        if grep -qE -- '--list.*grep[[:space:]]+-q' "$l12_script"; then
            test_fail "L12" "$(basename "$l12_script") pipes busybox --list into grep -q (unsafe under pipefail)"
            return
        fi
        if grep -qF 'tmp/.spm-flock-preflight' "$l12_script" ||
           grep -qF 'is not a busybox applet link' "$l12_script" ||
           grep -qF 'GUEST_FLOCK_PROBE' "$l12_script"; then
            test_fail "L12" "$(basename "$l12_script") still uses the predictable probe path, matches flock link text or needs guest mktemp"
            return
        fi
    done
    test_pass "L12: base/live BusyBox audit enables and links the flock applet"
}

# -----------------------------------------------------------------------------
# L13: shared readers open spm.lock read-only (0444 lock file still readable)
# -----------------------------------------------------------------------------
test_lock_shared_readonly_lockfile() {
    local tdir="$TEST_TMP/lock_shared_readonly"
    local root="$tdir/root"
    local lockfile="$root/var/lib/spm/spm.lock"
    mkdir -p "$root"
    "$SPM_BIN" init --root "$root" >/dev/null 2>&1 \
        || { test_fail "L13" "init failed"; return; }
    python_pkg_helper create_valid "$tdir/p.spm.tar.xz" "lock-ro" "1.0.0" "false" \
        "lock readonly" "usr/bin/lock-ro:ro-content"
    "$SPM_BIN" install "$tdir/p.spm.tar.xz" --root "$root" >/dev/null 2>&1 \
        || { test_fail "L13" "baseline install failed"; return; }

    chmod 0444 "$lockfile"
    local rc_l=0 rc_i=0 rc_q=0
    timeout 5 "$SPM_BIN" list --root "$root" >"$tdir/list.out" 2>"$tdir/list.err" || rc_l=$?
    timeout 5 "$SPM_BIN" info lock-ro --root "$root" >"$tdir/info.out" 2>"$tdir/info.err" || rc_i=$?
    timeout 5 "$SPM_BIN" query /usr/bin/lock-ro --root "$root" >"$tdir/query.out" 2>"$tdir/query.err" || rc_q=$?
    if [ "$(id -u)" -ne 0 ]; then
        local rc_w=0
        timeout 5 "$SPM_BIN" init --root "$root" >"$tdir/w.out" 2>"$tdir/w.err" || rc_w=$?
        if [ "$rc_w" -eq 0 ] || [ "$rc_w" -eq 124 ]; then
            chmod 0644 "$lockfile"
            test_fail "L13" "exclusive writer unexpectedly succeeded on a read-only lock file (rc=$rc_w)"
            return
        fi
    fi
    chmod 0644 "$lockfile"
    if [ "$rc_l" -ne 0 ] || [ "$rc_i" -ne 0 ] || [ "$rc_q" -ne 0 ] ||
       [ "$rc_l" -eq 124 ] || [ "$rc_i" -eq 124 ] || [ "$rc_q" -eq 124 ]; then
        test_fail "L13" "shared readers failed on a 0444 lock file (l=$rc_l i=$rc_i q=$rc_q err=$(cat "$tdir/list.err" "$tdir/info.err" "$tdir/query.err"))"
        return
    fi
    if ! grep -q "lock-ro" "$tdir/list.out" ||
       ! grep -q "Name: lock-ro" "$tdir/info.out" ||
       ! grep -q "provided by lock-ro" "$tdir/query.out"; then
        test_fail "L13" "shared reader output missing on a 0444 lock file"
        return
    fi
    test_pass "L13: shared readers open spm.lock read-only and work with a 0444 lock file"
}

# -----------------------------------------------------------------------------
# L14: execute the actual guest flock preflight from make-image.sh and
# sane-install.sh against chroot fixtures (working, broken /bin/flock, broken
# PATH flock, missing BusyBox applet, guest without mktemp).
# -----------------------------------------------------------------------------
test_guest_flock_preflight_fixtures() {
    local tdir="$TEST_TMP/guest_flock_fixtures"
    local run_as=""
    mkdir -p "$tdir"
    if [ "$(id -u)" -ne 0 ]; then
        if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
            run_as="sudo"
        elif command -v unshare >/dev/null 2>&1 && unshare -Ur true 2>/dev/null; then
            run_as="unshare -Ur"
        else
            test_fail "L14" "root, sudo or unprivileged user namespaces are required for chroot fixtures"
            return
        fi
    fi

    cat > "$tdir/fake-busybox.c" <<'C'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--list") == 0) {
        fputs("flock\nsh\n", stdout);
        return 0;
    }
    return 1;
}
C
    ${CC:-cc} -static -O2 -o "$tdir/fake-busybox" "$tdir/fake-busybox.c" || {
        test_fail "L14" "could not compile static fake busybox for chroot fixtures"
        return
    }

    l14_make_fixture() {
        local froot="$1"
        local lib=""
        rm -rf "$froot"
        mkdir -p "$froot/bin" "$froot/usr/bin" "$froot/tmp"
        cp -L /bin/sh "$froot/bin/sh"
        for lib in $(ldd /bin/sh 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i }'); do
            mkdir -p "$froot$(dirname "$lib")"
            cp -L "$lib" "$froot$lib"
        done
        cp "$tdir/fake-busybox" "$froot/bin/busybox"
        chmod 755 "$froot/bin/busybox"
        printf '#!/bin/sh\nexit 0\n' > "$froot/bin/flock"
        chmod 755 "$froot/bin/flock"
        chmod 1777 "$froot/tmp"
    }

    l14_run_preflight() {
        local script="$1"
        local froot="$2"
        local out="$3"
        local name=""
        local lib=""
        local driver=""
        local driver_shell="sh"
        local driver_set="set -eu"
        local rc=0
        name="$(basename "$script")"
        lib="$tdir/lib-$name.sh"
        driver="$tdir/driver-$name.sh"
        if [ "$name" = "make-image.sh" ]; then
            driver_shell="bash"
            driver_set="set -euo pipefail"
        fi
        sed -n '/^guest_chroot() {/,/^}/p; /^verify_installed_root_flock() {/,/^}/p' \
            "$script" > "$lib"
        if ! grep -qF 'guest_chroot() {' "$lib" ||
           ! grep -qF 'verify_installed_root_flock() {' "$lib"; then
            printf 'extract-failed\n' > "$out"
            return 99
        fi
        cat > "$driver" <<EOF
#!/bin/sh
$driver_set
PATH="/usr/sbin:/sbin:\$PATH"
SUDO=""
die() { printf 'ERROR: %s\\n' "\$*" >&2; exit 1; }
FLOCK_PROBE_DIR=""
. "$lib"
verify_installed_root_flock "$froot" "refusing to complete test provisioning"
printf 'PREFLIGHT-OK\\n'
EOF
        chmod 755 "$driver"
        $run_as "$driver_shell" "$driver" >"$out" 2>&1 || rc=$?
        return "$rc"
    }

    local script root out rc
    for script in "$REPO_ROOT/scripts/make-image.sh" "$REPO_ROOT/scripts/sane-install.sh"; do
        root="$tdir/good-$(basename "$script")"
        out="$tdir/good.out"
        l14_make_fixture "$root"
        rc=0
        l14_run_preflight "$script" "$root" "$out" || rc=$?
        if [ "$rc" -ne 0 ] || ! grep -qF 'PREFLIGHT-OK' "$out"; then
            test_fail "L14" "$(basename "$script") good fixture failed (rc=$rc out=$(cat "$out"))"
            return
        fi
        if [ -n "$(find "$root/tmp" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
            test_fail "L14" "$(basename "$script") left probe files in guest /tmp"
            return
        fi

        root="$tdir/broken-bin-flock-$(basename "$script")"
        out="$tdir/broken-bin-flock.out"
        l14_make_fixture "$root"
        printf '#!/bin/sh\nexit 1\n' > "$root/bin/flock"
        printf '#!/bin/sh\nexit 0\n' > "$root/usr/bin/flock"
        chmod 755 "$root/usr/bin/flock"
        rc=0
        l14_run_preflight "$script" "$root" "$out" || rc=$?
        if [ "$rc" -eq 0 ] || grep -qF 'PREFLIGHT-OK' "$out"; then
            test_fail "L14" "$(basename "$script") accepted a broken /bin/flock even when PATH flock works"
            return
        fi

        root="$tdir/broken-path-flock-$(basename "$script")"
        out="$tdir/broken-path-flock.out"
        l14_make_fixture "$root"
        printf '#!/bin/sh\nexit 1\n' > "$root/usr/bin/flock"
        chmod 755 "$root/usr/bin/flock"
        rc=0
        l14_run_preflight "$script" "$root" "$out" || rc=$?
        if [ "$rc" -eq 0 ] || grep -qF 'PREFLIGHT-OK' "$out"; then
            test_fail "L14" "$(basename "$script") accepted a broken PATH-resolved flock"
            return
        fi

        root="$tdir/missing-sh-$(basename "$script")"
        out="$tdir/missing-sh.out"
        l14_make_fixture "$root"
        rm -f "$root/bin/sh"
        rc=0
        l14_run_preflight "$script" "$root" "$out" || rc=$?
        if [ "$rc" -eq 0 ] ||
           ! grep -qF 'Installed root is missing executable /bin/sh' "$out"; then
            test_fail "L14" "$(basename "$script") did not report a missing guest /bin/sh distinctly (rc=$rc out=$(cat "$out"))"
            return
        fi

        root="$tdir/no-applet-$(basename "$script")"
        out="$tdir/no-applet.out"
        l14_make_fixture "$root"
        cat > "$root/bin/busybox" <<'SH'
#!/bin/sh
if [ "${1:-}" = "--list" ]; then
    printf 'sh\n'
fi
exit 0
SH
        chmod 755 "$root/bin/busybox"
        rc=0
        l14_run_preflight "$script" "$root" "$out" || rc=$?
        if [ "$rc" -eq 0 ] ||
           ! grep -qF 'Installed root BusyBox lacks the flock applet required by spm' "$out"; then
            test_fail "L14" "$(basename "$script") did not reject BusyBox without flock (rc=$rc out=$(cat "$out"))"
            return
        fi
    done
    test_pass "L14: guest flock preflight fixtures cover working (no guest mktemp), broken /bin/flock, broken PATH flock, missing /bin/sh and missing applet"
}

# -----------------------------------------------------------------------------
# Main Runner
# -----------------------------------------------------------------------------
main() {
    printf '=== S.A.N.E Package Manager (spm) Adversarial Test Suite ===\n'
    if [ ! -x "$SPM_BIN" ]; then
        printf 'ERROR: %s not found or not executable!\n' "$SPM_BIN" >&2
        exit 1
    fi

    test_fresh_install
    test_tar_slip_attack
    test_symlink_escape_attack
    test_file_collision_user_packages
    test_recover_subcommand
    test_pending_transaction_warning
    test_recover_partial_failure
    test_recover_idempotent
    test_recover_pending_journal
    test_flock_fail_closed
    test_remove_journaled_recovery
    test_remove_crash_matrix
    test_base_package_file_claim
    test_bottom_up_removal
    test_rollback_verification
    test_forbidden_ninit_snippet
    test_active_binary_replacement
    test_query_and_info
    test_concurrency_lock
    test_reverse_dependency_blocking
    test_base_guard_fixture
    test_force_remove_crash
    test_real_base_metadata
    test_meta_files_traversal_rejection
    test_meta_files_mismatch_rejection
    test_regular_file_rollback_restoration
    test_unified_db_rollback
    test_destination_symlink_escape_rejection
    test_fail_closed_checksum
    test_package_upgrade_obsolete_file_pruning
    test_package_upgrade_rdeps_pruning
    test_base_package_protection_and_atomic_replacement
    test_hardlink_rejection
    test_socket_rejection
    test_setuid_setgid_rejection
    test_duplicate_member_rejection
    test_invalid_dependency_name_rejection
    test_reserved_payload_namespace_rejected
    test_root_with_spaces_backup_mapping
    test_rollback_replay_conflict_aware
    test_rollback_replay_removal_conflict
    test_rollback_replay_symlink_targets
    test_recovery_requires_helper_before_mutation
    test_power_cut_journal_recovery
    test_invalid_metadata_rejection
    test_failed_upgrade_rollback
    test_rollback_failure_preserves_journal
    test_rollback_created_removal_failure
    test_rollback_transaction_stays_on_incomplete
    test_rollback_transaction_retires_journal
    test_rollback_guard_failures
    test_recovery_done_overrides_guard_fixture
    test_completed_cleanup_removes_guard_first
    test_sigkill_interrupted_install_recovery
    test_uninstall_with_shared_file
    test_concurrent_installs
    test_snippet_vocabulary
    test_doas_preserve_identical
    test_doas_reject_privilege_changes
    test_doas_fresh_stays_unprivileged
    test_validate_source_readonly
    test_validate_source_glob_path
    test_p0_symlink_root_rejection
    test_busybox_hardlink_and_nlink_rejection
    test_journal_sigkill_and_signal_safety
    test_mv_ft_and_leaf_conflict
    test_cross_seam_compat_and_deps
    test_query_root_prefix_normalization
    test_snippet_ipc_path_bypass
    test_rollback_glob_root_restore
    test_fsync_helper_unit
    test_fsync_barrier_ordering_install
    test_fsync_barrier_ordering_remove
    test_fsync_fault_install
    test_fsync_fault_remove
    test_fsync_batch_chunking
    test_fsync_recovery_ordering_and_guard
    test_fsync_root_override_gate
    test_check_helper_subcommand
    test_fsync_rollback_guard_durability
    test_fsync_pinned_helper
    test_forced_self_removal_final_barrier
    test_fsync_failed_recovery_blocks_command
    test_lock_writer_writer_fail_fast
    test_lock_reader_writer_semantics
    test_lock_sigkill_recovery
    test_lock_fresh_root_concurrent_init
    test_lock_root_aliases
    test_lock_inode_stable
    test_lock_replaced_mid_transaction
    test_lock_binary_replacement
    test_lock_fd_inheritance
    test_lock_reader_pending_journal
    test_lock_reentrant_same_process
    test_lock_busybox_flock_audit
    test_lock_shared_readonly_lockfile
    test_guest_flock_preflight_fixtures

    printf '\n==================================================\n'
    printf 'SPM Test Suite Summary: %d passed, %d failed\n' "$PASSED_COUNT" "$FAILED_COUNT"

    if [ "$FAILED_COUNT" -gt 0 ]; then
        exit 1
    fi
}

main "$@"