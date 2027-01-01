#!/usr/bin/env python3
"""Regression checks for the CI build gate, workflow hygiene and cgroup snapshots."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/ci.yml"
WORKFLOW_DIR = ROOT / ".github/workflows"


def copy_ninit_modules(tmp: Path) -> None:
    """Copy the single compilation entry point and unity-phase modules."""
    shutil.copy2(ROOT / "ninit.c", tmp / "ninit.c")
    for module in ROOT.glob("ninit_*.c"):
        shutil.copy2(module, tmp / module.name)
    # The Makefile takes its flag set from this one shared source.
    scripts = tmp / "scripts"
    scripts.mkdir(exist_ok=True)
    shutil.copy2(ROOT / "scripts/ninit-cflags.sh", scripts / "ninit-cflags.sh")


def job_block() -> str:
    text = WORKFLOW.read_text()
    start = text.index("  build-and-smoke-test:\n")
    end = text.index("  rootfs-distro:\n", start)
    return text[start:end]


def job_environment() -> dict[str, str]:
    block = job_block()
    if "    env:\n" not in block:
        return {}
    env_text = block.split("    env:\n", 1)[1].split("    steps:\n", 1)[0]
    result: dict[str, str] = {}
    for line in env_text.splitlines():
        match = re.match(r"^      ([A-Z_]+):\s*(.+?)\s*$", line)
        if match:
            result[match.group(1)] = shlex.split(match.group(2))[0]
    return result


def named_run_block(name: str) -> str:
    block = job_block()
    step = block.split(f"      - name: {name}\n", 1)[1]
    run = step.split("        run: |\n", 1)[1]
    lines = []
    for line in run.splitlines(keepends=True):
        if line.startswith("          "):
            lines.append(line[10:])
        else:
            break
    return "".join(lines)


def run_workflow_shell(script: str, cwd: Path, env: dict[str, str] | None = None):
    return subprocess.run(
        ["bash", "-e", "-o", "pipefail"],
        input=script,
        text=True,
        cwd=cwd,
        env=env,
        capture_output=True,
    )


def workflow_files() -> list[Path]:
    return sorted([*WORKFLOW_DIR.glob("*.yml"), *WORKFLOW_DIR.glob("*.yaml")])


def run_blocks(text: str) -> list[str]:
    """Return the script body of every `run:` step in a workflow file."""
    lines = text.splitlines()
    blocks: list[str] = []
    i = 0
    while i < len(lines):
        match = re.match(r"^(\s*)(?:-\s+)?run:\s*(.*)$", lines[i])
        if not match:
            i += 1
            continue
        indent = len(match.group(1))
        inline = match.group(2).strip()
        if inline and not inline.startswith(("|", ">")):
            blocks.append(inline)
            i += 1
            continue
        body: list[str] = []
        i += 1
        while i < len(lines):
            line = lines[i]
            if line.strip() and len(line) - len(line.lstrip(" ")) <= indent:
                break
            body.append(line)
            i += 1
        blocks.append("\n".join(body))
    return blocks


def test_static_gate() -> str | None:
    script = named_run_block("Strictly static binary check")
    with tempfile.TemporaryDirectory(prefix="sane-static-gate-") as tmp_name:
        tmp = Path(tmp_name)
        missing = run_workflow_shell(script, tmp)
        if missing.returncode == 0:
            return "static gate returned success without ninit\n" + missing.stdout + missing.stderr

        shutil.copy2(ROOT / "Makefile", tmp / "Makefile")
        copy_ninit_modules(tmp)
        env = os.environ.copy()
        env.pop("BIN", None)
        env.update(job_environment())
        build = subprocess.run(["make", "--no-print-directory"], cwd=tmp, env=env,
                               text=True, capture_output=True)
        if build.returncode != 0:
            return "production build failed\n" + build.stdout + build.stderr
        checked = run_workflow_shell(script, tmp, env)
        if checked.returncode != 0:
            return "static gate rejected the real production binary\n" + checked.stdout + checked.stderr
    return None


def test_workflow_builds_and_runs_both_binaries() -> str | None:
    env = os.environ.copy()
    env.pop("BIN", None)
    env.pop("TESTBIN", None)
    env.update(job_environment())
    with tempfile.TemporaryDirectory(prefix="sane-ci-build-") as tmp_name:
        tmp = Path(tmp_name)
        shutil.copy2(ROOT / "Makefile", tmp / "Makefile")
        copy_ninit_modules(tmp)
        outputs = []
        for args in (["make", "--no-print-directory"],
                     ["make", "--no-print-directory", "ninit-test"]):
            proc = subprocess.run(args, cwd=tmp, env=env, text=True, capture_output=True)
            outputs.append(f"$ {' '.join(args)}\n{proc.stdout}{proc.stderr}")
            if proc.returncode != 0:
                return "\n".join(outputs)

        production = tmp / "ninit"
        test_binary = tmp / "ninit-test"
        if not production.is_file() or not os.access(production, os.X_OK):
            return "workflow environment did not produce executable ninit\n" + "\n".join(outputs)
        if not test_binary.is_file() or not os.access(test_binary, os.X_OK):
            return "make ninit-test did not produce its separate executable\n" + "\n".join(outputs)
        if b"cgroup: base path overridden" in production.read_bytes():
            return "production binary unexpectedly contains the test-only cgroup override"
        if b"cgroup: base path overridden" not in test_binary.read_bytes():
            return "test binary is missing the -DNINIT_TESTING cgroup override"

        for binary in (production, test_binary):
            proc = subprocess.run([str(binary), "/nonexistent"], text=True, capture_output=True)
            if proc.returncode != 1 or "ninit must be run as PID 1" not in proc.stderr:
                return f"{binary.name} did not execute its non-PID-1 guard safely\n{proc.stdout}{proc.stderr}"
    return None


def test_cgroup_snapshots_allow_no_matches_and_detect_leaks() -> str | None:
    before_script = named_run_block("Record host cgroups before test battery")
    after_script = named_run_block("Verify no lingering /sys/fs/cgroup/ninit* leaks")
    with tempfile.TemporaryDirectory(prefix="sane-ci-cgroups-") as tmp_name:
        tmp = Path(tmp_name)
        fake_cgroups = tmp / "cgroups"
        fake_cgroups.mkdir()
        pattern = str(fake_cgroups / "ninit*")
        before_script = before_script.replace("/sys/fs/cgroup/ninit*", pattern)
        after_script = after_script.replace("/sys/fs/cgroup/ninit*", pattern)

        github_env = tmp / "github-env"
        env = os.environ.copy()
        env["GITHUB_ENV"] = str(github_env)
        before = run_workflow_shell(before_script, tmp, env)
        if before.returncode != 0:
            return "before snapshot failed with no matching cgroups\n" + before.stdout + before.stderr
        recorded = github_env.read_text().splitlines()
        if recorded != ["PRE_CGROUPS="]:
            return f"no-match snapshot recorded unexpected value: {recorded!r}"

        after_env = os.environ.copy()
        after_env["PRE_CGROUPS"] = ""
        clean_after = run_workflow_shell(after_script, tmp, after_env)
        if clean_after.returncode != 0:
            return "after snapshot failed when no cgroups matched\n" + clean_after.stdout + clean_after.stderr

        baseline = fake_cgroups / "ninit-baseline"
        baseline.mkdir()
        github_env.write_text("")
        recorded_before = run_workflow_shell(before_script, tmp, env)
        if recorded_before.returncode != 0:
            return "before snapshot failed with a matching cgroup\n" + recorded_before.stdout + recorded_before.stderr
        expected = f"PRE_CGROUPS={baseline} "
        recorded = github_env.read_text().splitlines()
        if recorded != [expected]:
            return f"matching cgroup snapshot recorded unexpected value: {recorded!r}"

        after_env["PRE_CGROUPS"] = f"{baseline} "
        existing_after = run_workflow_shell(after_script, tmp, after_env)
        if existing_after.returncode != 0:
            return "after snapshot rejected an unchanged cgroup set\n" + existing_after.stdout + existing_after.stderr

        (fake_cgroups / "ninit-leaked").mkdir()
        leaked_after = run_workflow_shell(after_script, tmp, after_env)
        if leaked_after.returncode == 0 or "FAIL: new lingering cgroups detected" not in leaked_after.stderr:
            return "after snapshot did not reject a newly created cgroup\n" + leaked_after.stdout + leaked_after.stderr
    return None


def test_installer_boot_uses_cpu_compatible_qemu_args() -> str | None:
    """The installer boot check must not fall back to QEMU's AVX-less qemu64 CPU."""
    script = (ROOT / "scripts/test-installer.sh").read_text()
    if "ACCEL_ARGS=()" not in script:
        return "test-installer.sh no longer configures ACCEL_ARGS"
    if "-enable-kvm -cpu host" not in script or "-cpu max" not in script:
        return "test-installer.sh is missing a KVM or TCG CPU compatibility branch"
    if '"${ACCEL_ARGS[@]}"' not in script:
        return "test-installer.sh does not pass ACCEL_ARGS to qemu-system-x86_64"
    return None


