#!/usr/bin/env python3
"""Sane-base generation fixture builder and root consistency oracle.

Subcommands:
  build-fixture --out DIR
      Build the adversarial G1/G2/G3 fixture archives plus spec.json.
  oracle --root DIR --spec FILE --expect-generation N [options]
      Verify that an installed root is internally consistent and matches the
      expected sane-base generation (or is a valid mixed-generation state
      described by an active persisted plan).
  plan-fingerprint --root DIR
      Print a digest of the persisted plan (state, actions, closure, archives)
      so a test can prove the target generation did not silently change.

The fixture is the single source for both the packages and the expectations:
every package carries executables that print their version, symlinks,
directories, a file that moves path between versions, a large file, many
small files and a changed config file.
"""

import argparse
import hashlib
import io
import json
import lzma
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

# ---------------------------------------------------------------------------
# Fixture definitions
# ---------------------------------------------------------------------------

FIXED_MTIME = 1700000000


def sh_exe(name, full):
    return f'#!/bin/sh\necho "{name} {full}"\n'.encode()


def big_file(name, full, size=256 * 1024):
    line_prefix = f"{name} {full} payload line "
    out = bytearray()
    i = 0
    while len(out) < size:
        out += f"{line_prefix}{i:06d}\n".encode()
        i += 1
    return bytes(out[:size])


def macro_pkg(kind, path, value, mode=0o644):
    if kind == "file":
        return ("file", path, mode, value)
    if kind == "symlink":
        return ("symlink", path, value)
    raise ValueError(kind)


def define_packages():
    """Return {name: {full: package definition}} for the whole fixture."""
    pkgs = {}

    def add(name, version, release, depends, files, arch="x86_64",
            ptype="package", base="false", description=None, generation=None):
        full = f"{version}-{release}"
        if description is None:
            description = f"{name} fixture package {full}"
        pkgs.setdefault(name, {})[full] = {
            "name": name,
            "version": version,
            "release": release,
            "full": full,
            "epoch": "0",
            "arch": arch,
            "type": ptype,
            "base": base,
            "depends": list(depends),
            "description": description,
            "generation": generation,
            "files": files,
        }

    # ---- libx: big file, symlink, obsolete file removed in G2 -----------
    add("libx", "1", "1", [],
        [
            macro_pkg("file", "usr/bin/libx", sh_exe("libx", "1-1"), 0o755),
            macro_pkg("file", "usr/lib/libx.so.1", big_file("libx", "1-1"), 0o644),
            macro_pkg("symlink", "usr/lib/libx.so", "libx.so.1"),
            macro_pkg("file", "usr/share/libx/data.txt", b"libx data 1-1\n"),
            macro_pkg("file", "usr/share/libx/v1-only.txt", b"only in libx 1-1\n"),
        ])
    add("libx", "2", "1", [],
        [
            macro_pkg("file", "usr/bin/libx", sh_exe("libx", "2-1"), 0o755),
            macro_pkg("file", "usr/lib/libx.so.1", big_file("libx", "2-1"), 0o644),
            macro_pkg("symlink", "usr/lib/libx.so", "libx.so.1"),
            macro_pkg("file", "usr/share/libx/data.txt", b"libx data 2-1\n"),
            macro_pkg("file", "usr/share/libx/v2-only.txt", b"only in libx 2-1\n"),
        ])

    # ---- core-a: path moves between versions, config changes, symlink ----
    add("core-a", "1", "1", ["libx>=1-1"],
        [
            macro_pkg("file", "usr/bin/core-a", sh_exe("core-a", "1-1"), 0o755),
            macro_pkg("symlink", "usr/bin/core-a-link", "core-a"),
            macro_pkg("file", "usr/share/core-a/old-layout.txt", b"core-a 1-1 old layout\n"),
            macro_pkg("file", "etc/core-a/core-a.conf", b"core-a=1-1\n"),
        ])
    add("core-a", "2", "1", ["libx>=2-1"],
        [
            macro_pkg("file", "usr/bin/core-a", sh_exe("core-a", "2-1"), 0o755),
            macro_pkg("symlink", "usr/bin/core-a-link", "core-a"),
            macro_pkg("file", "usr/share/core-a/new-layout/data.txt", b"core-a 2-1 new layout\n"),
            macro_pkg("file", "etc/core-a/core-a.conf", b"core-a=2-1\n"),
        ])
    add("core-a", "3", "1", ["libx>=2-1"],
        [
            macro_pkg("file", "usr/bin/core-a", sh_exe("core-a", "3-1"), 0o755),
            macro_pkg("symlink", "usr/bin/core-a-link", "core-a"),
            macro_pkg("file", "usr/share/core-a/new-layout/data.txt", b"core-a 3-1 new layout\n"),
            macro_pkg("file", "etc/core-a/core-a.conf", b"core-a=3-1\n"),
        ])
    # Mismatched adoption fixture: an older version not shipped by any generation.
    add("core-a", "0.9", "1", ["libx>=1-1"],
        [
            macro_pkg("file", "usr/bin/core-a", sh_exe("core-a", "0.9-1"), 0o755),
            macro_pkg("symlink", "usr/bin/core-a-link", "core-a"),
            macro_pkg("file", "usr/share/core-a/old-layout.txt", b"core-a 0.9-1 old layout\n"),
            macro_pkg("file", "etc/core-a/core-a.conf", b"core-a=0.9-1\n"),
        ])

    # ---- core-b: stable across every generation, many small files --------
    core_b_files = [
        macro_pkg("file", "usr/bin/core-b", sh_exe("core-b", "1-1"), 0o755),
        macro_pkg("symlink", "usr/share/core-b/current", "fragments"),
    ]
    for i in range(128):
        core_b_files.append(macro_pkg(
            "file", f"usr/share/core-b/fragments/f{i:03d}.txt",
            f"core-b fragment {i:03d}\n".encode()))
    add("core-b", "1", "1", [], core_b_files)

    # ---- removed-later: present in G1, removed in G2, returns in G3 -----
    add("removed-later", "1", "1", [],
        [
            macro_pkg("file", "usr/bin/removed-later", sh_exe("removed-later", "1-1"), 0o755),
            macro_pkg("symlink", "usr/bin/removed-later-link", "removed-later"),
            macro_pkg("file", "usr/share/removed-later/data.txt", b"removed-later 1-1\n"),
        ])
    add("removed-later", "2", "1", [],
        [
            macro_pkg("file", "usr/bin/removed-later", sh_exe("removed-later", "2-1"), 0o755),
            macro_pkg("symlink", "usr/bin/removed-later-link", "removed-later"),
            macro_pkg("file", "usr/share/removed-later/data.txt", b"removed-later 2-1\n"),
            macro_pkg("file", "usr/share/removed-later/v2.txt", b"removed-later 2-1 extra\n"),
        ])

    # ---- added: absent in G1, added in G2, updated in G3 ----------------
    add("added", "1", "1", [],
        [
            macro_pkg("file", "usr/bin/added", sh_exe("added", "1-1"), 0o755),
            macro_pkg("symlink", "usr/bin/added-link", "added"),
            macro_pkg("file", "usr/share/added/notes.txt", b"added notes 1-1\n"),
        ])
    add("added", "2", "1", [],
        [
            macro_pkg("file", "usr/bin/added", sh_exe("added", "2-1"), 0o755),
            macro_pkg("symlink", "usr/bin/added-link", "added"),
            macro_pkg("file", "usr/share/added/notes.txt", b"added notes 2-1\n"),
            macro_pkg("file", "usr/share/added/v2.txt", b"added v2 only in 2-1\n"),
        ])

    # ---- config: config package whose config changes every generation ----
    for gen in (1, 2, 3):
        full = f"{gen}-1"
        cfg_files = [
            macro_pkg("file", "etc/sane/config.conf", f"sane-config={gen}\n".encode()),
            macro_pkg("symlink", "etc/sane/config.link", "config.conf"),
            macro_pkg("file", "usr/bin/sane-config", sh_exe("config", full), 0o755),
            macro_pkg("file", "usr/share/config/README", f"config package version {gen}\n".encode()),
        ]
        for i in range(16):
            cfg_files.append(macro_pkg(
                "file", f"usr/share/config/defaults/d{i:02d}.conf",
                f"default[{i:02d}]={gen}\n".encode()))
        add("config", str(gen), "1", [], cfg_files)

    # ---- non-base user packages depending on members ---------------------
    add("user-libx", "1", "1", ["libx>=1-1"],
        [
            macro_pkg("file", "usr/bin/user-libx", sh_exe("user-libx", "1-1"), 0o755),
            macro_pkg("file", "usr/share/user-libx/info.txt", b"user-libx depends on libx\n"),
        ])
    add("user-removed", "1", "1", ["removed-later>=1-1"],
        [
            macro_pkg("file", "usr/bin/user-removed", sh_exe("user-removed", "1-1"), 0o755),
            macro_pkg("file", "usr/share/user-removed/info.txt", b"user-removed depends on removed-later\n"),
        ])

    # ---- sane-base meta packages ----------------------------------------
    generations = {
        "1": {
            "core-a": "1-1", "core-b": "1-1", "libx": "1-1",
            "removed-later": "1-1", "config": "1-1",
        },
        "2": {
            "core-a": "2-1", "core-b": "1-1", "libx": "2-1",
            "added": "1-1", "config": "2-1",
        },
        "3": {
            "core-a": "3-1", "core-b": "1-1", "libx": "2-1",
            "added": "2-1", "removed-later": "2-1", "config": "3-1",
        },
    }
    for gen_s, members in generations.items():
        pins = [f"{n}={v}" for n, v in sorted(members.items())]
        add("sane-base", gen_s, "1", pins, [],
            ptype="meta", base="true",
            description=f"S.A.N.E sane-base generation {gen_s} exact closure",
            generation=gen_s)

    return pkgs, generations


