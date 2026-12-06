"""scripts/testflight.py against a fake gh: what it refuses, and how many GitHub calls a round costs."""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("testflight", ROOT / "scripts" / "testflight.py")
testflight = importlib.util.module_from_spec(spec)
spec.loader.exec_module(testflight)

SHA = "a" * 40


class FakeGitHub:
    def __init__(self, busy=False, title="Dry run", shipped="TestFlight upload"):
        self.calls = []
        self.busy = busy
        self.title = title
        self.shipped = shipped
        self.notes = "- 第一条\n- 第二条\n\n感谢 @someone 的反馈（#1）\n"

    def __call__(self, *args):
        if args[0] == "git":
            if args[1] == "show":
                return self.notes
            return SHA if args[1] == "rev-parse" else ""
        self.calls.append(args)
        joined = " ".join(args)
        if args[1:3] == ("run", "list"):
            status = "in_progress" if self.busy else "completed"
            return json.dumps([{"databaseId": 1, "displayTitle": f"{self.shipped} {'b' * 40}", "status": status,
                                "conclusion": "success", "headSha": "b" * 40, "headBranch": "main",
                                "event": "workflow_dispatch", "url": "u1"}])
        if args[1] == "api" and args[2].endswith("deployment-branch-policies"):
            return json.dumps({"branch_policies": [{"name": "main"}]})
        if args[1] == "api":
            return json.dumps({"deployment_branch_policy": {"custom_branch_policies": True,
                                                            "protected_branches": False}})
        if args[1:3] == ("secret", "list"):
            return json.dumps([{"name": n} for n in testflight.SECRETS])
        if args[1:3] == ("workflow", "run"):
            return "https://github.com/KaiC5504/BiliFast/actions/runs/2\n"
        if args[1:3] == ("run", "cancel"):
            return ""
        if args[1:3] == ("run", "view"):
            return json.dumps({"databaseId": 2, "displayTitle": f"{self.title} {SHA}", "status": "queued",
                               "conclusion": "", "headSha": SHA, "headBranch": "main",
                               "event": "workflow_dispatch", "url": "u2", "jobs": []})
        raise AssertionError(f"unexpected call {args}")