def test_third_party_licenses() -> str | None:
    notice = ROOT / "THIRD_PARTY_LICENSES.md"
    if not notice.is_file():
        return "THIRD_PARTY_LICENSES.md is missing"
    text = notice.read_text()
    expected = {
        "busybox": "GPL-2.0",
        "linux kernel": "GPL-2.0",
        "libressl": "ISC",
        "curl": "curl",
        "wpa_supplicant": "BSD-3-Clause",
        "musl": "MIT",
        "limine": "BSD-2-Clause",
    }
    for component, license_id in expected.items():
        if component.lower() not in text.lower() or license_id.lower() not in text.lower():
            return f"third-party notice is missing {component} / {license_id}"
    if re.search(r"^\|\s*clawrza", text, re.M | re.I):
        return "maintainer-owned clawrza packages must not be listed as third-party"
    for link in ("THIRD_PARTY_LICENSES.md", "NOTICE"):
        if link not in (ROOT / "README.md").read_text():
            return f"README.md does not link {link}"
    return None


STATIC_GLIBC_BINARIES = (
    "packages/busybox/x/bin/busybox",
    "packages/ninit/x/sbin/init",
    "packages/disk-tools/x/usr/sbin/mkfs.fat",
    "packages/disk-tools/x/usr/sbin/mke2fs",
    "packages/disk-tools/x/usr/sbin/sgdisk",
    "packages/limine-static/x/usr/bin/limine",
    "packages/spm/x/usr/libexec/spm-fsync",
    "packages/spm/x/usr/libexec/spm-resolve",
)
GLIBC_VERSIONS = ("2.43-2ubuntu2.9",)


