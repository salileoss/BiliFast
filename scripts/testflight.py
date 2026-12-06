#!/usr/bin/env python3
"""Start and check a release (.github/workflows/testflight.yml).

    python scripts/testflight.py start [--testflight] [--dry-run] [--create-signing] [--again]
    python scripts/testflight.py status [RUN_ID]     # one GitHub call; default: the last run started here

start builds origin/main's head and publishes the unsigned IPA for sideloading, with source.json, as
the GitHub release v<version>-<build>. --testflight also signs the build and uploads it to TestFlight
(opt-in since 2026-11-19: KaiC installs dev builds from the Mac); the release then waits for Apple to
accept it. --dry-run publishes nothing: it builds the unsigned IPA, and with --testflight also signs
and checks the signed one, which makes it the check after a change to signing. --create-signing
(with --testflight) registers the bundle id and creates the profile or renews an expired certificate.
--again rebuilds a commit that already shipped.

It refuses unless the local gate passed on that commit (scripts/gate.py), nothing else is building,
and the `testflight` environment (the build number asks App Store Connect) is locked to main with its
secrets in place. The release's 更新内容 is docs/release-notes.md, so a release is refused while
that file is still the last shipped one's, or isn't in its shape (notes_problems). Each release also
keeps a dated copy of CLAUDE.md under local/.

There is no watch command: polling GitHub tripped its rate limit on 2026-10-17. Start, then run
`status` once, about 10 minutes later, or 20 with --testflight (green once Apple has processed it).
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO = "KaiC5504/BiliFast"
WORKFLOW = "testflight.yml"
ENVIRONMENT = "testflight"
SECRETS = {
    "APP_STORE_CONNECT_ISSUER_ID",
    "APP_STORE_CONNECT_KEY_IDENTIFIER",
    "APP_STORE_CONNECT_PRIVATE_KEY",
    "CERT_KEY_B64",
    "SIGNING_NAME",
}
# The workflow's run-name: "Release" or "Dry run", then " + TestFlight" when signed, then the commit.
RELEASE = "Release"
DRY_RUN = "Dry run"
WITH_TESTFLIGHT = " + TestFlight"
# Releases before TestFlight was opt-in.
OLD_UPLOAD = "TestFlight upload"
FIELDS = "databaseId,displayTitle,status,conclusion,headSha,headBranch,event,url"
ROOT = Path(__file__).resolve().parents[1]
GATE_STAMP = ROOT / ".git" / "gate-passed"
LAST_RUN = ROOT / ".git" / "testflight-last-run"
NOTES = "docs/release-notes.md"
PROJECT_NOTES = ROOT / "CLAUDE.md"
PROJECT_NOTES_KEPT = ROOT / "local" / "claude-md"
# Swift and clang `error:`, Dart `Error:`, Flutter's `Error (Xcode):`, and fatal ones.
ERROR_LINE = re.compile(r"error:|error \(xcode\)|fatal", re.IGNORECASE)

if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8")


def run(*args: str) -> str:
    result = subprocess.run(list(args), capture_output=True, text=True, encoding="utf-8",
                            errors="replace")
    if result.returncode != 0:
        raise SystemExit(f"{' '.join(args[:3])} failed: {result.stderr.strip()}")
    return result.stdout


def git(*args: str) -> str:
    return run("git", *args).strip()


def blob(sha: str, path: str) -> str:
    """The file's blob id at that commit, empty when the commit doesn't have it."""
    result = subprocess.run(["git", "rev-parse", "--verify", "-q", f"{sha}:{path}"],
                            capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else ""


THANKS = "感谢 "
CREDIT = re.compile(r"#\d|@[A-Za-z0-9]")


def notes_problems(text: str) -> list[str]:
    """What is wrong with docs/release-notes.md's shape; empty when nothing is.

    Lines starting `- ` say what a user notices: they are the release's 更新内容 and the update text
    the source shows inside SideStore, AltStore and the app. After them, optionally, one blank line and
    one line starting `感谢 ` naming who reported or contributed (@name, #issue): it shows on the
    release page only, the one place those link.
    """
    lines = text.rstrip().splitlines()
    if not any(line.strip() for line in lines):
        return [f"{NOTES} is empty"]
    problems = []
    thanks = [i for i, line in enumerate(lines) if line.startswith(THANKS)]
    changes = lines[:thanks[0]] if thanks else lines
    if thanks:
        if len(thanks) > 1 or thanks[0] != len(lines) - 1:
            problems.append("the 感谢 line is one line, and the last")
        if len(changes) < 2 or changes[-1].strip() or not changes[-2].strip():
            problems.append("exactly one blank line goes between the `- ` lines and the 感谢 line")
        if not CREDIT.search(lines[thanks[0]]):
            problems.append("the 感谢 line names nobody (@name) and no issue (#n)")
        while changes and not changes[-1].strip():
            changes = changes[:-1]
    if not changes:
        problems.append("no `- ` line says what changed")
    for number, line in enumerate(changes, 1):
        if not re.match(r"- \S", line):
            problems.append(f"line {number} isn't a `- ` line: {line[:30]!r}")
        elif CREDIT.search(line):
            problems.append(f"line {number} names an issue or a person: those go in the 感谢 line")
    return problems


def keep_project_notes(sha: str) -> None:
    """CLAUDE.md is gitignored, so a dated copy per upload is the only history it has."""
    if not PROJECT_NOTES.exists():
        return
    PROJECT_NOTES_KEPT.mkdir(parents=True, exist_ok=True)
    shutil.copy2(PROJECT_NOTES, PROJECT_NOTES_KEPT / f"{time.strftime('%Y-%m-%d')}-{sha[:8]}.md")


def runs(limit: int = 20) -> list[dict]:
    return json.loads(run("gh", "run", "list", "-R", REPO, "--workflow", WORKFLOW,
                          "--limit", str(limit), "--json", FIELDS))


def view(run_id: int | str, fields: str = FIELDS) -> dict:
    return json.loads(run("gh", "run", "view", str(run_id), "-R", REPO, "--json", fields))


def last_shipped(recent: list[dict]) -> dict | None:
    """The newest release run on main that passed."""
    return next((r for r in recent if r["displayTitle"].startswith((RELEASE, OLD_UPLOAD))
                 and r["headBranch"] == "main" and r.get("event") == "workflow_dispatch"
                 and r["conclusion"] == "success"), None)


def report(run_: dict) -> None:
    """Prints a run fetched with its jobs; fetches the log only when something failed."""
    state = run_["conclusion"] or run_["status"]
    print(f"run     {run_['databaseId']}  {state}")
    print(f"title   {run_['displayTitle']}")
    print(f"url     {run_['url']}")
    for job in run_.get("jobs", []):
        print(f"\n{job['name']}: {job['conclusion'] or job['status']}")
        for step in job["steps"]:
            step_state = step["conclusion"] or step["status"]
            marker = ("x" if step_state in {"failure", "cancelled", "timed_out"}
                      else "-" if step_state in {"skipped", "pending", "queued"} else "+")
            print(f"  {marker} {step['name']}: {step_state}")
    if run_["status"] == "completed" and run_["conclusion"] != "success":
        log = subprocess.run(["gh", "run", "view", str(run_["databaseId"]), "-R", REPO,
                              "--log-failed"], capture_output=True, text=True,
                             encoding="utf-8", errors="replace").stdout
        lines = [line for line in log.splitlines() if line.strip()]
        # Every error, not just the tail: a Release build type-checks the whole Swift module at
        # once, so one red run can list all of them and they get fixed in one round.
        errors = list(dict.fromkeys(message(line) for line in lines if ERROR_LINE.search(line)))
        if errors:
            print(f"\n--- {len(errors)} error lines ---")
            print("\n".join(errors[:200]))
        if lines:
            print(f"\n--- failed steps: last {min(len(lines), 30)} lines ---")
            print("\n".join(lines[-30:]))


def message(line: str) -> str:
    """A --log-failed line without its job, step and timestamp columns."""
    text = line.split("\t")[-1]
    return re.sub(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ", "", text)


def environment_problems() -> list[str]:
    """The secrets are only as safe as this environment's lock to main."""
    env = json.loads(run("gh", "api", f"repos/{REPO}/environments/{ENVIRONMENT}"))
    policy = env.get("deployment_branch_policy") or {}
    problems = []
    if not policy.get("custom_branch_policies") or policy.get("protected_branches"):
        problems.append(f"environment {ENVIRONMENT} isn't limited to chosen branches")
    else:
        branches = json.loads(run("gh", "api",
                                  f"repos/{REPO}/environments/{ENVIRONMENT}/deployment-branch-policies"))
        names = sorted(p["name"] for p in branches.get("branch_policies", []))
        if names != ["main"]:
            problems.append(f"environment {ENVIRONMENT} allows {names}, not just main")
    names = {s["name"] for s in json.loads(run("gh", "secret", "list", "--env", ENVIRONMENT,
                                                "-R", REPO, "--json", "name"))}
    problems += [f"environment {ENVIRONMENT} has no secret {n}" for n in sorted(SECRETS - names)]
    return problems


def dispatched_run(output: str, known: set[int], sha: str) -> dict | None:
    """The run `gh workflow run` just made. Its title is the bare workflow name until
    GitHub evaluates run-name, so the first look waits a few seconds."""
    match = re.search(r"/actions/runs/(\d+)", output)
    for _ in range(5):
        time.sleep(4)
        try:
            if match:
                found = view(match.group(1))
                if sha in found["displayTitle"]:
                    return found
            else:
                new = [r for r in runs(5) if r["databaseId"] not in known and sha in r["displayTitle"]]
                if new:
                    return new[0]
        except SystemExit:
            pass
    return None


def cmd_status(run_id: str | None) -> int:
    if run_id is None and LAST_RUN.exists():
        run_id = LAST_RUN.read_text(encoding="utf-8").strip()
    if run_id is None:
        latest = runs(1)
        if not latest:
            print("No TestFlight runs yet.")
            return 0
        run_id = str(latest[0]["databaseId"])
    current = view(run_id, FIELDS + ",jobs")
    report(current)
    if current["status"] != "completed":
        return 2
    return 0 if current["conclusion"] == "success" else 1


def cmd_start(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="testflight.py start")
    parser.add_argument("--testflight", action="store_true", help="also sign and upload to TestFlight")
    parser.add_argument("--dry-run", action="store_true", help="build and check, publish nothing")
    parser.add_argument("--create-signing", action="store_true",
                        help="with --testflight: register the bundle id / create the profile or certificate")
    parser.add_argument("--again", action="store_true", help="rebuild a commit that already shipped")
    args = parser.parse_args(argv)
    if args.create_signing and not args.testflight:
        print("--create-signing only applies to a signed build: add --testflight.")
        return 1

    git("fetch", "-q", "origin", "main")
    sha = git("rev-parse", "origin/main")
    # Local checks first: they cost no GitHub calls.
    gated = GATE_STAMP.read_text(encoding="utf-8").strip() if GATE_STAMP.exists() else ""
    if gated != sha:
        print(f"The local gate hasn't passed on {sha[:8]}: run `python scripts/gate.py` on that commit.")
        return 1

    wrong = notes_problems(git("show", f"{sha}:{NOTES}"))
    if wrong:
        print(f"{NOTES} isn't in the release's shape:\n" + "\n".join(f"  - {p}" for p in wrong))
        return 1

    recent = runs()
    busy = [r for r in recent if r["status"] != "completed"]
    if busy:
        print(f"run {busy[0]['databaseId']} is still {busy[0]['status']}: {busy[0]['url']}")
        return 1
    if not args.dry_run and not args.again:
        shipped = last_shipped(recent)
        if shipped and shipped["headSha"] == sha:
            print(f"{sha[:8]} already shipped in run {shipped['databaseId']}. "
                  "Use --again to build it under a new number.")
            return 1
        if shipped and blob(sha, NOTES) == blob(shipped["headSha"], NOTES):
            print(f"{NOTES} still describes the build shipped in run {shipped['databaseId']}: "
                  "write what this one changes.")
            return 1
    problems = environment_problems()
    if problems:
        print("Not starting:\n" + "\n".join(f"  - {p}" for p in problems))
        return 1

    if not args.dry_run:
        keep_project_notes(sha)
    output = run("gh", "workflow", "run", WORKFLOW, "-R", REPO, "--ref", "main",
                 "-f", f"sha={sha}",
                 "-f", f"release={'false' if args.dry_run else 'true'}",
                 "-f", f"testflight={'true' if args.testflight else 'false'}",
                 "-f", f"create_signing={'true' if args.create_signing else 'false'}")
    new = dispatched_run(output, {r["databaseId"] for r in recent}, sha)
    if not new:
        print("Dispatched, but the run hasn't appeared yet; see `testflight.py status`.")
        LAST_RUN.unlink(missing_ok=True)
        return 0
    want = (DRY_RUN if args.dry_run else RELEASE) + (WITH_TESTFLIGHT if args.testflight else "")
    if new["displayTitle"] != f"{want} {sha}":
        run("gh", "run", "cancel", str(new["databaseId"]), "-R", REPO)
        print(f"run {new['databaseId']} came up as {new['displayTitle']!r}, not {want!r}; "
              "cancelled it.")
        return 1
    LAST_RUN.write_text(f"{new['databaseId']}\n", encoding="utf-8")
    print(f"started run {new['databaseId']} on {sha[:8]}: {want}")
    print(new["url"])
    return 0


def main() -> int:
    command = sys.argv[1] if len(sys.argv) > 1 else "status"
    rest = sys.argv[2:]
    if command == "status":
        return cmd_status(rest[0] if rest else None)
    if command == "start":
        return cmd_start(rest)
    print(__doc__)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