# ---------------------------------------------------------------------------
# Fixture archive builder
# ---------------------------------------------------------------------------

def tar_dir(tf, path, mode=0o755):
    ti = tarfile.TarInfo(path)
    ti.type = tarfile.DIRTYPE
    ti.mode = mode
    ti.mtime = FIXED_MTIME
    ti.uid = 0
    ti.gid = 0
    ti.uname = ""
    ti.gname = ""
    tf.addfile(ti)


def tar_file(tf, path, mode, data):
    ti = tarfile.TarInfo(path)
    ti.size = len(data)
    ti.mode = mode
    ti.mtime = FIXED_MTIME
    ti.uid = 0
    ti.gid = 0
    ti.uname = ""
    ti.gname = ""
    tf.addfile(ti, io.BytesIO(data))


def tar_symlink(tf, path, target):
    ti = tarfile.TarInfo(path)
    ti.type = tarfile.SYMTYPE
    ti.linkname = target
    ti.mode = 0o777
    ti.mtime = FIXED_MTIME
    ti.uid = 0
    ti.gid = 0
    ti.uname = ""
    ti.gname = ""
    tf.addfile(ti)


def materialize_package(defn, out_dir):
    """Build the .spm.tar.xz archive for one package definition.

    Returns the spec entry describing the package and its files.
    """
    name = defn["name"]
    full = defn["full"]
    ptype = defn["type"]
    files = defn["files"]

    file_entries = {}
    payload = {}
    dirs = set()
    for item in files:
        kind, path = item[0], item[1]
        parts = path.split("/")
        for i in range(1, len(parts)):
            dirs.add("/".join(parts[:i]) + "/")
        if kind == "file":
            mode, data = item[2], item[3]
            payload[path] = (mode, data)
            file_entries[path] = {
                "type": "file",
                "mode": f"{mode:o}",
                "sha256": hashlib.sha256(data).hexdigest(),
                "size": len(data),
            }
        elif kind == "symlink":
            target = item[2]
            file_entries[path] = {"type": "symlink", "target": target}
        else:
            raise ValueError(kind)

    if ptype == "meta":
        assert not dirs and not file_entries, f"meta package {name} must have empty payload"
    manifest_entries = sorted(list(dirs) + list(file_entries))

    files_txt = "".join(e + "\n" for e in manifest_entries)
    sha_lines = []
    for path in sorted(file_entries):
        fe = file_entries[path]
        if fe["type"] == "file":
            sha_lines.append(f"{fe['sha256']}  {path}\n")
    sha_txt = "".join(sha_lines)
    depends_txt = "".join(d + "\n" for d in defn["depends"])

    pkg_lines = [
        f"name={name}",
        f"version={defn['version']}",
        f"release={defn['release']}",
        f"arch={defn['arch']}",
        f"description={defn['description']}",
        f"type={ptype}",
    ]
    if defn["generation"] is not None:
        pkg_lines.append(f"generation={defn['generation']}")
    if defn["depends"]:
        pkg_lines.append("dependencies=" + ",".join(defn["depends"]))
    pkg_lines.append(f"base={defn['base']}")
    pkg_txt = "\n".join(pkg_lines) + "\n"

    manifest_txt = None
    if name == "sane-base":
        mlines = [f"generation={defn['generation']}", "arch=x86_64", ""]
        for pin in defn["depends"]:
            mname, mver = pin.split("=", 1)
            mlines.append(f"member|{mname}|{mver}|runtime|{mname} fixture member")
        manifest_txt = "\n".join(mlines) + "\n"

    archive_name = f"{name}-{defn['version']}-{defn['release']}-{defn['arch']}.spm.tar.xz"
    out_path = os.path.join(out_dir, archive_name)
    buf = io.BytesIO()
    with lzma.open(buf, "wb", preset=6) as xz:
        with tarfile.open(fileobj=xz, mode="w", format=tarfile.GNU_FORMAT) as tf:
            tar_file(tf, "./.META/package", 0o644, pkg_txt.encode())
            tar_file(tf, "./.META/files", 0o644, files_txt.encode())
            tar_file(tf, "./.META/depends", 0o644, depends_txt.encode())
            tar_file(tf, "./.META/sha256", 0o644, sha_txt.encode())
            if manifest_txt is not None:
                tar_file(tf, "./.META/manifest", 0o644, manifest_txt.encode())
                tar_file(tf, "./.META/manifest.sha256", 0o644,
                         (hashlib.sha256(manifest_txt.encode()).hexdigest() + "\n").encode())
            tar_dir(tf, "./x", 0o755)
            for d in sorted(dirs):
                tar_dir(tf, "./x/" + d.rstrip("/"), 0o755)
            for path in sorted(file_entries):
                fe = file_entries[path]
                if fe["type"] == "file":
                    mode, data = payload[path]
                    tar_file(tf, "./x/" + path, mode, data)
                else:
                    tar_symlink(tf, "./x/" + path, fe["target"])
    with open(out_path, "wb") as f:
        f.write(buf.getvalue())

    executables = []
    for path in sorted(file_entries):
        fe = file_entries[path]
        if fe["type"] == "file" and path.startswith("usr/bin/") and fe["mode"] == "755":
            executables.append(path)

    entry = {
        "name": name,
        "version": defn["version"],
        "release": defn["release"],
        "full": full,
        "epoch": "0",
        "arch": defn["arch"],
        "type": ptype,
        "base": defn["base"],
        "depends": list(defn["depends"]),
        "description": defn["description"],
        "generation": defn["generation"],
        "archive": archive_name,
        "archive_sha256": hashlib.sha256(buf.getvalue()).hexdigest(),
        "files": dict(sorted(file_entries.items())),
        "dirs": sorted(dirs),
        "executables": executables,
    }
    if manifest_txt is not None:
        entry["manifest"] = manifest_txt
    return archive_name, entry