def test_license_compliance_artifacts() -> str | None:
    required_files = (
        "LICENSE",
        "NOTICE",
        "THIRD_PARTY_LICENSES.md",
        "SOURCE-OFFER.md",
        "licenses/LGPL-2.1.txt",
        "licenses/glibc-LICENSES.txt",
        "licenses/glibc-2.43-COPYRIGHT.txt",
        "licenses/README.md",
        "licenses/allowlist.json",
    )
    for rel in required_files:
        if not (ROOT / rel).is_file():
            return f"required license/compliance file is missing: {rel}"

    docs = {
        rel: (ROOT / rel).read_text()
        for rel in ("NOTICE", "THIRD_PARTY_LICENSES.md", "SOURCE-OFFER.md")
    }
    for rel, text in docs.items():
        if "LGPL-2.1" not in text:
            return f"{rel} does not mention LGPL-2.1"
        for version in GLIBC_VERSIONS:
            if version not in text:
                return f"{rel} does not name embedded glibc version {version}"
        for path in STATIC_GLIBC_BINARIES:
            if path not in text:
                return f"{rel} does not list static-glibc binary {path}"

    offer = docs["SOURCE-OFFER.md"].lower()
    for token in ("relink", "three years", "ryuzarza@gmail.com"):
        if token not in offer:
            return f"SOURCE-OFFER.md is missing {token!r}"

    lgpl_text = (ROOT / "licenses/LGPL-2.1.txt").read_text()
    if "GNU LESSER GENERAL PUBLIC LICENSE" not in lgpl_text or "Version 2.1" not in lgpl_text:
        return "licenses/LGPL-2.1.txt is not the LGPL-2.1 license text"
    for rel in ("licenses/glibc-LICENSES.txt", "licenses/glibc-2.43-COPYRIGHT.txt"):
        if "GNU C Library" not in (ROOT / rel).read_text():
            return f"{rel} is not the glibc copyright/license notice"

    # Validate allowlist metadata using the checker's own glob matcher.
    spec = importlib.util.spec_from_file_location(
        "check_license_artifacts", ROOT / "scripts/check-license-artifacts.py")
    if spec is None or spec.loader is None:
        return "cannot load scripts/check-license-artifacts.py"
    checker = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(checker)
    entries = json.loads((ROOT / "licenses/allowlist.json").read_text())
    cache: dict[str, re.Pattern[str]] = {}
    for path in STATIC_GLIBC_BINARIES:
        matches = [entry for entry in entries if checker.matches(path, entry, cache)]
        if not matches:
            return f"{path} is not covered by licenses/allowlist.json"
        meta_entries = [entry for entry in matches if entry.get("static_glibc")]
        if not meta_entries:
            return f"{path} lacks static_glibc metadata in licenses/allowlist.json"
        for entry in meta_entries:
            if "lgpl-2.1" not in str(entry.get("license", "")).lower():
                return f"{path} static-glibc entry does not name LGPL-2.1"
    for entry in entries:
        meta = entry.get("static_glibc")
        if not meta:
            continue
        for field in ("package", "version", "source_ref", "relink_ref"):
            if not isinstance(meta.get(field), str) or not meta[field].strip():
                return f"{entry.get('path')} static_glibc metadata is missing {field}"
        relink_file = meta["relink_ref"].split("#", 1)[0]
        if not (ROOT / relink_file).is_file():
            return f"{entry.get('path')} relink_ref points to missing {relink_file}"
        for ref in meta.get("copyright_refs", []):
            if not (ROOT / ref).is_file():
                return f"{entry.get('path')} copyright_ref is missing: {ref}"
    allow_text = (ROOT / "licenses/allowlist.json").read_text()
    for ref in sorted(set(re.findall(r"licenses/[A-Za-z0-9._-]+", allow_text))):
        if not (ROOT / ref).is_file():
            return f"licenses/allowlist.json references missing license file {ref}"

    readme = (ROOT / "licenses/README.md").read_text()
    for name in ("glibc-LICENSES.txt", "glibc-2.43-COPYRIGHT.txt",
                 "musl.txt", "doas.txt", "libressl.txt", "limine.txt",
                 "linux-COPYING.txt", "MPL-2.0.txt",
                 "ca-certificates-copyright.txt"):
        if f"`{name}`" not in readme:
            return f"licenses/README.md has no provenance entry for {name}"
    if re.search(r"^\| `(?:MIT|ISC|BSD-2-Clause|BSD-3-Clause)\.txt` \|", readme, re.M):
        return "licenses/README.md still lists a removed SPDX placeholder as a bundled file"

    bb_meta = (ROOT / "packages/busybox/.META/package").read_text()
    bb_fields = dict(line.split("=", 1) for line in bb_meta.splitlines() if "=" in line)
    if bb_fields.get("version") != "1.36.1":
        return "packages/busybox/.META/package does not record the source-built BusyBox 1.36.1"
    if "Ubuntu 1:1.37.0" in bb_meta:
        return "packages/busybox/.META/package still claims the flock-less Ubuntu 1.37.0 prebuilt"
    if "version=20260816ubuntu0.26.04.2" not in \
            (ROOT / "packages/ca-certificates/.META/package").read_text():
        return "packages/ca-certificates/.META/package has the wrong version"
    bundle_hash = "a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd"
    for rel in ("packages/ca-certificates/build.sh", "scripts/build-rootfs.sh",
                "licenses/allowlist.json", "THIRD_PARTY_LICENSES.md",
                "SOURCE-OFFER.md"):
        if bundle_hash not in (ROOT / rel).read_text():
            return f"{rel} does not pin/record the ca-certificates bundle SHA-256"

    build_rootfs = (ROOT / "scripts/build-rootfs.sh").read_text()
    make_image = (ROOT / "scripts/make-image.sh").read_text()
    for script_name, text in (("build-rootfs.sh", build_rootfs),
                              ("make-image.sh", make_image)):
        for marker in ("LICENSE", "NOTICE", "THIRD_PARTY_LICENSES.md", "SOURCE-OFFER.md"):
            if marker not in text:
                return f"{script_name} does not install {marker}"
    installer = (ROOT / "scripts/sane-install.sh").read_text()
    if 'die "license notices not found' not in installer:
        return "sane-install.sh does not fail closed when license notices are missing"
    if "WARNING: license notices not found" in installer:
        return "sane-install.sh still warns instead of failing closed on missing notices"

    for workflow in ("build-image.yml", "license-check.yml"):
        text = (WORKFLOW_DIR / workflow).read_text()
        if "Record build toolchain versions" not in text or \
                "gcc --version" not in text or "ldd --version" not in text:
            return f"{workflow} does not record build-host GCC/glibc versions"

    # Fixture check: a fake static-glibc ELF must be rejected without metadata
    # and accepted once complete static_glibc metadata is present.
    with tempfile.TemporaryDirectory(prefix="sane-license-fixture-") as tmp_name:
        tmp = Path(tmp_name)
        (tmp / "licenses").mkdir()
        fixture_docs = {
            "LICENSE": "MIT\n",
            "NOTICE": "LGPL-2.1\n" + "\n".join((*GLIBC_VERSIONS, "packages/demo/x/bin/demo")) + "\n",
            "THIRD_PARTY_LICENSES.md": "LGPL-2.1\n" + "\n".join((*GLIBC_VERSIONS, "packages/demo/x/bin/demo")) + "\n",
            "SOURCE-OFFER.md": "LGPL-2.1\nrelink\nthree years\nryuzarza@gmail.com\n"
                                + "\n".join((*GLIBC_VERSIONS, "packages/demo/x/bin/demo")) + "\n",
            "licenses/LGPL-2.1.txt": "GNU LESSER GENERAL PUBLIC LICENSE\nVersion 2.1\n",
            "licenses/glibc-LICENSES.txt": "GNU C Library\n",
            "licenses/glibc-2.43-COPYRIGHT.txt": "GNU C Library\n",
        }
        for rel, content in fixture_docs.items():
            (tmp / rel).write_text(content)
        demo = tmp / "packages/demo/x/bin/demo"
        demo.parent.mkdir(parents=True)
        demo.write_bytes(b"\x7fELF\x00\x00GLIBC_PRIVATE\x00GLIBC_TUNABLES\x00")

        allow_entry = {
            "path": "packages/demo/x/bin/demo",
            "license": "MIT",
            "source_ref": "fixture",
        }
        (tmp / "licenses/allowlist.json").write_text(json.dumps([allow_entry]))
        command = [
            sys.executable, str(ROOT / "scripts/check-license-artifacts.py"),
            "--repo-root", str(tmp), "--root", "packages",
            "--allowlist", "licenses/allowlist.json",
        ]
        rejected = subprocess.run(command, text=True, capture_output=True)
        if rejected.returncode == 0:
            return "license checker accepted a static-glibc ELF without metadata"

        allow_entry.update({
            "license": "MIT + LGPL-2.1 (embedded static glibc)",
            "static_glibc": {
                "package": "GNU C Library (glibc)",
                "version": GLIBC_VERSIONS[0],
                "source_ref": "fixture",
                "relink_ref": "SOURCE-OFFER.md#relink-kit-offer",
                "copyright_refs": ["licenses/LGPL-2.1.txt"],
            },
        })
        (tmp / "licenses/allowlist.json").write_text(json.dumps([allow_entry]))
        accepted = subprocess.run(command, text=True, capture_output=True)
        if accepted.returncode != 0:
            return ("license checker rejected a valid static-glibc fixture\n"
                    + accepted.stdout + accepted.stderr)
    return None


