#!/usr/bin/env bash
# Commit a patch on top of the checked-out commit, push it to a branch and open
# or update that branch's pull request. Plain git and gh, so that the job that
# holds the write token runs nobody else's code. The patch comes from a job
# without the token and is not trusted: it may only touch ALLOWED_PATHS.
#
# Environment: see action.yaml. The work tree and the index stay untouched, so
# a caller can publish several patches from one checkout.

set -euo pipefail

die() {
  echo "::error::$*" >&2
  exit 1
}

# ALLOWED_PATHS, one per line: "dir/" allows everything below it, anything else
# is one file.
path_allowed() {
  local file="$1" entry
  # Workflows run with secrets: never through a generated patch.
  [[ "$file" == .github/* ]] && return 1
  while IFS= read -r entry
  do
    [[ -z "$entry" ]] && continue
    if [[ "$file" == "$entry" || ( "$entry" == */ && "$file" == "$entry"* ) ]]
    then
      return 0
    fi
  done <<< "$ALLOWED_PATHS"
  return 1
}

check_changes() {
  local base="$1" tree="$2" meta file old new status count=0
  git diff-tree -r -z --raw --no-renames "$base" "$tree" > "$workdir/changes"
  while IFS= read -r -d '' meta && IFS= read -r -d '' file
  do
    read -r old new _ _ status <<< "${meta#:}"
    path_allowed "$file" || die "The patch changes ${file}, which is not allowed"
    # Regular files only, and no mode changes.
    case "$status:$old:$new" in
      A:000000:100644 | A:000000:100755) ;;
      D:100644:000000 | D:100755:000000) ;;
      M:100644:100644 | M:100755:100755) ;;
      *) die "The patch changes the type or mode of ${file} (${old} -> ${new})" ;;
    esac
    count=$((count + 1))
  done < "$workdir/changes"
  (( count > 0 )) || die "The patch changes nothing"
}

# Prepares a private keyring and a gpg wrapper for commit-tree.
import_signing_key() {
  export GNUPGHOME="$workdir/gnupg"
  install -d -m 700 "$GNUPGHOME"
  gpg --batch --quiet --import <<< "$GPG_PRIVATE_KEY"
  printf '%s' "${GPG_PASSPHRASE:-}" > "$workdir/passphrase"
  cat > "$workdir/gpg" <<GPG
#!/usr/bin/env bash
exec gpg --batch --no-tty --pinentry-mode loopback --passphrase-file '$workdir/passphrase' "\$@"
GPG
  chmod 700 "$workdir/gpg"
  key="$(gpg --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" && !seen++ { print $10 }')"
}

main() {
  : "${PATCH:?}" "${BRANCH:?}" "${TITLE:?}" "${ALLOWED_PATHS:?}" "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}"
  local base tree commit published='' key='' remote remote_sha number base_branch
  local server="${GITHUB_SERVER_URL:-https://github.com}"
  remote="${REMOTE:-${server}/${GITHUB_REPOSITORY}.git}"

  git check-ref-format "refs/heads/${BRANCH}" || die "Bad branch name: ${BRANCH}"
  [[ "$TITLE" != *$'\n'* ]] || die "The title must be one line"

  umask 077
  workdir="$(mktemp -d)"
  trap 'rm -rf -- "$workdir"' EXIT

  # Never on a command line, where other processes could read it.
  GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.${server}/.extraheader" GIT_CONFIG_VALUE_0

  base="$(git rev-parse --verify 'HEAD^{commit}')"
  export GIT_INDEX_FILE="$workdir/index"
  git read-tree "$base"
  git apply --cached --binary "$PATCH" || die "The patch does not apply"
  tree="$(git write-tree)"
  check_changes "$base" "$tree"

  remote_sha="$(git ls-remote "$remote" "refs/heads/${BRANCH}" | cut -f 1)"
  if [[ -n "$remote_sha" ]]
  then
    git fetch --quiet --no-tags --depth=2 "$remote" "$remote_sha"
    published="$(git log -1 --format='%P %T' "$remote_sha")"
  fi
  if [[ "$published" == "$base $tree" ]]
  then
    echo "${BRANCH} is up to date"
  else
    if [[ -n "${GPG_PRIVATE_KEY:-}" ]]
    then
      import_signing_key
    fi
    commit="$(
      GIT_AUTHOR_NAME="$GIT_NAME" GIT_AUTHOR_EMAIL="$GIT_EMAIL" \
        GIT_COMMITTER_NAME="$GIT_NAME" GIT_COMMITTER_EMAIL="$GIT_EMAIL" \
        git -c "gpg.program=$workdir/gpg" commit-tree ${key:+"-S${key}"} \
        -p "$base" -m "${COMMIT_MESSAGE:-$TITLE}" "$tree"
    )"
    if [[ -n "$key" ]]
    then
      gpgconf --kill gpg-agent
    fi
    # The lease refuses to overwrite a push made in the meantime.
    git -c core.hooksPath=/dev/null push --quiet \
      "--force-with-lease=refs/heads/${BRANCH}:${remote_sha}" \
      "$remote" "${commit}:refs/heads/${BRANCH}"
    echo "Pushed ${commit} to ${BRANCH}"
  fi

  # GitHub's limit is 65536 characters; -c drops a character cut in half.
  : > "$workdir/body"
  if [[ -n "${BODY_FILE:-}" ]]
  then
    head -c 60000 "$BODY_FILE" > "$workdir/body.raw"
    iconv -c -f utf-8 -t utf-8 "$workdir/body.raw" > "$workdir/body" || true
  fi

  # REST: the GraphQL queries of `gh pr` need scopes that update tokens lack.
  base_branch="${BASE_BRANCH:-$(gh api "repos/${GITHUB_REPOSITORY}" --jq .default_branch)}"
  number="$(gh api -X GET "repos/${GITHUB_REPOSITORY}/pulls" -f state=open \
    -f "head=${GITHUB_REPOSITORY%%/*}:${BRANCH}" -f "base=${base_branch}" --jq '.[0].number // empty')"
  if [[ -n "$number" ]]
  then
    gh api --silent -X PATCH "repos/${GITHUB_REPOSITORY}/pulls/${number}" \
      -f "title=${TITLE}" -F "body=@${workdir}/body"
    echo "Updated pull request #${number}"
  else
    number="$(gh api "repos/${GITHUB_REPOSITORY}/pulls" -f "head=${BRANCH}" -f "base=${base_branch}" \
      -f "title=${TITLE}" -F "body=@${workdir}/body" --jq .number)"
    echo "Opened pull request #${number}"
  fi

  local label
  local -a labels=()
  while IFS= read -r label
  do
    if [[ -n "$label" ]]
    then
      labels+=(-f "labels[]=${label}")
    fi
  done <<< "${LABELS:-}"
  if (( ${#labels[@]} ))
  then
    gh api --silent "repos/${GITHUB_REPOSITORY}/issues/${number}/labels" "${labels[@]}"
  fi

  if [[ -n "${GITHUB_OUTPUT:-}" ]]
  then
    echo "number=${number}" >> "$GITHUB_OUTPUT"
  fi
}

main "$@"

# vim: set ft=sh et ts=2 sw=2 :
