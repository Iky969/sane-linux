#!/usr/bin/env python3
"""Fail if an ELF binary in a build/output tree is not registered in allowlist.

Stdlib only. The allowlist is a JSON list of entries:
  {"path": "packages/busybox/x/bin/busybox", "component": "BusyBox",
   "license": "GPL-2.0-only", "source_ref": "busybox-ubuntu-...tar.gz",
   "sha256": "optional", "match": "exact|glob",
   "static_glibc": {"package": "GNU C Library (glibc)",
                    "version": "2.43-2ubuntu2.9",
                    "source_ref": "https://... or SOURCE-OFFER.md",
                    "relink_ref": "SOURCE-OFFER.md#relink-kit-offer",
                    "copyright_refs": ["licenses/..."]}}

- `match: exact` compares the repo-relative path exactly.
- `match: glob` uses POSIX-like globbing: `*` and `?` do not cross `/`;
  `**` matches any number of path segments, including none.
- `sha256` is optional; when present every matched ET_EXEC/ELF file is checked,
  and pinned exact entries are also checked when the payload is not ELF
  (vmlinuz, .a, CA bundle, Limine payloads).
- Symlinks are skipped because applet symlinks are not independent payloads;
  a new regular ELF still fails unless it is registered here.
- `first_party: true` marks entries whose source is this repository itself.
- Any ELF containing glibc static-link markers (`GLIBC_PRIVATE` or
  `GLIBC_TUNABLES`) must match an entry with `static_glibc` metadata whose
  license names LGPL-2.1. The checker also enforces the bundled LGPL-2.1/glibc
  texts and requires each detected static-glibc binary to be listed in NOTICE,
  THIRD_PARTY_LICENSES.md and SOURCE-OFFER.md.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

STATIC_GLIBC_MARKERS = (b"GLIBC_PRIVATE", b"GLIBC_TUNABLES")
REQUIRED_COMPLIANCE_FILES = (
    "LICENSE",
    "NOTICE",
    "THIRD_PARTY_LICENSES.md",
    "SOURCE-OFFER.md",
    "licenses/LGPL-2.1.txt",
    "licenses/glibc-LICENSES.txt",
    "licenses/glibc-2.43-COPYRIGHT.txt",
)
NOTICE_DOCS = ("NOTICE", "THIRD_PARTY_LICENSES.md", "SOURCE-OFFER.md")
GLIBC_TEXT_CHECKS = {
    "licenses/LGPL-2.1.txt": ("GNU LESSER GENERAL PUBLIC LICENSE", "Version 2.1"),
    "licenses/glibc-LICENSES.txt": ("GNU C Library",),
    "licenses/glibc-2.43-COPYRIGHT.txt": ("GNU C Library",),
}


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


def has_static_glibc_markers(path: Path) -> bool:
    """Return True if the file embeds glibc's static-link marker strings."""
    overlap = max(len(marker) for marker in STATIC_GLIBC_MARKERS) - 1
    tail = b""
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                return False
            data = tail + chunk
            if any(marker in data for marker in STATIC_GLIBC_MARKERS):
                return True
            tail = data[-overlap:] if overlap else b""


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


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def load_allowlist(path: Path) -> list[dict]:
    try:
        data = json.loads(path.read_text())
    except OSError as exc:
        fail(f"cannot read allowlist {path}: {exc}")
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON in allowlist {path}: {exc}")

    if not isinstance(data, list):
        fail(f"allowlist {path} must contain a JSON list")

    for index, entry in enumerate(data):
        if not isinstance(entry, dict) or not isinstance(entry.get("path"), str):
            fail(f"allowlist entry {index} is missing a string path")
        for field in ("license", "source_ref"):
            value = entry.get(field)
            if not isinstance(value, str) or not value.strip():
                fail(f"allowlist entry {index} is missing a non-empty {field}")
        if entry.get("match", "exact") not in ("exact", "glob"):
            fail(f"allowlist entry {index} has an invalid match mode")
        digest = entry.get("sha256")
        if digest is not None and not re.fullmatch(r"[0-9a-f]{64}", digest):
            fail(f"allowlist entry {index} has an invalid sha256")
        meta = entry.get("static_glibc")
        if meta is not None:
            if not isinstance(meta, dict):
                fail(f"allowlist entry {index} static_glibc must be an object")
            for field in ("package", "version", "source_ref", "relink_ref"):
                value = meta.get(field)
                if not isinstance(value, str) or not value.strip():
                    fail(f"allowlist entry {index} static_glibc is missing a non-empty {field}")
            if "lgpl-2.1" not in entry["license"].lower():
                fail(f"allowlist entry {index} statically links glibc but its license "
                     "does not name LGPL-2.1")
            refs = meta.get("copyright_refs", [])
            if not isinstance(refs, list) or any(
                    not isinstance(ref, str) or not ref.strip() for ref in refs):
                fail(f"allowlist entry {index} static_glibc.copyright_refs must be "
                     "a list of non-empty paths")
    return data