def test_ninit_glibc_provenance_validation() -> str | None:
    """Build-time provenance sidecars stay optional at docs time and are validated when present."""
    if "packages/*/.META/glibc-provenance" not in (ROOT / ".gitignore").read_text():
        return ".gitignore does not exclude generated packages/*/.META/glibc-provenance sidecars"
    entries = json.loads((ROOT / "licenses/allowlist.json").read_text())
    for path, sidecar_rel in (
            ("packages/ninit/x/sbin/init", "packages/ninit/.META/glibc-provenance"),
            ("packages/busybox/x/bin/busybox", "packages/busybox/.META/glibc-provenance")):
        matching = [entry for entry in entries if entry.get("path") == path]
        if not matching:
            return f"licenses/allowlist.json has no entry for {path}"
        if matching[0].get("glibc_provenance") != sidecar_rel:
            return f"licenses/allowlist.json {path} does not name {sidecar_rel}"
        if not matching[0].get("prebuilt_sha256"):
            return f"licenses/allowlist.json {path} has no prebuilt_sha256"
    for rel in ("NOTICE", "THIRD_PARTY_LICENSES.md", "SOURCE-OFFER.md"):
        if "glibc-provenance" not in (ROOT / rel).read_text():
            return f"{rel} does not document the glibc-provenance sidecar"
    if 'id="build-host-glibc-source"' not in (ROOT / "SOURCE-OFFER.md").read_text():
        return "SOURCE-OFFER.md is missing the build-host-glibc-source anchor"

    with tempfile.TemporaryDirectory(prefix="sane-ninit-provenance-") as tmp_name:
        tmp = Path(tmp_name)
        (tmp / "licenses").mkdir()
        artifact = b"\x7fELF\x00\x00GLIBC_PRIVATE\x00GLIBC_TUNABLES\x00"
        artifact_digest = hashlib.sha256(artifact).hexdigest()
        fixture_docs = {
            "LICENSE": "MIT\n",
            "NOTICE": "LGPL-2.1 2.43-2ubuntu2.9 packages/demo/x/bin/demo\n"
                       "build-host glibc glibc-provenance\n",
            "THIRD_PARTY_LICENSES.md": "LGPL-2.1 2.43-2ubuntu2.9 "
                                         "packages/demo/x/bin/demo\nbuild-host glibc glibc-provenance\n",
            "SOURCE-OFFER.md": "LGPL-2.1 2.43-2ubuntu2.9 packages/demo/x/bin/demo\n"
                                "relink three years ryuzarza@gmail.com\n"
                                "build-host glibc glibc-provenance\n"
                                '<a id="build-host-glibc-source"></a>\n',
            "licenses/LGPL-2.1.txt": "GNU LESSER GENERAL PUBLIC LICENSE\nVersion 2.1\n",
            "licenses/glibc-LICENSES.txt": "GNU C Library\n",
            "licenses/glibc-2.43-COPYRIGHT.txt": "GNU C Library\n",
        }
        for rel, content in fixture_docs.items():
            (tmp / rel).write_text(content)
        artifact_path = tmp / "packages/demo/x/bin/demo"
        artifact_path.parent.mkdir(parents=True)
        sidecar_path = tmp / "packages/demo/.META/glibc-provenance"
        sidecar_path.parent.mkdir(parents=True)

        def output(proc) -> str:
            return proc.stdout + proc.stderr

        def run_case(sidecar: str | None, prebuilt_sha: str,
                     payload: bytes = artifact):
            artifact_path.write_bytes(payload)
            if sidecar is None:
                if sidecar_path.exists():
                    sidecar_path.unlink()
            else:
                sidecar_path.write_text(sidecar)
            allow_entry = {
                "path": "packages/demo/x/bin/demo",
                "license": "MIT + LGPL-2.1 (embedded static glibc)",
                "source_ref": "fixture",
                "glibc_provenance": "packages/demo/.META/glibc-provenance",
                "prebuilt_sha256": prebuilt_sha,
                "static_glibc": {
                    "package": "GNU C Library (glibc)",
                    "version": "2.43-2ubuntu2.9",
                    "source_ref": "fixture",
                    "relink_ref": "SOURCE-OFFER.md#relink-kit-offer",
                    "copyright_refs": ["licenses/LGPL-2.1.txt"],
                },
            }
            (tmp / "licenses/allowlist.json").write_text(json.dumps([allow_entry]))
            return subprocess.run(
                [
                    sys.executable, str(ROOT / "scripts/check-license-artifacts.py"),
                    "--repo-root", str(tmp), "--root", "packages",
                    "--allowlist", "licenses/allowlist.json",
                ],
                text=True,
                capture_output=True,
            )

        def sidecar(variant: str, sha: str, version: str = "2.43-2ubuntu2.9",
                    distro: str = "ubuntu-26.04",
                    source_version: str = "2.43-2ubuntu2.9",
                    source: str = "https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9",
                    compiler: str = "gcc fixture") -> str:
            return (
                f"variant={variant}\n"
                "binary_path=packages/demo/x/bin/demo\n"
                f"sha256={sha}\n"
                f"glibc_version={version}\n"
                f"glibc_distro={distro}\n"
                "glibc_source_package=glibc\n"
                f"glibc_source_version={source_version}\n"
                f"glibc_source={source}\n"
                f"compiler={compiler}\n"
            )

        # Clean checkout / docs-only validation: no sidecar exists yet, and no
        # ELF payload is scanned. Documentation checks must still pass.
        if sidecar_path.exists():
            sidecar_path.unlink()
        clean_root = tmp / "clean"
        clean_root.mkdir()
        (tmp / "licenses/allowlist.json").write_text(json.dumps([{
            "path": "packages/demo/x/bin/demo",
            "license": "MIT + LGPL-2.1 (embedded static glibc)",
            "source_ref": "fixture",
            "glibc_provenance": "packages/demo/.META/glibc-provenance",
            "prebuilt_sha256": artifact_digest,
            "static_glibc": {
                "package": "GNU C Library (glibc)",
                "version": "2.43-2ubuntu2.9",
                "source_ref": "fixture",
                "relink_ref": "SOURCE-OFFER.md#relink-kit-offer",
                "copyright_refs": ["licenses/LGPL-2.1.txt"],
            },
        }]))
        docs_only = subprocess.run(
            [
                sys.executable, str(ROOT / "scripts/check-license-artifacts.py"),
                "--repo-root", str(tmp), "--root", str(clean_root),
                "--allowlist", "licenses/allowlist.json",
            ],
            text=True,
            capture_output=True,
        )
        if docs_only.returncode != 0:
            return ("checker rejected docs-only validation without a build-time sidecar\n"
                    + docs_only.stdout + docs_only.stderr)
        missing_sidecar = run_case(None, artifact_digest)
        if missing_sidecar.returncode == 0 or \
                "glibc provenance sidecar is missing" not in output(missing_sidecar):
            return "checker accepted a scanned ELF without its build-time provenance sidecar"
        valid_prebuilt = run_case(sidecar("prebuilt", artifact_digest), artifact_digest)
        if valid_prebuilt.returncode != 0:
            return ("checker rejected a valid prebuilt ninit provenance fixture\n"
                    + valid_prebuilt.stdout + valid_prebuilt.stderr)
        bad_prebuilt_sha = run_case(sidecar("prebuilt", "0" * 64), artifact_digest)
        if bad_prebuilt_sha.returncode == 0 or \
                "prebuilt glibc provenance sha256" not in output(bad_prebuilt_sha):
            return "checker accepted prebuilt provenance with a mismatched sha256"
        bad_prebuilt_version = run_case(
            sidecar("prebuilt", artifact_digest, version="9.9-fixture"), artifact_digest)
        if bad_prebuilt_version.returncode == 0 or \
                "prebuilt glibc provenance version" not in output(bad_prebuilt_version):
            return "checker accepted prebuilt provenance with a mismatched glibc version"
        bad_prebuilt_source = run_case(
            sidecar("prebuilt", artifact_digest, source="ftp://invalid.example/glibc"),
            artifact_digest)
        if bad_prebuilt_source.returncode == 0:
            return "checker accepted prebuilt provenance with a non-http(s) source URL"

        host_source = "https://sources.debian.org/src/glibc/2.41-12+deb13u4/"
        valid_host = run_case(
            sidecar("host-rebuild", artifact_digest, version="2.41-12+deb13u4",
                     distro="debian-13", source_version="2.41-12+deb13u4",
                     source=host_source),
            "f" * 64)
        if valid_host.returncode != 0:
            return ("checker rejected a valid host-rebuild ninit provenance fixture\n"
                    + valid_host.stdout + valid_host.stderr)
        reused_prebuilt = run_case(
            sidecar("host-rebuild", artifact_digest, version="2.41-12+deb13u4",
                     distro="debian-13", source_version="2.41-12+deb13u4",
                     source=host_source),
            artifact_digest)
        if reused_prebuilt.returncode == 0 or \
                "reuses the prebuilt sha256" not in output(reused_prebuilt):
            return "checker accepted host-rebuild provenance reusing the prebuilt sha256"
        stale_payload = run_case(
            sidecar("host-rebuild", artifact_digest, version="2.41-12+deb13u4",
                     distro="debian-13", source_version="2.41-12+deb13u4",
                     source=host_source),
            "f" * 64, payload=artifact + b"tampered")
        if stale_payload.returncode == 0 or \
                "glibc provenance sha256 mismatch" not in output(stale_payload):
            return "checker accepted a host-rebuild sidecar whose sha256 does not match the payload"
        bad_host_source = run_case(
            sidecar("host-rebuild", artifact_digest, version="2.41-12+deb13u4",
                     distro="debian-13", source_version="2.41-12+deb13u4",
                     source="https://sources.debian.org/src/glibc/other/"),
            "f" * 64)
        if bad_host_source.returncode == 0 or \
                "does not name glibc_source_version" not in output(bad_host_source):
            return "checker accepted a host-rebuild source URL without the glibc_source_version"
        anchor_ok = run_case(
            sidecar("host-rebuild", artifact_digest, version="2.41-12+deb13u4",
                     distro="unknown", source_version="2.41-12+deb13u4",
                     source="SOURCE-OFFER.md#build-host-glibc-source"),
            "f" * 64)
        if anchor_ok.returncode != 0:
            return ("checker rejected a host-rebuild provenance anchor present in SOURCE-OFFER.md\n"
                    + anchor_ok.stdout + anchor_ok.stderr)
        anchor_missing = run_case(
            sidecar("host-rebuild", artifact_digest, version="2.41-12+deb13u4",
                     distro="unknown", source_version="2.41-12+deb13u4",
                     source="SOURCE-OFFER.md#missing-anchor"),
            "f" * 64)
        if anchor_missing.returncode == 0 or \
                "missing from SOURCE-OFFER.md" not in output(anchor_missing):
            return "checker accepted a host-rebuild provenance anchor missing from SOURCE-OFFER.md"
        bad_variant = run_case(sidecar("bogus", artifact_digest), "f" * 64)
        if bad_variant.returncode == 0 or \
                "invalid glibc provenance variant" not in output(bad_variant):
            return "checker accepted an invalid glibc provenance variant"
    return None


