#!/usr/bin/env bash
# scripts/test-sane-base-corruption.sh
#
# Corruption and malicious input tests (test.txt "Korupsi dan input jahat"):
#   - malformed/malicious archives (truncated, wrong hash, traversal, absolute
#     path, symlink escape, device/fifo, hardlink, setuid/setgid, odd mode,
#     odd ownership, collisions, unowned claims, empty .META/files, meta
#     payload)
#   - signed index/repository corruption: bad signature, replay, mismatched
#     epoch/generation pairs, exact pin missing in index, archive metadata
#     differing from the signed index, plain-name depends in index
#   - damaged/manually edited persisted plan state: never a permission to
#     delete packages arbitrarily; restore the plan and resume converges
set -u

SANE_BASE_SUITE_NAME="Sane-base corruption suite"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

SERVER_PID=""
cleanup_corrupt() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    sb_cleanup
}
trap cleanup_corrupt EXIT

section() { printf '\n---- %s ----\n' "$1"; }

base="$SB_TMP/base-g1"
sb_install_gen "$base" 1 > "$SB_TMP/base.out" 2>&1 || {
    echo "cannot prepare base G1 root" >&2
    exit 1
}
mapfile -t g1_archives < <(sb_gen_archives 1)
mapfile -t g2_archives < <(sb_gen_archives 2)

fresh_g1() {
    rm -rf "$1"
    cp -a "$base" "$1"
}

# -----------------------------------------------------------------------------
# 0. Helper that crafts malicious archives
# -----------------------------------------------------------------------------
CRAFT="$SB_TMP/craft.py"
cat > "$CRAFT" <<'PYEOF'
import hashlib
import io
import lzma
import os
import sys
import tarfile

MTIME = 1700000000


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def add_meta(tf, name, data):
    if isinstance(data, str):
        data = data.encode()
    ti = tarfile.TarInfo(name)
    ti.size = len(data)
    ti.mode = 0o644
    ti.mtime = MTIME
    tf.addfile(ti, io.BytesIO(data))


def add_file(tf, name, data, mode=0o644, uid=0, gid=0):
    if isinstance(data, str):
        data = data.encode()
    ti = tarfile.TarInfo(name)
    ti.size = len(data)
    ti.mode = mode
    ti.uid = uid
    ti.gid = gid
    ti.mtime = MTIME
    tf.addfile(ti, io.BytesIO(data))


def add_dir(tf, name, mode=0o755):
    ti = tarfile.TarInfo(name)
    ti.type = tarfile.DIRTYPE
    ti.mode = mode
    ti.mtime = MTIME
    tf.addfile(ti)


def add_symlink(tf, name, target):
    ti = tarfile.TarInfo(name)
    ti.type = tarfile.SYMTYPE
    ti.linkname = target
    ti.mode = 0o777
    ti.mtime = MTIME
    tf.addfile(ti)


def build_archive(out, name="evil", version="1.0", release="1", arch="x86_64",
                   ptype="package", base="false", depends=None,
                   payload=None, symlinks=None, extra_dirs=None,
                   raw_tar=None, meta_files=None, meta_sha=None,
                   meta_package=None, meta_depends=None,
                   omit_meta=None, file_modes=None, uid=0, gid=0):
    depends = depends or []
    payload = payload if payload is not None else {"usr/bin/evil": "#!/bin/sh\necho evil\n"}
    symlinks = symlinks or []
    extra_dirs = extra_dirs or []
    raw_tar = raw_tar or []
    omit_meta = omit_meta or []
    file_modes = file_modes or {}

    dirs = set()
    for p in list(payload) + [s[0] for s in symlinks]:
        parts = p.split("/")
        for i in range(1, len(parts)):
            dirs.add("/".join(parts[:i]) + "/")
    dirs.update(extra_dirs)

    if meta_files is None:
        meta_files = "".join(e + "\n" for e in sorted(
            list(dirs) + list(payload) + [s[0] for s in symlinks]))
    if meta_sha is None:
        meta_sha = "".join(
            f"{sha256(v.encode() if isinstance(v, str) else v)}  {p}\n"
            for p, v in sorted(payload.items()))
    if meta_package is None:
        lines = [
            f"name={name}",
            f"version={version}",
            f"release={release}",
            f"arch={arch}",
            f"description={name} test package",
            f"type={ptype}",
        ]
        if depends:
            lines.append("dependencies=" + ",".join(depends))
        lines.append(f"base={base}")
        meta_package = "\n".join(lines) + "\n"
    if meta_depends is None:
        meta_depends = "".join(d + "\n" for d in depends)

    buf = io.BytesIO()
    with lzma.open(buf, "wb", preset=6) as xz:
        with tarfile.open(fileobj=xz, mode="w", format=tarfile.GNU_FORMAT) as tf:
            for mname, mdata in [
                ("./.META/package", meta_package),
                ("./.META/files", meta_files),
                ("./.META/depends", meta_depends),
                ("./.META/sha256", meta_sha),
            ]:
                key = mname.split("/")[-1]
                if key in omit_meta:
                    continue
                add_meta(tf, mname, mdata)
            add_dir(tf, "./x")
            for d in sorted(dirs):
                add_dir(tf, "./x/" + d.rstrip("/"))
            for p, data in sorted(payload.items()):
                mode = file_modes.get(p, 0o755 if "bin/" in p else 0o644)
                add_file(tf, "./x/" + p, data, mode, uid, gid)
            for p, target in symlinks:
                add_symlink(tf, "./x/" + p, target)
            for entry in raw_tar:
                kind = entry.get("kind", "file")
                nm = entry["name"]
                if not nm.startswith("./x/"):
                    nm = "./x/" + nm if not nm.startswith("/") else nm
                if kind == "file":
                    add_file(tf, nm, entry.get("data", "x\n"),
                             int(entry.get("mode", "644"), 8),
                             entry.get("uid", 0), entry.get("gid", 0))
                elif kind == "dir":
                    add_dir(tf, nm, int(entry.get("mode", "755"), 8))
                elif kind == "symlink":
                    add_symlink(tf, nm, entry["target"])
                elif kind in ("char", "block", "fifo"):
                    ti = tarfile.TarInfo(nm)
                    ti.type = {"char": tarfile.CHRTYPE, "block": tarfile.BLKTYPE,
                                "fifo": tarfile.FIFOTYPE}[kind]
                    ti.mode = 0o644
                    ti.mtime = MTIME
                    tf.addfile(ti)
                elif kind == "hardlink":
                    ti = tarfile.TarInfo(nm)
                    ti.type = tarfile.LNKTYPE
                    ti.linkname = entry.get("target", "usr/bin/evil")
                    ti.mode = 0o644
                    ti.mtime = MTIME
                    tf.addfile(ti)
                else:
                    raise SystemExit(f"unknown raw kind {kind}")
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "wb") as f:
        f.write(buf.getvalue())


