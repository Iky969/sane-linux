#!/usr/bin/env python3
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

MAX_DIFF_CHARS = 12000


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


def get_local_diff():
    try:
        subprocess.check_output(["git", "rev-parse", "HEAD~1"], stderr=subprocess.DEVNULL)
        cmd = ["git", "diff", "HEAD~1", "HEAD", "--", ".", ":(exclude)*.lock", ":(exclude)dist/*"]
    except Exception:
        cmd = ["git", "show", "--stat", "--oneline"]
    out = subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT)
    return out


def call_llm(api_key, model, base_url, system_prompt, diff_text):
    base_url = base_url.rstrip("/")
    url = base_url if base_url.endswith("/chat/completions") else base_url + "/chat/completions"

    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": f"Repository diff to audit:\n\n{diff_text}"},
        ],
        "temperature": 0.1,
        "max_tokens": 800,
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

    prompt_path = "scripts/licenseAuditPrompt.txt"
    system_prompt = (
        open(prompt_path, encoding="utf-8").read()
        if os.path.exists(prompt_path)
        else "Audit the following repository diff for open-source license compliance."
    )

    try:
        if pr_number and token and repo:
            diff = get_pr_diff(repo, pr_number, token)
        else:
            diff = get_local_diff()
    except Exception as e:
        print(f"ERROR fetching diff: {e}")
        sys.exit(1)

    if len(diff) > MAX_DIFF_CHARS:
        diff = diff[:MAX_DIFF_CHARS] + "\n\n[TRUNCATED: diff exceeded token limit]"

    try:
        result = call_llm(api_key, model, base_url, system_prompt, diff)
    except urllib.error.HTTPError as e:
        print(f"HTTP Error {e.code}: {e.read().decode('utf-8', errors='replace')}")
        sys.exit(1)
    except Exception as e:
        print(f"ERROR calling LLM: {e}")
        sys.exit(1)

    header = f"## AI License Audit (PR #{pr_number})\n\n" if pr_number else "## AI License Audit (Latest Commit)\n\n"
    print(result)

    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as f:
            f.write(header + result + "\n")

    if pr_number and token and repo:
        try:
            comment_url = f"https://api.github.com/repos/{repo}/issues/{pr_number}/comments"
            github_api(comment_url, token, method="POST", body={"body": header + result})
            print(f"Posted audit comment to PR #{pr_number}.")
        except Exception as e:
            print(f"WARN: failed to post PR comment: {e}")


if __name__ == "__main__":
    main()