def build_fixture(out_dir):
    pkgs, generations = define_packages()
    if os.path.exists(out_dir):
        if not os.path.isdir(out_dir):
            sys.exit(f"build-fixture: {out_dir} exists and is not a directory")
    os.makedirs(out_dir, exist_ok=True)
    for sub in ("gen1", "gen2", "gen3", "extra", "manifests"):
        d = os.path.join(out_dir, sub)
        if os.path.isdir(d):
            for fn in os.listdir(d):
                os.remove(os.path.join(d, fn))
        os.makedirs(d, exist_ok=True)

    spec = {
        "fixture_version": 1,
        "generations": {},
        "packages": {},
    }
    archive_cache = {}
    for name in sorted(pkgs):
        spec["packages"][name] = {}
        for full in sorted(pkgs[name]):
            defn = pkgs[name][full]
            # Cache identical package builds (e.g. core-b 1-1 in every gen).
            key = (name, full)
            if key not in archive_cache:
                archive_cache[key] = materialize_package(defn, os.path.join(out_dir, "extra"))
            archive_name, entry = archive_cache[key]
            spec["packages"][name][full] = entry

    for gen_s in sorted(generations, key=int):
        members = generations[gen_s]
        gen_dir = os.path.join(out_dir, f"gen{gen_s}")
        archives = []
        for name in sorted(members):
            full = members[name]
            entry = spec["packages"][name][full]
            src = os.path.join(out_dir, "extra", entry["archive"])
            dst = os.path.join(gen_dir, entry["archive"])
            shutil.copyfile(src, dst)
            archives.append(entry["archive"])
        sb = spec["packages"]["sane-base"][f"{gen_s}-1"]
        src = os.path.join(out_dir, "extra", sb["archive"])
        dst = os.path.join(gen_dir, sb["archive"])
        shutil.copyfile(src, dst)
        archives.append(sb["archive"])
        manifest_rel = f"manifests/gen{gen_s}.manifest"
        with open(os.path.join(out_dir, manifest_rel), "w") as f:
            f.write(sb["manifest"])
        spec["generations"][gen_s] = {
            "generation": int(gen_s),
            "sane_base": f"{gen_s}-1",
            "members": dict(sorted(members.items())),
            "archives": sorted(archives),
            "manifest": manifest_rel,
        }

    # Remove the shared build staging dir so only generation and extra
    # archives remain; extras are the non-generation packages.
    extra_dir = os.path.join(out_dir, "extra")
    gen_archives = set()
    for gen_s in generations:
        for a in spec["generations"][gen_s]["archives"]:
            gen_archives.add(a)
    for fn in sorted(os.listdir(extra_dir)):
        p = os.path.join(extra_dir, fn)
        # Keep one copy of every package archive that is not part of any gen.
        if fn in gen_archives and os.path.exists(os.path.join(out_dir, "gen1", fn)):
            os.remove(p)
        elif fn in gen_archives:
            # Find a generation that has it.
            for gen_s in sorted(generations, key=int):
                if os.path.exists(os.path.join(out_dir, f"gen{gen_s}", fn)):
                    os.remove(p)
                    break

    with open(os.path.join(out_dir, "spec.json"), "w") as f:
        json.dump(spec, f, indent=1, sort_keys=True)
        f.write("\n")
    return spec


def build_payload_package(out_path, name="bigpkg", version="1.0", release="1",
                           num_files=2000, file_size=64, big_size=0,
                           depends=None, symlinks=None):
    """Build a standalone package with many small files / a big file.

    Used by crash tests (mid-extraction kill) and resource stress tests.
    `symlinks` is a list of (rel_path, target) pairs.
    Returns the number of payload files written.
    """
    depends = depends or []
    symlinks = symlinks or []
    full = f"{version}-{release}"
    payload = {}
    payload[f"usr/bin/{name}"] = (0o755, sh_exe(name, full))
    for i in range(num_files):
        data = f"{name} {full} file {i:05d}\n".encode()
        if file_size > len(data):
            data = data + b"." * (file_size - len(data))
        payload[f"usr/share/{name}/files/f{i:05d}.dat"] = (0o644, data)
    if big_size > 0:
        payload[f"usr/share/{name}/big.bin"] = (0o644, big_file(name, full, big_size))

    dirs = set()
    for p in list(payload) + [p for p, _t in symlinks]:
        parts = p.split("/")
        for i in range(1, len(parts)):
            dirs.add("/".join(parts[:i]) + "/")

    entries = sorted(list(dirs) + list(payload) + [p for p, _t in symlinks])
    files_txt = "".join(e + "\n" for e in entries)
    sha_txt = "".join(
        f"{hashlib.sha256(data).hexdigest()}  {p}\n"
        for p in sorted(payload) for _mode, data in [payload[p]])
    depends_txt = "".join(d + "\n" for d in depends)
    pkg_lines = [
        f"name={name}",
        f"version={version}",
        f"release={release}",
        f"arch=x86_64",
        f"description={name} stress payload package {full}",
        "type=package",
    ]
    if depends:
        pkg_lines.append("dependencies=" + ",".join(depends))
    pkg_lines.append("base=false")
    pkg_txt = "\n".join(pkg_lines) + "\n"

    buf = io.BytesIO()
    with lzma.open(buf, "wb", preset=6) as xz:
        with tarfile.open(fileobj=xz, mode="w", format=tarfile.GNU_FORMAT) as tf:
            tar_file(tf, "./.META/package", 0o644, pkg_txt.encode())
            tar_file(tf, "./.META/files", 0o644, files_txt.encode())
            tar_file(tf, "./.META/depends", 0o644, depends_txt.encode())
            tar_file(tf, "./.META/sha256", 0o644, sha_txt.encode())
            tar_dir(tf, "./x", 0o755)
            for d in sorted(dirs):
                tar_dir(tf, "./x/" + d.rstrip("/"), 0o755)
            for p in sorted(payload):
                mode, data = payload[p]
                tar_file(tf, "./x/" + p, mode, data)
            for p, target in sorted(symlinks):
                tar_symlink(tf, "./x/" + p, target)
    with open(out_path, "wb") as f:
        f.write(buf.getvalue())
    return len(payload) + len(symlinks)


# ---------------------------------------------------------------------------
# Oracle
# ---------------------------------------------------------------------------

ALLOWED_DB_ENTRIES = {
    "installed", "rdeps", "staging", "providers", "world", "spm.lock",
    "plan", "reboot-required",
}
ALLOWED_INSTALLED_ENTRIES = {"package", "files.list", "sha256", "depends", "version"}
ALLOWED_PLAN_ENTRIES = {
    "state", "actions.tsv", "target-closure.tsv", "removed.tsv",
    "archives", "meta",
}
PLAN_PHASES = {"planned", "applying", "sane-base-recorded", "done"}
SHA_LINE_RE = re.compile(r"^([0-9a-f]{64})  (.+)$")


