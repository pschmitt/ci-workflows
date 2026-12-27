# ci-workflows

Reusable GitHub Actions workflows, actions and scripts shared by my repositories.
The extension workflows serve projects including [rbw](https://github.com/pschmitt/rbw),
[browser-daemon](https://github.com/pschmitt/browser-daemon),
and [bruvtab](https://github.com/pschmitt/bruvtab).

| Workflow | What it does |
|---|---|
| `sign-extension.yaml` | Signs the extension for a version tag (Firefox via AMO, Chromium as a CRX3), reusing the tag's release assets when they match the source (AMO signs a version only once). Produces the `browser-extensions` artifact. |
| `pin-release.yaml` | Writes the release assets' version and SHA-256 to `browser/packages/metadata.json` on the default branch; the Nix packages fetch the assets by those hashes. |
| `verify-pin.yaml` | CI check: the pinned assets match their hashes and the pinned tag's source. |
| `home-assistant.yaml` | Hassfest and Ruff for Home Assistant integrations. Use `lint-path` to scope Ruff in a repository with other Python code. The caller owns the triggers. |
| `home-assistant-hassfest.yaml` | Hassfest alone, for callers with separate lint or test jobs. Use `integration-root` when `custom_components/` is nested. |
| `home-assistant-ruff.yaml` | Ruff alone, for callers with custom Hassfest checks. |
| `rust-lint.yaml` | rustfmt, clippy (`-D warnings`) and optionally cargo-deny. |
| `extension-lint.yaml` | Builds the extension, runs the repository's checks and `web-ext lint`. |
| `nix-lint.yaml` | statix, deadnix and nixfmt over every tracked Nix file, with the linters from the caller's locked nixpkgs. The caller owns the triggers and should run on `**.nix` and `flake.lock`. |
| `nix-build.yaml` | Builds selected Nix package outputs on a native runner, pushes package and dependency paths to niks3, and can upload image and producer-metadata artifacts. |
| `nix-checks.yaml` | Runs native flake checks, collects their outputs and pushes those paths to niks3 for later jobs and runs. |
| `nix-aarch64.yaml` | Compatibility workflow with sequential `build` and `checks` jobs on native arm runners to build a flake's aarch64-linux packages and checks, then push their outputs to the niks3 S3 cache with a GitHub OIDC token (main pins `<pin-prefix>-<package>-<n>` and `<pin-prefix>-check-<check>-<n>`; pull requests push unpinned). For crane packages it also pushes their dependency build and vendored sources (`cargoArtifacts`, `cargoVendorDir`, pinned as `<pin-prefix>-<package>-<input>-<n>`), so a source change does not rebuild every dependency. The caller needs `id-token: write`, the variable `NIKS3_SERVER_URL`, and the server must trust the repository. It reads the same bucket as a substituter (trusting the keys its paths are signed with, `s3-public-keys`) when the caller passes the read-only `s3_store`, `s3_access_key` and `s3_secret_key` secrets and keeps a Nix store cache for main. `exclude` leaves out packages and `exclude-checks` flake checks that cannot run there (NixOS VM tests: the runners have no KVM). |
| `nix-consumer-build.yaml` | Builds the given flake attributes (`packages`) with a consumer flake's nixpkgs pin (`consumer`, default `pschmitt/nixos-config`, read from its `flake.lock` on `consumer-ref`) and pins them in niks3 as `<pin-prefix>-<n>`. For a consumer that makes this flake's nixpkgs follow its own: their store paths differ from those of the caller's lock, so without it the consumer compiles them itself. Call it on pushes to main; needs `id-token: write`, `NIKS3_SERVER_URL` and the read-only S3 secrets like `nix-aarch64.yaml`. |
| `nix-image.yaml` | Loads a same-run Nix `dockerTools` image artifact or builds a flake image output, runs an optional caller test script, then optionally publishes the verified image to GHCR. |
| `nix-hash-fixup.yaml` | On a dependency-update pull request (Renovate), refreshes the fixed-output hashes of the given flake `packages` with `nix-update --version=skip` (npmDepsHash, cargoHash, vendorHash, ...) and commits them to the pull request branch. With `cargo-git-hashes` (Nix files), it also refreshes the `outputHashes` of Cargo's git dependencies (`scripts/update-cargo-git-hashes.py`), which `nix-update` does not handle. With `playwright-dir`, it first pins that package's `@playwright/test` to the flake's nixpkgs `playwright-driver` version. It pushes as the `pschmitt-ci` GitHub App (secrets `app_id`, `app_private_key`; the app needs Contents read & write on the repository) so the pull request's checks run again; forks are skipped. Callers trigger it on `pull_request` for their lockfiles and list the bot (`<id>+pschmitt-ci[bot]@users.noreply.github.com`) in Renovate's `gitIgnoredAuthors`. Logo: `docs/pschmitt-ci.svg`. |
| `github-release.yaml` | Generates changelog text from the previous tag and creates a GitHub release. `dry-run: true` validates changelog generation without creating the release. |

Renovate preset `renovate/automerge-non-major.json`: repositories extend
`github>pschmitt/ci-workflows//renovate/automerge-non-major` to have Renovate
merge minor, patch, digest, pin and lock-file maintenance updates once every
check of the pull request passed. Major updates stay open for review.
Extend it only where CI runs on pull requests: the checks are the gate.

`scripts/verify-extension.py` is the check both signing and verification use.
`scripts/release.sh` is the release tool (`prepare VERSION`, `tag`). Repositories
run it from here rather than keeping a copy, typically from their `justfile`:

```shell
nix run github:pschmitt/ci-workflows#release -- prepare X.Y.Z
nix run github:pschmitt/ci-workflows#release -- tag
```

It follows `main`, like the reusable workflows. A repository whose version lives
somewhere other than `Cargo.toml` adds a `tools/release-hooks.sh`.
Callers reference these with `uses: pschmitt/ci-workflows/.github/workflows/<name>.yaml@main`.
Keep tag-push and manual-dispatch triggers in each caller; set the reusable
workflow's `dry-run` input to `true` for a safe manual validation.

Repositories with `nixbot.toml` also wait for successful Circus `x86_64` and
`aarch64` jobsets on the exact commit. Set `RELEASE_CIRCUS_JOBSETS` to select
different jobsets, `RELEASE_NIX_CI=nixbot` for a repository still on nixbot, or
`RELEASE_NIX_CI=none` to tag without waiting for Nix CI (when Circus is down or
never reports on the commit; the GitHub workflows still have to be green).
`prepare` refuses while dependency PRs (Renovate, Dependabot, flake updates)
are open; name deliberately skipped ones in `RELEASE_SKIP_PRS` (`"#12 #34"`, or
`all`).
A cancelled job whose name matches `RELEASE_OPTIONAL_JOBS` (an extended regex,
default `macos`) does not block the tag: scarce macOS runners get cancelled before
they start, which says nothing about the code. Failed jobs always block.

## Python

After checkout, `.github/actions/python-lint` sets up the requested Python
version and runs Flake8 and Black. For example:

```yaml
- uses: actions/checkout@v7
- uses: pschmitt/ci-workflows/.github/actions/python-lint@main
  with:
    python-version: '3.15'
```

For projects using pip and Ruff, `.github/actions/python-ruff` installs Ruff and
runs `ruff check`; set `github-output: 'true'` to emit GitHub annotations or
`format-check: 'true'` to also check formatting. Set `upgrade-pip: 'false'`
to retain the runner's existing pip version.

`python-lint` also supports `flake8-mode: custom`, an optional requirements
file, and configurable Flake8 and Black arguments. Argument strings are split
on whitespace; shell quoting and expansion are not supported. The default mode
continues to use `py-actions/flake8@v2`.

For Home Assistant integrations using `setup-uv@v5`, the
`.github/actions/homeassistant-ruff-v5` composite runs `uvx ruff check .` and
`uvx ruff format --check .` after the caller checks out its code. Keep the
Hassfest job and repository-specific tests in the caller. The
`homeassistant-ruff-v10` variant uses `setup-uv@v10.3.3` for callers already on
that version.

## Shell

`.github/actions/shellcheck` checks discovered shell files together using
`ludeeus/action-shellcheck`; the optional `ignore_names` input excludes names.
The caller performs checkout and can supply `SHELLCHECK_OPTS` in its environment.

## Nix

Install upstream Nix with `pschmitt/ci-workflows/.github/actions/nix-setup@main`.
Pass additional `nix.conf` lines through the optional `extra-conf` input.

`nix-flake-lock.yaml` updates `flake.lock` and opens an update pull request.
The caller owns the schedule and manual trigger and must grant `contents: write`
and `pull-requests: write`. With the default GitHub token, GitHub holds the
checks of the update pull request until somebody approves them. Pass the
optional secrets `app_id` and `app_private_key` of a GitHub App with contents
and pull requests write access to let them start on their own.

It is built from two composite actions that callers with other needs can use
directly. `flake-lock-update` runs `nix flake update` and writes a patch;
`publish-pr` commits a patch, pushes it to a branch and opens or updates its pull
request with plain `git` and `gh`. Keep them in separate jobs: the job that runs
Nix or third-party actions gets no write token, and `publish-pr` refuses changes
outside its `allowed-paths` and anything under `.github/`.

Third-party actions are pinned to commits, with the version in a comment;
Renovate updates both once a release is a week old.

To build an x86_64 Nix output once per run and reuse it in later jobs (and runs),
`.github/actions/nix-niks3` installs Nix with the niks3 S3 store as a
substituter (pass the read-only `NIKS3_S3_*` secrets; without them it is plain
Nix), and `.github/actions/niks3-push` pushes store paths there with the job's
GitHub OIDC token (needs `id-token: write` and `NIKS3_SERVER_URL`; pinned as
`<pin-prefix>-<name>` on the default branch, unpinned on pull requests, skipped
elsewhere):

```yaml
- uses: pschmitt/ci-workflows/.github/actions/nix-niks3@main
  with:
    s3-store: ${{ secrets.NIKS3_S3_STORE }}
    s3-access-key: ${{ secrets.NIKS3_S3_ACCESS_KEY }}
    s3-secret-key: ${{ secrets.NIKS3_S3_SECRET_KEY }}
- run: echo "server $(nix build --no-link --print-out-paths .#server)" > "$RUNNER_TEMP/paths"
- uses: pschmitt/ci-workflows/.github/actions/niks3-push@main
  with:
    paths: ...           # "name /nix/store/..." lines
    pin-prefix: gh-<repo>-main
    server-url: ${{ vars.NIKS3_SERVER_URL }}
```

`.github/actions/netbird-connect` installs the NetBird client from Nix and
joins the runner to a NetBird network (inputs `setup-key`, `hostname`,
`management-url`, `args`, `package` (default `nixpkgs#netbird`),
`connect-timeout`). NetBird reports "connected" before it installs its
routes: `wait-for-routes` lists hosts or IPv4 addresses whose every address
must route through `interface` (`wt0`) within `route-timeout` (180 s);
`routes-required: false` only warns when they do not. It replaces `Alemiz112/netbird-connect`, whose single
installer download fails the job when GitHub's release assets intermittently
answer HTTP 618. Run `nix-setup` or `nix-niks3` first; no checkout is needed:

```yaml
- uses: pschmitt/ci-workflows/.github/actions/netbird-connect@main
  with:
    setup-key: ${{ secrets.NB_SETUP_KEY }}
    wait-for-routes: git.example.com
```

`nix-build.yaml` has one `build` job. Its inputs are `runner`
(`ubuntu-latest`), `system` (`x86_64-linux`), `packages` (`[]`), `exclude`
(`[]`), required `pin-prefix`, `extra-conf` (empty), `image-package` (empty),
`image-artifact` (empty), `image-archive-file` (`image.tar.gz`) and
`producer-metadata-artifact` (empty). Package and exclusion lists are JSON
arrays; an empty `packages` list builds all packages for the selected system,
minus `exclude`. The job pushes package outputs and crane dependency outputs to
niks3 before uploading configured image and producer-metadata artifacts. It
relies on niks3 for store reuse instead of a GitHub Nix store cache. Set
`image-package` and `image-artifact` together to upload the package's single
archive output as `image-archive-file`; `producer-metadata-artifact` separately
uploads the source and workflow-run identity JSON.

`nix-checks.yaml` has one `checks` job with `runner` (`ubuntu-latest`),
`system` (`x86_64-linux`), `full-flake-check` (`true`), `exclude-checks`
(`[]`), required `pin-prefix` and `extra-conf` (empty). It verifies that Nix's
native system matches `system`. Full flake validation is the default; when
`full-flake-check` is false, it builds each check not listed in
`exclude-checks`. A nonempty exclusion list requires that mode. Check outputs
are deduplicated and pushed to niks3 with pins named
`<pin-prefix>-check-<attribute>-<index>` on the default branch; pull-request
paths remain unpinned. Run this gate after the matching `nix-build.yaml`
producer so checks can substitute its package paths.
Both workflows accept the optional read-only `s3_store`, `s3_access_key` and
`s3_secret_key` secrets; their jobs need `id-token: write` to publish to niks3.

## Docker

`docker-build.yaml` builds and publishes multi-platform images to Docker Hub
and GHCR. The caller specifies the image name and platforms, passes the Docker
Hub credentials, and grants `contents: read` and `packages: write`. For a
non-publishing build, set `publish: false`; it skips registry logins, image
pushes and cache export and can run with read-only permissions.

`docker-native.yaml` builds each platform on a native GitHub runner instead of
under QEMU (linux/amd64 on `ubuntu-latest`, linux/arm64 on
`ubuntu-24.04-arm`), pushes each by digest and joins them into one manifest per
registry (`registries`, default `["ghcr.io"]`; add `docker.io` with the Docker
Hub secrets). It tags `latest`, `sha-<commit>`, the branch on branch pushes and
the version on tag pushes, and attests the GHCR image. The attestation is
signed by this reusable workflow, so verifying it needs
`--signer-repo pschmitt/ci-workflows` next to `-R OWNER/REPO`. Use it for images that
compile native code. The caller decides `publish`; to publish it grants
`contents: read`, `packages: write`, `id-token: write` and
`attestations: write`.

```yaml
docker:
  permissions:
    contents: read
    packages: write
    id-token: write
    attestations: write
  uses: pschmitt/ci-workflows/.github/workflows/docker-native.yaml@main
  with:
    image-name: pschmitt/example
    registries: '["docker.io", "ghcr.io"]'
    publish: ${{ github.event_name != 'pull_request' && github.ref == 'refs/heads/main' }}
  secrets:
    dockerhub_username: ${{ secrets.DOCKER_USERNAME }}
    dockerhub_password: ${{ secrets.DOCKER_PASSWORD }}
```

`nix-image.yaml` tests Nix `dockerTools` archives on native runners. It accepts
comma-separated `platforms` (`linux/amd64` by default; also `linux/arm64`) and a
`prebuilt-artifacts` JSON object mapping each platform to a same-run artifact.
Without that map, the legacy `prebuilt-artifact` remains available for a single
platform, or the workflow installs Nix and builds the flake output named by
`package` (default `.#docker`) on each native runner. Optional read-only Niks3
secrets enable cache substitutions in the build fallback. Each runner checks
the loaded image architecture and sets `NIX_IMAGE` to its name and source tag
while running the optional checked-in test script.

When publishing, each native runner publishes its tested platform manifest by
digest, without assigning a tag. The image tags move only after every native
test and digest upload succeeds: the workflow creates them as one OCI index and
verifies the exact platform set. With
`publish: false`, it runs the native tests without logging into GHCR or pushing.
The reusable image job keeps the existing `packages: write` requirement for its
conditional digest-publish step; callers must grant it even when publication is
false.

```yaml
nix-image:
  runs-on: ubuntu-latest
  steps:
    - uses: actions/checkout@v7
    - uses: pschmitt/ci-workflows/.github/actions/nix-niks3@main
    - run: nix build --out-link result-image .#stricknani-docker
    - run: cp --dereference result-image "$RUNNER_TEMP/stricknani-image.tar.gz"
    - uses: actions/upload-artifact@v7
      with:
        name: nix-container-amd64
        path: ${{ runner.temp }}/stricknani-image.tar.gz
        compression-level: 0

nix-aarch64:
  permissions:
    contents: read
    id-token: write
  uses: pschmitt/ci-workflows/.github/workflows/nix-aarch64.yaml@main
  with:
    pin-prefix: gh-stricknani-main
    image-package: stricknani-docker
    image-artifact: nix-container-arm64
    image-archive-file: stricknani-image.tar.gz
  secrets:
    s3_store: ${{ secrets.NIKS3_S3_STORE }}
    s3_access_key: ${{ secrets.NIKS3_S3_ACCESS_KEY }}
    s3_secret_key: ${{ secrets.NIKS3_S3_SECRET_KEY }}

publish-image:
  needs: [nix-image, nix-aarch64]
  permissions:
    contents: read
    packages: write # Required even when publish is false.
  uses: pschmitt/ci-workflows/.github/workflows/nix-image.yaml@main
  with:
    image-name: ghcr.io/pschmitt/stricknani
    platforms: linux/amd64,linux/arm64
    prebuilt-artifacts: '{"linux/amd64":"nix-container-amd64","linux/arm64":"nix-container-arm64"}'
    archive-file: stricknani-image.tar.gz
    test-script: ci/verify-container.sh
    publish: ${{ github.event_name != 'pull_request' }}
```

## Forks

`sync-upstream.yaml` keeps a fork current: when the upstream repository has new
commits, it force-pushes a `sync-upstream` branch to upstream's head and keeps one
PR open from it. Merge that PR with a merge commit. It detects what it can: a GitHub
fork's parent is the upstream, upstream's default branch comes from the remote (any
git host), and the PR targets the fork's default branch. A repository GitHub does
not know as a fork (an upstream on Codeberg, a copy pushed to a new repository)
passes `upstream-url`. The caller keeps the trigger and grants `contents: write`
and `pull-requests: write`; the repository must allow GitHub Actions to create pull
requests (`gh api -X PUT repos/OWNER/REPO/actions/permissions/workflow -f
default_workflow_permissions=write -F can_approve_pull_request_reviews=true`).

```yaml
on:
  schedule:
    - cron: '0 6 * * 1'
  workflow_dispatch:
jobs:
  sync:
    uses: pschmitt/ci-workflows/.github/workflows/sync-upstream.yaml@main
    # Only for a repository that is not a GitHub fork:
    # with:
    #   upstream-url: https://codeberg.org/OWNER/UPSTREAM.git
    permissions:
      contents: write
      pull-requests: write
```

## Android

The Android interfaces were brought over from
[android-app-ci](https://github.com/pschmitt/android-app-ci). See the
[provenance and license notice](ANDROID-CI-NOTICE.md) and the
[Android caller examples and input documentation](docs/android-ci.md).
Existing callers can continue using the original repository during migration.

| Workflow | Purpose |
|---|---|
| `build.yaml` | Debug build, unit tests and APK artifacts. |
| `lint.yaml` | ktfmt and Android Lint. |
| `release.yaml` | Signed APK release and attestations. |
| `play-store.yaml` | AAB build and gated Play Store publishing. |
| `play-store-assets.yaml` | Upload Play Store listing assets. |
| `screenshots-open-pr.yaml` | Collect screenshot artifacts and open or update a PR. |

Call these through `pschmitt/ci-workflows/.github/workflows/<name>.yaml@main`.

`release.yaml` also attaches `fdroid-metadata.zip`, built by
`.github/actions/fdroid-metadata` from the app's `fdroid/` directory, for the F-Droid
publisher; see [F-Droid metadata archive](docs/fdroid-metadata.md).
Composite actions live in `.github/actions/`; screenshot capture remains in
the caller, and can invoke `scripts/wait-for-android-emulator.sh` inside the
emulator runner. Shared Just recipes and the Nix devShell helper remain at
`just/` and `nix/devshells.nix` for existing integration patterns. Review each
workflow's inputs, permissions and secrets before changing a caller.