def main():
    case = sys.argv[1]
    out = sys.argv[2]
    if case == "valid":
        build_archive(out, name="evil")
    elif case == "wrong_hash":
        build_archive(out, name="evil", meta_sha="0" * 64 + "  usr/bin/evil\n")
    elif case == "traversal_tar":
        build_archive(out, name="evil", raw_tar=[{
            "kind": "file", "name": "../escape.txt", "data": "escaped\n"}])
    elif case == "traversal_meta":
        build_archive(out, name="evil", meta_files="../escape.txt\n")
    elif case == "absolute_tar":
        build_archive(out, name="evil", raw_tar=[{
            "kind": "file", "name": "/etc/evil-abs", "data": "abs\n"}])
    elif case == "absolute_meta":
        build_archive(out, name="evil", meta_files="/etc/evil-abs\n")
    elif case == "symlink_escape":
        build_archive(out, name="evil", payload={},
                       meta_files="usr/\nusr/bin/\nusr/bin/evil-link\nusr/bin/evil-link/inner\n",
                       meta_sha="",
                       raw_tar=[
                           {"kind": "symlink", "name": "usr/bin/evil-link",
                            "target": "../../../../etc/passwd"},
                           {"kind": "file", "name": "usr/bin/evil-link/inner",
                            "data": "x\n"}])
    elif case == "symlink_abs":
        build_archive(out, name="evil",
                       symlinks=[("usr/bin/evil-link", "/etc/passwd")])
    elif case == "device":
        build_archive(out, name="evil", raw_tar=[{
            "kind": "char", "name": "dev/evil-null"}])
    elif case == "fifo":
        build_archive(out, name="evil", raw_tar=[{
            "kind": "fifo", "name": "dev/evil-fifo"}])
    elif case == "hardlink":
        build_archive(out, name="evil",
                       raw_tar=[{"kind": "hardlink", "name": "usr/bin/evil-hard",
                                 "target": "usr/bin/evil"}])
    elif case == "setuid":
        build_archive(out, name="evil",
                       payload={"usr/bin/evil": "#!/bin/sh\necho evil\n"},
                       file_modes={"usr/bin/evil": 0o4755})
    elif case == "setgid":
        build_archive(out, name="evil",
                       payload={"usr/bin/evil": "#!/bin/sh\necho evil\n"},
                       file_modes={"usr/bin/evil": 0o2755})
    elif case == "sticky_world":
        build_archive(out, name="evil",
                       payload={"usr/bin/evil": "#!/bin/sh\necho evil\n"},
                       file_modes={"usr/bin/evil": 0o7777})
    elif case == "mode_000":
        build_archive(out, name="evil",
                       payload={"usr/bin/evil": "#!/bin/sh\necho evil\n"},
                       file_modes={"usr/bin/evil": 0o000})
    elif case == "mode_0777":
        build_archive(out, name="evil",
                       payload={"usr/bin/evil": "#!/bin/sh\necho evil\n"},
                       file_modes={"usr/bin/evil": 0o777})
    elif case == "weird_owner":
        build_archive(out, name="evil", uid=1234, gid=5678)
    elif case == "empty_regular":
        build_archive(out, name="evil", payload={}, meta_files="", meta_sha="")
    elif case == "meta_with_payload":
        build_archive(out, name="evil", ptype="meta", base="true",
                       payload={"usr/bin/evil": "x\n"})
    elif case == "empty_meta_files_regular":
        build_archive(out, name="evil", meta_files="")
    elif case == "collision_libx":
        build_archive(out, name="evil", payload={"usr/bin/libx": "taken\n"})
    elif case == "claim_ok":
        build_archive(out, name="claimer", base="true",
                       payload={"usr/bin/claimfile": b"exact\n"},
                       file_modes={"usr/bin/claimfile": 0o755})
    elif case == "claim_bad_content":
        build_archive(out, name="claimer", base="true",
                       payload={"usr/bin/claimfile": b"different\n"},
                       file_modes={"usr/bin/claimfile": 0o755})
    elif case == "claim_bad_mode":
        build_archive(out, name="claimer", base="true",
                       payload={"usr/bin/claimfile": b"exact\n"},
                       file_modes={"usr/bin/claimfile": 0o755})
    elif case == "claim_symlink_diff":
        build_archive(out, name="claimer", base="true", payload={},
                       symlinks=[("usr/bin/claimlink", "other-target")])
    elif case == "claim_nonbase":
        build_archive(out, name="claimer", base="false",
                       payload={"usr/bin/claimfile": b"exact\n"},
                       file_modes={"usr/bin/claimfile": 0o755})
    else:
        raise SystemExit(f"unknown case {case}")


