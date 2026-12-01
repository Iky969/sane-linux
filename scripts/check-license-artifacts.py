#!/usr/bin/env python3
"""Fail if an ELF binary in a build/output tree is not registered in allowlist.

Stdlib only. The allowlist is a JSON list of entries:
  {"path": "packages/busybox/x/bin/busybox", "component": "BusyBox",
   "license": "GPL-2.0-only", "source_ref": "busybox-ubuntu-...tar.gz",
   "sha256": "optional", "match": "exact|glob"}

- `match: exact` compares the repo-relative path exactly.
- `match: glob` uses POSIX-like globbing: `*` and `?` do not cross `/`;
  `**` matches any number of path segments, including none.
- `sha256` is optional; when present every matched ELF file is checked, and
  exact pinned entries are also checked when the payload is not ELF (vmlinuz).
- Symlinks are skipped because applet symlinks are not independent payloads;
  a new regular ELF still fails unless it is registered here.
- `first_party: true` marks entries whose source is this repository itself.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def iter_elf_files(root: Path, on_error=None):
    """Yield (path, error). Unreadable candidates and directories are reported."""
    for dirpath, dirnames, filenames in os.walk(root, onerror=on_error,
                                               followlinks=False):
        dirnames.sort()
        filenames.sort()
        for name in filenames:
            p = Path(dirpath) / name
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


def glob_to_regex(pattern: str) -> re.Pattern[str]:
    """Translate the allowlist glob dialect into an anchored regex."""
    out = ["^"]
    i = 0
    while i < len(pattern):
        char = pattern[i]
        if char == "*":
            if i + 1 < len(pattern) and pattern[i + 1] == "*":
                i += 2
                if i < len(pattern) and pattern[i] == "/":
                    out.append("(?:.*/)?")
                    i += 1
                else:
                    out.append(".*")
            else:
                out.append("[^/]*")
                i += 1
        elif char == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(char))
            i += 1
    out.append("$")
    return re.compile("".join(out))


def matches(path: str, entry: dict, cache: dict[str, re.Pattern[str]]) -> bool:
    pattern = entry["path"]
    if entry.get("match", "exact") == "glob":
        regex = cache.get(pattern)
        if regex is None:
            regex = glob_to_regex(pattern)
            cache[pattern] = regex
        return bool(regex.match(path))
    return path == pattern


def load_allowlist(path: Path) -> list[dict]:
    try:
        data = json.loads(path.read_text())
    except OSError as exc:
        print(f"FAIL: cannot read allowlist {path}: {exc}", file=sys.stderr)
        raise SystemExit(1)
    except json.JSONDecodeError as exc:
        print(f"FAIL: invalid JSON in allowlist {path}: {exc}", file=sys.stderr)
        raise SystemExit(1)

    if not isinstance(data, list):
        print(f"FAIL: allowlist {path} must contain a JSON list", file=sys.stderr)
        raise SystemExit(1)

    for index, entry in enumerate(data):
        if not isinstance(entry, dict) or not isinstance(entry.get("path"), str):
            print(f"FAIL: allowlist entry {index} is missing a string path", file=sys.stderr)
            raise SystemExit(1)
        for field in ("license", "source_ref"):
            value = entry.get(field)
            if not isinstance(value, str) or not value.strip():
                print(f"FAIL: allowlist entry {index} is missing a non-empty {field}",
                      file=sys.stderr)
                raise SystemExit(1)
        if entry.get("match", "exact") not in ("exact", "glob"):
            print(f"FAIL: allowlist entry {index} has an invalid match mode", file=sys.stderr)
            raise SystemExit(1)
        digest = entry.get("sha256")
        if digest is not None and not re.fullmatch(r"[0-9a-f]{64}", digest):
            print(f"FAIL: allowlist entry {index} has an invalid sha256", file=sys.stderr)
            raise SystemExit(1)
    return data


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", action="append", required=True,
                    help="Directory to scan; may be repeated.")
    ap.add_argument("--allowlist", default="licenses/allowlist.json")
    ap.add_argument("--repo-root", default=".",
                    help="Base for relative paths; defaults to the current directory.")
    args = ap.parse_args()

    base = Path(args.repo_root).resolve()
    allowlist_path = Path(args.allowlist)
    if not allowlist_path.is_absolute():
        allowlist_path = base / allowlist_path
    entries = load_allowlist(allowlist_path)

    cache: dict[str, re.Pattern[str]] = {}
    failures: list[tuple[str, str]] = []
    checked = 0
    scanned: set[str] = set()

    def on_scan_error(exc: OSError) -> None:
        filename = getattr(exc, "filename", None)
        failures.append((str(filename) if filename else "scan root",
                         f"cannot scan: {exc}"))

    for root_arg in args.root:
        root = Path(root_arg)
        if not root.is_absolute():
            root = base / root
        if not root.exists():
            failures.append((root_arg, "scan root does not exist"))
            continue
        for elf, error in iter_elf_files(root, on_scan_error):
            try:
                rel = elf.relative_to(base).as_posix()
            except ValueError:
                rel = elf.as_posix()
            if error:
                failures.append((rel, error))
                continue
            scanned.add(rel)
            checked += 1
            matching = [entry for entry in entries if matches(rel, entry, cache)]
            if not matching:
                failures.append((rel, "not registered in licenses/allowlist.json"))
                continue
            for entry in matching:
                expected = entry.get("sha256")
                if not expected:
                    continue
                try:
                    actual = sha256_of(elf)
                except OSError as exc:
                    failures.append((rel, f"cannot hash: {exc}"))
                    continue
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
        if rel in scanned:
            continue
        path = base / rel
        if not path.exists():
            failures.append((rel, "expected binary is missing"))
            continue
        if path.is_symlink():
            failures.append((rel, "pinned artifact must be a regular file"))
            continue
        try:
            actual = sha256_of(path)
        except OSError as exc:
            failures.append((rel, f"cannot hash: {exc}"))
            continue
        if actual != expected:
            failures.append(
                (rel,
                 f"sha256 mismatch: expected {expected}, got {actual}. "
                 "Update the allowlist and its source asset in the same PR."))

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