def test_installer_license_preflight_order() -> str | None:
    script = (ROOT / "scripts/sane-install.sh").read_text()
    lines = script.splitlines()

    def first_line(needle: str) -> int | None:
        for number, line in enumerate(lines, 1):
            if needle in line:
                return number
        return None

    notice_resolution = first_line('NOTICE_BASE=""')
    notice_die = first_line('die "license notices not found')
    partition = first_line("# Step 1: Partitioning")
    copy = first_line('"$TARGET_ROOT/usr/share/doc/sane-linux/$notice_file"')
    if None in (notice_resolution, notice_die, partition, copy):
        return "sane-install.sh is missing license preflight/partition/copy landmarks"
    if not (notice_resolution < notice_die < partition):
        return (f"sane-install.sh must resolve and validate NOTICE_BASE before "
                f"partitioning (notice={notice_resolution}, die={notice_die}, "
                f"partition={partition})")
    if not (partition < copy):
        return "sane-install.sh should keep the notice copy after partitioning"
    late = [
        (number, line.strip()) for number, line in enumerate(lines, 1)
        if "NOTICE_BASE=" in line and number > partition
    ]
    if late:
        return f"sane-install.sh resolves NOTICE_BASE after partitioning: {late[0]}"
    return None


def test_security_scope_and_signing_freeze() -> str | None:
    for name in ("SECURITY.md", "SECURITY.id.md"):
        text = (ROOT / name).read_text().lower()
        for term in ("spm", "installer", "sane-accounts", "sane-net", "snapshot", "rollback"):
            if term not in text:
                return f"{name} does not cover {term}"
        if "frozen" not in text:
            return f"{name} does not record the frozen package-signature item"
    return None