class Oracle:
    def __init__(self, args):
        self.args = args
        self.root = os.path.abspath(args.root)
        self.db = os.path.join(self.root, "var/lib/spm")
        self.installed_dir = os.path.join(self.db, "installed")
        self.errors = []
        self.notes = []
        self.checks = 0
        with open(args.spec) as f:
            self.spec = json.load(f)
        self.helper_bin = args.resolve_helper
        self.installed = {}
        self.plan = None
        self.plan_active = False
        self.expected_generation = args.expect_generation
        if args.expect_world is None:
            self.expected_world = {"sane-base"}
        elif args.expect_world == "" or args.expect_world == "none":
            self.expected_world = set()
        else:
            self.expected_world = {w for w in args.expect_world.split(",") if w}

    # -- reporting ---------------------------------------------------------
    def fail(self, check, detail=""):
        msg = f"{check}: {detail}" if detail else check
        self.errors.append(msg)
        print(f"[ORACLE-FAIL] {msg}")

    def check(self, cond, check, detail=""):
        self.checks += 1
        if not cond:
            self.fail(check, detail)
        return cond

    # -- helpers -----------------------------------------------------------
    def helper(self, *args):
        return subprocess.run(
            [self.helper_bin, *args], capture_output=True, text=True)

    def spec_pkg(self, name, full):
        return self.spec["packages"].get(name, {}).get(full)

    def gen_spec(self, gen):
        return self.spec["generations"].get(str(gen))

    def installed_names(self):
        return sorted(self.installed)

    # -- 1. DB layout and cleanliness --------------------------------------
    def check_db_layout(self):
        self.check(os.path.isdir(self.root), "root exists", self.root)
        self.check(os.path.isdir(self.db) and not os.path.islink(self.db),
                   "db directory is a real directory", self.db)
        for entry in ("installed", "rdeps", "staging"):
            p = os.path.join(self.db, entry)
            self.check(os.path.isdir(p) and not os.path.islink(p),
                       f"db/{entry} is a real directory", p)
        for entry in ("providers", "world", "spm.lock"):
            p = os.path.join(self.db, entry)
            self.check(os.path.isfile(p) and not os.path.islink(p),
                       f"db/{entry} is a regular file", p)
        if os.path.isdir(self.db):
            unexpected = sorted(set(os.listdir(self.db)) - ALLOWED_DB_ENTRIES)
            self.check(not unexpected, "no temp/stray entries in db directory",
                       ",".join(unexpected))
        staging = os.path.join(self.db, "staging")
        if os.path.isdir(staging):
            left = sorted(os.listdir(staging))
            self.check(not left, "staging is empty after transaction/recovery",
                       ",".join(left))
        lock = os.path.join(self.db, "spm.lock")
        if os.path.isfile(lock):
            p = subprocess.run(["flock", "-n", lock, "true"],
                                capture_output=True, text=True)
            self.check(p.returncode == 0, "spm.lock is not held (no stale lock)",
                       p.stderr.strip())
        if self.args.check_host_tmp:
            ht = self.args.check_host_tmp
            if os.path.isdir(ht):
                left = sorted(os.listdir(ht))
                self.check(not left, "host temp directory has no leftovers",
                           ",".join(left))
            else:
                self.fail("host temp directory missing", ht)
        if self.args.forbid_plan and os.path.isdir(os.path.join(self.db, "plan")):
            self.fail("plan directory must not exist", os.path.join(self.db, "plan"))
        if self.args.expect_plan == "none":
            self.check(not os.path.exists(os.path.join(self.db, "plan")),
                       "no active plan directory expected", os.path.join(self.db, "plan"))
        if self.args.expect_plan == "active":
            self.check(os.path.isfile(os.path.join(self.db, "plan", "state")),
                       "active plan state exists", os.path.join(self.db, "plan/state"))

    # -- 2. installed records ---------------------------------------------
    def load_installed(self):
        if not os.path.isdir(self.installed_dir):
            self.fail("installed directory missing", self.installed_dir)
            return
        for name in sorted(os.listdir(self.installed_dir)):
            pdir = os.path.join(self.installed_dir, name)
            if not os.path.isdir(pdir) or os.path.islink(pdir):
                self.fail("installed entry is not a real directory", pdir)
                continue
            unexpected = sorted(set(os.listdir(pdir)) - ALLOWED_INSTALLED_ENTRIES)
            self.check(not unexpected, f"installed/{name} has only known record files",
                       ",".join(unexpected))
            missing = sorted(ALLOWED_INSTALLED_ENTRIES - set(os.listdir(pdir)))
            self.check(not missing, f"installed/{name} record is complete",
                       "missing=" + ",".join(missing))
            rec = {"name": name, "dir": pdir}
            pkg_file = os.path.join(pdir, "package")
            if not os.path.isfile(pkg_file) or os.path.islink(pkg_file):
                self.fail("installed record package file missing", pkg_file)
                rec["package"] = {}
            else:
                fields = {}
                with open(pkg_file) as f:
                    for line in f:
                        line = line.rstrip("\n")
                        if "=" not in line:
                            continue
                        k, v = line.split("=", 1)
                        fields.setdefault(k, v)
                rec["package"] = fields
                self.check(fields.get("name") == name,
                           f"installed/{name}/package name matches directory",
                           f"got {fields.get('name')!r}")
                self.check(bool(fields.get("version")),
                           f"installed/{name}/package has version")
                self.check(bool(fields.get("arch")),
                           f"installed/{name}/package has arch")
                if self.helper_bin:
                    ph = self.helper("validate-manifest", pkg_file)
                    self.check(ph.returncode == 0,
                               f"installed/{name}/package validates with spm-resolve",
                               ph.stderr.strip())
            vfile = os.path.join(pdir, "version")
            rec["full"] = None
            if os.path.isfile(vfile):
                with open(vfile) as f:
                    rec["full"] = f.read().strip()
                self.check(bool(rec["full"]),
                           f"installed/{name}/version is non-empty")
            if rec.get("full") and rec.get("package"):
                fields = rec["package"]
                epoch = fields.get("epoch", "") or ""
                hargs = ["package-identity", fields.get("version", ""),
                         fields.get("release", "1") or "1"]
                if epoch:
                    hargs.append(epoch)
                pr = self.helper(*hargs)
                if pr.returncode == 0:
                    ident_full = pr.stdout.strip().split("\t")[-1]
                    self.check(ident_full == rec["full"],
                               f"installed/{name}/version matches package identity",
                               f"version file={rec['full']} identity={ident_full}")
                else:
                    self.fail(f"installed/{name}/version cannot be derived",
                              pr.stderr.strip())
            files_file = os.path.join(pdir, "files.list")
            rec["files"] = []
            if os.path.isfile(files_file):
                with open(files_file) as f:
                    rec["files"] = [ln.rstrip("\n") for ln in f if ln.strip() != ""]
                self.check(rec["files"] == sorted(rec["files"]),
                           f"installed/{name}/files.list is sorted")
                self.check(len(rec["files"]) == len(set(rec["files"])),
                           f"installed/{name}/files.list has no duplicates")
            else:
                self.fail(f"installed/{name}/files.list missing", files_file)
            sha_file = os.path.join(pdir, "sha256")
            rec["sha"] = {}
            if os.path.isfile(sha_file):
                bad_sha = []
                with open(sha_file) as f:
                    for ln in f:
                        ln = ln.rstrip("\n")
                        if ln == "":
                            continue
                        m = SHA_LINE_RE.match(ln)
                        if not m:
                            bad_sha.append(ln)
                            continue
                        if m.group(2) in rec["sha"]:
                            self.fail(f"installed/{name}/sha256 duplicate entry", m.group(2))
                        rec["sha"][m.group(2)] = m.group(1)
                self.check(not bad_sha,
                           f"installed/{name}/sha256 lines are well-formed",
                           "; ".join(bad_sha[:3]))
            else:
                self.fail(f"installed/{name}/sha256 missing", sha_file)
            dep_file = os.path.join(pdir, "depends")
            rec["depends"] = []
            if os.path.isfile(dep_file):
                with open(dep_file) as f:
                    rec["depends"] = [ln.rstrip("\n") for ln in f if ln.strip() != ""]
                if self.helper_bin:
                    pn = self.helper("normalize-dependencies", dep_file)
                    if pn.returncode == 0:
                        canon = [ln for ln in pn.stdout.splitlines() if ln]
                        self.check(canon == rec["depends"],
                                   f"installed/{name}/depends is canonical")
            self.installed[name] = rec

    # -- 3. files on disk, types, modes, hashes ---------------------------
    def check_files_on_disk(self):
        owned_files = {}  # path -> pkg
        for name, rec in sorted(self.installed.items()):
            spec = self.spec_pkg(name, rec.get("full") or "")
            spec_files = None
            if spec is not None:
                spec_files = {}
                for p, fe in spec["files"].items():
                    spec_files[p] = fe
                for d in spec.get("dirs", []):
                    spec_files[d.rstrip("/")] = {"type": "dir"}
            reg_files_in_db = set()
            for entry in rec["files"]:
                is_dir = entry.endswith("/")
                clean = entry[:-1] if is_dir else entry
                if not clean.startswith("/") or clean.startswith("//") or "'" in clean:
                    self.check(False, f"installed/{name}/files.list entry is a normalized absolute path", entry)
                    continue
                parts = clean.split("/")
                if ".." in parts or "." in parts or "" in parts[1:]:
                    self.check(False, f"installed/{name}/files.list entry has no dot/traversal components", entry)
                    continue
                if clean == "/var/lib/spm" or clean.startswith("/var/lib/spm/"):
                    self.check(False, f"installed/{name}/files.list entry does not touch spm state", entry)
                disk = self.root + clean
                if not os.path.lexists(disk):
                    self.fail(f"owned path missing on disk ({name})", entry)
                    continue
                st = os.lstat(disk)
                rel = clean.lstrip("/")
                if is_dir:
                    if not stat.S_ISDIR(st.st_mode):
                        self.fail(f"owned directory path is not a directory ({name})", entry)
                        continue
                    if spec_files is not None and rel in spec_files:
                        if spec_files[rel]["type"] != "dir":
                            self.fail(f"owned directory path expected non-dir by fixture ({name})", entry)
                    continue
                if clean in owned_files:
                    self.fail("path owned by more than one installed package",
                              f"{entry}: {owned_files[clean]} and {name}")
                owned_files[clean] = name
                if stat.S_ISLNK(st.st_mode):
                    target = os.readlink(disk)
                    if spec_files is not None:
                        if rel not in spec_files:
                            self.fail(f"installed file not in fixture spec ({name})", entry)
                        elif spec_files[rel]["type"] != "symlink":
                            self.fail(f"expected regular file but disk has symlink ({name})", entry)
                        elif target != spec_files[rel]["target"]:
                            self.fail(f"symlink target mismatch ({name})",
                                      f"{entry}: expected {spec_files[rel]['target']!r} got {target!r}")
                    if rel in rec["sha"]:
                        self.fail(f"symlink must not be listed in sha256 ({name})", entry)
                elif stat.S_ISREG(st.st_mode):
                    reg_files_in_db.add(rel)
                    mode = stat.S_IMODE(st.st_mode)
                    if spec_files is not None:
                        if rel not in spec_files:
                            self.fail(f"installed file not in fixture spec ({name})", entry)
                        elif spec_files[rel]["type"] != "file":
                            self.fail(f"expected symlink but disk has regular file ({name})", entry)
                        else:
                            exp_mode = int(spec_files[rel]["mode"], 8)
                            if mode != exp_mode:
                                self.fail(f"mode mismatch ({name})",
                                          f"{entry}: expected {exp_mode:o} got {mode:o}")
                            exp_sha = spec_files[rel]["sha256"]
                            with open(disk, "rb") as f:
                                got_sha = hashlib.sha256(f.read()).hexdigest()
                            if got_sha != exp_sha:
                                self.fail(f"content hash mismatch vs fixture ({name})",
                                          f"{entry}: expected {exp_sha} got {got_sha}")
                    if rel not in rec["sha"]:
                        self.fail(f"regular file missing from installed sha256 record ({name})", entry)
                    else:
                        with open(disk, "rb") as f:
                            got_sha = hashlib.sha256(f.read()).hexdigest()
                        if got_sha != rec["sha"][rel]:
                            self.fail(f"content hash mismatch vs installed record ({name})",
                                      f"{entry}: record {rec['sha'][rel]} got {got_sha}")
                else:
                    self.fail(f"owned path is not a file, directory or symlink ({name})", entry)
            # sha256 entries must refer to regular files listed in files.list
            for rel in sorted(rec["sha"]):
                if rel not in reg_files_in_db:
                    self.fail(f"sha256 entry has no regular file in files.list ({name})", rel)
            # For fixture packages, files.list must equal the expected payload
            # of the installed version exactly (no stale entries, no missing).
            if spec is not None and spec_files is not None:
                expected = set("/" + p + ("/" if fe["type"] == "dir" else "")
                                for p, fe in spec_files.items())
                actual = set(rec["files"])
                if actual != expected:
                    missing = sorted(expected - actual)
                    extra = sorted(actual - expected)
                    self.fail("files.list does not match fixture payload",
                              f"{name}={rec['full']}: missing={missing[:5]} extra={extra[:5]}")
        self.owned_files = owned_files

    # -- 4. providers ------------------------------------------------------
    def check_providers(self):
        pfile = os.path.join(self.db, "providers")
        if not os.path.isfile(pfile):
            return
        with open(pfile) as f:
            lines = [ln.rstrip("\n") for ln in f if ln.strip() != ""]
        self.check(lines == sorted(lines), "providers is sorted")
        self.check(len(lines) == len(set(lines)), "providers has no duplicate lines")
        owners = {}
        for ln in lines:
            parts = ln.split("\t")
            if len(parts) != 2 or not parts[0].startswith("/") or parts[0].endswith("/"):
                self.fail("providers line is well-formed", ln)
                continue
            path, pkg = parts
            owners.setdefault(path, []).append(pkg)
            if pkg not in self.installed:
                self.fail("providers owner is not an installed package", ln)
        for path, pkgs in sorted(owners.items()):
            self.check(len(pkgs) == 1, "providers path has exactly one owner",
                       f"{path}: {pkgs}")
            pkg = pkgs[0]
            rec = self.installed.get(pkg)
            if rec is not None and path not in rec["files"]:
                self.fail("providers path is not in the owner's files.list",
                          f"{path} -> {pkg}")
        expected = {}
        for name, rec in self.installed.items():
            for entry in rec["files"]:
                if not entry.endswith("/"):
                    expected[entry] = name
        for path in sorted(expected):
            if path not in owners:
                self.fail("owned file missing from providers", f"{path} ({expected[path]})")
        for path in sorted(owners):
            if path not in expected:
                self.fail("providers path is not owned by any installed package", path)

    # -- 5. rdeps rebuild --------------------------------------------------
    def check_rdeps(self):
        rdir = os.path.join(self.db, "rdeps")
        if not os.path.isdir(rdir):
            return
        rebuilt = {}
        for name, rec in self.installed.items():
            if not rec["depends"]:
                continue
            if self.helper_bin:
                with tempfile.NamedTemporaryFile("w", delete=False, suffix=".deps") as tf:
                    tf.write("".join(d + "\n" for d in rec["depends"]))
                    tmppath = tf.name
                try:
                    p = self.helper("dependencies-names", tmppath)
                    if p.returncode != 0:
                        self.fail(f"cannot parse depends for {name}", p.stderr.strip())
                        continue
                    dep_names = [ln for ln in p.stdout.splitlines() if ln]
                finally:
                    os.unlink(tmppath)
            else:
                dep_names = [re.split(r"[<>= ]", d, 1)[0] for d in rec["depends"]]
            for dep in dep_names:
                rebuilt.setdefault(dep, set()).add(name)
        stored = {}
        for fn in sorted(os.listdir(rdir)):
            p = os.path.join(rdir, fn)
            if not os.path.isfile(p) or os.path.islink(p):
                self.fail("rdeps entry is not a regular file", p)
                continue
            with open(p) as f:
                lines = [ln.rstrip("\n") for ln in f if ln.strip() != ""]
            self.check(lines == sorted(set(lines)),
                       f"rdeps/{fn} lines are sorted and unique")
            deps = set()
            for ln in lines:
                parts = ln.split("\t")
                if len(parts) != 2 or parts[0] != fn:
                    self.fail(f"rdeps/{fn} line is well-formed", ln)
                    continue
                deps.add(parts[1])
            if not deps:
                self.fail(f"rdeps/{fn} is empty", p)
            stored[fn] = deps
        for dep in sorted(set(rebuilt) | set(stored)):
            exp = rebuilt.get(dep, set())
            got = stored.get(dep, set())
            if exp != got:
                self.fail("rdeps does not match rebuilt dependency index",
                          f"{dep}: expected {sorted(exp)} got {sorted(got)}")

    # -- 6. persisted plan -------------------------------------------------
    def load_plan(self):
        pdir = os.path.join(self.db, "plan")
        if not os.path.isdir(pdir):
            self.plan = None
            self.plan_active = False
            return
        self.plan = {"dir": pdir, "state": {}, "actions": [],
                      "closure": [], "removed": []}
        unexpected = sorted(set(os.listdir(pdir)) - ALLOWED_PLAN_ENTRIES)
        self.check(not unexpected, "plan directory has only known entries",
                   ",".join(unexpected))
        state_file = os.path.join(pdir, "state")
        if not os.path.isfile(state_file):
            self.fail("plan/state missing", state_file)
            self.plan_active = True
            return
        with open(state_file) as f:
            for line in f:
                line = line.rstrip("\n")
                if "=" in line:
                    k, v = line.split("=", 1)
                    self.plan["state"][k] = v
        st = self.plan["state"]
        for key in ("phase", "source", "old_sane_base", "target_sane_base",
                    "old_sane_generation", "target_sane_generation",
                    "index_epoch", "index_generation", "index_sane_generation",
                    "target_arch", "reboot_required", "created"):
            self.check(key in st, f"plan/state has {key}")
        phase = st.get("phase", "")
        self.check(phase in PLAN_PHASES, "plan/state phase is valid", phase)
        self.plan_active = phase not in ("", "done")
        self.check(st.get("target_sane_generation") == str(self.expected_generation),
                   "plan target generation matches expected generation",
                   f"plan={st.get('target_sane_generation')} expected={self.expected_generation}")
        self.check(st.get("target_sane_base") == f"{self.expected_generation}-1",
                   "plan target sane-base matches expected generation",
                   st.get("target_sane_base", ""))

        actions_file = os.path.join(pdir, "actions.tsv")
        if os.path.isfile(actions_file):
            with open(actions_file) as f:
                for ln in f:
                    ln = ln.rstrip("\n")
                    if not ln:
                        continue
                    cols = ln.split("\t")
                    if len(cols) != 12:
                        self.fail("plan/actions.tsv row has 12 columns", ln)
                        continue
                    self.plan["actions"].append(cols)
            names = [a[1] for a in self.plan["actions"]]
            self.check(len(names) == len(set(names)),
                       "plan/actions.tsv has unique package names")
            self.check(bool(self.plan["actions"]) and names[-1] == "sane-base",
                       "plan/actions.tsv ends with sane-base",
                       names[-1] if names else "empty")
            self.check("sane-base" in names,
                       "plan/actions.tsv contains sane-base")
            for a in self.plan["actions"]:
                action, name, epoch, up, rel, arch, full, sha, old_full, src_rel, mrel, drel = a
                self.check(action in {"install", "upgrade", "downgrade", "keep"},
                           "plan action is valid", f"{name}:{action}")
                self.check(full == f"{up}-{rel}",
                           "plan action version-release is consistent",
                           f"{name}: {full} vs {up}-{rel}")
                archive = os.path.join(pdir, src_rel)
                if not os.path.isfile(archive) or os.path.islink(archive):
                    self.fail("plan action archive missing or symlink",
                              f"{name}: {src_rel}")
                    continue
                with open(archive, "rb") as f:
                    got_sha = hashlib.sha256(f.read()).hexdigest()
                self.check(got_sha == sha, "plan action archive hash matches actions.tsv",
                           f"{name}: expected {sha} got {got_sha}")
                sp = self.spec_pkg(name, full)
                if sp is not None:
                    self.check(sp["archive_sha256"] == sha,
                               "plan target archive hash matches fixture generation",
                               f"{name}={full}: expected {sp['archive_sha256']} plan {sha}")
                manifest = os.path.join(pdir, mrel)
                if not os.path.isfile(manifest):
                    self.fail("plan action manifest missing", f"{name}: {mrel}")
                else:
                    ar_manifest = self._archive_member(archive, "./.META/package")
                    if ar_manifest is None:
                        self.fail("plan archive has .META/package", f"{name}: {src_rel}")
                    else:
                        with open(manifest, "rb") as f:
                            self.check(f.read() == ar_manifest,
                                       "plan manifest matches archive bytes",
                                       f"{name}: {mrel}")
                deps = os.path.join(pdir, drel)
                if not os.path.isfile(deps):
                    self.fail("plan action dependency metadata missing",
                              f"{name}: {drel}")
                else:
                    ar_deps = self._archive_member(archive, "./.META/depends") or b""
                    ar_norm = b"".join(
                        ln + b"\n" for ln in sorted(
                            set(x for x in ar_deps.split(b"\n") if x)))
                    with open(deps, "rb") as f:
                        have = f.read()
                    if have != ar_norm:
                        self.fail("plan dependency metadata matches archive",
                                  f"{name}: {drel}")
            archives_dir = os.path.join(pdir, "archives")
            if os.path.isdir(archives_dir):
                referenced = {a[9] for a in self.plan["actions"]}
                for fn in sorted(os.listdir(archives_dir)):
                    rel = f"archives/{fn}"
                    if rel not in referenced:
                        self.fail("plan archive is not referenced by actions.tsv", rel)
            meta_dir = os.path.join(pdir, "meta")
            if os.path.isdir(meta_dir):
                referenced = set()
                for a in self.plan["actions"]:
                    referenced.add(a[10])
                    referenced.add(a[11])
                for fn in sorted(os.listdir(meta_dir)):
                    rel = f"meta/{fn}"
                    if rel not in referenced:
                        self.fail("plan meta file is not referenced by actions.tsv", rel)

        closure_file = os.path.join(pdir, "target-closure.tsv")
        if os.path.isfile(closure_file):
            with open(closure_file) as f:
                for ln in f:
                    ln = ln.rstrip("\n")
                    if not ln:
                        continue
                    cols = ln.split("\t")
                    if len(cols) != 5:
                        self.fail("plan/target-closure.tsv row has 5 columns", ln)
                        continue
                    self.plan["closure"].append(cols)
            expected_rows = sorted(
                [a[1], a[6], a[5], a[7], a[0]] for a in self.plan["actions"])
            self.check(self.plan["closure"] == expected_rows,
                       "plan target-closure.tsv matches actions.tsv")
        else:
            self.fail("plan/target-closure.tsv missing", closure_file)

        removed_file = os.path.join(pdir, "removed.tsv")
        if os.path.isfile(removed_file):
            with open(removed_file) as f:
                for ln in f:
                    ln = ln.rstrip("\n")
                    if not ln:
                        continue
                    cols = ln.split("\t")
                    if len(cols) != 4:
                        self.fail("plan/removed.tsv row has 4 columns", ln)
                        continue
                    self.check(cols[2] in {"retained", "orphan-candidate"},
                               "plan/removed.tsv classification is valid", ln)
                    self.plan["removed"].append(cols)

    def _archive_member(self, archive, member):
        try:
            with lzma.open(archive, "rb") as xz:
                with tarfile.open(fileobj=xz, mode="r:") as tf:
                    f = tf.extractfile(member)
                    return f.read() if f is not None else None
        except Exception:
            return None

    # -- 7. dependency constraints ----------------------------------------
    def check_constraints(self):
        if not self.helper_bin:
            self.fail("constraint check requires --resolve-helper")
            return
        p = self.helper("broken-packages", self.installed_dir)
        self.check(p.returncode == 0, "spm-resolve broken-packages succeeds",
                   p.stderr.strip())
        broken = []
        for ln in p.stdout.splitlines():
            if not ln:
                continue
            parts = ln.split("\t")
            if len(parts) < 3:
                parts = (ln.split("\t") + ["", "", ""])[:3]
            broken.append((parts[0], parts[1], parts[2]))
        phase = self.plan["state"].get("phase", "") if self.plan else ""
        mixed_allowed = self.plan_active and phase in ("applying", "sane-base-recorded")
        target_names = set()
        target_versions = {}
        old_versions = {}
        if self.plan:
            for row in self.plan.get("closure", []):
                target_names.add(row[0])
                target_versions[row[0]] = row[1]
            old_gen = self.plan["state"].get("old_sane_generation", "")
            old_spec = self.gen_spec(old_gen) if old_gen not in ("", "0") else None
            if old_spec:
                old_versions = dict(old_spec["members"])
                old_versions["sane-base"] = old_spec["sane_base"]
        self.mixed_violations = []
        for pkg, category, detail in broken:
            if not mixed_allowed:
                self.fail("installed dependency constraints are satisfied",
                          f"{pkg}: {category}: {detail}")
                continue
            cur = self.installed.get(pkg, {}).get("full")
            allowed = (pkg == "sane-base" or pkg in target_names)
            allowed = allowed and (
                cur == target_versions.get(pkg) or cur == old_versions.get(pkg))
            allowed = allowed and category not in ("SELF_DEPENDENCY", "ARCH_MISMATCH")
            if allowed:
                self.mixed_violations.append((pkg, category, detail))
            else:
                self.fail("dependency violation is not explained by the active plan",
                          f"{pkg}={cur}: {category}: {detail}")

    # -- 8. world ----------------------------------------------------------
    def check_world(self):
        wfile = os.path.join(self.db, "world")
        if not os.path.isfile(wfile):
            self.fail("world file missing", wfile)
            return
        with open(wfile) as f:
            lines = [ln.rstrip("\n") for ln in f if ln.strip() != ""]
        self.check(lines == sorted(set(lines)), "world is sorted and unique")
        for w in lines:
            if w not in self.installed:
                self.fail("world entry is not installed", w)
        got = set(lines)
        if got != self.expected_world:
            self.fail("world contains exactly the expected explicit roots",
                      f"expected {sorted(self.expected_world)} got {sorted(got)}")

    # -- 9. generation / plan consistency ---------------------------------
    def check_generation(self):
        sb = self.installed.get("sane-base")
        if sb is None:
            self.fail("sane-base is installed")
            return
        sb_full = sb.get("full") or ""
        sb_gen = sb["package"].get("generation", "")
        exp = str(self.expected_generation)
        gen_spec = self.gen_spec(exp)
        if gen_spec is None:
            self.fail("expected generation exists in fixture spec", exp)
            return

        if not self.plan_active:
            self.check(sb_gen == exp, "installed sane-base generation is expected",
                       f"installed={sb_gen} expected={exp}")
            self.check(sb_full == gen_spec["sane_base"],
                       "installed sane-base version matches generation",
                       f"installed={sb_full} expected={gen_spec['sane_base']}")
            self.check(sb["package"].get("type") == "meta",
                       "sane-base record is type=meta",
                       sb["package"].get("type", ""))
            self.check(not sb["files"], "sane-base has no owned files",
                       ",".join(sb["files"][:3]))
            self.check(not sb["sha"], "sane-base has no checksums",
                       ",".join(sorted(sb["sha"])[:3]))
            with open(os.path.join(self.db, "providers")) as f:
                prov = f.read()
            self.check(not any(ln.endswith("\tsane-base")
                                for ln in prov.splitlines() if ln),
                       "sane-base owns no providers entries")
            expected_pins = sorted(f"{n}={v}"
                                    for n, v in gen_spec["members"].items())
            self.check(sb["depends"] == expected_pins,
                       "sane-base depends equals exact pins of the generation",
                       f"got={sb['depends']} expected={expected_pins}")
            pkg_deps = sb["package"].get("dependencies", "")
            self.check(sorted(pkg_deps.split(",")) == expected_pins,
                       "sane-base package dependencies match depends",
                       pkg_deps)
            for name, full in sorted(gen_spec["members"].items()):
                rec = self.installed.get(name)
                if rec is None:
                    self.fail("generation closure member is installed",
                              f"{name}={full} missing")
                    continue
                self.check(rec.get("full") == full,
                           "generation closure member has exact pin",
                           f"{name}: expected {full} got {rec.get('full')}")
            # Extra fixture packages outside the closure are allowed (v1 keeps
            # old members) but must be a known fixture version.
            for name, rec in sorted(self.installed.items()):
                if name == "sane-base":
                    continue
                versions = self.spec["packages"].get(name)
                if versions is not None:
                    if rec.get("full") not in versions:
                        self.fail("installed fixture package has a known version",
                                  f"{name}={rec.get('full')} not in {sorted(versions)}")
                if name in gen_spec["members"]:
                    continue
                if rec.get("full") != gen_spec["members"].get(name):
                    self.notes.append(
                        f"extra installed package outside generation closure: {name}={rec.get('full')}")
        else:
            st = self.plan["state"]
            old_gen = st.get("old_sane_generation", "")
            old_spec = self.gen_spec(old_gen) if old_gen not in ("", "0") else None
            target_versions = {row[0]: row[1] for row in self.plan.get("closure", [])}
            old_versions = dict(old_spec["members"]) if old_spec else {}
            if old_spec:
                old_versions["sane-base"] = old_spec["sane_base"]
            self.check(sb_full in {st.get("old_sane_base"), st.get("target_sane_base")},
                       "sane-base is at old or target version during active plan",
                       f"installed={sb_full} old={st.get('old_sane_base')} target={st.get('target_sane_base')}")
            members = set(target_versions) | set(old_versions)
            for name in sorted(members):
                rec = self.installed.get(name)
                if rec is None:
                    if name in target_versions and name not in old_versions:
                        continue  # not yet installed new member
                    if name in target_versions and name in old_versions:
                        continue
                    self.fail("old generation member is installed during active plan",
                              f"{name} missing")
                    continue
                cur = rec.get("full")
                ok_ver = (cur == target_versions.get(name) or
                          cur == old_versions.get(name))
                self.check(ok_ver,
                           "member version is old generation or target (never a third version)",
                           f"{name}={cur} old={old_versions.get(name)} target={target_versions.get(name)}")
            # Extra fixture packages must still be known versions.
            for name, rec in sorted(self.installed.items()):
                versions = self.spec["packages"].get(name)
                if versions is not None and rec.get("full") not in versions:
                    self.fail("installed fixture package has a known version",
                              f"{name}={rec.get('full')}")

    # -- 10. status / mixed generation visibility -------------------------
    def check_status(self):
        if not self.args.check_status:
            return
        if not self.args.spm:
            self.fail("--check-status requires --spm")
            return
        env = dict(os.environ)
        if self.args.resolve_helper:
            env["SPM_RESOLVE_HELPER"] = self.args.resolve_helper
        if self.args.fsync_helper:
            env["SPM_FSYNC_HELPER"] = self.args.fsync_helper
        p = subprocess.run(["sh", self.args.spm, "--root", self.root, "status"],
                            capture_output=True, text=True, env=env, timeout=120)
        self.check(p.returncode == 0, "spm status succeeds", p.stderr.strip())
        out = p.stdout
        if self.plan_active:
            self.check("Upgrade plan: none" not in out,
                       "status reports the active plan")
            target_names = {row[0]: row[1] for row in self.plan.get("closure", [])}
            not_at_target = False
            for name, full in target_names.items():
                rec = self.installed.get(name)
                if rec is None or rec.get("full") != full:
                    not_at_target = True
                    break
            if not_at_target:
                self.check("State: MIXED GENERATION" in out,
                           "status shows MIXED GENERATION while target is incomplete",
                           out.strip().replace("\n", " | "))
            else:
                self.check(("State: applying target generation" in out or
                             "State: MIXED GENERATION" in out),
                           "status reports applying target when plan unfinished",
                           out.strip().replace("\n", " | "))
        else:
            self.check("Upgrade plan: none" in out,
                       "status reports no upgrade plan", out.strip().replace("\n", " | "))

    # -- 11. fixture executables ------------------------------------------
    def check_executables(self):
        if self.args.skip_exec:
            return
        for name, rec in sorted(self.installed.items()):
            if name == "sane-base":
                continue
            spec = self.spec_pkg(name, rec.get("full") or "")
            if spec is None:
                continue
            for rel in spec.get("executables", []):
                disk = os.path.join(self.root, rel)
                if not os.path.isfile(disk) or os.path.islink(disk):
                    self.fail("fixture executable missing", f"{name}: /{rel}")
                    continue
                try:
                    p = subprocess.run([disk], capture_output=True, text=True,
                                        timeout=10)
                except Exception as e:
                    self.fail("fixture executable runs", f"{name}: /{rel}: {e}")
                    continue
                expected = f"{name} {rec.get('full')}"
                if p.returncode != 0 or p.stdout.strip() != expected:
                    self.fail("fixture executable reports installed version",
                              f"{name}: /{rel}: rc={p.returncode} out={p.stdout.strip()!r} expected={expected!r}")
            # Symlinked alias in /usr/bin must resolve to the same executable.
            for p, fe in spec["files"].items():
                if fe.get("type") == "symlink" and p.startswith("usr/bin/"):
                    disk = os.path.join(self.root, p)
                    if not os.path.islink(disk):
                        self.fail("fixture executable symlink missing", f"{name}: /{p}")
                        continue
                    try:
                        q = subprocess.run([disk], capture_output=True, text=True,
                                            timeout=10)
                    except Exception as e:
                        self.fail("fixture executable symlink runs", f"{name}: /{p}: {e}")
                        continue
                    expected = f"{name} {rec.get('full')}"
                    if q.returncode != 0 or q.stdout.strip() != expected:
                        self.fail("fixture executable symlink reports installed version",
                                  f"{name}: /{p}: rc={q.returncode} out={q.stdout.strip()!r}")

    # -- run ---------------------------------------------------------------
    def run(self):
        self.check_db_layout()
        self.load_installed()
        self.load_plan()
        self.check_files_on_disk()
        self.check_providers()
        self.check_rdeps()
        self.check_constraints()
        self.check_world()
        self.check_generation()
        self.check_status()
        self.check_executables()
        print(f"Oracle summary: {self.checks} checks, {len(self.errors)} failures, "
              f"installed={','.join(self.installed_names())}")
        for note in self.notes:
            print(f"[ORACLE-NOTE] {note}")
        if self.errors:
            for e in self.errors:
                print(f"[ORACLE-ERROR] {e}")
            return 1
        return 0


