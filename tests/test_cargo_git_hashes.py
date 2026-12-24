import importlib.util
import pathlib
import unittest

SCRIPT = pathlib.Path(__file__).parents[1] / "scripts" / "update-cargo-git-hashes.py"
SPEC = importlib.util.spec_from_file_location("update_cargo_git_hashes", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

OLD, NEW, OTHER = "a" * 40, "b" * 40, "c" * 40
OLD_HASH = "sha256-" + "A" * 43 + "="
NEW_HASH = "sha256-" + "B" * 43 + "="


def source(rev, repo="console"):
    return f"git+https://example.org/{repo}?rev={rev}#{rev}"


def package(name, version, src):
    return f'[[package]]\nname = "{name}"\nversion = "{version}"\nsource = "{src}"\n\n'


class CargoGitHashes(unittest.TestCase):
    def setUp(self):
        self.fetched = []

    def refresh(self, text, lock):
        def fetch(src):
            self.fetched.append(src)
            return NEW_HASH

        return MODULE.refresh({"f": text}, lock, fetch)["f"]

    def test_crane_entry(self):
        text = f'  "{source(OLD)}" =\n    "{OLD_HASH}";\n'
        lock = package("a", "0.1.0", source(NEW)) + package("b", "0.1.0", source(NEW))
        self.assertEqual(
            self.refresh(text, lock), f'  "{source(NEW)}" =\n    "{NEW_HASH}";\n'
        )
        self.assertEqual(self.fetched, [source(NEW)])

    def test_current_crane_entry_is_not_fetched(self):
        text = f'"{source(OLD)}" = "{OLD_HASH}";'
        self.assertEqual(self.refresh(text, package("a", "0.1.0", source(OLD))), text)
        self.assertEqual(self.fetched, [])

    def test_crate_version_entry(self):
        text = f'outputHashes."term-graphics-0.1.0" = "{OLD_HASH}"; "x-1.0.0" = "{OLD_HASH}";'
        lock = package("term-graphics", "0.2.0", source(NEW))
        self.assertEqual(
            self.refresh(text, lock),
            f'outputHashes."term-graphics-0.2.0" = "{NEW_HASH}"; "x-1.0.0" = "{OLD_HASH}";',
        )

    def test_only_the_moved_repository_changes(self):
        keep = f'"{source(OTHER, "kept")}" = "{OLD_HASH}";'
        text = f'{keep}\n"{source(OLD)}" = "{OLD_HASH}";'
        lock = package("a", "0.1.0", source(NEW)) + package(
            "k", "0.1.0", source(OTHER, "kept")
        )
        self.assertEqual(
            self.refresh(text, lock), f'{keep}\n"{source(NEW)}" = "{NEW_HASH}";'
        )

    def test_missing_entry_fails(self):
        with self.assertRaises(SystemExit):
            self.refresh("{ }", package("a", "0.1.0", source(NEW)))

    def test_ambiguous_revisions_fail(self):
        text = f'"{source(OLD)}" = "{OLD_HASH}";'
        lock = package("a", "0.1.0", source(NEW)) + package("b", "0.1.0", source(OTHER))
        with self.assertRaises(SystemExit):
            self.refresh(text, lock)


if __name__ == "__main__":
    unittest.main()