def test_docs_sync() -> str | None:
    doc_readme = (ROOT / "doc/README.md").read_text()
    for command in ("start", "stop", "restart", "status"):
        if command not in doc_readme:
            return f"doc/README.md IPC list is missing {command}"
    for item in ("spm", "sane-install.sh", "sane-firstboot"):
        if item not in doc_readme:
            return f"doc/README.md structure is missing {item}"
    root_readme = (ROOT / "README.md").read_text()
    for item in ("boot-pipeline.md", "package-format.md", "package-manager.md"):
        if item not in root_readme:
            return f"root README documentation index is missing {item}"
    builder = (ROOT / "doc/distro-builder.md").read_text()
    image = (ROOT / "doc/distro-image-builder.md").read_text()
    if "distro-image-builder.md" not in builder or "distro-builder.md" not in image:
        return "builder docs do not cross-link each other"
    return None


def test_community_files() -> str | None:
    required = [
        "CONTRIBUTING.md", "CODE_OF_CONDUCT.md",
        ".github/ISSUE_TEMPLATE/bug_report.md",
        ".github/ISSUE_TEMPLATE/feature_request.md",
        ".github/ISSUE_TEMPLATE/config.yml",
        ".github/PULL_REQUEST_TEMPLATE.md", ".github/CODEOWNERS",
        ".github/dependabot.yml",
    ]
    for name in required:
        if not (ROOT / name).is_file():
            return f"missing community file: {name}"
    dependabot = (ROOT / ".github/dependabot.yml").read_text()
    if "github-actions" not in dependabot:
        return "dependabot.yml has no github-actions ecosystem"
    return None


def test_image_jobs_build_busybox_with_flock() -> str | None:
    """CI image/rootfs boot jobs must not use Ubuntu's prebuilt BusyBox, which lacks flock."""
    ci = WORKFLOW.read_text()
    if "BUSYBOX_MODE=source SANE_WEAK_DEFAULT_CREDS=1 SECS=40 sh ./scripts/test-integration.sh" not in ci:
        return "rootfs-distro integration test does not force BUSYBOX_MODE=source"
    lifecycle = ci.split("  boot-lifecycle:\n", 1)[1].split("\n  clawrza-packages:\n", 1)[0]
    source_at = lifecycle.find("BUSYBOX_MODE=source")
    image_at = lifecycle.find("make image")
    if source_at == -1 or image_at == -1 or source_at > image_at:
        return "boot-lifecycle does not build a source BusyBox before 'make image'"
    integration = (ROOT / "scripts/test-integration.sh").read_text()
    if "BUSYBOX_MODE=${BUSYBOX_MODE:-auto}" not in integration:
        return "test-integration.sh does not default to BUSYBOX_MODE=auto"
    make_image = (ROOT / "scripts/make-image.sh").read_text()
    if "lacks the flock applet required by spm" not in make_image:
        return "make-image.sh does not reject a BusyBox without the flock applet"
    return None