def plan_fingerprint(root):
    pdir = os.path.join(os.path.abspath(root), "var/lib/spm/plan")
    if not os.path.isdir(pdir):
        print("none")
        return 0
    h = hashlib.sha256()
    for base, dirs, files in os.walk(pdir):
        dirs.sort()
        for fn in sorted(files):
            p = os.path.join(base, fn)
            rel = os.path.relpath(p, pdir)
            h.update(rel.encode() + b"\0")
            with open(p, "rb") as f:
                h.update(hashlib.sha256(f.read()).digest())
    print(h.hexdigest())
    return 0


def main(argv):
    ap = argparse.ArgumentParser(prog="test-sane-base-harness.py")
    sub = ap.add_subparsers(dest="cmd", required=True)

    b = sub.add_parser("build-fixture")
    b.add_argument("--out", required=True)

    o = sub.add_parser("oracle")
    o.add_argument("--root", required=True)
    o.add_argument("--spec", required=True)
    o.add_argument("--expect-generation", required=True, type=int)
    o.add_argument("--expect-world", default=None,
                    help="comma-separated exact world set; '' or 'none' for empty")
    o.add_argument("--expect-plan", choices=["none", "active", "any"], default="any")
    o.add_argument("--forbid-plan", action="store_true")
    o.add_argument("--resolve-helper", default="")
    o.add_argument("--fsync-helper", default="")
    o.add_argument("--spm", default="")
    o.add_argument("--check-status", action="store_true")
    o.add_argument("--check-host-tmp", default="")
    o.add_argument("--skip-exec", action="store_true")

    bp = sub.add_parser("build-payload-package")
    bp.add_argument("--out", required=True)
    bp.add_argument("--name", default="bigpkg")
    bp.add_argument("--version", default="1.0")
    bp.add_argument("--release", default="1")
    bp.add_argument("--files", type=int, default=2000)
    bp.add_argument("--file-size", type=int, default=64)
    bp.add_argument("--big-size", type=int, default=0)
    bp.add_argument("--depends", default="")
    bp.add_argument("--symlink", action="append", default=[],
                     help="REL=TARGET payload symlink (repeatable)")

    f = sub.add_parser("plan-fingerprint")
    f.add_argument("--root", required=True)

    args = ap.parse_args(argv)
    if args.cmd == "build-fixture":
        build_fixture(args.out)
        print(f"fixture written to {args.out}")
        return 0
    if args.cmd == "build-payload-package":
        deps = [d for d in args.depends.split(",") if d]
        syms = []
        for s in args.symlink:
            if "=" not in s:
                sys.exit(f"invalid --symlink {s!r}, expected REL=TARGET")
            rel, target = s.split("=", 1)
            syms.append((rel, target))
        n = build_payload_package(args.out, args.name, args.version,
                                   args.release, args.files, args.file_size,
                                   args.big_size, deps, syms)
        print(f"wrote {args.out} ({n} payload files)")
        return 0
    if args.cmd == "oracle":
        return Oracle(args).run()
    if args.cmd == "plan-fingerprint":
        return plan_fingerprint(args.root)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
