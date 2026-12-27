#!/usr/bin/env python3
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

MAX_DIFF_CHARS = 300000
DIFF_EXCLUDES = (":(exclude)*.lock", ":(exclude)dist/*")


class InsufficientHistoryError(RuntimeError):
    """Raised when the local checkout cannot provide the commit's parent/patch."""


def github_api(url, token, accept="application/vnd.github+json", method="GET", body=None):
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": accept,
        "X-GitHub-Api-Version": "2022-11-28",
    }
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    else:
        data = None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read().decode("utf-8", errors="replace")


def get_pr_diff(repo, pr_number, token):
    url = f"https://api.github.com/repos/{repo}/pulls/{pr_number}"
    return github_api(url, token, accept="application/vnd.github.v3.diff")


def _commit_parent():
    """Return HEAD's first parent SHA, or None for a genuine root commit.

    `git rev-list` hides parents in shallow clones (treating the shallow
    boundary as a root), so read the raw commit object instead. A shallow
    commit still carries its `parent` header, which lets us distinguish
    missing history from a real root commit.
    """
    try:
        raw = subprocess.check_output(
            ["git", "cat-file", "-p", "HEAD"],
            text=True,
            stderr=subprocess.STDOUT,
        )
    except FileNotFoundError as exc:
        raise InsufficientHistoryError("git executable is not available") from exc
    except subprocess.CalledProcessError as exc:
        detail = (exc.output or "").strip()
        raise InsufficientHistoryError(
            f"cannot read HEAD commit to generate a source diff: {detail}"
        ) from exc
    for line in raw.splitlines():
        if not line:
            break
        if line.startswith("parent "):
            parts = line.split()
            if len(parts) >= 2:
                return parts[1]
    return None


def _commit_exists(rev):
    proc = subprocess.run(
        ["git", "cat-file", "-e", f"{rev}^{{commit}}"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return proc.returncode == 0


def _try_fetch_parent(parent):
    """Try to fetch a missing parent in a shallow clone before giving up."""
    proc = subprocess.run(
        ["git", "remote"],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    remotes = proc.stdout.split() if proc.returncode == 0 else []
    if not remotes:
        return False
    ordered = (["origin"] if "origin" in remotes else []) + [
        remote for remote in remotes if remote != "origin"
    ]
    for remote in ordered:
        fetches = (
            ["git", "fetch", "--no-tags", "--deepen=1", remote],
            ["git", "fetch", "--no-tags", "--deepen=2", remote],
        )
        for cmd in fetches:
            try:
                fetch = subprocess.run(
                    cmd,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    timeout=120,
                )
            except (OSError, subprocess.SubprocessError):
                continue
            if fetch.returncode == 0 and _commit_exists(parent):
                return True
    return False


def _git_diff(args):
    proc = subprocess.run(
        ["git", *args],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise InsufficientHistoryError(f"git diff failed: {detail}")
    return proc.stdout


def get_local_diff():
    parent = _commit_parent()
    if parent is None:
        # Genuine root commit: show its full patch against the empty tree.
        return _git_diff([
            "diff-tree", "--no-commit-id", "--patch", "--root", "HEAD", "--",
            ".", *DIFF_EXCLUDES,
        ])
    if not _commit_exists(parent):
        if not _try_fetch_parent(parent):
            raise InsufficientHistoryError(
                "insufficient git history: parent commit "
                f"{parent} of HEAD is unavailable; fetch the parent commit "
                "(for example with actions/checkout fetch-depth: 2) or run "
                "the audit with a pull request number"
            )
    return _git_diff(["diff", parent, "HEAD", "--", ".", *DIFF_EXCLUDES])


def prepare_diff(diff):
    """Return (diff_for_model, truncated, original_length)."""
    original_length = len(diff)
    if original_length > MAX_DIFF_CHARS:
        return (
            diff[:MAX_DIFF_CHARS] + "\n\n[TRUNCATED: diff exceeded token limit]",
            True,
            original_length,
        )
    return diff, False, original_length


def build_report(header, result, truncated, original_length):
    """Build the published report; incomplete coverage is always disclosed."""
    warning = ""
    if truncated:
        warning = (
            "> **WARNING: INCOMPLETE AUDIT - DIFF WAS TRUNCATED.** "
            f"The diff was {original_length} characters; only the first "
            f"{MAX_DIFF_CHARS} characters were sent to the model, so later "
            "changes were NOT reviewed. This report is partial and MUST NOT "
            "be treated as an unqualified PASS.\n\n"
        )
    return header + warning + result


def call_llm(api_key, model, base_url, system_prompt, diff_text):
    base_url = base_url.rstrip("/")
    url = base_url if base_url.endswith("/chat/completions") else base_url + "/chat/completions"

    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": f"Repository diff to audit:\n\n{diff_text}"},
        ],
        "temperature": 0.7,
        "max_tokens": 1000000,
    }

    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {api_key}",
        },
        method="POST",
    )

    with urllib.request.urlopen(req, timeout=90) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return data["choices"][0]["message"]["content"]


def main():
    api_key = os.environ.get("LLM_API_KEY")
    model = os.environ.get("LLM_MODEL_API")
    base_url = os.environ.get("LLM_URL_API")
    token = os.environ.get("GITHUB_TOKEN")
    repo = os.environ.get("GITHUB_REPOSITORY")

    if not api_key or not model or not base_url:
        print("ERROR: LLM_API_KEY / LLM_MODEL_API / LLM_URL_API secrets are incomplete.")
        sys.exit(1)

    pr_number = (os.environ.get("INPUT_PR_NUMBER") or os.environ.get("ISSUE_NUMBER") or "").strip()

    prompt_path = os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "licenseAuditPrompt.txt"
    )
    system_prompt = (
        open(prompt_path, encoding="utf-8").read()
        if os.path.exists(prompt_path)
        else "Audit the following repository diff for open-source license compliance."
    )

    try:
        if pr_number and token and repo:
            raw_diff = get_pr_diff(repo, pr_number, token)
        else:
            raw_diff = get_local_diff()
    except Exception as e:
        print(f"ERROR fetching diff: {e}")
        sys.exit(1)

    diff, truncated, original_length = prepare_diff(raw_diff)

    try:
        result = call_llm(api_key, model, base_url, system_prompt, diff)
    except urllib.error.HTTPError as e:
        print(f"HTTP Error {e.code}: {e.read().decode('utf-8', errors='replace')}")
        sys.exit(1)
    except Exception as e:
        print(f"ERROR calling LLM: {e}")
        sys.exit(1)

    header = (
        f"## AI License Audit (PR #{pr_number})\n\n"
        if pr_number
        else "## AI License Audit (Latest Commit)\n\n"
    )
    report = build_report(header, result, truncated, original_length)
    print(report)

    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as f:
            f.write(report + "\n")

    if pr_number and token and repo:
        try:
            comment_url = f"https://api.github.com/repos/{repo}/issues/{pr_number}/comments"
            github_api(comment_url, token, method="POST", body={"body": report})
            print(f"Posted audit comment to PR #{pr_number}.")
        except Exception as e:
            print(f"WARN: failed to post PR comment: {e}")


if __name__ == "__main__":
    main()