if __name__ == "__main__":
    main()
PYEOF

mkdir -p "$SB_TMP/pkgs"
craft() {
    local case="$1"
    python3 "$CRAFT" "$case" "$SB_TMP/pkgs/$case.spm.tar.xz" >/dev/null || {
        echo "craft $case failed" >&2
        exit 1
    }
}
for c in valid wrong_hash traversal_tar traversal_meta absolute_tar absolute_meta \
         symlink_escape symlink_abs device fifo hardlink setuid setgid sticky_world \
         mode_000 mode_0777 weird_owner empty_regular meta_with_payload \
         empty_meta_files_regular collision_libx claim_ok claim_bad_content \
         claim_bad_mode claim_symlink_diff claim_nonbase; do
    craft "$c"
done
head -c 100 "$SB_TMP/pkgs/valid.spm.tar.xz" > "$SB_TMP/pkgs/truncated.spm.tar.xz"

# -----------------------------------------------------------------------------
# 1. Malicious archives must be rejected before any mutation
# -----------------------------------------------------------------------------
section "1. Malicious archives rejected before mutation"

expect_install_rejected() {
    local id="$1" case_name="$2" pattern="$3" alt="${4:-}"
    local root="$SB_TMP/rej-$id"
    fresh_g1 "$root"
    local out="$SB_TMP/rej-$id.out"
    local rc=0
    sb_spm --root "$root" install "$SB_TMP/pkgs/$case_name.spm.tar.xz" > "$out" 2>&1 || rc=$?
    local pattern_matched=0
    if grep -qF -- "$pattern" "$out"; then
        pattern_matched=1
    elif [ -n "$alt" ] && grep -qF -- "$alt" "$out"; then
        # BusyBox tar strips leading '../' and '/' from member names when it
        # lists an archive, so the rejection is reported as a forbidden entry
        # instead of traversal/leading-slash. Both fail closed before mutation.
        pattern_matched=1
    fi
    if [ "$rc" -ne 0 ] && [ "$pattern_matched" -eq 1 ] && \
       [ ! -d "$root/var/lib/spm/installed/evil" ] && \
       [ ! -d "$root/var/lib/spm/installed/claimer" ] && \
       [ ! -d "$root/var/lib/spm/plan" ] && \
       [ -z "$(find "$root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        sb_ok "rejects $id before mutation"
    else
        sb_bad "rejects $id before mutation" \
            "rc=$rc expected='$pattern' out=$(tail -5 "$out" | tr '\n' ' ')"
    fi
    sb_oracle_check "oracle passes after rejecting $id" \
        "$root" --expect-generation 1 --expect-world sane-base --expect-plan none
}

expect_install_rejected "truncated-archive" truncated "Failed to inspect archive"
expect_install_rejected "wrong-hash" wrong_hash "Checksum mismatch for 'usr/bin/evil'"
expect_install_rejected "traversal-tar" traversal_tar "Path traversal detected in archive entry" "Forbidden archive entry outside ./.META/ and ./x/"
expect_install_rejected "traversal-meta" traversal_meta "Path traversal detected in .META/files"
expect_install_rejected "absolute-tar" absolute_tar "Archive entry has forbidden leading slash" "Forbidden archive entry outside ./.META/ and ./x/"
expect_install_rejected "absolute-meta" absolute_meta "Invalid entry in .META/files: leading slash forbidden"
expect_install_rejected "symlink-escape" symlink_escape "Relative symlink escapes target payload root"
expect_install_rejected "symlink-abs" symlink_abs "Symlink escape attack: forbidden system target"
expect_install_rejected "device-node" device "forbidden special file"
expect_install_rejected "fifo-node" fifo "forbidden special file"
expect_install_rejected "hardlink" hardlink "forbidden hard link"
expect_install_rejected "setuid" setuid "forbidden setuid/setgid file"
expect_install_rejected "setgid" setgid "forbidden setuid/setgid file"
expect_install_rejected "sticky-world" sticky_world "forbidden setuid/setgid file"
expect_install_rejected "mode-000" mode_000 "Checksum mismatch for 'usr/bin/evil'"
expect_install_rejected "collision-with-libx" collision_libx \
    "File collision: path '/usr/bin/libx' is already owned by package 'libx'"
expect_install_rejected "empty-meta-files-regular" empty_meta_files_regular \
    "Archive metadata .META/files is empty"
expect_install_rejected "meta-package-with-payload" meta_with_payload \
    "Meta package .META/files must be empty (type=meta)"

# Weird archive ownership is neutralized: tar --no-same-owner installs the file
# owned by the invoking user, never uid/gid 1234:5678 from the archive.
root="$SB_TMP/weird-owner"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" install "$SB_TMP/pkgs/weird_owner.spm.tar.xz" \
    > "$SB_TMP/weird-owner.out" 2>&1 || rc=$?
want_owner="$(id -u):$(id -g)"
got_owner="$(stat -c '%u:%g' "$root/usr/bin/evil" 2>/dev/null || true)"
if [ "$rc" -eq 0 ] && [ "$got_owner" = "$want_owner" ]; then
    sb_ok "archive uid/gid 1234:5678 is discarded; installed file is owned by the invoking user"
else
    sb_bad "archive uid/gid 1234:5678 is discarded; installed file is owned by the invoking user" \
        "rc=$rc owner=$got_owner expected=$want_owner out=$(tail -3 "$SB_TMP/weird-owner.out")"
fi
sb_oracle_check "oracle passes after installing the weird-ownership archive" \
    "$root" --expect-generation 1 --expect-world sane-base,evil --expect-plan none

# World-writable mode is accepted but masked by the process umask and loses
# no safety bits; a 0600 payload stays 0600.
root="$SB_TMP/mode-0777"
fresh_g1 "$root"
rc=0
( umask 0022; sb_spm --root "$root" install "$SB_TMP/pkgs/mode_0777.spm.tar.xz" ) \
    > "$SB_TMP/mode-0777.out" 2>&1 || rc=$?
got_mode="$(stat -c '%a' "$root/usr/bin/evil" 2>/dev/null || true)"
if [ "$rc" -eq 0 ] && [ "$got_mode" = "755" ]; then
    sb_ok "world-writable archive mode 0777 is masked to 0755 by umask (no setuid/setgid)"
else
    sb_bad "world-writable archive mode 0777 is masked to 0755 by umask (no setuid/setgid)" \
        "rc=$rc mode=$got_mode out=$(tail -3 "$SB_TMP/mode-0777.out")"
fi
sb_oracle_check "oracle passes after installing the 0777 archive" \
    "$root" --expect-generation 1 --expect-world sane-base,evil --expect-plan none

# Exact pin pointing at a version that is not in the archive snapshot.
root="$SB_TMP/rej-missing-pin"
fresh_g1 "$root"
rc=0
sb_spm --root "$root" upgrade \
    "$SB_FIXTURE/gen2/added-1-1-x86_64.spm.tar.xz" \
    "$SB_FIXTURE/gen2/config-2-1-x86_64.spm.tar.xz" \
    "$SB_FIXTURE/gen2/core-b-1-1-x86_64.spm.tar.xz" \
    "$SB_FIXTURE/gen2/libx-2-1-x86_64.spm.tar.xz" \
    "$SB_FIXTURE/gen2/sane-base-2-1-x86_64.spm.tar.xz" \
    > "$SB_TMP/rej-missing-pin.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF "Target closure exact pin core-a=2-1 has no matching archive in snapshot" "$SB_TMP/rej-missing-pin.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$root/var/lib/spm/plan" ]; then
    sb_ok "exact pin with no matching archive in the snapshot is rejected before plan activation"
else
    sb_bad "exact pin with no matching archive in the snapshot is rejected before plan activation" \
        "rc=$rc out=$(tail -5 "$SB_TMP/rej-missing-pin.out")"
fi
sb_oracle_check "oracle passes after rejecting a missing closure archive" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# Unowned-file claims: matching content+mode is accepted; every mismatch is
# rejected without touching the pre-existing file.
root="$SB_TMP/claim-ok"
fresh_g1 "$root"
mkdir -p "$root/usr/bin"
printf 'exact\n' > "$root/usr/bin/claimfile"
chmod 0755 "$root/usr/bin/claimfile"
rc=0
sb_spm --root "$root" install "$SB_TMP/pkgs/claim_ok.spm.tar.xz" \
    > "$SB_TMP/claim-ok.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$root/usr/bin/claimfile")" = "exact" ] && \
   grep -qx "$(printf '/usr/bin/claimfile\tclaimer')" "$root/var/lib/spm/providers"; then
    sb_ok "base=true claim of a matching unowned file succeeds and records the provider"
