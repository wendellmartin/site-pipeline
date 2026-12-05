#!/usr/bin/env bash
# Point the tag named after an environment (dev, stage, prod) at a commit, then
# wait for the web host's pull-deploy.sh to report a deploy/<environment>
# commit status on that commit.
set -euo pipefail

: "${ENVIRONMENT:?}" "${SHA:?}" "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}"
repo="repos/$GITHUB_REPOSITORY"
context="deploy/$ENVIRONMENT"
timeout=$(( ${TIMEOUT_MINUTES:-15} * 60 ))

current=$(gh api "$repo/git/matching-refs/tags/$ENVIRONMENT" \
  --jq ".[] | select(.ref == \"refs/tags/$ENVIRONMENT\") | .object.sha")

if [ "$current" = "$SHA" ]; then
  # Nothing moves, so the host won't deploy again: a status it already
  # reported for this commit is the answer.
  echo "$ENVIRONMENT already points at ${SHA:0:7}."
  since=""
else
  # Only a status reported after the move counts. The margin covers clock
  # differences between this runner and GitHub.
  since=$(date -u -d '-30 seconds' +%Y-%m-%dT%H:%M:%SZ)
  if [ -n "$current" ]; then
    gh api -X PATCH "$repo/git/refs/tags/$ENVIRONMENT" -f sha="$SHA" -F force=true >/dev/null
  else
    gh api -X POST "$repo/git/refs" -f ref="refs/tags/$ENVIRONMENT" -f sha="$SHA" >/dev/null
  fi
  echo "Moved $ENVIRONMENT to ${SHA:0:7}."
fi

echo "Waiting up to $(( timeout / 60 )) minutes for the host to report $context..."
deadline=$(( SECONDS + timeout ))
while (( SECONDS < deadline )); do
  status=$(gh api "$repo/commits/$SHA/statuses" --jq "
    [.[] | select(.context == \"$context\" and .created_at >= \"$since\")][0]
    | select(. != null) | \"\(.state)\t\(.description)\"")
  state=${status%%$'\t'*}
  description=${status#*$'\t'}
  case "$state" in
    success) echo "$description"; exit 0 ;;
    failure|error) echo "::error::$context failed: $description"; exit 1 ;;
  esac
  sleep 20
done

echo "::error::Timed out: the host never reported $context for ${SHA:0:7}. Is its cron job running? Check ~/deploy/log on the host."
exit 1