def check_compliance_docs(base: Path, entries: list[dict],
                          failures: list[tuple[str, str]]) -> dict[str, str]:
    for rel in REQUIRED_COMPLIANCE_FILES:
        path = base / rel
        if not path.is_file():
            failures.append((rel, "required LGPL-2.1/glibc compliance file is missing"))
            continue
        if rel in GLIBC_TEXT_CHECKS:
            try:
                text = path.read_text(errors="replace")
            except OSError as exc:
                failures.append((rel, f"cannot read compliance text: {exc}"))
                continue
            for needle in GLIBC_TEXT_CHECKS[rel]:
                if needle not in text:
                    failures.append((rel, f"compliance text does not contain {needle!r}"))

    docs: dict[str, str] = {}
    for rel in NOTICE_DOCS:
        path = base / rel
        if not path.is_file():
            continue
        try:
            docs[rel] = path.read_text(errors="replace")
        except OSError as exc:
            failures.append((rel, f"cannot read notice: {exc}"))

    for rel, text in docs.items():
        if "LGPL-2.1" not in text:
            failures.append((rel, "does not reference LGPL-2.1"))
    offer = docs.get("SOURCE-OFFER.md")
    if offer is not None:
        lower = offer.lower()
        if "relink" not in lower:
            failures.append(("SOURCE-OFFER.md", "does not describe the relink/object-file offer"))
        if "three years" not in lower and "3 years" not in lower:
            failures.append(("SOURCE-OFFER.md", "does not state the offer validity period"))
        if "ryuzarza@gmail.com" not in offer:
            failures.append(("SOURCE-OFFER.md", "does not provide the request contact address"))

    seen_versions: set[str] = set()
    for entry in entries:
        meta = entry.get("static_glibc")
        if not meta:
            continue
        version = meta["version"]
        if version not in seen_versions:
            seen_versions.add(version)
            for doc_rel, text in docs.items():
                if version not in text:
                    failures.append((entry["path"],
                                     f"embedded glibc version {version} is not listed in {doc_rel}"))
        relink_file = meta["relink_ref"].split("#", 1)[0]
        if not (base / relink_file).is_file():
            failures.append((entry["path"],
                             f"static_glibc relink_ref points to missing file {relink_file}"))
        for ref in meta.get("copyright_refs", []):
            if not (base / ref).is_file():
                failures.append((entry["path"],
                                 f"static_glibc copyright_ref is missing: {ref}"))
        if entry.get("match", "exact") == "exact":
            for doc_rel, text in docs.items():
                if entry["path"] not in text:
                    failures.append((entry["path"],
                                     f"static-glibc binary is not listed in {doc_rel}"))
    return docs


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
    docs = check_compliance_docs(base, entries, failures)
    checked = 0
    static_glibc_checked = 0
    scanned: set[str] = set()
    reported: set[tuple[str, str]] = set()

    def add_failure(rel: str, why: str) -> None:
        key = (rel, why)
        if key not in reported:
            reported.add(key)
            failures.append(key)

    def on_scan_error(exc: OSError) -> None:
        filename = getattr(exc, "filename", None)
        add_failure(str(filename) if filename else "scan root",
                    f"cannot scan: {exc}")

    for root_arg in args.root:
        root = Path(root_arg)
        if not root.is_absolute():
            root = base / root
        if not root.exists():
            add_failure(root_arg, "scan root does not exist")
            continue
        for elf, error in iter_elf_files(root, on_scan_error):
            try:
                rel = elf.relative_to(base).as_posix()
            except ValueError:
                rel = elf.as_posix()
            if error:
                add_failure(rel, error)
                continue
            scanned.add(rel)
            checked += 1
            try:
                static_glibc = has_static_glibc_markers(elf)
            except OSError as exc:
                add_failure(rel, f"cannot scan for glibc markers: {exc}")
                static_glibc = False
            matching = [entry for entry in entries if matches(rel, entry, cache)]
            if not matching:
                add_failure(rel, "not registered in licenses/allowlist.json")
                continue
            if static_glibc:
                static_glibc_checked += 1
                metadata_entries = [e for e in matching if e.get("static_glibc")]
                if not metadata_entries:
                    add_failure(
                        rel,
                        "contains static glibc markers (GLIBC_PRIVATE/GLIBC_TUNABLES) "
                        "but its allowlist entry lacks static_glibc metadata")
                for doc_rel, text in docs.items():
                    if rel not in text:
                        add_failure(
                            rel,
                            f"static-glibc binary is not listed in {doc_rel}")
            for entry in matching:
                expected = entry.get("sha256")
                if not expected:
                    continue
                try:
                    actual = sha256_of(elf)
                except OSError as exc:
                    add_failure(rel, f"cannot hash: {exc}")
                    continue
                if actual != expected:
                    add_failure(
                        rel,
                        f"sha256 mismatch: expected {expected}, got {actual}. "
                        "Update the allowlist and its source asset in the same PR.")

    # Pinned exact entries are checked even when the payload is not ELF, e.g.
    # vmlinuz, static archives, and the ca-certificates bundle. Glob entries
    # were already checked for every ELF they matched.
    for entry in entries:
        expected = entry.get("sha256")
        if not expected or entry.get("match", "exact") == "glob":
            continue
        rel = entry["path"]
        if rel in scanned:
            continue
        path = base / rel
        if not path.exists():
            add_failure(rel, "expected binary is missing")
            continue
        if path.is_symlink():
            add_failure(rel, "pinned artifact must be a regular file")
            continue
        try:
            actual = sha256_of(path)
        except OSError as exc:
            add_failure(rel, f"cannot hash: {exc}")
            continue
        if actual != expected:
            add_failure(
                rel,
                f"sha256 mismatch: expected {expected}, got {actual}. "
                "Update the allowlist and its source asset in the same PR.")

    if failures:
        print(f"FAIL: {len(failures)} unlicensed or mismatched artifact(s)")
        for rel, why in failures:
            print(f"  - {rel}: {why}")
        print("Add the artifact to licenses/allowlist.json and to "
              "THIRD_PARTY_LICENSES.md/NOTICE/SOURCE-OFFER.md (plus its source "
              "asset and static_glibc metadata if it embeds glibc).")
        return 1

    print(f"PASS: {checked} ELF artifact(s) registered in licenses/allowlist.json "
          f"({static_glibc_checked} static-glibc)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