else
    sb_bad "base=true claim of a matching unowned file succeeds and records the provider" \
        "rc=$rc out=$(tail -3 "$SB_TMP/claim-ok.out")"
fi
sb_oracle_check "oracle passes after a successful base claim" \
    "$root" --expect-generation 1 --expect-world sane-base,claimer --expect-plan none

# claim content mismatch
root="$SB_TMP/claim-bad-content"
fresh_g1 "$root"
mkdir -p "$root/usr/bin"
printf 'exact\n' > "$root/usr/bin/claimfile"
chmod 0755 "$root/usr/bin/claimfile"
rc=0
sb_spm --root "$root" install "$SB_TMP/pkgs/claim_bad_content.spm.tar.xz" \
    > "$SB_TMP/claim-bad-content.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF "content/hash mismatch" "$SB_TMP/claim-bad-content.out" && \
   [ "$(cat "$root/usr/bin/claimfile")" = "exact" ] && \
   [ ! -d "$root/var/lib/spm/installed/claimer" ]; then
    sb_ok "base=true claim with differing content is rejected and leaves the file unchanged"
else
    sb_bad "base=true claim with differing content is rejected and leaves the file unchanged" \
        "rc=$rc out=$(tail -3 "$SB_TMP/claim-bad-content.out")"
fi
sb_oracle_check "oracle passes after rejecting a differing-content claim" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# claim mode mismatch
root="$SB_TMP/claim-bad-mode"
fresh_g1 "$root"
mkdir -p "$root/usr/bin"
printf 'exact\n' > "$root/usr/bin/claimfile"
chmod 0644 "$root/usr/bin/claimfile"
rc=0
sb_spm --root "$root" install "$SB_TMP/pkgs/claim_bad_mode.spm.tar.xz" \
    > "$SB_TMP/claim-bad-mode.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF "mode mismatch" "$SB_TMP/claim-bad-mode.out" && \
   [ "$(stat -c '%a' "$root/usr/bin/claimfile")" = "644" ] && \
   [ ! -d "$root/var/lib/spm/installed/claimer" ]; then
    sb_ok "base=true claim with differing mode is rejected and leaves the file unchanged"
