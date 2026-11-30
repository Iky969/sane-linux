#!/usr/bin/env python3
"""Fail if an ELF binary in a build/output tree is not registered in allowlist.

Stdlib only. The allowlist is a JSON list of entries:
  {"path": "packages/busybox/x/bin/busybox", "component": "BusyBox",
   "license": "GPL-2.0-only", "source_ref": "busybox-ubuntu-...tar.gz",
   "sha256": "optional", "match": "exact|glob"}

- `match: exact` compares the repo-relative path exactly.
- `match: glob` uses fnmatch, e.g. packages/kernel/x/lib/modules/*.ko.
- `sha256` is optional; when present it must match the binary's digest.
- `first_party: true` marks entries whose source is this repository itself.
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
from pathlib import Path


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def iter_elf_files(root: Path):
    if not root.exists():
        return
    for p in sorted(root.rglob("*")):
        if not p.is_file():
            continue
        try:
            with p.open("rb") as f:
                magic = f.read(4)
        except OSError:
            continue
        if magic == b"\x7fELF":
            yield p


def matches(path: str, entry: dict) -> bool:
    if entry.get("match", "exact") == "glob":
        return fnmatch.fnmatch(path, entry["path"])
    return path == entry["path"]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", action="append", required=True,
                    help="Directory to scan; may be repeated.")
    ap.add_argument("--allowlist", default="licenses/allowlist.json")
    args = ap.parse_args()

    entries = json.loads(Path(args.allowlist).read_text())
    failures = []
    checked = 0

    for root_arg in args.root:
        root = Path(root_arg)
        for elf in iter_elf_files(root):
            try:
                rel = elf.relative_to(Path.cwd()).as_posix()
            except ValueError:
                rel = elf.as_posix()
            checked += 1
            entry = next((e for e in entries if matches(rel, e)), None)
            if entry is None:
                failures.append((rel, "not registered in licenses/allowlist.json"))
                continue
            expected = entry.get("sha256")
            if expected:
                actual = sha256_of(elf)
                if actual != expected:
                    failures.append(
                        (rel,
                         f"sha256 mismatch: expected {expected}, got {actual}. "
                         f"Update the allowlist and its source asset in the same PR."))

    if failures:
        print(f"FAIL: {len(failures)} unlicensed or mismatched artifact(s)")
        for rel, why in failures:
            print(f"  - {rel}: {why}")
        print("Add the artifact to licenses/allowlist.json and to "
              "THIRD_PARTY_LICENSES.md (plus its source asset if third-party).")
        return 1

    print(f"PASS: {checked} ELF artifact(s) registered in licenses/allowlist.json")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
