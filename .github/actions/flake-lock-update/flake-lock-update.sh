#!/usr/bin/env bash
# See action.yaml.

set -euo pipefail

# Names of the direct inputs that do not come from the GitHub owner $1.
inputs_not_from() {
  jq -r --arg owner "${1,,}" '
    . as $lock
    | $lock.nodes.root.inputs
    | to_entries[]
    | select(.value | type == "string")
    | .key as $name
    | $lock.nodes[.value].original as $o
    | select((($o.owner // "") | ascii_downcase) != $owner)
    | select((($o.url // "") | ascii_downcase | contains("github.com/" + $owner + "/")) | not)
    | $name
  ' flake.lock
}

main() {
  local log="${RUNNER_TEMP:?}/flake-update.log" patch="${OUTPUT:?}/flake-lock.patch" list
  local -a names=()
  read -r -d '' -a names <<< "${INPUTS:-}" || true
  if (( ${#names[@]} == 0 )) && [[ -n "${EXCLUDE_OWNER:-}" ]]
  then
    list="$(inputs_not_from "$EXCLUDE_OWNER")"
    # No names would update every input, the excluded ones included.
    if [[ -z "$list" ]]
    then
      echo "changed=false" >> "$GITHUB_OUTPUT"
      return 0
    fi
    mapfile -t names <<< "$list"
  fi

  mkdir -p "$OUTPUT"
  nix flake update "${names[@]}" 2>&1 | tee "$log"
  git diff --binary --no-textconv -- flake.lock > "$patch"
  if [[ ! -s "$patch" ]]
  then
    echo "changed=false" >> "$GITHUB_OUTPUT"
    return 0
  fi
  {
    echo 'Flake lock file updates:'
    echo
    echo '```'
    # Drop colours, progress and warnings; keep the list of inputs.
    sed 's/\x1b\[[0-9;]*m//g' "$log" | sed -n '/^• /,$p'
    echo '```'
  } > "$OUTPUT/body.md"
  echo "changed=true" >> "$GITHUB_OUTPUT"
}

main "$@"

# vim: set ft=sh et ts=2 sw=2 :
