# site-pipeline

Shared build and deploy pipeline for the static sites hosted on Exabytes
(wendellmartin.com, siderealsolutions.net, and any later ones).

## How it works

```
push to main ──> check links ──> tag vX.Y.Z ──> move "dev" tag ──> wait ──> move "stage" tag ──> wait
"Deploy to Production" button ──> move "prod" tag ──> wait
```

GitHub never connects to the web host. Promoting a commit only moves a git tag
named after the environment. On the host, `host/pull-deploy.sh` runs from cron
every two minutes, notices the tag moved, copies the site files into place,
checks that every file landed, and reports back as a `deploy/<env>` commit
status. The workflow waits for that status.

It's built this way because Exabytes' bot protection (Imunify360) blocks the
cPanel API from GitHub's runners, and the live sites refuse non-browser
clients. Pulling from the host sidesteps both. The live sites can't be tested
by a script, so links are checked on the files before anything deploys, and
dev and stage are for looking at in a browser.

Versions live only in tags. Every push to main gets the next patch version.
The Increment Version button starts a new minor or major version.

## Adding a site

1. Copy `templates/.github/workflows/*.yml` into the site repo's
   `.github/workflows/`. The site's files go in `src/web/` (or pass `web_root`).
2. Add the repo to the `exabytes-site-deploy` token's repository list on GitHub.
3. Add its dev, stage and prod lines to `~/deploy/etc/sites.conf` on the host
   (see `host/sites.conf.example`).

## Host setup (once)

In cPanel → Terminal:

```bash
git config --global credential.https://github.com.helper '!f() { if test "$1" = get; then printf "username=x-access-token\npassword=%s\n" "$(tr -d "[:space:]" < ~/deploy/etc/github-token)"; fi; }; f'
git clone https://github.com/wendellmartin/site-pipeline.git ~/deploy/site-pipeline
cp ~/deploy/site-pipeline/host/sites.conf.example ~/deploy/etc/sites.conf
```

Then in cPanel → Cron Jobs, every two minutes:

```
/bin/bash $HOME/deploy/site-pipeline/host/pull-deploy.sh >>$HOME/deploy/log/cron.log 2>&1
```

To pick up a change to the script: `git -C ~/deploy/site-pipeline pull`.

## Running it

- **Logs:** `~/deploy/log/deploy.log` has one line per deploy, and
  `~/deploy/log/cron.log` has anything unexpected.
- **Retry a failed deploy of the same commit:** delete its file in
  `~/deploy/state/`, or push a fix.
- **Roll back prod:** run Deploy to Production with an older version. It only
  accepts versions that deployed cleanly to stage.
- **Deleted files on prod:** prod is copied over, never cleaned, because its
  docroot also holds other sites. Remove a dropped file by hand. Dev and stage
  are replaced whole.
- **Token renewal:** the token expires after a year. Regenerate it with the
  same settings (Contents read-only, Commit statuses read and write, the site
  repos and this one), and replace `~/deploy/etc/github-token`.
