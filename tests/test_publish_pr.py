"""publish-pr.sh against a local bare repository and a recording gh stub."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / ".github/actions/publish-pr/publish-pr.sh"
GH = """#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$*" in
  *"-X GET"*) echo "${GH_OPEN_PR:-}" ;;
  *"--jq .number"*) echo 7 ;;
esac
"""


class PublishPrTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.remote = self.root / "remote.git"
        (self.root / "bin").mkdir()
        gh = self.root / "bin/gh"
        gh.write_text(GH)
        gh.chmod(0o755)
        self.env = {
            "PATH": f"{gh.parent}:{os.environ['PATH']}",
            "HOME": str(self.root),
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_SYSTEM": "/dev/null",
        }
        subprocess.run(["git", "init", "-q", "--bare", self.remote], check=True, env=self.env)
        subprocess.run(["git", "init", "-q", "-b", "main", self.repo], check=True, env=self.env)
        (self.repo / "pkgs").mkdir()
        (self.repo / "pkgs/a.nix").write_text("one\n")
        (self.repo / "flake.nix").write_text("flake\n")
        self.commit("base")

    def git(self, *args, cwd=None):
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.org"]
        return subprocess.run(
            ["git", *identity, *args],
            cwd=cwd or self.repo, check=True, text=True, capture_output=True, env=self.env,
        ).stdout.strip()

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        self.git("push", "-q", str(self.remote), "HEAD:refs/heads/main")

    def patch(self, change):
        change()
        self.git("add", "-A")
        text = subprocess.run(
            ["git", "diff", "--cached", "--binary", "--no-textconv"],
            cwd=self.repo, check=True, capture_output=True, env=self.env,
        ).stdout
        self.git("reset", "-q", "--hard")
        path = self.root / "change.patch"
        path.write_bytes(text)
        return path

    def publish(self, patch, **extra):
        env = {
            **self.env,
            "PATCH": str(patch), "BRANCH": "chore/x", "TITLE": "update a", "ALLOWED_PATHS": "pkgs/",
            "GH_TOKEN": "sekret", "GITHUB_REPOSITORY": "o/r", "BASE_BRANCH": "main",
            "REMOTE": str(self.remote), "GIT_NAME": "bot", "GIT_EMAIL": "bot@example.org",
            "GH_LOG": str(self.root / "gh.log"), **extra,
        }
        return subprocess.run(
            [str(SCRIPT)], cwd=self.repo, env=env, text=True, capture_output=True, check=False
        )

    def branch(self):
        return self.git("for-each-ref", "--format=%(objectname)", "refs/heads/chore/x", cwd=self.remote)

    def edit(self):
        (self.repo / "pkgs/a.nix").write_text("two\n")

    def test_opens_a_pull_request_on_top_of_the_checkout(self):
        result = self.publish(self.patch(self.edit), LABELS="one\ntwo\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git("cat-file", "blob", "chore/x:pkgs/a.nix", cwd=self.remote), "two")
        self.assertEqual(
            self.git("rev-parse", "chore/x^", cwd=self.remote), self.git("rev-parse", "HEAD")
        )
        log = (self.root / "gh.log").read_text()
        self.assertIn("labels[]=one", log)
        self.assertIn("labels[]=two", log)
        self.assertNotIn("sekret", log + result.stdout + result.stderr)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_unchanged_update_is_not_pushed_again(self):
        patch = self.patch(self.edit)
        self.publish(patch)
        before = self.branch()
        result = self.publish(patch, GH_OPEN_PR="7")
        self.assertIn("up to date", result.stdout)
        self.assertIn("Updated pull request #7", result.stdout)
        self.assertEqual(self.branch(), before)

    def test_replaces_the_branch_when_the_base_moved(self):
        patch = self.patch(self.edit)
        self.publish(patch)
        (self.repo / "flake.nix").write_text("moved\n")
        self.commit("move")
        result = self.publish(patch)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.git("rev-parse", "chore/x^", cwd=self.remote), self.git("rev-parse", "HEAD")
        )

    def refused(self, change, message, **extra):
        result = self.publish(self.patch(change), **extra)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertEqual(self.branch(), "")
        self.assertFalse((self.root / "gh.log").exists())

    def test_refuses_other_paths(self):
        self.refused(lambda: (self.repo / "flake.nix").write_text("x\n"), "not allowed")

    def test_refuses_renames_out_of_the_allowed_directory(self):
        self.refused(lambda: (self.repo / "pkgs/a.nix").rename(self.repo / "a.nix"), "not allowed")

    def test_refuses_workflows_even_when_listed(self):
        def change():
            (self.repo / ".github").mkdir()
            (self.repo / ".github/x.yaml").write_text("x\n")

        self.refused(change, "not allowed", ALLOWED_PATHS=".github/")

    def test_refuses_symlinks_and_mode_changes(self):
        self.refused(lambda: (self.repo / "pkgs/l").symlink_to("/etc/hosts"), "type or mode")
        self.refused(lambda: (self.repo / "pkgs/a.nix").chmod(0o755), "type or mode")

    def test_signs_with_the_given_key(self):
        home = self.root / "k"
        home.mkdir(mode=0o700)
        env = {**self.env, "GNUPGHOME": str(home)}
        gpg = ["gpg", "--batch", "--quiet", "--pinentry-mode", "loopback", "--passphrase", "pw"]
        subprocess.run(
            [*gpg, "--quick-gen-key", "bot <bot@example.org>", "ed25519", "sign"],
            check=True, env=env, capture_output=True,
        )
        key = subprocess.run(
            [*gpg, "--armor", "--export-secret-keys"],
            check=True, env=env, capture_output=True, text=True,
        ).stdout
        subprocess.run(["gpgconf", "--kill", "gpg-agent"], env=env, check=False)
        result = self.publish(self.patch(self.edit), GPG_PRIVATE_KEY=key, GPG_PASSPHRASE="pw")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("gpgsig", self.git("cat-file", "commit", "chore/x", cwd=self.remote))


if __name__ == "__main__":
    unittest.main()
