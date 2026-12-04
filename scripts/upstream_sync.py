#!/usr/bin/env python3
"""Preview or publish a stable BiliFast release to the fork's sync branch."""

import argparse
import hashlib
import json
import os
import subprocess
import tempfile
from pathlib import Path
from urllib.parse import quote, urlencode
from urllib.request import urlopen

FORK = "salileoss/BiliFast"
UPSTREAM = "KaiC5504/BiliFast"
MAINTAINER = "salileoss"
SYNC_BRANCH = "automation/upstream-sync"
SYNC_REF = f"refs/heads/{SYNC_BRANCH}"
FORK_URL = f"https://github.com/{FORK}"
UPSTREAM_URL = f"https://github.com/{UPSTREAM}"
ISSUE_MARKER = "<!-- bilifast-upstream-sync-conflict -->"
IPA_CHECK = "Build unsigned iPhone IPA"
ACTIONS_CHECK_APP_ID = 15368
CI_WORKFLOW = "upstream-sync-ci.yml"
REVIEW_PENDING = "<!-- upstream-sync-review-pending -->"


def git(repo, *args, check=True):
    return subprocess.run(["git", *args], cwd=repo, check=check, stdout=subprocess.PIPE)


def ancestor(repo, first, second):
    result = git(repo, "merge-base", "--is-ancestor", first, second, check=False)
    if result.returncode != 1:
        result.check_returncode()
    return result.returncode == 0


class MergeConflict(Exception):
    def __init__(self, phase, files):
        self.phase = phase
        self.files = sorted({file.decode("utf-8", errors="replace") for file in files})


def merge(repo, first, second, message):
    if ancestor(repo, second, first):
        return first
    if ancestor(repo, first, second):
        return second
    result = git(repo, "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z",
                 first, second, check=False)
    tree, *files = result.stdout.rstrip(b"\0").split(b"\0")
    if result.returncode == 1 and files:
        raise MergeConflict(message, files)
    result.check_returncode()
    return git(repo, "-c", "user.name=BiliFast upstream sync",
               "-c", "user.email=upstream-sync@users.noreply.github.com",
               "commit-tree", tree.decode("ascii"), "-p", first, "-p", second,
               "-m", message).stdout.decode("ascii").strip()


def gh(path="", *, pages=False, method="GET", data=None):
    endpoint = f"repos/{FORK}/{path}" if path else f"repos/{FORK}"
    args = ["gh", "api", "--method", method, endpoint]
    if pages:
        args += ["--paginate", "--slurp"]
    if data is not None:
        args += ["--input", "-"]
    result = subprocess.run(args, input=json.dumps(data) if data is not None else None,
                            capture_output=True, encoding="utf-8")
    if result.returncode:
        raise RuntimeError(f"GitHub API {method} {endpoint}: {result.stderr.strip()}")
    if not result.stdout.strip():
        return None
    response = json.loads(result.stdout)
    return [item for page in response for item in page] if pages else response


def latest_release():
    with urlopen(f"https://api.github.com/repos/{UPSTREAM}/releases/latest", timeout=30) as response:
        release = json.load(response)
    if release["draft"] or release["prerelease"] or not release["published_at"]:
        raise RuntimeError("The upstream latest release is not a published stable release")
    return release


def fetch(repo, base_branch, tag):
    git(repo, "init", "--bare", "--quiet")
    base_ref = f"refs/heads/{base_branch}"
    refs = git(repo, "ls-remote", "--refs", FORK_URL, SYNC_REF).stdout
    refspecs = [f"{base_ref}:refs/sync/base"]
    if refs:
        refspecs.append(f"{SYNC_REF}:refs/sync/current")
    git(repo, "fetch", "--no-tags", "--quiet", FORK_URL, *refspecs)
    tag_ref = f"refs/tags/{tag}"
    git(repo, "check-ref-format", tag_ref)
    git(repo, "fetch", "--no-tags", "--quiet", UPSTREAM_URL, f"{tag_ref}:refs/sync/upstream")
    base = git(repo, "rev-parse", "refs/sync/base").stdout.decode("ascii").strip()
    sync = git(repo, "rev-parse", "refs/sync/current").stdout.decode("ascii").strip() if refs else None
    revision = git(repo, "rev-parse", "refs/sync/upstream^{commit}").stdout.decode("ascii").strip()
    return base, sync, revision


def report(message):
    print(message)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as file:
            file.write(f"{message}\n\n")


def conflict_issue(has_issues):
    if not has_issues:
        return None
    issues = gh("issues?state=all&per_page=100", pages=True)
    return next((issue for issue in issues if "pull_request" not in issue
                 and ISSUE_MARKER in (issue["body"] or "")), None)


