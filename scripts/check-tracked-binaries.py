#!/usr/bin/env python3
"""Fail if a compiled binary is tracked under packages/ (must use prebuilt asset)."""
from __future__ import annotations

import subprocess
from pathlib import Path

MAGICS = (
    b"\x7fELF",
    b"MZ",
    b"!<arch>\n",
)


def index_entries() -> list[tuple[str, str]]:
    raw = subprocess.check_output(["git", "ls-files", "-s", "-z", "packages"])
    entries: list[tuple[str, str]] = []
    for record in raw.split(b"\0"):
        if not record:
            continue
        meta, raw_path = record.split(b"\t", 1)
        mode, sha, _stage = meta.split()
        if mode not in (b"100644", b"100755"):
            continue
        entries.append((sha.decode(), raw_path.decode()))
    return entries


def blob_size(sha: str) -> int | None:
    result = subprocess.run(
        ["git", "cat-file", "-s", sha],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    if result.returncode != 0:
        return None
    return int(result.stdout.strip())


def blob_prefix(sha: str, limit: int = 8) -> bytes:
    """Read only the first bytes of an indexed blob; do not buffer the payload."""
    proc = subprocess.Popen(
        ["git", "cat-file", "blob", sha],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    assert proc.stdout is not None
    try:
        return proc.stdout.read(limit)
    finally:
        try:
            proc.kill()
        except ProcessLookupError:
            pass
        proc.wait()


def main() -> int:
    bad = []
    failed = []
    for sha, path in index_entries():
        size = blob_size(sha)
        if size is None:
            failed.append(path)
            continue
        if size == 0:
            continue
        prefix = blob_prefix(sha)
        if not prefix:
            failed.append(path)
            continue
        if any(prefix.startswith(magic) for magic in MAGICS):
            bad.append(path)

    if failed:
        print("FAIL: could not inspect tracked blobs:")
        for path in failed:
            print(f"  - {path}")
        return 1

    if bad:
        print("FAIL: tracked package binaries are not allowed:")
        for path in bad:
            print(f"  - {path}")
        print("Run `make prebuilt` and keep the payload ignored by .gitignore.")
        return 1

    print("PASS: no tracked package binaries")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
