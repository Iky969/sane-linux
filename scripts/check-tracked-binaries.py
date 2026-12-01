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


def main() -> int:
    bad = []
    entries = index_entries()
    if entries:
        proc = subprocess.Popen(
            ["git", "cat-file", "--batch"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        assert proc.stdin is not None and proc.stdout is not None
        for sha, path in entries:
            proc.stdin.write((sha + "\n").encode())
            proc.stdin.flush()
            header = proc.stdout.readline().split()
            if len(header) != 3:
                continue
            size = int(header[2])
            prefix = proc.stdout.read(min(size, 8))
            if size > len(prefix):
                proc.stdout.read(size - len(prefix))
            proc.stdout.read(1)
            if any(prefix.startswith(magic) for magic in MAGICS):
                bad.append(path)
        proc.stdin.close()
        proc.wait()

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
