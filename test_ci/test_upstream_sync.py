import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("upstream_sync", ROOT / "scripts/upstream_sync.py")
sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync)

AUTO_MERGE = {"allow_auto_merge": True, "allow_merge_commit": True}
IPA_RULE = {"type": "required_status_checks", "parameters": {
    "strict_required_status_checks_policy": True,
    "required_status_checks": [{"context": sync.IPA_CHECK, "integration_id": sync.ACTIONS_CHECK_APP_ID}],
}}


class GitSyncTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name)
        self.git("init", "--quiet")
        self.git("config", "user.name", "Sync test")
        self.git("config", "user.email", "sync@example.com")
        self.root = self.commit("shared.txt", "common ancestor")

    def git(self, *args):
        return sync.git(self.repo, *args).stdout.decode().strip()

    def commit(self, path, contents, parent=None):
        if parent:
            self.git("checkout", "--quiet", "--detach", parent)
        (self.repo / path).write_text(contents + "\n", encoding="utf-8")
        self.git("add", path)
        self.git("commit", "--quiet", "-m", contents)
        return self.git("rev-parse", "HEAD")

    def test_sync_preserves_default_upstream_and_maintainer_commits(self):
        default = self.commit("fork.txt", "fork main work", self.root)
        prior_sync = self.commit("maintainer.txt", "sync branch work", self.root)
        revision = self.commit("upstream.txt", "release work", self.root)
        current_default = sync.merge(self.repo, default, prior_sync, "Merge current default branch")
        candidate = sync.merge(self.repo, current_default, revision, "Merge upstream release")

        self.assertEqual([current_default, revision], self.git("show", "-s", "--format=%P", candidate).split())
        for commit in (default, prior_sync, revision):
            self.assertTrue(sync.ancestor(self.repo, commit, candidate))
        self.assertEqual("fork main work", self.git("show", f"{candidate}:fork.txt"))
        self.assertEqual("sync branch work", self.git("show", f"{candidate}:maintainer.txt"))
        self.assertEqual("release work", self.git("show", f"{candidate}:upstream.txt"))
        self.assertEqual(candidate, sync.merge(self.repo, default, candidate, "Already based on default"))
        self.assertEqual(candidate, sync.merge(self.repo, candidate, revision, "Already on sync branch"))

    def test_dry_run_classifies_conflicts_and_issues_no_writes(self):
        default = self.commit("shared.txt", "fork edit", self.root)
        revision = self.commit("shared.txt", "upstream edit", self.root)
        release = {"tag_name": "v2", "html_url": "https://example.com/releases/v2"}
        with (patch.object(sync, "latest_release", return_value=release),
              patch.object(sync, "fetch", return_value=(default, None, revision)),
              patch.object(sync, "gh", return_value={"default_branch": "main", "has_issues": False}) as gh,
              patch.object(sync, "report") as report):
            self.assertEqual(0, sync.sync_release(self.repo, True, "https://example.com/run"))
        gh.assert_called_once_with()
        self.assertTrue(any('conflicts in ["shared.txt"]' in call.args[0] for call in report.call_args_list))
        self.assertTrue(any("Would open a conflict issue" in call.args[0] for call in report.call_args_list))

    def test_already_integrated_release_skips_pr_and_push(self):
        revision = self.commit("upstream.txt", "upstream release", self.root)
        default = self.commit("fork.txt", "work after the release", revision)
        release = {"tag_name": "v2", "html_url": "https://example.com/releases/v2"}
        with (patch.object(sync, "latest_release", return_value=release),
              patch.object(sync, "fetch", return_value=(default, None, revision)),
              patch.object(sync, "gh", return_value={"default_branch": "main", "has_issues": False}) as gh,
              patch.object(sync, "report") as report):
            self.assertEqual(0, sync.sync_release(self.repo, False, "https://example.com/run"))
        gh.assert_called_once_with()
        self.assertTrue(any("already in the default branch" in call.args[0] for call in report.call_args_list))

    def test_unchanged_open_pr_with_auto_merge_needs_no_write(self):
        revision = self.commit("upstream.txt", "new release", self.root)
        pr = {"number": 3, "html_url": "https://example.com/pull/3", "base": {"ref": "main"},
              "head": {"repo": {"full_name": sync.FORK}},
              "body": f"<!-- upstream-sync: {self.root} {revision} {revision} -->",
              "auto_merge": {"merge_method": "merge"}}
        release = {"tag_name": "v2", "html_url": "https://example.com/releases/v2"}
        fork = {"default_branch": "main", "has_issues": False, **AUTO_MERGE}
        with (patch.object(sync, "latest_release", return_value=release),
              patch.object(sync, "fetch", return_value=(self.root, revision, revision)),
              patch.object(sync, "gh", side_effect=[fork, [pr], [IPA_RULE], {"workflow_runs": [
                  {"display_title": "Sync IPA PR #3", "head_branch": sync.SYNC_BRANCH},
              ]}]) as gh,
              patch.object(sync, "git", wraps=sync.git) as git,
              patch.object(sync, "report")):
            self.assertEqual(0, sync.sync_release(self.repo, False, "https://example.com/run"))
        self.assertEqual(4, gh.call_count)
        self.assertTrue(all(not call.kwargs for call in gh.call_args_list))
        self.assertTrue(all("push" not in call.args for call in git.call_args_list))

    def test_new_pr_queues_auto_merge_for_the_exact_sync_head(self):
        revision = self.commit("upstream.txt", "new release", self.root)
        release = {"tag_name": "v2", "html_url": "https://example.com/releases/v2"}
        fork = {"default_branch": "main", "has_issues": False, **AUTO_MERGE}
        pr = {"number": 3, "html_url": "https://example.com/pull/3", "auto_merge": None,
              "requested_reviewers": []}
        review = {"requested_reviewers": [{"login": sync.MAINTAINER}]}
        run = subprocess.run

        def run_except_github_merge(args, **kwargs):
            if args[0] != "gh":
                return run(args, **kwargs)
            self.assertEqual(["gh", "pr", "merge", "3", "--repo", sync.FORK,
                              "--merge", "--auto", "--match-head-commit", revision], args)

        with (patch.object(sync, "latest_release", return_value=release),
              patch.object(sync, "fetch", return_value=(self.root, revision, revision)),
              patch.object(sync, "gh", side_effect=[fork, [], [IPA_RULE], pr, [], review,
                                                    pr, {"workflow_runs": []}, None, None]) as gh,
              patch.object(sync.subprocess, "run", side_effect=run_except_github_merge) as runner,
              patch.object(sync, "report")):
            self.assertEqual(0, sync.sync_release(self.repo, False, "https://example.com/run"))
        writes = [call for call in gh.call_args_list if "method" in call.kwargs]
        self.assertEqual(["pulls", "pulls/3/requested_reviewers", "pulls/3",
                          f"statuses/{revision}",
                          f"actions/workflows/{sync.CI_WORKFLOW}/dispatches"],
                         [call.args[0] for call in writes])
        self.assertEqual({"reviewers": [sync.MAINTAINER]}, writes[1].kwargs["data"])
        self.assertEqual({"ref": sync.SYNC_BRANCH, "inputs": {"pr_number": "3", "head_sha": revision}},
                         writes[-1].kwargs["data"])
        self.assertEqual(1, sum(call.args[0][0] == "gh" for call in runner.call_args_list))


