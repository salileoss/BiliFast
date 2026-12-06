"""Static checks on .github/workflows/check.yml, the check a pull request gets. It runs code from forks, so these
keep it without secrets, without write access, and off every trigger but pull_request.
"""
import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/check.yml"
PINNED = re.compile(r"^[\w.-]+/[\w.-]+@[0-9a-f]{40}$")

sys.path.insert(0, str(ROOT / "scripts"))
import gate  # noqa: E402


class CheckWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = WORKFLOW.read_text(encoding="utf-8")
        cls.doc = yaml.safe_load(cls.text)
        cls.steps = [step for job in cls.doc["jobs"].values() for step in job["steps"]]

    def test_runs_on_pull_requests_only(self):
        # pull_request_target would run a fork's code with the repository's own token and secrets.
        # PyYAML reads the key `on` as True.
        self.assertEqual({"pull_request": None}, self.doc[True])

    def test_can_only_read(self):
        self.assertEqual({"contents": "read"}, self.doc["permissions"])
        for name, job in self.doc["jobs"].items():
            self.assertNotIn("permissions", job, name)
            self.assertNotIn("environment", job, name)

    def test_names_no_secret(self):
        self.assertNotRegex(self.text, r"\bsecrets\b")
        self.assertNotIn("github.token", self.text)
        self.assertNotIn("GITHUB_TOKEN", self.text)

    def test_checkout_keeps_no_credentials(self):
        for name, job in self.doc["jobs"].items():
            checkouts = [step for step in job["steps"] if step.get("uses", "").startswith("actions/checkout@")]
            self.assertEqual(1, len(checkouts), name)
            self.assertIs(False, checkouts[0]["with"]["persist-credentials"], name)

    def test_nothing_of_the_pull_request_reaches_a_command(self):
        # A title or branch name written into a `run:` line would run as shell.
        for step in self.steps:
            self.assertNotRegex(step.get("run", ""), r"github\.(event|head_ref|ref_name|actor)")

    def test_the_shards_cover_the_app_tests(self):
        job = self.doc["jobs"]["app"]
        shards = job["strategy"]["matrix"]["shard"]
        self.assertEqual(list(range(len(shards))), shards)
        self.assertIs(False, job["strategy"]["fail-fast"])
        run = next(step["run"] for step in job["steps"] if step.get("name") == "App tests")
        self.assertIn(f"--total-shards {len(shards)} --shard-index ${{{{ matrix.shard }}}}", run)

    def test_actions_are_pinned_to_commits(self):
        for step in self.steps:
            if "uses" in step:
                self.assertRegex(step["uses"], PINNED, step["uses"])

    def test_flutter_is_the_pinned_version(self):
        version = str(self.doc["env"]["FLUTTER_VERSION"])
        self.assertIn(f'"{version}"', (ROOT / ".fvmrc").read_text(encoding="utf-8"))
        pubspec = yaml.safe_load((ROOT / "pubspec.yaml").read_text(encoding="utf-8"))
        self.assertEqual(version, str(pubspec["environment"]["flutter"]))

    def test_formats_what_the_gate_formats(self):
        step = next(step for step in self.steps if step.get("name") == "Format")
        self.assertEqual(
            "dart format --output=none --set-exit-if-changed " + " ".join(gate.FORMATTED),
            step["run"].strip(),
        )


if __name__ == "__main__":
    unittest.main()