def test_static_analysis_gates() -> str | None:
    ci = (ROOT / ".github/workflows/ci.yml").read_text()
    if "cppcheck" not in ci:
        return "ci.yml has no cppcheck gate"
    workflow = ROOT / ".github/workflows/codeql.yml"
    if not workflow.is_file():
        return "codeql.yml is missing"
    codeql = workflow.read_text()
    for step in ("init", "analyze"):
        if not re.search(r"github/codeql-action/" + step + r"@[0-9a-f]{40}(?:\s|$)", codeql):
            return f"CodeQL {step} is not pinned to a 40-hex commit SHA"
    makefile = (ROOT / "Makefile").read_text()
    if "ubsan:" not in makefile or "-fsanitize=undefined" not in makefile:
        return "Makefile has no static UBSan target"
    if not (ROOT / "scripts/test-ubsan.sh").is_file():
        return "scripts/test-ubsan.sh is missing"
    return None


ACTION_USE = re.compile(r"^\s*(?:-\s+)?uses:\s*(\S+)", re.M)
MAKE_SEPARATORS = {"&&", "||", ";", "|", "&"}
# make options that take the next word as their argument
MAKE_OPTIONS_WITH_ARGUMENT = {
    "-C", "--directory", "-f", "--file", "-I", "--include-dir",
    "-l", "--load-average", "-o", "--old-file", "-W", "--what-if", "--eval",
}
SCRIPT_REF = re.compile(r"(?<![\w./-])(?:\./)?(scripts/[A-Za-z0-9_.-]+)")


def make_targets(line: str) -> list[str]:
    """Targets named by make invocations in one shell line.

    Options (with their arguments) and variable assignments are skipped, so
    `make VAR=1 target`, `make -C dir target` and `make -j 4 target` each
    yield just `target`. `-j` takes an OPTIONAL numeric argument, so
    `make -j missing-target` keeps `missing-target`.
    """
    try:
        words = shlex.split(line, comments=True)
    except ValueError:
        words = line.split()
    targets: list[str] = []
    expect_command = True
    in_make = False
    i = 0
    while i < len(words):
        word = words[i]
        i += 1
        if word in MAKE_SEPARATORS:
            expect_command = True
            in_make = False
            continue
        if expect_command:
            # Prefixes that keep the command position: sudo/env, their options,
            # and VAR=value assignments (`CI=1 make target`).
            if word in ("sudo", "env") or word.startswith("-") or \
                    re.match(r"^[A-Za-z_]\w*=", word):
                continue
            if word == "make":
                in_make = True
                expect_command = False
                continue
            expect_command = False
            continue
        if not in_make:
            continue
        if word in ("-j", "--jobs"):
            # GNU make: the argument is optional and only a number.
            if i < len(words) and words[i].isdigit():
                i += 1
            continue
        if word in MAKE_OPTIONS_WITH_ARGUMENT:
            i += 1
            continue
        if word.startswith("-"):
            continue
        if re.match(r"^[A-Za-z_]\w*=", word):
            continue
        if re.fullmatch(r"\d*[<>]+", word):
            # Separate redirection token: its operand is not a target.
            i += 1
            continue
        if re.match(r"^\d*[<>]", word):
            continue
        targets.append(word)
    return targets


def test_actions_are_pinned_and_consistent() -> str | None:
    pins: dict[str, tuple[str, str]] = {}
    for workflow in workflow_files():
        for action in ACTION_USE.findall(workflow.read_text()):
            if action.startswith("./"):
                continue
            name, _, revision = action.partition("@")
            if not re.fullmatch(r"[0-9a-f]{40}", revision):
                return f"{workflow.name}: {name} is not pinned to a 40-hex commit SHA: {action}"
            if name in pins and pins[name][0] != revision:
                other_revision, other_file = pins[name]
                return (f"{workflow.name}: {name}@{revision} disagrees with "
                        f"{other_file} pin {other_revision}")
            pins.setdefault(name, (revision, workflow.name))
    return None


def test_license_audit_workflow_triggers() -> str | None:
    workflow = (WORKFLOW_DIR / "license-audit.yml").read_text()
    if not re.search(r"^  pull_request:", workflow, re.M):
        return "license-audit.yml lacks a pull_request trigger for PR-only branches"
    if not re.search(r"^  workflow_dispatch:", workflow, re.M):
        return "license-audit.yml lacks workflow_dispatch"
    if not re.search(r"^  issue_comment:", workflow, re.M):
        return "license-audit.yml lacks issue_comment"
    if "github.event_name == 'pull_request'" not in workflow:
        return "license-audit.yml job condition does not allow pull_request events"
    if "github.event.pull_request.number" not in workflow:
        return "license-audit.yml does not map pull_request.number into INPUT_PR_NUMBER"
    if "github.event.pull_request.head.repo.full_name == github.repository" not in workflow:
        return "license-audit.yml does not skip fork pull requests (LLM secrets unavailable)"
    return None


def test_workflows_use_least_privilege_permissions() -> str | None:
    for workflow in workflow_files():
        header = workflow.read_text().partition("\njobs:\n")[0]
        match = re.search(r"^permissions:[ \t]*(.*)$", header, re.M)
        if match is None:
            return f"{workflow.name} has no top-level permissions block"
        inline = match.group(1).split("#", 1)[0].strip()
        if inline:
            # An inline form is only acceptable when it grants nothing at all.
            if inline != "{}":
                return f"{workflow.name} has an unsupported top-level permissions form"
            continue
        block = re.search(r"^permissions:[ \t]*\n((?:[ \t]+.*\n?)*)", header, re.M)
        if block is None:
            return f"{workflow.name} has an unsupported top-level permissions form"
        for line in block.group(1).splitlines():
            match = re.match(r"\s*([\w-]+):\s*(\S+)", line)
            if match and match.group(2) not in ("read", "none"):
                return (f"{workflow.name}: top-level permission "
                        f"{match.group(1)}: {match.group(2)} is broader than read")
    return None