else
    sb_bad "base=true claim with differing mode is rejected and leaves the file unchanged" \
        "rc=$rc out=$(tail -3 "$SB_TMP/claim-bad-mode.out")"
fi
sb_oracle_check "oracle passes after rejecting a differing-mode claim" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# claim symlink target mismatch
root="$SB_TMP/claim-bad-symlink"
fresh_g1 "$root"
mkdir -p "$root/usr/bin"
ln -s want-target "$root/usr/bin/claimlink"
rc=0
sb_spm --root "$root" install "$SB_TMP/pkgs/claim_symlink_diff.spm.tar.xz" \
    > "$SB_TMP/claim-bad-symlink.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF "type/target mismatch" "$SB_TMP/claim-bad-symlink.out" && \
   [ "$(readlink "$root/usr/bin/claimlink")" = "want-target" ] && \
   [ ! -d "$root/var/lib/spm/installed/claimer" ]; then
    sb_ok "base=true claim with a differing symlink target is rejected and leaves the link unchanged"
else
    sb_bad "base=true claim with a differing symlink target is rejected and leaves the link unchanged" \
        "rc=$rc out=$(tail -3 "$SB_TMP/claim-bad-symlink.out")"
fi
sb_oracle_check "oracle passes after rejecting a differing-symlink claim" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# claim by non-base package
root="$SB_TMP/claim-nonbase"
fresh_g1 "$root"
mkdir -p "$root/usr/bin"
printf 'exact\n' > "$root/usr/bin/claimfile"
chmod 0755 "$root/usr/bin/claimfile"
rc=0
sb_spm --root "$root" install "$SB_TMP/pkgs/claim_nonbase.spm.tar.xz" \
    > "$SB_TMP/claim-nonbase.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF "already exists on disk but is unowned" "$SB_TMP/claim-nonbase.out" && \
   [ "$(cat "$root/usr/bin/claimfile")" = "exact" ] && \
   [ ! -d "$root/var/lib/spm/installed/claimer" ]; then
    sb_ok "base=false package cannot claim an unowned pre-existing file"
else
    sb_bad "base=false package cannot claim an unowned pre-existing file" \
        "rc=$rc out=$(tail -3 "$SB_TMP/claim-nonbase.out")"
fi
sb_oracle_check "oracle passes after rejecting a non-base claim" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# -----------------------------------------------------------------------------
# 2. Signed index / repository corruption
# -----------------------------------------------------------------------------
section "2. Signed index and repository corruption"
sb_setup_minisign "$SB_TMP/minisign-bin"
minisign -G -W -p "$SB_TMP/test.pub" -s "$SB_TMP/test.key" >/dev/null 2>&1 || {
    echo "cannot generate throwaway minisign key" >&2
    exit 1
}
REPO_OUT="$SB_TMP/repo-out"
PUBLISH="$SANE_BASE_REPO_ROOT/scripts/publish-repo.sh"
FETCH="$SANE_BASE_REPO_ROOT/scripts/fetch-repo.sh"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen1" --out "$REPO_OUT" \
    --manifest "$SB_FIXTURE/manifests/gen1.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/pub1.out" 2>&1 || {
    echo "publish G1 failed: $(tail -3 "$SB_TMP/pub1.out")" >&2
    exit 1
}
cp "$REPO_OUT/index.json" "$SB_TMP/index1.json"
cp "$REPO_OUT/index.json.sig" "$SB_TMP/index1.json.sig"
bash "$PUBLISH" --packages "$SB_FIXTURE/gen2" --out "$REPO_OUT" \
    --manifest "$SB_FIXTURE/manifests/gen2.manifest" \
    --key "$SB_TMP/test.key" --pubkey "$SB_TMP/test.pub" > "$SB_TMP/pub2.out" 2>&1 || {
    echo "publish G2 failed: $(tail -3 "$SB_TMP/pub2.out")" >&2
    exit 1
}
cp "$REPO_OUT/index.json" "$SB_TMP/index2.json"
cp "$REPO_OUT/index.json.sig" "$SB_TMP/index2.json.sig"

