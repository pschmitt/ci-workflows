#!/usr/bin/env python3
"""Refresh the Nix hashes of Cargo's git dependencies.

Renovate moves the revision of a git dependency in Cargo.toml and Cargo.lock,
but not the hash that Nix needs for it. This rewrites the matching entries in
the given Nix files. Two forms are supported:

  crane (outputHashes)      "git+https://host/repo?rev=REV#REV" = "sha256-...";
  nixpkgs (cargoLock)       outputHashes."crate-1.2.3" = "sha256-...";

Hashes are only computed for revisions the files do not have yet, or for
crate-version entries, whose key does not name the revision.
Fails when a git source of Cargo.lock ends up without an entry.
"""

import argparse
import json
import pathlib
import re
import subprocess
import sys
import tomllib

HASH = r"sha256-[A-Za-z0-9+/]{43}="
ENTRY = re.compile(r'"(?P<key>[^"\n]+)"(?P<sep>\s*=\s*)"(?P<hash>' + HASH + r')"')
CRATE = re.compile(r"(?P<name>[A-Za-z0-9_-]+?)-(?P<version>\d+\.\d+\.\d+[^/]*)")


def repository(source):
    """The repository URL of a Cargo source, without revision or branch."""
    return re.split(r"[?#]", source.removeprefix("git+"), maxsplit=1)[0]


def revision(source):
    return source.rsplit("#", 1)[1]


def prefetch(source):
    url = f"git+{repository(source)}?rev={revision(source)}"
    result = subprocess.run(
        ["nix", "flake", "prefetch", "--json", url],
        check=True,
        stdout=subprocess.PIPE,
        text=True,
    )
    return json.loads(result.stdout)["hash"]


def git_packages(lock):
    return [
        package
        for package in tomllib.loads(lock).get("package", [])
        if package.get("source", "").startswith("git+")
    ]


def refresh(texts, lock, fetch=prefetch):
    """Return the rewritten texts (a dict by file name)."""
    packages = git_packages(lock)
    sources = {package["source"] for package in packages}
    hashes = {}

    def hash_of(source):
        if source not in hashes:
            hashes[source] = fetch(source)
        return hashes[source]

    present = {
        match["key"]
        for text in texts.values()
        for match in ENTRY.finditer(text)
        if match["key"].startswith("git+")
    }
    covered = set()

    def replace(match):
        key = match["key"]
        if key.startswith("git+"):
            if key in sources:
                covered.add(key)
                return match[0]
            new = [
                source
                for source in sources - present
                if repository(source) == repository(key)
            ]
            if not new:
                raise SystemExit(f"error: {key} is not in Cargo.lock any more")
            if len(new) > 1:
                raise SystemExit(f"error: several new revisions of {repository(key)}")
            source = key = new[0]
        else:
            crate = CRATE.fullmatch(key)
            candidates = [
                package
                for package in packages
                if crate and package["name"] == crate["name"]
            ]
            if not candidates:
                # Not a git dependency of Cargo.lock: some other hash.
                return match[0]
            if len(candidates) > 1:
                raise SystemExit(f"error: several git versions of {crate['name']}")
            source = candidates[0]["source"]
            key = f"{candidates[0]['name']}-{candidates[0]['version']}"
        covered.add(source)
        return f'"{key}"{match["sep"]}"{hash_of(source)}"'

    result = {name: ENTRY.sub(replace, text) for name, text in texts.items()}
    missing = sources - covered
    if missing:
        raise SystemExit("error: no hash entry for " + ", ".join(sorted(missing)))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--lock", default="Cargo.lock", type=pathlib.Path)
    parser.add_argument("files", nargs="+", type=pathlib.Path)
    args = parser.parse_args()

    texts = {path: path.read_text(encoding="utf-8") for path in args.files}
    updated = refresh(texts, args.lock.read_text(encoding="utf-8"))
    for path, text in updated.items():
        if text == texts[path]:
            print(f"{path}: up to date")
        else:
            path.write_text(text, encoding="utf-8")
            print(f"{path}: updated")


if __name__ == "__main__":
    sys.exit(main())
