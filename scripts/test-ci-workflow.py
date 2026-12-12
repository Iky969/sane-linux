#!/usr/bin/env python3
"""Regression checks for the CI build gate, workflow hygiene and cgroup snapshots."""
from __future__ import annotations

import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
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


def main() -> int:
    tests = [
        ("static gate rejects missing artifact and accepts a static build", test_static_gate),
        ("workflow environment builds and runs production and test binaries", test_workflow_builds_and_runs_both_binaries),
        ("cgroup snapshots tolerate no matches and detect leaks", test_cgroup_snapshots_allow_no_matches_and_detect_leaks),
        ("installer boot check uses KVM host CPU or TCG -cpu max", test_installer_boot_uses_cpu_compatible_qemu_args),
        ("third-party license notice covers bundled components", test_third_party_licenses),
        ("security policy covers all components and freezes SPM signing", test_security_scope_and_signing_freeze),
        ("documentation index and IPC list are current", test_docs_sync),
        ("community and dependabot files exist", test_community_files),
        ("static analysis and UBSan gates are configured", test_static_analysis_gates),
        ("workflow actions are SHA-pinned and pinned consistently", test_actions_are_pinned_and_consistent),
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