WWW="$SB_TMP/www"
rm -rf "$WWW"; mkdir -p "$WWW/packages"
cp "$SB_FIXTURE/gen2"/*.spm.tar.xz "$WWW/packages/"
cp "$SB_TMP/index2.json" "$WWW/index.json"
cp "$SB_TMP/index2.json.sig" "$WWW/index.json.sig"
sb_make_spm_wrapper "$SB_TMP/bin"
REPO_PATH="$SB_TMP/bin:$PATH"

REPO_PORT_FILE="$SB_TMP/corrupt-server.port"
rm -f "$REPO_PORT_FILE"
python3 - "$WWW" "$REPO_PORT_FILE" <<'PYEOF' &
import http.server, sys, socketserver
root, port_file = sys.argv[1], sys.argv[2]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=root, **kw)
    def log_message(self, fmt, *a):
        pass
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
srv = S(("127.0.0.1", 0), H)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]) + "\n")
srv.serve_forever()
PYEOF
SERVER_PID=$!
i=0
while [ ! -s "$REPO_PORT_FILE" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
REPO_PORT="$(cat "$REPO_PORT_FILE" 2>/dev/null || true)"
REPO_URL="http://127.0.0.1:$REPO_PORT"

run_fetch() {
    local root="$1" state="$2"
    shift 2
    env SANE_BASE_TARGET_ROOT="$root" PATH="$REPO_PATH" SPM_REPO_STATE_DIR="$state" \
        sh "$FETCH" -r "$REPO_URL" -k "$SB_TMP/test.pub" --insecure "$@"
}

# Serve index2 unchanged: successful baseline G1 -> G2 via repo.
root_ok="$SB_TMP/repo-ok"
fresh_g1 "$root_ok"
rc=0
run_fetch "$root_ok" "$SB_TMP/state-ok" --install sane-base > "$SB_TMP/repo-ok.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$root_ok/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "baseline fetch + install of G2 from the signed index succeeds"
else
    sb_bad "baseline fetch + install of G2 from the signed index succeeds" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-ok.out")"
fi
sb_oracle_check "oracle passes after baseline repo-driven G2 install" \
    "$root_ok" --expect-generation 2 --expect-world sane-base --expect-plan none

# Bad signature: the signature of a different index (or any unverifiable sig)
# is rejected before any state change. Copying index1's signature over index2's
# invalidates it for both real minisign and the test shim.
rm -rf "$SB_TMP/state-badsig"
cp "$SB_TMP/index2.json" "$WWW/index.json"
cp "$SB_TMP/index1.json.sig" "$WWW/index.json.sig"
root="$SB_TMP/repo-badsig"
fresh_g1 "$root"
rc=0
run_fetch "$root" "$SB_TMP/state-badsig" --install sane-base \
    > "$SB_TMP/repo-badsig.out" 2>&1 || rc=$?
good_retry_rc=0
cp "$SB_TMP/index2.json.sig" "$WWW/index.json.sig"
if [ "$rc" -ne 0 ] && grep -qF 'signature verification FAILED' "$SB_TMP/repo-badsig.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ -z "$(ls -A "$SB_TMP/state-badsig" 2>/dev/null)" ]; then
    sb_ok "tampered index signature is rejected before writing replay state"
else
    sb_bad "tampered index signature is rejected before writing replay state" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-badsig.out") state=$(ls -A "$SB_TMP/state-badsig" 2>/dev/null | tr '\n' ' ')"
fi
run_fetch "$root" "$SB_TMP/state-badsig" --install sane-base \
    > "$SB_TMP/repo-badsig-ok.out" 2>&1 || good_retry_rc=$?
if [ "$good_retry_rc" -eq 0 ] && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "retry after bad signature with the good index succeeds"
else
    sb_bad "retry after bad signature with the good index succeeds" \
        "rc=$good_retry_rc out=$(tail -5 "$SB_TMP/repo-badsig-ok.out")"
fi
sb_oracle_check "oracle passes after bad-signature retry" \
    "$root" --expect-generation 2 --expect-world sane-base --expect-plan none

# Index replay against a state already at epoch 2 / generation 2.
cp "$SB_TMP/index1.json" "$WWW/index.json"
cp "$SB_TMP/index1.json.sig" "$WWW/index.json.sig"
rc=0
run_fetch "$root_ok" "$SB_TMP/state-ok" --install sane-base \
    > "$SB_TMP/repo-replay.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'possible rollback' "$SB_TMP/repo-replay.out" && \
   [ "$(cat "$root_ok/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "replay of an older signed index is rejected"
else
    sb_bad "replay of an older signed index is rejected" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-replay.out")"
fi

# Helper to write a modified signed index and sign it with the throwaway key.
sign_variant() {
    local mode="$1"
    python3 - "$SB_TMP/index2.json" "$WWW/index.json" "$mode" <<'PYEOF'
import pathlib, sys
src, dst, mode = sys.argv[1], sys.argv[2], sys.argv[3]
lines = pathlib.Path(src).read_text().splitlines(keepends=True)
out = []
for ln in lines:
    if mode == "epoch-down" and ln.startswith('"epoch":'):
        ln = '"epoch":1,\n'
    elif mode == "epoch-up" and ln.startswith('"epoch":'):
        ln = '"epoch":3,\n'
    elif mode == "missing-pin" and ln.startswith('{"name":"sane-base"'):
        ln = ln.replace("core-a=2-1", "core-a=9-1", 1)
    elif mode == "meta-mismatch":
        if ln.startswith('{"name":"core-a"'):
            ln = ln.replace('"version":"2"', '"version":"9"', 1)
        if ln.startswith('{"name":"sane-base"'):
            ln = ln.replace("core-a=2-1", "core-a=9-1", 1)
    elif mode == "plain-depends":
        if ln.startswith('{"name":"core-a"'):
            ln = ln.replace('"depends":"libx>=2-1"', '"depends":"libx"', 1)
    out.append(ln)
pathlib.Path(dst).write_text("".join(out))
PYEOF
    minisign -S -s "$SB_TMP/test.key" -p "$SB_TMP/test.pub" \
        -m "$WWW/index.json" -x "$WWW/index.json.sig" >/dev/null 2>&1 || {
        echo "cannot sign index variant" >&2
        return 1
    }
}

# Epoch/generation pair mismatch: epoch lower than seen while generation equal.
sign_variant epoch-down
rc=0
run_fetch "$root_ok" "$SB_TMP/state-ok" --install sane-base \
    > "$SB_TMP/repo-epoch-down.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'possible rollback' "$SB_TMP/repo-epoch-down.out" && \
   [ "$(cat "$root_ok/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "index with a decreased epoch (not a valid epoch/generation pair) is rejected"
else
    sb_bad "index with a decreased epoch (not a valid epoch/generation pair) is rejected" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-epoch-down.out")"
fi

# Same generation with a different epoch/content is rejected.
sign_variant epoch-up
rc=0
run_fetch "$root_ok" "$SB_TMP/state-ok" --install sane-base \
    > "$SB_TMP/repo-epoch-up.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'already seen with different' "$SB_TMP/repo-epoch-up.out" && \
   [ "$(cat "$root_ok/var/lib/spm/installed/sane-base/version")" = "2-1" ]; then
    sb_ok "index reusing the seen generation with a different epoch/content is rejected"
else
    sb_bad "index reusing the seen generation with a different epoch/content is rejected" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-epoch-up.out")"
fi
sb_oracle_check "oracle passes after rejected epoch/generation mismatch indexes" \
    "$root_ok" --expect-generation 2 --expect-world sane-base --expect-plan none

# Exact pin in sane-base depends pointing at a version absent from the index.
sign_variant missing-pin
root="$SB_TMP/repo-missing-pin"
fresh_g1 "$root"
rc=0
run_fetch "$root" "$SB_TMP/state-missing-pin" --install sane-base \
    > "$SB_TMP/repo-missing-pin.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'constraint not satisfied' "$SB_TMP/repo-missing-pin.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$root/var/lib/spm/plan" ]; then
    sb_ok "index with an exact pin missing from the package set is rejected before download"
else
    sb_bad "index with an exact pin missing from the package set is rejected before download" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-missing-pin.out")"
fi
sb_oracle_check "oracle passes after rejecting a missing exact pin index" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# Archive metadata differs from the signed index entry.
sign_variant meta-mismatch
root="$SB_TMP/repo-meta-mismatch"
fresh_g1 "$root"
rc=0
run_fetch "$root" "$SB_TMP/state-meta-mismatch" --install sane-base \
    > "$SB_TMP/repo-meta-mismatch.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF 'archive metadata does not match signed index for core-a' "$SB_TMP/repo-meta-mismatch.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$root/var/lib/spm/plan" ]; then
    sb_ok "archive metadata differing from the signed index is rejected before install"
else
    sb_bad "archive metadata differing from the signed index is rejected before install" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-meta-mismatch.out")"
fi
sb_oracle_check "oracle passes after rejecting archive/index metadata mismatch" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

# Index depends loses its version constraint and becomes a plain name.
sign_variant plain-depends
root="$SB_TMP/repo-plain-depends"
fresh_g1 "$root"
rc=0
run_fetch "$root" "$SB_TMP/state-plain-depends" --install sane-base \
    > "$SB_TMP/repo-plain-depends.out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && \
   grep -qF 'archive dependency metadata does not match signed index for core-a' "$SB_TMP/repo-plain-depends.out" && \
   [ "$(cat "$root/var/lib/spm/installed/sane-base/version")" = "1-1" ] && \
   [ ! -d "$root/var/lib/spm/plan" ]; then
    sb_ok "index depends that lost its constraint and became a plain name is rejected before install"
else
    sb_bad "index depends that lost its constraint and became a plain name is rejected before install" \
        "rc=$rc out=$(tail -5 "$SB_TMP/repo-plain-depends.out")"
fi
sb_oracle_check "oracle passes after rejecting a plain-name index depends" \
    "$root" --expect-generation 1 --expect-world sane-base --expect-plan none

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# -----------------------------------------------------------------------------
# 3. Corrupted / manually edited plan state
# -----------------------------------------------------------------------------
section "3. Corrupted or manually modified plan state"
plan_tpl="$SB_TMP/plan-template"
fresh_g1 "$plan_tpl"
touch "$plan_tpl/.spm-test-root"
rc=0
SPM_TEST_CRASH_AT=upgrade-after-libx SPM_TEST_CRASH_MODE=kill \
    sh "$SPM_CRASH_BIN" --root "$plan_tpl" upgrade "${g2_archives[@]}" \
    > "$SB_TMP/plan-tpl.out" 2>&1 || rc=$?
if [ "$rc" -eq 137 ] && \
   [ "$(sed -n 's/^phase=//p' "$plan_tpl/var/lib/spm/plan/state")" = "applying" ] && \
   [ "$(cat "$plan_tpl/var/lib/spm/installed/sane-base/version")" = "1-1" ]; then
    sb_ok "plan template prepared with an active mixed-generation plan"
else
    sb_bad "plan template prepared with an active mixed-generation plan" \
        "rc=$rc state=$(cat "$plan_tpl/var/lib/spm/plan/state" 2>/dev/null | tr '\n' ' ')"
fi
sb_oracle_check "oracle accepts the active plan template" \
    "$plan_tpl" --expect-generation 2 --expect-world sane-base --expect-plan active

plan_backup="$SB_TMP/plan-backup"
rm -rf "$plan_backup"
cp -a "$plan_tpl/var/lib/spm/plan" "$plan_backup"

plan_tamper() {
    local id="$1" mutate="$2" pattern="$3"
    local root="$SB_TMP/plan-$id"
    rm -rf "$root"
    cp -a "$plan_tpl" "$root"
    ( cd "$root" && eval "$mutate" ) || {
        sb_bad "damaged plan ($id): mutation failed" "mutate"
        return
    }
    local rc=0
    sb_spm --root "$root" upgrade --resume > "$SB_TMP/plan-$id.out" 2>&1 || rc=$?
    local detail=""
    [ "$rc" -ne 0 ] || detail="${detail}resume succeeded unexpectedly; "
    grep -qF -- "$pattern" "$SB_TMP/plan-$id.out" || \
        detail="${detail}missing '$pattern'; "
    # No package record may be deleted by a damaged plan.
    for p in added config core-a core-b libx removed-later sane-base; do
        [ -d "$root/var/lib/spm/installed/$p" ] || \
            detail="${detail}package $p disappeared; "
    done
    [ -z "$(find "$root/var/lib/spm/staging" -mindepth 1 -print -quit 2>/dev/null)" ] || \
        detail="${detail}staging leftovers; "
    local exec_out=""
    exec_out="$("$root/usr/bin/core-a" 2>&1 || true)"
    case "$exec_out" in
        "core-a 1-1"|"core-a 2-1") ;;
        *) detail="${detail}core-a executable broken: $exec_out; " ;;
    esac
    if [ -z "$detail" ]; then
        sb_ok "damaged plan ($id) is rejected without deleting packages"
    else
        sb_bad "damaged plan ($id) is rejected without deleting packages" \
            "rc=$rc $detail out=$(tail -4 "$SB_TMP/plan-$id.out" | tr '\n' ' ')"
    fi
    # Restoring the original plan must let resume converge and the oracle pass.
    rm -rf "$root/var/lib/spm/plan"
    cp -a "$plan_backup" "$root/var/lib/spm/plan"
    local rc2=0
    sb_spm --root "$root" upgrade --resume > "$SB_TMP/plan-$id-restore.out" 2>&1 || rc2=$?
    if [ "$rc2" -eq 0 ]; then
        local orc=0 orc_out=""
        orc_out="$(sb_oracle "$root" --expect-generation 2 --expect-world sane-base --expect-plan none 2>&1)" || orc=$?
        if [ "$orc" -eq 0 ]; then
            sb_ok "damaged plan ($id): restoring the plan and resuming converges with oracle passing"
        else
            sb_bad "damaged plan ($id): restoring the plan and resuming converges with oracle passing" \
                "$(printf '%s\n' "$orc_out" | tail -4 | tr '\n' ' ')"
        fi
    else
        sb_bad "damaged plan ($id): restoring the plan and resuming converges with oracle passing" \
            "resume rc=$rc2 out=$(tail -4 "$SB_TMP/plan-$id-restore.out" | tr '\n' ' ')"
    fi
}

plan_tamper "phase-garbage" \
    "sed -i 's/^phase=.*/phase=garbage/' var/lib/spm/plan/state" \
    "Invalid plan phase 'garbage'"
