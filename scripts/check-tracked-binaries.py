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


def main() -> int:
    files = subprocess.check_output(["git", "ls-files", "-z", "packages"]).split(b"\0")
    bad = []
    for raw in files:
        if not raw:
            continue
        path = Path(raw.decode())
        if path.is_symlink() or not path.is_file():
            continue
        try:
            magic = path.read_bytes()[:8]
        except OSError:
            continue
        if any(magic.startswith(prefix) for prefix in MAGICS):
            bad.append(path.as_posix())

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