def report_conflict(issue, conflict, source, revision, run_url, dry_run, has_issues):
    files = json.dumps(conflict.files, ensure_ascii=True)
    fingerprint = hashlib.sha256(f"{revision}\n{files}".encode()).hexdigest()
    marker = f"<!-- upstream-sync-conflict: {fingerprint} -->"
    report(f"{conflict.phase} stopped on conflicts in {files}.")
    if issue and marker in (issue["body"] or "") and (
        issue["state"] == "closed" or any(user["login"] == MAINTAINER for user in issue["assignees"])
    ):
        report(f"This conflict already has an alert in {issue['html_url']}.")
        return

    action = f"update issue #{issue['number']}" if issue else "open a conflict issue"
    if dry_run:
        report(f"Would {action} assigned to @{MAINTAINER}.")
        if not has_issues:
            report("Enable Issues in the fork's repository settings before publishing conflict alerts.")
        return
    if not has_issues:
        raise RuntimeError("Enable Issues in the fork's repository settings to publish the conflict alert")

    title = "Upstream sync is blocked by merge conflicts"
    body = (f"{ISSUE_MARKER}\n{marker}\n\nUpstream {source}\n\n"
            f"{conflict.phase} stopped on conflicts in these files.\n\n"
            f"```json\n{json.dumps(conflict.files, indent=2)}\n```\n\n"
            f"[Workflow run]({run_url})")
    data = {"title": title, "body": body, "assignees": [MAINTAINER]}
    if issue:
        data["state"] = "open"
        updated = gh(f"issues/{issue['number']}", method="PATCH", data=data)
    else:
        updated = gh("issues", method="POST", data=data)
    if not any(user["login"] == MAINTAINER for user in updated["assignees"]):
        raise RuntimeError(f"GitHub did not assign {updated['html_url']} to {MAINTAINER}")
    report(f"Conflict alert: {updated['html_url']}")


def close_conflict(issue, dry_run):
    if issue and issue["state"] == "open":
        if dry_run:
            report(f"Would close the resolved conflict issue {issue['html_url']}.")
        else:
            gh(f"issues/{issue['number']}", method="PATCH", data={"state": "closed"})
            report(f"Closed the resolved conflict issue {issue['html_url']}.")


def ensure_review(pr):
    path = f"pulls/{pr['number']}"
    if any(user["login"] == MAINTAINER for user in pr["requested_reviewers"]):
        return
    reviews = gh(f"{path}/reviews?per_page=100", pages=True)
    if any(review["user"]["login"] == MAINTAINER and review["submitted_at"] for review in reviews):
        return
    updated = gh(f"{path}/requested_reviewers", method="POST", data={"reviewers": [MAINTAINER]})
    if not any(user["login"] == MAINTAINER for user in updated["requested_reviewers"]):
        raise RuntimeError(f"GitHub did not request @{MAINTAINER}'s review on {pr['html_url']}")
    report(f"Requested @{MAINTAINER}'s review on {pr['html_url']}.")


def dispatch_ci(number, candidate):
    workflow = f"actions/workflows/{CI_WORKFLOW}"
    params = urlencode({"event": "workflow_dispatch", "head_sha": candidate, "per_page": 100})
    runs = gh(f"{workflow}/runs?{params}")["workflow_runs"]
    title = f"Sync IPA PR #{number}"
    if any(run["display_title"] == title and run["head_branch"] == SYNC_BRANCH for run in runs):
        return
    gh(f"statuses/{candidate}", method="POST", data={
        "context": IPA_CHECK, "state": "pending", "description": "Waiting for the unsigned IPA build.",
    })
    run = gh(f"{workflow}/dispatches", method="POST", data={
        "ref": SYNC_BRANCH, "inputs": {"pr_number": str(number), "head_sha": candidate},
    })
    run_url = (run or {}).get("html_url", "")
    report(f"Dispatched unsigned IPA CI for PR #{number}. {run_url}".rstrip())


def require_auto_merge_gate(fork, branch):
    if not fork["allow_auto_merge"] or not fork["allow_merge_commit"]:
        raise RuntimeError("Enable auto-merge and merge commits on the fork")
    rules = gh(f"rules/branches/{quote(branch, safe='')}")
    for rule in rules:
        if rule["type"] != "required_status_checks":
            continue
        parameters = rule["parameters"]
        if parameters["strict_required_status_checks_policy"] and any(
            check["context"] == IPA_CHECK and check.get("integration_id") == ACTIONS_CHECK_APP_ID
            for check in parameters["required_status_checks"]
        ):
            return
    raise RuntimeError(f"The active rules for {branch} must require '{IPA_CHECK}' from GitHub Actions "
                       "and require the branch to be up to date before merging")


