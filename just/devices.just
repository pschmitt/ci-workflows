# Generic test-device recipes, built on adbhub (https://github.com/pschmitt/adbhub). Imported by
# single-module.just (single-Gradle-module apps) and directly by multi-module apps (jollyfin):
#
#   import '.just/android-app-ci/just/devices.just'
#
# Needs no variables from the importing justfile. A device is named by its adbhub id (`adbhub
# devices` lists them: zf10, mp4, px5, p11, tv, ...), fuzzy-matched. Recipes no longer need to
# know where a device is plugged in, its serial or how to enable wireless adb: `adbhub connect`
# puts the device on this host's adb server (through the cluster relay when it is attached to
# another host) and prints the serial to use with `adb -s`. Devices with `confirm.connect` (p11,
# tv) ask for confirmation; these recipes never pass `-y`.

[private]
_require-adbhub:
    #!/usr/bin/env bash
    if ! command -v adbhub >/dev/null 2>&1; then
      printf 'adbhub not found on PATH - the device recipes need it (https://github.com/pschmitt/adbhub)\n' >&2
      exit 127
    fi

# Print the adb serial of a device (puts it on this host's adb server first).
device-serial dev: _require-adbhub
    @adbhub connect "{{ dev }}"

# Install an APK on a device (adb install -r).
device-install dev apk: _require-adbhub
    #!/usr/bin/env bash
    set -euo pipefail
    serial=$(adbhub connect "{{ dev }}")
    adb -s "$serial" install -r "{{ apk }}"

# Uninstall a package from a device. WARNING: wipes that app's local data (Room DB, saved
# credentials).
device-uninstall dev pkg: _require-adbhub
    #!/usr/bin/env bash
    set -euo pipefail
    serial=$(adbhub connect "{{ dev }}")
    adb -s "$serial" uninstall "{{ pkg }}"

# Follow a device's logcat through `adbhub logcat`; extra arguments are adbhub filters, e.g.
# `just device-logcat zf10 --app dev.example.app --level warn --grep timeout`.
device-logcat dev *args: _require-adbhub
    adbhub logcat "{{ dev }}" {{ args }}

# Open a shell on a device, or run a command: `just device-shell mp4 getprop ro.build.version.sdk`.
device-shell dev *cmd: _require-adbhub
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -n "{{ cmd }}" ]]; then
      adbhub shell "{{ dev }}" -- {{ cmd }}
    else
      adbhub shell "{{ dev }}"
    fi
