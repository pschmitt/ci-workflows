# Shared remote build/deploy pipeline for single-Gradle-module apps in the fleet (nyetbox, augh,
# syncwich - jollyfin is multi-module and keeps its own local versions instead, see
# just/common.just's header comment). Imported the same way:
#
#   import '.just/single-module.just'
#
# Variables an importing justfile must define before this import (a plain `import` fails
# immediately if any recipe here references an undefined variable, so define them even if a value
# is just ""):
#   remote_host, remote_path, local_dist, application_id
#   default_abi             - "" for a universal APK (no per-ABI split), else e.g. "arm64-v8a"
#   gradle_extra_props       - "" or e.g. "-PaughCommit=abc123", appended to every remote Gradle
#                              invocation
#   enable_release_signing  - the literal string "true" or "false" (a recipe-body string, not a
#                              real `just` boolean). false: `build variant=release` just runs
#                              assembleRelease with no keystore - the app's own build.gradle.kts
#                              decides how (or whether) it's signed.
#   rbw_keystore_entry, keystore_jks_attachment, keystore_env_attachment, ci_tmp_dir_name
#                            - only read when enable_release_signing is "true"; see `build` below
#
# The device recipes (zenfone-*, mipad-*, px5-*, deploy-*, deploy-all) need no device variables:
# they resolve the target with adbhub (see devices.just), which must be on PATH. The old
# zenfone_serial / mipad_host / mipad_ssh_port / mipad_adb_port / px5_host variables are gone.

# --- Remote build (remote_host, from the app's justfile or ANDROID_REMOTE_HOST) ----------

# Sync the working tree to the remote build host (excludes .git/build/.gradle). The .git exclude
# has no trailing slash so it matches both a real .git/ directory (the main checkout) and a plain
# .git file (a linked worktree's gitlink, which points at a local-only .git/worktrees/... path
# that doesn't exist on the remote host and breaks `nix develop` there if it gets copied over).
sync host=remote_host:
    rsync -az --delete \
        --exclude='.git' --exclude='**/build/' \
        --exclude='.gradle/' --exclude='**/.gradle/' \
        ./ {{ host }}:{{ remote_path }}/

# Run one or more Gradle tasks on the remote host (syncs first).
gradle host=remote_host *tasks: (sync host)
    ssh {{ host }} 'cd {{ remote_path }} && nix develop --command ./gradlew {{ tasks }} {{ gradle_extra_props }}'

