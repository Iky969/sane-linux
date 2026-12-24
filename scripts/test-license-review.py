#!/usr/bin/env python3
"""Regression tests for scripts/license_review.py (diff source + truncation disclosure)."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/license_review.py"


def load_module():
    spec = importlib.util.spec_from_file_location("license_review", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=cwd, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


@contextlib.contextmanager
def working_directory(path: Path):
    previous = Path.cwd()
    os.chdir(path)
    try:
        yield
    finally:
        os.chdir(previous)


def test_root_commit_patch(module) -> str | None:
    with tempfile.TemporaryDirectory(prefix="sane-license-review-root-") as tmp_name:
        tmp = Path(tmp_name)
        git(tmp, "init", "-q")
        git(tmp, "config", "user.email", "test@example.invalid")
        git(tmp, "config", "user.name", "Test")
        (tmp / "a.txt").write_text("hello-license-fixture\n")
        (tmp / "ignored.lock").write_text("lock\n")
        (tmp / "dist").mkdir()
        (tmp / "dist/out.bin").write_text("dist\n")
        git(tmp, "add", "a.txt", "ignored.lock", "dist/out.bin")
        git(tmp, "commit", "-qm", "root commit")
        with working_directory(tmp):
            diff = module.get_local_diff()
        if "diff --git a/a.txt b/a.txt" not in diff:
            return "root commit fallback did not emit a real patch for a.txt"
        if "+hello-license-fixture" not in diff:
            return "root commit fallback omitted the added source line"
        if "ignored.lock" in diff or "dist/out.bin" in diff:
            return "root commit patch did not honor lock/dist exclusions"
        if "files changed" in diff or "@@" not in diff:
            return "root commit fallback emitted commit statistics instead of a patch"
    return None


def test_shallow_clone_fetches_parent(module) -> str | None:
    with tempfile.TemporaryDirectory(prefix="sane-license-review-shallow-") as tmp_name:
        tmp = Path(tmp_name)
        origin = tmp / "origin"
        clone = tmp / "shallow"
        origin.mkdir()
        git(origin, "init", "-q")
        git(origin, "config", "user.email", "test@example.invalid")
        git(origin, "config", "user.name", "Test")
        (origin / "f.txt").write_text("first\n")
        git(origin, "add", "f.txt")
        git(origin, "commit", "-qm", "first")
        (origin / "f.txt").write_text("first\nsecond\n")
        git(origin, "commit", "-qam", "second")
        subprocess.run(
            ["git", "clone", "-q", "--depth", "1", f"file://{origin}", str(clone)],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        with working_directory(clone):
            if subprocess.run(
                ["git", "rev-parse", "--verify", "HEAD~1"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode == 0:
                return "shallow clone fixture unexpectedly already has HEAD~1"
            try:
                diff = module.get_local_diff()
            except Exception as exc:
                return f"shallow clone diff failed instead of fetching parent: {exc}"
            if subprocess.run(
                ["git", "rev-parse", "--verify", "HEAD~1"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode != 0:
                return "shallow clone fallback did not fetch the parent commit"
        if "diff --git a/f.txt b/f.txt" not in diff or "+second" not in diff:
            return "shallow clone fallback did not return the parent..HEAD patch"
        if "+first" in diff:
            return "shallow clone fallback included unrelated first-commit content"
        if "files changed" in diff:
            return "shallow clone fallback returned a diffstat"
    return None


def test_missing_parent_fails_closed(module) -> str | None:
    with tempfile.TemporaryDirectory(prefix="sane-license-review-no-parent-") as tmp_name:
        tmp = Path(tmp_name)
        origin = tmp / "origin"
        clone = tmp / "shallow"
        origin.mkdir()
        git(origin, "init", "-q")
        git(origin, "config", "user.email", "test@example.invalid")
        git(origin, "config", "user.name", "Test")
        (origin / "f.txt").write_text("one\n")
        git(origin, "add", "f.txt")
        git(origin, "commit", "-qm", "first")
        (origin / "f.txt").write_text("one\ntwo\n")
        git(origin, "commit", "-qam", "second")
        subprocess.run(
            ["git", "clone", "-q", "--depth", "1", f"file://{origin}", str(clone)],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        git(clone, "remote", "remove", "origin")
        with working_directory(clone):
            try:
                module.get_local_diff()
            except module.InsufficientHistoryError as exc:
                if "insufficient git history" not in str(exc) and "parent commit" not in str(exc):
                    return f"insufficient-history error is not descriptive: {exc}"
                return None
            except Exception as exc:
                return f"missing parent raised {type(exc).__name__} instead of InsufficientHistoryError: {exc}"
            return "missing parent unexpectedly produced a diff"
    return None


def test_truncation_warning_in_all_outputs(module) -> str | None:
    saved_max = module.MAX_DIFF_CHARS
    saved_get_pr_diff = module.get_pr_diff
    saved_call_llm = module.call_llm
    saved_github_api = module.github_api
    saved_env = os.environ.copy()
    try:
        with tempfile.TemporaryDirectory(prefix="sane-license-review-main-") as tmp_name:
            tmp = Path(tmp_name)
            summary_path = tmp / "summary.md"
            captured: dict = {}

            module.MAX_DIFF_CHARS = 40
            module.get_pr_diff = lambda repo, pr_number, token: "x" * 200
            module.call_llm = lambda api_key, model, base_url, system_prompt, diff_text: (
                captured.__setitem__("diff", diff_text) or
                "Status: PASS\nSummary: fixture PASS\n"
            )

            def fake_github_api(url, token, accept="application/vnd.github+json",
                                 method="GET", body=None):
                captured["api_url"] = url
                captured["api_method"] = method
                captured["api_body"] = body
                return "{}"

            module.github_api = fake_github_api
            os.environ.update({
                "LLM_API_KEY": "test-key",
                "LLM_MODEL_API": "test-model",
                "LLM_URL_API": "http://127.0.0.1:9",
                "GITHUB_TOKEN": "test-token",
                "GITHUB_REPOSITORY": "owner/repo",
                "INPUT_PR_NUMBER": "128",
                "GITHUB_STEP_SUMMARY": str(summary_path),
            })
            os.environ.pop("ISSUE_NUMBER", None)

            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                module.main()
            stdout_text = stdout.getvalue()
            summary_text = summary_path.read_text()
            comment_body = captured.get("api_body", {}).get("body", "")

            model_diff = captured.get("diff", "")
            if "[TRUNCATED: diff exceeded token limit]" not in model_diff:
                return "truncation marker was not sent to the model"
            if len(model_diff) > module.MAX_DIFF_CHARS + len(
                    "\n\n[TRUNCATED: diff exceeded token limit]"):
                return "diff was not actually truncated to MAX_DIFF_CHARS"
            for label, text in (
                ("stdout", stdout_text),
                ("GITHUB_STEP_SUMMARY", summary_text),
                ("PR comment", comment_body),
            ):
                if "INCOMPLETE AUDIT - DIFF WAS TRUNCATED" not in text:
                    return f"truncation warning missing from {label}"
                if "MUST NOT be treated as an unqualified PASS" not in text:
                    return f"truncation warning lacks unqualified-PASS disclaimer in {label}"
                if "Status: PASS" not in text:
                    return f"model result missing from {label}"
            if captured.get("api_method") != "POST" or "issues/128/comments" not in captured.get("api_url", ""):
                return "PR comment was not posted to the PR comments endpoint"

            # A short diff must not claim truncation.
            summary_short = tmp / "summary-short.md"
            captured.clear()
            module.get_pr_diff = lambda repo, pr_number, token: "short diff"
            os.environ["GITHUB_STEP_SUMMARY"] = str(summary_short)
            stdout_short = io.StringIO()
            with contextlib.redirect_stdout(stdout_short):
                module.main()
            short_texts = (
                stdout_short.getvalue(),
                summary_short.read_text(),
                captured.get("api_body", {}).get("body", ""),
            )
            for text in short_texts:
                if "INCOMPLETE AUDIT - DIFF WAS TRUNCATED" in text:
                    return "truncation warning appeared for a non-truncated diff"
    finally:
        module.MAX_DIFF_CHARS = saved_max
        module.get_pr_diff = saved_get_pr_diff
        module.call_llm = saved_call_llm
        module.github_api = saved_github_api
        os.environ.clear()
        os.environ.update(saved_env)
    return None


def main() -> int:
    module = load_module()
    tests = [
        ("root commit produces a patch, not a diffstat", lambda: test_root_commit_patch(module)),
        ("shallow clone fetches the parent before diffing", lambda: test_shallow_clone_fetches_parent(module)),
        ("missing parent fails closed with insufficient-history error", lambda: test_missing_parent_fails_closed(module)),
        ("truncation warning appears in stdout, summary and PR comment", lambda: test_truncation_warning_in_all_outputs(module)),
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
