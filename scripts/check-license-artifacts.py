#!/usr/bin/env python3
"""Fail if an ELF binary in a build/output tree is not registered in allowlist.

Stdlib only. The allowlist is a JSON list of entries:
  {"path": "packages/busybox/x/bin/busybox", "component": "BusyBox",
   "license": "GPL-2.0-only", "source_ref": "busybox-ubuntu-...tar.gz",
   "sha256": "optional", "match": "exact|glob"}

- `match: exact` compares the repo-relative path exactly.
- `match: glob` uses fnmatch, e.g. packages/kernel/x/lib/modules/*.ko.
- `sha256` is optional; when present every matched ELF file is checked, and
  exact pinned entries are also checked when the payload is not ELF (vmlinuz).
- Symlinks are skipped because applet symlinks are not independent payloads;
  a new regular ELF still fails unless it is registered here.
- `first_party: true` marks entries whose source is this repository itself.
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
from pathlib import Path


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def iter_elf_files(root: Path):
    """Yield (path, error). Unreadable candidates are reported, not skipped."""
    for p in sorted(root.rglob("*")):
        if p.is_symlink() or not p.is_file():
            continue
        try:
            with p.open("rb") as f:
                magic = f.read(4)
        except OSError as exc:
            yield p, f"cannot read: {exc}"
            continue
        if magic == b"\x7fELF":
            yield p, None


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
    base = Path(args.allowlist).resolve().parent.parent
    failures = []
    checked = 0

    for root_arg in args.root:
        root = Path(root_arg)
        if not root.exists():
            failures.append((root_arg, "scan root does not exist"))
            continue
        for elf, error in iter_elf_files(root):
            try:
                rel = elf.relative_to(base).as_posix()
            except ValueError:
                rel = elf.as_posix()
            if error:
                failures.append((rel, error))
                continue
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
                         "Update the allowlist and its source asset in the same PR."))

    # Pinned exact entries are checked even when the payload is not ELF, e.g.
    # vmlinuz. Glob entries were already checked for every ELF they matched.
    for entry in entries:
        expected = entry.get("sha256")
        if not expected or entry.get("match", "exact") == "glob":
            continue
        rel = entry["path"]
        path = base / rel
        if not path.exists():
            failures.append((rel, "expected binary is missing"))
            continue
        actual = sha256_of(path)
        if actual != expected:
            failures.append(
                (rel,
                 f"sha256 mismatch: expected {expected}, got {actual}. "
                 "Update the allowlist and its source asset in the same PR."))

    if failures:
        failures = list(dict.fromkeys(failures))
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