# Build an APK remotely. variant: debug (default) or release. With enable_release_signing="true",
# release builds are signed with the persistent CI keystore (fetched from the rbw entry named by
# rbw_keystore_entry and staged on the build host only for the duration of the build) - without
# it, Gradle silently signs with the host's throwaway ~/.android/debug.keystore, and devices
# carrying CI-signed installs (GitHub releases / Obtainium) reject the APK with
# INSTALL_FAILED_UPDATE_INCOMPATIBLE.
#
# Opt-in debug signing: an importing justfile may `export ENABLE_DEBUG_SIGNING := "true"` (or the
# caller may set it in the environment) to stage the same keystore for debug builds, so a
# hand-deployed debug build shares its key with CI debug APKs. It needs the same rbw_keystore_entry
# etc. variables and defaults to off, leaving sibling apps untouched.
build variant="debug" host=remote_host:
    #!/usr/bin/env bash
    set -euo pipefail
    sign=false
    if [[ "{{ variant }}" == "release" && "{{ enable_release_signing }}" == "true" ]]; then
      sign=true
    elif [[ "{{ variant }}" != "release" && "${ENABLE_DEBUG_SIGNING:-false}" == "true" ]]; then
      sign=true
    fi
    cap_variant=Debug
    [[ "{{ variant }}" == "release" ]] && cap_variant=Release
    git_revision=$(git describe --always --abbrev=12 --dirty --exclude=latest)
    build_date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ "$sign" != "true" ]]; then
      just sync "{{ host }}"
      task="assembleDebug"
      [[ "{{ variant }}" == "release" ]] && task="assembleRelease"
      ssh "{{ host }}" "
        export GIT_REVISION='$git_revision'
        export BUILD_DATE='$build_date'
        cd {{ remote_path }} && nix develop --command ./gradlew ':app:'$task {{ gradle_extra_props }}
      "
      exit 0
    fi
    if ! rbw unlocked >/dev/null 2>&1; then
      printf 'rbw is locked - run "rbw unlock" first (needed for the CI signing keystore)\n' >&2
      exit 2
    fi
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' EXIT
    rbw attachment get "{{ rbw_keystore_entry }}" --attachment {{ keystore_jks_attachment }} --output "$tmpdir/ci.jks"
    rbw attachment get "{{ rbw_keystore_entry }}" --attachment {{ keystore_env_attachment }} --output "$tmpdir/ci-keystore.env"
    just sync "{{ host }}"
    ssh "{{ host }}" 'mkdir -p ~/{{ ci_tmp_dir_name }} && chmod 700 ~/{{ ci_tmp_dir_name }}'
    scp -q "$tmpdir/ci.jks" "$tmpdir/ci-keystore.env" "{{ host }}:{{ ci_tmp_dir_name }}/"
    # The keystore is shredded on the host whether or not the build succeeds.
    ssh "{{ host }}" "
      artifact={{ remote_path }}/app/build/outputs/apk/{{ variant }}/app{{ if default_abi != '' { '-' + default_abi } else { '' } }}-{{ variant }}.apk
      previous_mtime=0
      [[ -f \"\$artifact\" ]] && previous_mtime=\$(stat -c %Y \"\$artifact\")
      set -a
      . ~/{{ ci_tmp_dir_name }}/ci-keystore.env
      set +a
      export CI_KEYSTORE_PATH=\$HOME/{{ ci_tmp_dir_name }}/ci.jks
      export GIT_REVISION='$git_revision'
      export BUILD_DATE='$build_date'
      cd {{ remote_path }} && nix develop --command ./gradlew ':app:assemble$cap_variant' {{ gradle_extra_props }} --rerun-tasks 2>&1 | tee ~/{{ ci_tmp_dir_name }}-build.log
      rc=\$?
      if [[ \$rc -eq 0 && (! -f \"\$artifact\" || \$(stat -c %Y \"\$artifact\") -le \$previous_mtime) ]]; then
        echo '$cap_variant build did not refresh its APK artifact' >&2
        rc=1
      fi
      shred -u ~/{{ ci_tmp_dir_name }}/* 2>/dev/null || true
      rmdir ~/{{ ci_tmp_dir_name }} 2>/dev/null || true
      exit \$rc
    "

# Copy a built APK split back to ./dist locally. variant/host same as `build`, plus abi=<abi>
# (default_abi may be "" for a universal, non-split APK).
fetch variant="debug" host=remote_host abi=default_abi:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p {{ local_dist }}
    suffix="{{ abi }}"
    [ -n "$suffix" ] && suffix="-$suffix"
    scp "{{ host }}:{{ remote_path }}/app/build/outputs/apk/{{ variant }}/app$suffix-{{ variant }}.apk" {{ local_dist }}/

# Build an APK remotely and copy it back to ./dist. Same args as `build`.
build-fetch variant="debug" host=remote_host:
    just build {{ variant }} {{ host }}
    just fetch {{ variant }} {{ host }}

# ktfmt check with the flake's nixpkgs ktfmt - the same binary CI's lint workflow and the pre-commit
# hook use. Lightweight, so it runs locally (no Gradle).
lint:
    git ls-files -z '*.kt' '*.kts' | xargs -0 nix develop .#ktfmt --command ktfmt --kotlinlang-style --dry-run --set-exit-if-changed

# Run the unit test suite remotely.
test host=remote_host: (gradle host ":app:testDebugUnitTest")

# Remote `./gradlew clean`.
clean host=remote_host: (gradle host "clean")

# --- Devices (adbhub) --------------------------------------------------------------------------

import 'devices.just'

# Local path of the APK that `build-fetch` leaves in local_dist for a variant.
[private]
_apk variant:
    @echo "{{ local_dist }}/app{{ if default_abi != '' { '-' + default_abi } else { '' } }}-{{ variant }}.apk"

# Build an APK remotely, fetch it, and install it on a device (adbhub id, e.g. zf10, mp4, px5).
# variant: debug (default) or release.
deploy dev variant="debug":
    just build-fetch {{ variant }}
    just device-install "{{ dev }}" "$(just _apk {{ variant }})"

# Build once, fetch once, install on every named test device (zf10, mp4, px5). The default target
# for iterating on changes - see AGENTS.md.
deploy-all variant="debug":
    #!/usr/bin/env bash
    set -euo pipefail
    just build-fetch {{ variant }}
    apk=$(just _apk {{ variant }})
    for dev in zf10 mp4 px5; do
      just device-install "$dev" "$apk"
    done

# Compatibility aliases for the per-device recipe names (zf10 = Zenfone 10, mp4 = Mi Pad 4,
# px5 = Pixel 5). Prefer the generic device-*/deploy recipes above for new work.

zenfone-install apk: (device-install "zf10" apk)

zenfone-uninstall pkg=application_id: (device-uninstall "zf10" pkg)

# Tail the app's logcat on a device through adbhub, optionally narrowed to lines containing a text.
zenfone-logcat $filter="": _require-adbhub
    adbhub logcat "zf10" --app "{{ application_id }}" ${filter:+--grep "$filter"}

deploy-zenfone variant="debug": (deploy "zf10" variant)

mipad-shell *cmd: (device-shell "mp4" cmd)

mipad-install apk: (device-install "mp4" apk)

mipad-uninstall pkg=application_id: (device-uninstall "mp4" pkg)

mipad-logcat $filter="": _require-adbhub
    adbhub logcat "mp4" --app "{{ application_id }}" ${filter:+--grep "$filter"}

deploy-mipad variant="debug": (deploy "mp4" variant)

px5-install apk: (device-install "px5" apk)

px5-uninstall pkg=application_id: (device-uninstall "px5" pkg)

px5-logcat $filter="": _require-adbhub
    adbhub logcat "px5" --app "{{ application_id }}" ${filter:+--grep "$filter"}

deploy-px5 variant="debug": (deploy "px5" variant)