plan_tamper "target-mismatch" \
    "sed -i 's/^target_sane_base=.*/target_sane_base=3-1/' var/lib/spm/plan/state" \
    "Persisted plan sane-base target mismatch"
plan_tamper "action-sha" \
    "awk -F'\t' -v OFS='\t' '\$2==\"core-a\"{\$8=\"0000000000000000000000000000000000000000000000000000000000000000\"} {print}' var/lib/spm/plan/actions.tsv > var/lib/spm/plan/actions.new && mv var/lib/spm/plan/actions.new var/lib/spm/plan/actions.tsv" \
    "Plan archive hash mismatch for 'core-a'"
plan_tamper "action-keep" \
    "awk -F'\t' -v OFS='\t' '\$2==\"core-a\"{\$1=\"keep\"} {print}' var/lib/spm/plan/actions.tsv > var/lib/spm/plan/actions.new && mv var/lib/spm/plan/actions.new var/lib/spm/plan/actions.tsv" \
    "Plan state changed: 'core-a'"
plan_tamper "action-remove" \
    "awk -F'\t' -v OFS='\t' '\$2==\"core-a\"{\$1=\"remove\"} {print}' var/lib/spm/plan/actions.tsv > var/lib/spm/plan/actions.new && mv var/lib/spm/plan/actions.new var/lib/spm/plan/actions.tsv" \
    "Invalid package action 'remove' for 'core-a' in persisted plan"
plan_tamper "missing-action-row" \
    "awk -F'\t' '\$2!=\"core-a\"' var/lib/spm/plan/actions.tsv > var/lib/spm/plan/actions.new && mv var/lib/spm/plan/actions.new var/lib/spm/plan/actions.tsv" \
    "Plan incomplete: 'core-a' is 1-1/x86_64, expected 2-1/x86_64"
plan_tamper "missing-closure" \
    "rm -f var/lib/spm/plan/target-closure.tsv" \
    "cannot open"
plan_tamper "missing-actions" \
    "rm -f var/lib/spm/plan/actions.tsv" \
    "No persisted upgrade plan found"
plan_tamper "corrupt-archive" \
    "f=\$(awk -F'\t' '\$2==\"core-a\"{print \$10}' var/lib/spm/plan/actions.tsv); printf 'x' >> \"var/lib/spm/plan/\$f\"" \
    "Plan archive hash mismatch for 'core-a'"
plan_tamper "corrupt-manifest" \
    "printf 'x' >> var/lib/spm/plan/meta/core-a.package" \
    "Plan manifest does not match archive bytes for 'core-a'"

sb_summary
