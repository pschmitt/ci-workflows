#!/usr/bin/env bash
# Registers a tagged version with Sentry; see action.yaml. Registering a known version updates it.

set -euo pipefail

if [[ ! "$TAG" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]]
then
  echo "::error::Not a semantic-version tag: $TAG"
  exit 1
fi

if [[ -z "$SENTRY_AUTH_TOKEN" ]]
then
  echo "::error::The Sentry auth token is empty; is the SENTRY_AUTH_TOKEN secret set?"
  exit 1
fi

commit="$(git rev-parse HEAD)"
tag_commit="$(git rev-parse --verify --quiet "refs/tags/$TAG^{commit}" || true)"

if [[ "$tag_commit" != "$commit" ]]
then
  echo "::error::The checked-out commit $commit is not tag $TAG (${tag_commit:-no such tag here})"
  exit 1
fi

release="${RELEASE_TEMPLATE//'{version}'/"${TAG#v}"}"
release="${release//'{tag}'/"$TAG"}"
release="${release//'{commit}'/"$commit"}"

if [[ "$release" =~ [[:space:]{}/] ]]
then
  echo "::error::Not a usable release name: $release"
  exit 1
fi

released="$(TZ=UTC git log -1 --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd)"
response="$(mktemp)"
trap 'rm -f "$response"' EXIT

payload="$(jq -n --arg version "$release" --arg project "$PROJECT" --arg released "$released" \
  '{version: $version, projects: [$project], dateReleased: $released}')"

# The token goes in through stdin to keep it out of the process list.
if ! curl --config - --fail-with-body --silent --show-error --retry 3 --output "$response" \
  --header 'Content-Type: application/json' --data "$payload" \
  "$SENTRY_URL/api/0/organizations/$SENTRY_ORG/releases/" \
  <<< "header = \"Authorization: Bearer $SENTRY_AUTH_TOKEN\""
then
  jq -r '.detail // .' "$response" || true
  echo "::error::Sentry did not accept $release"
  exit 1
fi

registered="$(jq -r .version "$response")"
echo "release=$registered" >> "$GITHUB_OUTPUT"
echo "Registered $registered" | tee -a "$GITHUB_STEP_SUMMARY"