class GitHubSyncTest(unittest.TestCase):
    def test_same_conflict_reuses_issue_and_new_revision_updates_it(self):
        conflict = sync.MergeConflict("Merge upstream release v2", [b"shared.txt"])
        assignees = [{"login": sync.MAINTAINER}]
        issue = {"number": 4, "state": "open", "html_url": "https://example.com/issues/4", "assignees": assignees}
        with patch.object(sync, "gh", return_value=issue) as gh, patch.object(sync, "report"):
            sync.report_conflict(None, conflict, "release v2 at abc", "abc", "run/1", False, True)
            gh.assert_called_once()
            self.assertEqual("POST", gh.call_args.kwargs["method"])
            issue["body"] = gh.call_args.kwargs["data"]["body"]
            gh.reset_mock()

            sync.report_conflict(issue, conflict, "release v2 at abc", "abc", "run/2", False, True)
            gh.assert_not_called()

            sync.report_conflict(issue, conflict, "release v3 at def", "def", "run/3", False, True)
            gh.assert_called_once()
            self.assertEqual(("issues/4",), gh.call_args.args)
            self.assertEqual("PATCH", gh.call_args.kwargs["method"])
            self.assertIn("run/3", gh.call_args.kwargs["data"]["body"])

    def test_auto_merge_requires_the_exact_ipa_check_from_github_actions_and_a_current_base(self):
        with patch.object(sync, "gh", return_value=[IPA_RULE]) as gh:
            sync.require_auto_merge_gate(AUTO_MERGE, "release/main")
            gh.assert_called_once_with("rules/branches/release%2Fmain")
        for strict, app in ((False, sync.ACTIONS_CHECK_APP_ID), (True, None), (True, 12345)):
            with self.subTest(strict=strict, app=app), patch.object(sync, "gh", return_value=[{
                "type": "required_status_checks", "parameters": {
                    "strict_required_status_checks_policy": strict,
                    "required_status_checks": [{"context": sync.IPA_CHECK, "integration_id": app}],
                },
            }]):
                with self.assertRaisesRegex(RuntimeError, "active rules"):
                    sync.require_auto_merge_gate(AUTO_MERGE, "main")
        with patch.object(sync, "gh") as gh:
            with self.assertRaisesRegex(RuntimeError, "Enable auto-merge"):
                sync.require_auto_merge_gate({**AUTO_MERGE, "allow_auto_merge": False}, "main")
            gh.assert_not_called()

    def test_only_sync_can_dispatch_ci_and_pr_code_gets_a_read_token(self):
        def workflow(name):
            return yaml.safe_load((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))

        automation = workflow("upstream-sync.yml")
        check = workflow("upstream-sync-ci.yml")
        self.assertTrue(automation[True]["workflow_dispatch"]["inputs"]["dry_run"]["default"])
        self.assertNotIn("pull_request", check[True])
        self.assertEqual({"pr_number", "head_sha"}, set(check[True]["workflow_dispatch"]["inputs"]))
        self.assertEqual({"contents": "read"}, check["permissions"])
        reporter = check["jobs"]["report_ipa"]
        self.assertEqual("sideload", reporter["needs"])
        self.assertEqual({"statuses": "write"}, reporter["permissions"])
        self.assertIn(sync.IPA_CHECK, reporter["steps"][0]["run"])
        self.assertEqual({"actions": "write", "contents": "write", "issues": "write",
                          "pull-requests": "write", "statuses": "write"}, automation["jobs"]["sync"]["permissions"])
        self.assertNotIn("checkout", json.dumps(check["jobs"]["other_pr"]))
        for job in (automation["jobs"]["preview"], check["jobs"]["sideload"]):
            self.assertNotIn("environment", job)
            self.assertNotIn("secrets", json.dumps(job))


if __name__ == "__main__":
    unittest.main()
