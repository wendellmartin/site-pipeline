#!/usr/bin/env bash
# Exercise pull-deploy.sh against a local throwaway repo and a fake GitHub
# statuses API. From the repo root: bash tests/test-pull-deploy.sh host/pull-deploy.sh tests/fake-github.py
set -euo pipefail
script=$(realpath "$1") fake=$(realpath "$2")
T=$HOME/pd-test
rm -rf "$T"; mkdir -p "$T"
g() { git -c user.name=t -c user.email=t@t "$@"; }

python3 "$fake" 18766 "$T/posts" "$T/api-down" &
api=$!
trap 'kill $api' EXIT

# Site repo with a web root, published as a bare "remote".
mkdir -p "$T/work/src/web/images"
cd "$T/work"
g init -q -b main
echo '<a href="a.html">a</a>' >src/web/index.html
echo a >src/web/a.html
printf 'png' >src/web/images/x.png
echo readme >README.md
g add -A; g commit -qm one
g tag v0.0.1; g tag dev; g tag prod
mkdir -p "$T/remote/test"
g clone -q --bare "$T/work" "$T/remote/test/site.git"
publish() { g push -q --force "$T/remote/test/site.git" 'refs/tags/*:refs/tags/*'; }

# Prod docroot that already holds another site's folder.
mkdir -p "$T/www/othersite"; echo keep >"$T/www/othersite/index.html"; echo old >"$T/www/stale.html"

export DEPLOY_HOME=$T/deploy REMOTE_BASE=file://$T/remote GITHUB_API=http://127.0.0.1:18766
mkdir -p "$DEPLOY_HOME/etc"
echo ' dummy-token ' >"$DEPLOY_HOME/etc/github-token"
cat >"$DEPLOY_HOME/etc/sites.conf" <<EOF
# test config
test/site   dev    $T/www/dev    replace
test/site   prod   $T/www        overlay
EOF
sleep 1  # let the fake API start

check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fi; }
sha1=$(git -C "$T/work" rev-parse HEAD)

check "no process substitution"  '! grep -n "<(" "$script"'

echo "== run 1: first deploy"
bash "$script" </dev/null && rc=0 || rc=$?
check "exit 0"                   '[ $rc -eq 0 ]'
check "dev has files"            '[ -f $T/www/dev/index.html ] && [ -f $T/www/dev/images/x.png ]'
check "dev has marker"           '[ -f $T/www/dev/.site-pipeline ]'
check "dev has no README"        '[ ! -e $T/www/dev/README.md ]'
check "prod overlaid"            '[ -f $T/www/a.html ] && [ -f $T/www/othersite/index.html ] && [ -f $T/www/stale.html ]'
check "state recorded"           '[ "$(cat $DEPLOY_HOME/state/test__site.dev)" = "$sha1" ]'
check "3 files verified in log"  'grep -q "OK test/site dev v0.0.1 .*: 3 files verified" $DEPLOY_HOME/log/deploy.log'
check "two statuses posted"      '[ "$(wc -l <$T/posts)" = 2 ]'
check "auth header sent"         '! grep -v "^Bearer dummy-token	" $T/posts'
check "dev status right"         'grep -q "/repos/test/site/statuses/$sha1	{\"state\":\"success\",\"context\":\"deploy/dev\",\"description\":\"Deployed v0.0.1: 3 files verified\"}" $T/posts'

echo "== run 2: nothing moved"
before=$(wc -l <"$DEPLOY_HOME/log/deploy.log")
bash "$script" </dev/null || true
check "no new log lines"         '[ "$(wc -l <$DEPLOY_HOME/log/deploy.log)" = "$before" ]'
check "no new posts"             '[ "$(wc -l <$T/posts)" = 2 ]'

echo "== run 3: delete a.html, move dev only, GitHub down"
cd "$T/work"; g rm -q src/web/a.html; g commit -qm two; g tag v0.0.2; g tag -f dev >/dev/null; publish
sha2=$(git -C "$T/work" rev-parse HEAD)
touch "$T/api-down"
bash "$script" </dev/null || true
check "a.html gone from dev"     '[ ! -e $T/www/dev/a.html ]'
check "a.html kept on prod"      '[ -f $T/www/a.html ]'
check "no leftovers"             '[ ! -e $T/www/dev.incoming ] && [ ! -e $T/www/dev.previous ]'
check "result kept to retry"     'grep -q "^success	Deployed v0.0.2: 2 files verified$" $DEPLOY_HOME/state/test__site.dev.unreported'

echo "== run 4: GitHub back, status retried without redeploying"
rm "$T/api-down"
before=$(grep -c "^.* OK " "$DEPLOY_HOME/log/deploy.log")
bash "$script" </dev/null || true
check "retried status posted"    'grep -q "statuses/$sha2	.*\"deploy/dev\",\"description\":\"Deployed v0.0.2: 2 files verified\"" $T/posts'
check "unreported cleared"       '[ ! -e $DEPLOY_HOME/state/test__site.dev.unreported ]'
check "no redeploy"              '[ "$(grep -c "^.* OK " $DEPLOY_HOME/log/deploy.log)" = "$before" ]'

echo "== run 5: replace refuses a folder it didn't create"
echo "test/site   stage  $T/www/othersite  replace" >>"$DEPLOY_HOME/etc/sites.conf"
cd "$T/work"; g tag stage; publish
bash "$script" </dev/null && rc=0 || rc=$?
check "nonzero exit"             '[ $rc -ne 0 ]'
check "othersite untouched"      '[ "$(cat $T/www/othersite/index.html)" = keep ] && [ ! -e $T/www/othersite/a.html ]'
check "failure recorded"         'grep -q "^failed " $DEPLOY_HOME/state/test__site.stage'
check "failure posted"           'grep -q "\"state\":\"failure\",\"context\":\"deploy/stage\"" $T/posts'

echo "== log"
cat "$DEPLOY_HOME/log/deploy.log"
rm -rf "$T"
