#!/usr/bin/env bash
# pull-deploy.sh: deploy sites by pulling them from GitHub. Runs from cron on
# the web host.
#
# Each line of sites.conf names a site repo, an environment (dev, stage, prod)
# and a target folder. The environment is also a tag in the repo, which the
# site-pipeline workflows move. When a tag points at a new commit, this copies
# the commit's site files into the target, checks every file landed, and
# reports the result to GitHub as a "deploy/<env>" commit status. The workflow
# that moved the tag is waiting for that status.
#
# Everything lives under $DEPLOY_HOME (default ~/deploy):
#   etc/sites.conf    what to deploy where (see sites.conf.example)
#   etc/github-token  fine-grained token: Contents read, Commit statuses write
#   repos/            bare clones of the site repos
#   state/            the commit last deployed for each line
#   log/deploy.log    one line per deploy
#
# A failed deploy isn't retried until the tag moves again. To retry the same
# commit, delete its file in state/.
set -euo pipefail

DEPLOY_HOME=${DEPLOY_HOME:-$HOME/deploy}
CONF=$DEPLOY_HOME/etc/sites.conf
TOKEN_FILE=$DEPLOY_HOME/etc/github-token
REPOS=$DEPLOY_HOME/repos
STATE=$DEPLOY_HOME/state
LOG=$DEPLOY_HOME/log/deploy.log
# Marks a folder that "replace" mode owns, so it never wipes anything else.
MARKER=.site-pipeline

mkdir -p "$REPOS" "$STATE" "${LOG%/*}"

# One run at a time. Cron starts another in a couple of minutes anyway.
exec 9>"$STATE/.lock"
flock -n 9 || exit 0

log() {
  local line
  line="$(date '+%F %T') $*"
  printf '%s\n' "$line" >>"$LOG"
  if [ -t 1 ]; then printf '%s\n' "$line"; fi
}

[ -r "$CONF" ] || { log "ERROR: $CONF is missing"; exit 1; }
[ -r "$TOKEN_FILE" ] || { log "ERROR: $TOKEN_FILE is missing"; exit 1; }

# git gets the token from a credential helper that reads the file when asked,
# so it never appears on a command line or in a config file.
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=credential.https://github.com.helper
export GIT_CONFIG_VALUE_0="!f() { if test \"\$1\" = get; then printf 'username=x-access-token\npassword=%s\n' \"\$(tr -d '[:space:]' <'$TOKEN_FILE')\"; fi; }; f"

# No bash process substitution anywhere in this script: the web host's CageFS
# has no /dev/fd, so it fails there, and curl -s and read loops fail
# silently. Pipes and plain files work.

post_status() {  # repo sha env state description
  local description=${5//[\"\\]/}
  # The auth header goes to curl as a config file on stdin, so the token
  # never appears on a command line.
  printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '[:space:]' <"$TOKEN_FILE")" \
    | curl -fsS -o /dev/null -X POST -K - \
        -H 'Accept: application/vnd.github+json' \
        -d "{\"state\":\"$4\",\"context\":\"deploy/$3\",\"description\":\"${description:0:140}\"}" \
        "${GITHUB_API:-https://api.github.com}/repos/$1/statuses/$2" \
    || { log "WARNING: couldn't report $4 to GitHub for $1 $3; will retry"; return 1; }
}

sync_repo() {  # owner/name: fetch its tags, print the bare clone's path
  local dir="$REPOS/${1//\//__}.git"
  if [ ! -d "$dir" ]; then
    git clone -q --bare "${REMOTE_BASE:-https://github.com}/$1.git" "$dir" || return 1
  fi
  git -C "$dir" fetch -q --force --prune origin '+refs/tags/*:refs/tags/*' || return 1
  printf '%s\n' "$dir"
}

verify() {  # git_dir sha target web_root: every file must match the commit
  local git_dir=$1 sha=$2 target=$3 web_root=$4 meta path count=0 bad=0
  local list="$STATE/.files"
  git -C "$git_dir" ls-tree -r -z "$sha:$web_root" >"$list" \
    || { echo "couldn't list the files in $web_root"; return 1; }
  while IFS=$'\t' read -r -d '' meta path; do
    count=$((count + 1))
    if [ "$(git hash-object -- "$target/$path" 2>/dev/null)" != "${meta##* }" ]; then
      echo "doesn't match the commit: $path"
      bad=$((bad + 1))
    fi
  done <"$list"
  rm -f -- "$list"
  if [ "$count" -eq 0 ]; then
    echo "found no files to verify in $web_root"
    return 1
  fi
  if [ "$bad" -gt 0 ]; then
    echo "$bad of $count files didn't land"
    return 1
  fi
  echo "$count files verified"
}

deploy_one() {  # git_dir sha target mode web_root; last line of output is the summary
  local git_dir=$1 sha=$2 target=$3 mode=$4 web_root=$5
  git -C "$git_dir" cat-file -e "$sha:$web_root" 2>/dev/null \
    || { echo "$web_root isn't in the commit"; return 1; }

  case "$mode" in
    overlay)
      # Copy over what's there and delete nothing: a prod docroot such as
      # public_html also holds other sites and the dev and stage folders.
      [ -d "$target" ] || { echo "$target doesn't exist"; return 1; }
      git -C "$git_dir" archive "$sha:$web_root" | tar -x -C "$target" \
        || { echo "copying into $target failed"; return 1; }
      ;;
    replace)
      # Build a fresh copy beside the target, then swap it in, so files
      # removed from the repo disappear too.
      if [ -e "$target" ] && [ ! -e "$target/$MARKER" ] && [ -n "$(ls -A "$target")" ]; then
        echo "$target holds files this script didn't put there; move it aside first"
        return 1
      fi
      local incoming="$target.incoming" previous="$target.previous"
      rm -rf -- "$incoming" "$previous"
      mkdir -p -- "$incoming" || return 1
      git -C "$git_dir" archive "$sha:$web_root" | tar -x -C "$incoming" \
        || { echo "copying into $incoming failed"; return 1; }
      printf '%s\n' "$sha" >"$incoming/$MARKER"
      if [ -e "$target" ]; then mv -- "$target" "$previous" || return 1; fi
      mv -- "$incoming" "$target" || return 1
      rm -rf -- "$previous"
      ;;
  esac

  verify "$git_dir" "$sha" "$target" "$web_root"
}