class StartTest(unittest.TestCase):
    def setUp(self):
        folder = Path(tempfile.mkdtemp())
        self.stamp = folder / "gate-passed"
        self.last = folder / "last-run"
        self.notes = folder / "CLAUDE.md"
        self.notes.write_text("notes", encoding="utf-8")
        self.kept = folder / "kept"
        for name, value in (("GATE_STAMP", self.stamp), ("LAST_RUN", self.last),
                            ("PROJECT_NOTES", self.notes), ("PROJECT_NOTES_KEPT", self.kept)):
            patcher = mock.patch.object(testflight, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        sleep = mock.patch.object(testflight.time, "sleep")
        sleep.start()
        self.addCleanup(sleep.stop)

    def start(self, fake, *argv):
        with mock.patch.object(testflight, "run", fake), mock.patch("builtins.print"):
            return testflight.cmd_start(list(argv))

    def test_without_the_local_gate_nothing_touches_github(self):
        fake = FakeGitHub()
        self.assertEqual(1, self.start(fake, "--dry-run"))
        self.assertEqual([], fake.calls)

    def test_a_gate_on_another_commit_does_not_count(self):
        self.stamp.write_text("c" * 40)
        fake = FakeGitHub()
        self.assertEqual(1, self.start(fake, "--dry-run"))
        self.assertEqual([], fake.calls)

    def test_a_busy_run_stops_it(self):
        self.stamp.write_text(SHA)
        fake = FakeGitHub(busy=True)
        self.assertEqual(1, self.start(fake, "--dry-run"))
        self.assertFalse(any(c[1:3] == ("workflow", "run") for c in fake.calls))

    def test_a_dry_run_costs_six_calls_and_remembers_the_run(self):
        self.stamp.write_text(SHA)
        fake = FakeGitHub()
        self.assertEqual(0, self.start(fake, "--dry-run"))
        # run list, environment x3, dispatch, one look at the new run
        self.assertEqual(6, len(fake.calls))
        self.assertEqual("2", self.last.read_text().strip())
        dispatch = next(c for c in fake.calls if c[1:3] == ("workflow", "run"))
        self.assertIn("release=false", dispatch)
        self.assertIn("testflight=false", dispatch)
        self.assertIn(f"sha={SHA}", dispatch)

    def upload(self, blobs, *argv, title="Release", shipped="TestFlight upload"):
        self.stamp.write_text(SHA)
        fake = FakeGitHub(title=title, shipped=shipped)
        with mock.patch.object(testflight, "blob", lambda sha, path: blobs[sha]):
            return self.start(fake, *argv), fake

    def test_an_upload_with_the_last_builds_notes_is_refused(self):
        code, fake = self.upload({SHA: "n1", "b" * 40: "n1"})
        self.assertEqual(1, code)
        self.assertEqual(1, len(fake.calls))

    def test_notes_out_of_shape_start_nothing_not_even_a_dry_run(self):
        self.stamp.write_text(SHA)
        for argv in ((), ("--dry-run",)):
            fake = FakeGitHub()
            fake.notes = "- 第一条\n\n## 安装\n"
            self.assertEqual(1, self.start(fake, *argv))
            self.assertEqual([], fake.calls, "refused before any GitHub call")

    def test_the_notes_shape(self):
        right = ["- 第一条\n",
                 "- 第一条\n- 回复与@ 更清楚\n",
                 "- 第一条\n- 第二条\n\n感谢 @someone 的反馈（#5 #7）和 @other 的贡献（#15）\n"]
        for text in right:
            self.assertEqual([], testflight.notes_problems(text), text)
        wrong = {"": "empty",
                 "\n\n": "empty",
                 "第一条\n": "isn't a `- ` line",
                 "- 第一条\n\n## 安装\n": "isn't a `- ` line",
                 "- 修复某问题 (#7)\n": "go in the 感谢 line",
                 "- 感谢 @someone\n": "go in the 感谢 line",
                 "- 第一条\n感谢 @someone 的反馈\n": "one blank line",
                 "- 第一条\n\n\n感谢 @someone 的反馈\n": "one blank line",
                 "- 第一条\n\n感谢大家的反馈\n": "isn't a `- ` line",
                 "- 第一条\n\n感谢 大家的反馈\n": "names nobody",
                 "- 第一条\n\n感谢 @a 的反馈\n感谢 @b 的贡献\n": "one line, and the last",
                 "- 第一条\n\n感谢 @a 的反馈\n- 第二条\n": "one line, and the last",
                 "感谢 @a 的反馈\n": "no `- ` line"}
        for text, why in wrong.items():
            problems = testflight.notes_problems(text)
            self.assertTrue(any(why in p for p in problems), (text, problems))

    def test_the_committed_notes_are_in_shape(self):
        # The gate runs this, so a malformed file is caught long before a release is started.
        text = (ROOT / "docs" / "release-notes.md").read_text(encoding="utf-8")
        self.assertEqual([], testflight.notes_problems(text))

    def test_an_upload_with_new_notes_starts(self):
        code, fake = self.upload({SHA: "n2", "b" * 40: "n1"})
        self.assertEqual(0, code)
        dispatch = next(c for c in fake.calls if c[1:3] == ("workflow", "run"))
        self.assertIn("release=true", dispatch)
        self.assertIn("testflight=false", dispatch)
        [copy] = self.kept.iterdir()
        self.assertTrue(copy.name.endswith(f"-{SHA[:8]}.md"), copy.name)
        self.assertEqual("notes", copy.read_text(encoding="utf-8"))

    def test_a_release_since_testflight_went_opt_in_counts_as_shipped(self):
        code, fake = self.upload({SHA: "n1", "b" * 40: "n1"}, shipped="Release")
        self.assertEqual(1, code)
        self.assertEqual(1, len(fake.calls))

    def test_testflight_is_asked_for(self):
        code, fake = self.upload({SHA: "n2", "b" * 40: "n1"}, "--testflight", title="Release + TestFlight")
        self.assertEqual(0, code)
        dispatch = next(c for c in fake.calls if c[1:3] == ("workflow", "run"))
        self.assertIn("release=true", dispatch)
        self.assertIn("testflight=true", dispatch)

    def test_a_run_in_the_wrong_mode_is_cancelled(self):
        # Asked for a plain release, the run came up signing.
        code, fake = self.upload({SHA: "n2", "b" * 40: "n1"}, title="Release + TestFlight")
        self.assertEqual(1, code)
        self.assertTrue(any(c[1:3] == ("run", "cancel") for c in fake.calls))
        self.assertFalse(self.last.exists())

    def test_create_signing_needs_testflight(self):
        self.stamp.write_text(SHA)
        fake = FakeGitHub()
        self.assertEqual(1, self.start(fake, "--create-signing"))
        self.assertEqual([], fake.calls)

    def test_a_dry_run_keeps_no_copy_of_the_project_notes(self):
        self.stamp.write_text(SHA)
        self.assertEqual(0, self.start(FakeGitHub(), "--dry-run"))
        self.assertFalse(self.kept.exists())

    def test_status_is_one_call(self):
        self.last.write_text("2")
        fake = FakeGitHub()
        with mock.patch.object(testflight, "run", fake), mock.patch("builtins.print"):
            testflight.cmd_status(None)
        self.assertEqual(1, len(fake.calls))


class ReportTest(unittest.TestCase):
    def test_a_failed_run_lists_every_error_line_once(self):
        log = "\n".join([
            "build\tBuild IPA\t2026-10-18T10:00:00.0000000Z Compiling Runner",
            "build\tBuild IPA\t2026-10-18T10:00:01.0000000Z /x/PlayerHost.swift:12:3: error: cannot find 'foo'",
            "build\tBuild IPA\t2026-10-18T10:00:02.0000000Z /x/Registry.swift:40:9: error: missing return",
            "build\tBuild IPA\t2026-10-18T10:00:03.0000000Z /x/PlayerHost.swift:12:3: error: cannot find 'foo'",
            "build\tBuild IPA\t2026-10-18T10:00:04.0000000Z Error (Xcode): Command SwiftCompile failed",
        ] + [f"build\tBuild IPA\t2026-10-18T10:00:05.0000000Z noise {n}" for n in range(40)])
        failed = {"databaseId": 3, "displayTitle": "t", "status": "completed", "conclusion": "failure",
                  "url": "u", "jobs": []}
        printed = []
        result = mock.Mock(stdout=log)
        with mock.patch.object(testflight.subprocess, "run", return_value=result), \
                mock.patch("builtins.print", side_effect=lambda *a: printed.append(" ".join(map(str, a)))):
            testflight.report(failed)
        text = "\n".join(printed)
        self.assertIn("3 error lines", text)
        self.assertEqual(1, text.count("/x/PlayerHost.swift:12:3: error: cannot find 'foo'"))
        self.assertIn("/x/Registry.swift:40:9: error: missing return", text)
        self.assertIn("Error (Xcode): Command SwiftCompile failed", text)


if __name__ == "__main__":
    unittest.main()