def sync_release(repo, dry_run, run_url):
    fork = gh()
    base_branch = fork["default_branch"]
    if base_branch == SYNC_BRANCH:
        raise RuntimeError("The sync branch cannot be the fork's default branch")
    release = latest_release()
    tag = release["tag_name"]
    base, sync, revision = fetch(repo, base_branch, tag)
    source = f"release [{tag}]({release['html_url']}) at `{revision}`"
    report(f"Fork `{FORK}` base `{base_branch}` at `{base}`. Upstream {source}.")
    issue = conflict_issue(fork["has_issues"])
    if ancestor(repo, revision, base):
        report("The release is already in the default branch's history.")
        close_conflict(issue, dry_run)
        return 0

    try:
        candidate = base
        if sync:
            candidate = merge(repo, base, sync, "Integrate the fork's default branch with the sync branch")
        candidate = merge(repo, candidate, revision, f"Merge upstream release {tag}")
    except MergeConflict as conflict:
        report_conflict(issue, conflict, source, revision, run_url, dry_run, fork["has_issues"])
        return 0 if dry_run else 1

    query = urlencode({"state": "open", "head": f"{FORK.split('/')[0]}:{SYNC_BRANCH}"})
    prs = gh(f"pulls?{query}")
    pr = next((item for item in prs
               if (item["head"]["repo"] or {}).get("full_name", "").lower() == FORK.lower()), None)
    compare = f"{FORK_URL}/compare/{base}...{candidate}"
    marker = f"<!-- upstream-sync: {base} {revision} {candidate} -->"
    previous_body = (pr["body"] or "") if pr else ""
    update = bool(pr and (marker not in previous_body or pr["base"]["ref"] != base_branch))
    pending = REVIEW_PENDING in previous_body
    report(f"Planned sync head `{candidate}` on `{SYNC_BRANCH}`.")
    if candidate != sync:
        paths = git(repo, "diff", "--name-only", "-z", sync or base, candidate, "--",
                    ".github/workflows/").stdout.decode("utf-8", errors="replace").split("\0")
        files = [path for path in paths if path]
        if files:
            report(f"GitHub may reject this `GITHUB_TOKEN` push because the update changes workflow files "
                   f"{json.dumps(files)}.")
    if dry_run:
        if candidate != sync:
            report(f"Would push `{SYNC_BRANCH}` to `{FORK}`.")
        if not pr:
            report(f"Would open a PR into `{base_branch}` and request @{MAINTAINER}'s review.")
        elif update or pending:
            report(f"Would update PR {pr['html_url']} with base `{base_branch}`.")
        else:
            report(f"PR {pr['html_url']} is already up to date.")
        report("Would explicitly dispatch the unsigned IPA workflow if needed for this PR and commit.")
        report(f"Would auto-merge after the required '{IPA_CHECK}' check passes.")
        close_conflict(issue, dry_run)
        return 0

    require_auto_merge_gate(fork, base_branch)
    if candidate != sync:
        git(repo, "-c", "credential.helper=", "-c", "credential.helper=!gh auth git-credential",
            "push", FORK_URL, f"{candidate}:{SYNC_REF}")

    ci = f"{FORK_URL}/actions/workflows/{CI_WORKFLOW}?" + urlencode({"query": f"branch:{SYNC_BRANCH}"})
    title = f"Sync upstream {tag}"
    body = (f"{marker}\nUpstream {source}.\n\n"
            f"- [Compare with the fork's default branch]({compare})\n"
            f"- [Unsigned IPA builds and artifacts]({ci})\n"
            f"- [Upstream sync run]({run_url})")
    changes = {"title": title, "body": body, "base": base_branch}
    if not pr:
        pr = gh("pulls", method="POST", data={**changes, "head": SYNC_BRANCH,
                "body": f"{body}\n\n{REVIEW_PENDING}"})
        pending = True
    if pending:
        ensure_review(pr)
    if pending or update:
        pr = gh(f"pulls/{pr['number']}", method="PATCH", data=changes)
    dispatch_ci(pr["number"], candidate)
    if pr.get("auto_merge") is None:
        subprocess.run(["gh", "pr", "merge", str(pr["number"]), "--repo", FORK,
                        "--merge", "--auto", "--match-head-commit", candidate], check=True)
    report(f"Sync PR: {pr['html_url']}")
    close_conflict(issue, dry_run)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="publish from GitHub Actions")
    args = parser.parse_args()
    if args.apply and (os.environ.get("GITHUB_REPOSITORY", "").lower() != FORK.lower()
                       or os.environ.get("GITHUB_ACTIONS") != "true" or not os.environ.get("GH_TOKEN")):
        parser.error("--apply requires the fork's GitHub Actions job and its GITHUB_TOKEN")
    run_url = f"{FORK_URL}/actions/runs/{os.environ.get('GITHUB_RUN_ID', '')}"
    with tempfile.TemporaryDirectory(prefix="bilifast-upstream-sync-") as directory:
        return sync_release(Path(directory), not args.apply, run_url)


if __name__ == "__main__":
    raise SystemExit(main())