declare -A clones=()
failed=0
while read -r repo env target mode web_root _ <&3; do
  [[ -z "$repo" || "$repo" == \#* ]] && continue
  web_root=${web_root:-src/web}
  line="$repo $env"

  if [[ "$mode" != replace && "$mode" != overlay ]]; then
    log "ERROR: $line: mode must be replace or overlay, not '$mode'"; failed=1; continue
  fi
  if [[ "$target" != "$HOME"/?* ]]; then
    log "ERROR: $line: target must be a folder under $HOME, not '$target'"; failed=1; continue
  fi

  if [ -z "${clones[$repo]:-}" ]; then
    if output=$(sync_repo "$repo" 2>&1); then
      clones[$repo]=${output##*$'\n'}
    else
      log "ERROR: $repo: fetch from GitHub failed: ${output//$'\n'/; }"
      clones[$repo]=FAILED
    fi
  fi
  [ "${clones[$repo]}" = FAILED ] && { failed=1; continue; }
  git_dir=${clones[$repo]}

  # No tag yet means nothing has been promoted to this environment.
  sha=$(git -C "$git_dir" rev-parse -q --verify "refs/tags/$env^{commit}") || continue

  state_file="$STATE/${repo//\//__}.$env"
  # A result GitHub hasn't heard about yet: "state<TAB>description".
  unreported="$state_file.unreported"
  last=$(cat "$state_file" 2>/dev/null || true)
  if [ "$last" = "$sha" ] || [ "$last" = "failed $sha" ]; then
    if [ -f "$unreported" ]; then
      IFS=$'\t' read -r result description <"$unreported" || true
      post_status "$repo" "$sha" "$env" "$result" "$description" && rm -f -- "$unreported"
    fi
    continue
  fi
  rm -f -- "$unreported"

  version=$(git -C "$git_dir" tag --points-at "$sha" --list 'v[0-9]*' | sort -V | tail -n1)
  version=${version:-${sha:0:7}}

  if output=$(deploy_one "$git_dir" "$sha" "$target" "$mode" "$web_root" 2>&1); then
    result=success description="Deployed $version: ${output##*$'\n'}"
    printf '%s\n' "$sha" >"$state_file"
    log "OK $line $version -> $target: ${output##*$'\n'}"
  else
    result=failure description=${output##*$'\n'}
    printf 'failed %s\n' "$sha" >"$state_file"
    log "FAILED $line $version -> $target: ${output//$'\n'/; }"
    failed=1
  fi
  post_status "$repo" "$sha" "$env" "$result" "$description" \
    || printf '%s\t%s\n' "$result" "$description" >"$unreported"
done 3<"$CONF"

exit "$failed"
