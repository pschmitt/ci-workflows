"""sentry-release.sh against a local repository and a recording curl stub."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = (
    Path(__file__).resolve().parents[1] / ".github/actions/sentry-release/sentry-release.sh"
)
CURL = """#!/usr/bin/env bash
printf '%s\\n' "$@" > "$CURL_LOG/args"
cat > "$CURL_LOG/stdin"
while [[ $# -gt 0 ]]
do
  case "$1" in
    --output) output="$2" ;;
    --data) data="$2" ;;
  esac
  shift
done
printf '%s' "$data" > "$CURL_LOG/data"
printf '%s' "${CURL_RESPONSE:-$data}" > "$output"
exit "${CURL_EXIT:-0}"
"""


class SentryReleaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        curl = self.root / "bin/curl"
        curl.parent.mkdir()
        curl.write_text(CURL)
        curl.chmod(0o755)
        self.env = {
            "PATH": f"{curl.parent}:{os.environ['PATH']}",
            "HOME": str(self.root),
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_SYSTEM": "/dev/null",
            "GIT_COMMITTER_DATE": "2026-12-29T18:30:00+01:00",
            "CURL_LOG": str(self.root),
            "GITHUB_OUTPUT": str(self.root / "output"),
            "GITHUB_STEP_SUMMARY": str(self.root / "summary"),
            "SENTRY_AUTH_TOKEN": "test-token",
            "SENTRY_ORG": "org",
            "SENTRY_URL": "https://sentry.example.org",
            "PROJECT": "app",
        }
        subprocess.run(["git", "init", "-q", "-b", "main", self.repo], check=True, env=self.env)
        self.git("commit", "-q", "--allow-empty", "-m", "one")
        self.git("tag", "-a", "v1.2.3", "-m", "v1.2.3")
        self.commit = self.git("rev-parse", "HEAD")

    def git(self, *args):
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.org"]
        return subprocess.run(
            ["git", *identity, *args],
            cwd=self.repo, check=True, text=True, capture_output=True, env=self.env,
        ).stdout.strip()

    def register(self, release, tag="v1.2.3", **env):
        return subprocess.run(
            [SCRIPT],
            cwd=self.repo, text=True, capture_output=True,
            env=self.env | {"RELEASE_TEMPLATE": release, "TAG": tag} | env,
        )

    def assert_refused(self, result, message):
        self.assertEqual(result.returncode, 1)
        self.assertIn(message, result.stdout)
        self.assertFalse((self.root / "data").exists())

    def test_registers_the_release(self):
        result = self.register("app@{version}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads((self.root / "data").read_text()),
            {
                "version": "app@1.2.3",
                "projects": ["app"],
                "dateReleased": "2026-12-29T17:30:00Z",
            },
        )
        self.assertIn(
            "https://sentry.example.org/api/0/organizations/org/releases/",
            (self.root / "args").read_text(),
        )
        self.assertEqual((self.root / "output").read_text(), "release=app@1.2.3\n")

    def test_fills_in_tag_and_commit(self):
        self.register("app@{version}+{tag}")
        self.assertEqual(json.loads((self.root / "data").read_text())["version"], "app@1.2.3+v1.2.3")
        self.register("app@{version}+{commit}")
        self.assertEqual(
            json.loads((self.root / "data").read_text())["version"], f"app@1.2.3+{self.commit}"
        )

    def test_accepts_a_tag_without_v(self):
        self.git("tag", "2.0.0")
        self.assertEqual(self.register("app@{version}", tag="2.0.0").returncode, 0)

    def test_token_stays_out_of_arguments_and_output(self):
        result = self.register("app@{version}")
        self.assertNotIn("test-token", (self.root / "args").read_text())
        self.assertNotIn("test-token", result.stdout + result.stderr)
        self.assertIn("Bearer test-token", (self.root / "stdin").read_text())

    def test_refuses_other_tags_and_commits(self):
        self.assert_refused(self.register("app@{version}", tag="latest"), "Not a semantic-version")
        self.assert_refused(self.register("app@{version}", tag="v9.9.9"), "no such tag here")
        self.git("commit", "-q", "--allow-empty", "-m", "two")
        self.assert_refused(self.register("app@{version}"), "is not tag v1.2.3")

    def test_refuses_an_unknown_placeholder_and_an_empty_token(self):
        self.assert_refused(self.register("app@{code}"), "Not a usable release name")
        self.assert_refused(self.register("app@{version}", SENTRY_AUTH_TOKEN=""), "token is empty")

    def test_reports_a_rejection(self):
        result = self.register(
            "app@{version}", CURL_EXIT="22", CURL_RESPONSE='{"detail": "Invalid token"}'
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("Invalid token", result.stdout)


if __name__ == "__main__":
    unittest.main()