def test_workflow_commands_reference_existing_make_targets_and_scripts() -> str | None:
    makefile = (ROOT / "Makefile").read_text()
    # Targets may be spelled through variables ($(TESTBIN): ...), so expand the
    # simple assignments before collecting the target names.
    values = dict(re.findall(r"^(\w+)\s*[?:]?=\s*([^\s$][^\n]*)$", makefile, re.M))
    expanded = makefile
    for name, value in values.items():
        expanded = expanded.replace(f"$({name})", value.strip())
    targets: set[str] = set()
    for line in expanded.splitlines():
        if not line or line[0] == "\t" or line.lstrip().startswith("#"):
            continue
        match = re.match(r"^([^:=#]+):(?!=)", line)
        if not match:
            continue
        # A rule may list several targets (`fuzz test-fuzz:`): collect all.
        for name in match.group(1).split():
            if re.fullmatch(r"[A-Za-z0-9][\w-]*", name):
                targets.add(name)
    for workflow in workflow_files():
        for block in run_blocks(workflow.read_text()):
            for line in block.splitlines():
                if line.lstrip().startswith("#"):
                    continue
                for target in make_targets(line):
                    if target not in targets:
                        return f"{workflow.name}: make target {target!r} is not defined in Makefile"
                for script in SCRIPT_REF.findall(line):
                    if not (ROOT / script).is_file():
                        return f"{workflow.name}: referenced script {script!r} does not exist"
    return None


def test_make_command_parsing() -> str | None:
    cases = {
        "make VAR=1 build": ["build"],
        "make -C distro image": ["image"],
        "make -j 4 ninit-test": ["ninit-test"],
        "make -j4 ninit-test": ["ninit-test"],
        "sudo make install": ["install"],
        "CI=1 make missing-target": ["missing-target"],
        "sudo env VAR=1 make missing-target": ["missing-target"],
        "sudo -E make test": ["test"],
        "make clean && make test": ["clean", "test"],
        "echo make not-a-target": [],
    }
    for line, expected in cases.items():
        got = make_targets(line)
        if got != expected:
            return f"{line!r} parsed as {got}, expected {expected}"
    return None


def test_image_boot_archive_links() -> str | None:
    """Archived boot reports link to the console logs produced by the same run."""
    with tempfile.TemporaryDirectory(prefix="sane-boot-archive-") as tmp_name:
        tmp = Path(tmp_name)
        distro = tmp / "distro"
        report_dir = tmp / "report"
        fakebin = tmp / "bin"
        distro.mkdir()
        report_dir.mkdir()
        fakebin.mkdir()
        image = distro / "test.img"
        image.write_bytes(b"\0" * 4096)
        fake_qemu = fakebin / "qemu-system-x86_64"
        fake_qemu.write_text("#!/bin/sh\nexit 0\n")
        fake_qemu.chmod(0o755)
        env = os.environ.copy()
        env["DISTRO_DIR"] = str(distro)
        env["REPORT_DIR"] = str(report_dir)
        env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
        proc = subprocess.run(
            ["bash", str(ROOT / "scripts/test-image-boot.sh"),
             "--image", str(image), "--bios"],
            env=env, text=True, capture_output=True, timeout=30,
        )
        reports = sorted(report_dir.glob("boot-test-report-*.md"))
        if len(reports) != 1:
            return (f"expected one timestamped boot report, found {[p.name for p in report_dir.iterdir()]}"
                    f"\n{proc.stdout}{proc.stderr}")
        report_text = reports[0].read_text()
        links = re.findall(r"\]\(\./([^)]+)\)", report_text)
        if len(links) < 2:
            return f"boot report does not contain console log links\n{report_text}"
        for link in links:
            if link in ("qemu-image-console-bios.log", "qemu-image-console-uefi.log"):
                return f"boot report links to a stale static console log: {link}"
            if not (report_dir / link).is_file():
                return f"boot report links to missing console log: {link}"
        if not any(name.startswith("qemu-image-console-bios-") for name in links):
            return f"boot report BIOS link is not timestamped: {links}"
        if not any(name.startswith("qemu-image-console-uefi-") for name in links):
            return f"boot report UEFI link is not timestamped: {links}"

    archive_dir = ROOT / "doc/archives"
    for md in sorted(archive_dir.glob("*.md")):
        text = md.read_text(errors="replace")
        for target in re.findall(r"\]\(\./([^)]+)\)", text):
            if not (md.parent / target).exists():
                return f"{md.name} links to missing archive file: ./{target}"
    return None


def main() -> int:
    tests = [
        ("static gate rejects missing artifact and accepts a static build", test_static_gate),
        ("workflow environment builds and runs production and test binaries", test_workflow_builds_and_runs_both_binaries),
        ("cgroup snapshots tolerate no matches and detect leaks", test_cgroup_snapshots_allow_no_matches_and_detect_leaks),
        ("installer boot check uses KVM host CPU or TCG -cpu max", test_installer_boot_uses_cpu_compatible_qemu_args),
        ("third-party license notice covers bundled components", test_third_party_licenses),
        ("license compliance artifacts cover static glibc and fail closed", test_license_compliance_artifacts),
        ("glibc provenance sidecars are build-time only and keep prebuilt/host-rebuild validated and distinct", test_ninit_glibc_provenance_validation),
        ("installer license notice preflight runs before partitioning", test_installer_license_preflight_order),
        ("security policy covers all components and freezes SPM signing", test_security_scope_and_signing_freeze),
        ("documentation index and IPC list are current", test_docs_sync),
        ("boot archive reports link to this run's timestamped console logs", test_image_boot_archive_links),
        ("community and dependabot files exist", test_community_files),
        ("image/rootfs CI jobs build a BusyBox with the flock applet", test_image_jobs_build_busybox_with_flock),
        ("static analysis and UBSan gates are configured", test_static_analysis_gates),
        ("workflow actions are SHA-pinned and pinned consistently", test_actions_are_pinned_and_consistent),
        ("license-audit workflow is triggerable from PRs, manual dispatch and owner comments", test_license_audit_workflow_triggers),
        ("workflows declare least-privilege top-level permissions", test_workflows_use_least_privilege_permissions),
        ("make command parsing skips options and assignments", test_make_command_parsing),
        ("workflow commands reference existing make targets and scripts", test_workflow_commands_reference_existing_make_targets_and_scripts),
    ]
    failures = 0
    for name, test in tests:
        try:
            detail = test()
        except Exception as exc:  # one broken check must not hide the rest
            detail = f"raised {type(exc).__name__}: {exc}"
        if detail is None:
            print(f"PASS: {name}")
        else:
            failures += 1
            print(f"FAIL: {name}\n{detail}")
    print(f"RESULT: {len(tests) - failures} passed, {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
