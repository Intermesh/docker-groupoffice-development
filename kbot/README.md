# kbot

kbot is an unattended Claude Code ticket runner on the server `tools`. Every
15 minutes cron runs `kbot/run-tickets.sh` on the host. That script:

1. resets `src/master` and the business module repositories to the latest
   `origin/<branch>`,
2. starts the dev stack if it isn't running and waits until it's ready,
3. starts one headless Claude Code session **inside the `groupoffice`
   container**, as `www-data`, with `ticket-prompt.md` on stdin.

Claude reads the support tickets assigned to the GroupOffice user `kbot`
through the GroupOffice MCP server, fixes them on a branch
`claude/ticket-<id>`, runs the tests, commits (never pushes), and writes a
draft reply and a private note on the ticket.

The dev stack is the same one developers run (`compose.yaml`, with
`src/master` bind-mounted). On `tools` it runs permanently, so there is a live
GroupOffice, a database and a built vendor and frontend. Everything
kbot-specific lives in this directory. The server adds it through
`compose.override.yaml`, which is gitignored, so developers' machines are not
affected.

## Files

| File | Purpose |
|---|---|
| `Dockerfile` | The kbot image: the dev image plus Claude Code, `git` and `jq`. `www-data` gets the UID and GID of the host user. |
| `compose.override.yaml.example` | Server override: kbot image, ports bound to `127.0.0.1`. Copy to `../compose.override.yaml`. |
| `entrypoint.sh` | Entrypoint in front of the dev entrypoint. Runs the first `scripts/build.sh` as `www-data` instead of root. |
| `kbot-session.sh` | Session script in the container (`/usr/local/bin/kbot-session`). Writes the MCP config, sets the environment and runs `claude -p`. |
| `managed-settings.json` | Allow and deny rules and other locked settings, installed as Claude Code's managed settings (`/etc/claude-code/managed-settings.json`, root-owned). |
| `git-guard.php` | PreToolUse hook in the managed settings that denies `git push`, `git remote`, `git config` and `git -c` (`/usr/local/share/kbot/git-guard.php`). Tested by `git-guard-test.php`. |
| `result-schema.json` | JSON Schema of the run result. Claude Code makes Claude return the result in this form (`--json-schema`) and validates it. |
| `run-tickets.sh` | Host script for cron. The only part that uses Docker. |
| `ticket-prompt.md` | The prompt. `{{...}}` placeholders are filled in by `run-tickets.sh`. |

## How the image is built

A Dockerfile can't `FROM` another Dockerfile. The override defines a service
`groupoffice-base` that builds the normal dev Dockerfile
(`groupoffice/testing.Dockerfile` for master). It has the profile
`build-only`, so it never starts. The `groupoffice` service builds
`kbot/Dockerfile` with the additional build context
`base: service:groupoffice-base`, and `kbot/Dockerfile` starts with
`FROM base`. A plain `docker compose build` builds both, in the right order,
and the dev Dockerfiles stay unchanged. This needs a Docker Compose version that
supports `service:` build contexts (tested with Compose 5.7 and Docker 29).

## Security model

- Claude runs only in the container as `www-data`. It has no Docker socket, no
  access to the host and no git credentials. `src/master` is the only host
  directory it can write to.
- The Claude login (`CLAUDE_CODE_OAUTH_TOKEN` for a Claude account, or
  `ANTHROPIC_API_KEY`) and `GO_MCP_API_KEY` are in
  `/srv/claude-work/secrets.env` on the host. They are not in the container's
  environment, and Claude Code stores no login in the container.
  `run-tickets.sh` passes them only to the `docker compose exec` call of the
  session, so Apache and developer processes don't see them.
- `kbot-session` writes the MCP config with the key to
  `/home/kbot/.kbot-secrets/` (mode 600), removes `GO_MCP_API_KEY` from its
  environment, and deletes the file when the session ends.
- `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` is off (`0`). With it on, Claude Code
  removes the login from the environment of the commands Claude runs, but it
  needs bubblewrap with user namespaces, which Docker's default seccomp profile
  doesn't allow. It also overrides `--permission-mode`. So the commands Claude
  runs can see the token or API key. A leaked account token gives access to
  that Claude account's usage until you revoke it, so watch the account's usage
  and create a new token if you suspect a leak.
- The session runs with `--permission-mode dontAsk`. Every tool call that no
  allow rule in `managed-settings.json` covers is denied. Allowed: edits in
  `/usr/local/share/src`, a set of `git` subcommands, phpunit, `php -l` and the
  GroupOffice MCP tools. Denied: `git push`, `git remote`, `git config` and
  `git -c`, reading the MCP config, `/proc`, Claude's own config and
  `/etc/groupoffice`, and editing `.git/` and `.claude/`.
- The git calls are checked by `git-guard.php`, a managed PreToolUse hook,
  because a permission rule can't do it: its `*` also matches spaces, so
  `Bash(git * config*)` also denied a commit whose message said "configured"
  (#38474). The hook splits the command into words, finds the git subcommand
  after global options such as `-C <path>`, also in `&&`, `;`, pipes and
  `$(...)`, and denies `push`, `remote`, `config`, `-c`, `--config-env` and
  `--exec-path`. When it can't parse a command or fails, it denies. The deny
  rules for commands that start with `git push`, `git remote`, `git config` and
  `git -c` stay as a second line. Test the hook with
  `php kbot/git-guard-test.php`.
- Git hooks, the pager and credential helpers are switched off through
  `GIT_CONFIG_COUNT`, which the repository's `.git/config` can't override.
- The container can write to `src/master/.git`, and `run-tickets.sh` runs git
  there on the host as `claude-runner` (fetch, reset, checkout). A planted hook
  or config entry (`core.sshCommand`, `core.fsmonitor`, a filter driver, ...)
  would run on the host. So before every git command, `run-tickets.sh`
  replaces `.git/config` with a trusted copy in `/srv/claude-work/git-config/`
  (saved with `--save-git-config`). It also turns off hooks, fsmonitor and
  credential helpers through `GIT_CONFIG_COUNT`, and refuses a repository with
  a symlink in its path or in `.git`. One gap remains: a process that keeps
  running in the container could change `.git/config` again between the
  restore and the git command.
- The rules are Claude Code's managed settings, root-owned, so a session can't
  change them. They rank above every other settings source and lock down:
  - `allowManagedPermissionRulesOnly`: allow and deny rules come only from
    this file. Rules in user settings, `--settings` and `--allowedTools` are
    ignored, so code run by phpunit can't add rules for later sessions through
    `/home/kbot/.claude/settings.json`.
  - `allowManagedHooksOnly`: hooks from any other source don't run.
  - `disableBypassPermissionsMode`: `--dangerously-skip-permissions` is
    refused.
  - `defaultMode: dontAsk`, also passed as `--permission-mode` by
    `kbot-session`.
- MCP servers come only from the generated config: `--strict-mcp-config`
  ignores servers in user settings and in the repository.
- `--setting-sources user` makes the session ignore `.claude/` settings in the
  repository.

The allow rules are not a sandbox. phpunit runs PHP code that Claude wrote, so
that code can do anything `www-data` can do in the container: read the Claude
login and the MCP config while the session runs, reach the network, and use the
database as root, with the credentials in `tests/config.php`. What keeps the
server safe is the container: no Docker, no host access, no git credentials, and ports bound
to `127.0.0.1`.

## First-time setup on `tools`

These steps assume a host user `claude-runner` in the `docker` group that owns
`/srv/claude-work`.

1. **Clone.** Clone `src/master` as a normal repository, not as a submodule.
   With `--recurse-submodules`, `src/master/.git` is a file that points to
   `../../.git/modules/src/master`. That path doesn't exist in the container, so
   git in the container fails (`kbot-session` stops with an error).

   ```bash
   cd /srv/claude-work
   git clone https://github.com/Intermesh/groupoffice-docker-development.git docker-groupoffice-development
   cd docker-groupoffice-development
   git clone -b master https://github.com/Intermesh/groupoffice.git src/master
   ```

   Clone the business module repositories into
   `src/master/www/go/modules/business/` and add them to `MODULE_REPOS` in
   `kbot/run-tickets.sh`. The origin remotes must be fetchable by
   `claude-runner` (read-only deploy keys).

2. **Override.**

   ```bash
   cp kbot/compose.override.yaml.example compose.override.yaml
   id -u; id -g
   ```

   Set `KBOT_UID` and `KBOT_GID` in `compose.override.yaml` to these IDs of
   `claude-runner`. `www-data` in the image gets them. Check the `dockerfile:`
   of `groupoffice-base` too (`testing.Dockerfile` for master).

   On the first start, `kbot/entrypoint.sh` runs `scripts/build.sh` (composer
   and npm) as `www-data`, so `vendor` and `node_modules` belong to
   `claude-runner`. The dev image would run it as root.

3. **Build and start.**

   ```bash
   docker compose build
   docker compose up -d
   docker compose logs -f groupoffice   # the first start runs composer and npm
   ```

   Then install GroupOffice: open an ssh tunnel
   (`ssh -L 8080:127.0.0.1:8080 tools`) and go to
   `http://localhost:8080/install/`.

   For GroupOffice's own cron job, use `-u www-data`. Otherwise root creates
   files that `www-data` can't change:

   ```cron
   * * * * * claude-runner cd /srv/claude-work/docker-groupoffice-development && docker compose exec -T -u www-data groupoffice php /usr/local/share/groupoffice/cron.php
   ```

4. **Claude login.** kbot logs in with your Claude account through a
   long-lived token (this needs a Claude subscription). Create it once,
   in the container or on any machine with Claude Code:

   ```bash
   docker compose exec -u www-data groupoffice claude setup-token
   ```

   It shows a URL. Open it in your browser, log in, paste the code back, and
   copy the token it prints (`sk-ant-oat01-...`). The token is printed only and
   not stored in the container. It is long-lived (one year at the time of
   writing); repeat this step to renew it. kbot's usage counts toward your
   account's plan limits.

   To use an API key instead, set `ANTHROPIC_API_KEY` and leave
   `CLAUDE_CODE_OAUTH_TOKEN` out. Set only one of the two.

5. **Secrets.** Write `/srv/claude-work/secrets.env` as plain `NAME=value`
   lines, without `export`. `run-tickets.sh` sources the file and refuses to
   run unless it is chmod 600.

   ```bash
   cat > /srv/claude-work/secrets.env <<'EOF'
   CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-...
   GO_MCP_URL=https://groupoffice.example.com/mcp
   GO_MCP_API_KEY=...
   # GroupOffice username to notify when no colleague handed the ticket over
   DEFAULT_USERNAME=jdoe
   # Receives the failure e-mails
   ALERT_EMAIL=jdoe@example.com
   EOF
   chmod 600 /srv/claude-work/secrets.env
   ```

6. **Prompt and log directory.**

   ```bash
   ln -s /srv/claude-work/docker-groupoffice-development/kbot/ticket-prompt.md /srv/claude-work/ticket-prompt.md
   sudo install -d -o claude-runner /var/log/claude
   ```

   Don't put the prompt anywhere in `src/master`: `run-tickets.sh` resets and
   cleans that checkout.

   Save the trusted git configs. `run-tickets.sh` restores them before every
   git command on the host and refuses to run without them. Check each
   `.git/config` first. On a server where kbot has already run, look for
   anything unexpected, such as `core.sshCommand`, `core.fsmonitor`,
   `include`, `filter.*`, `*.uploadpack` or `core.hooksPath`:

   ```bash
   git config --file /srv/claude-work/docker-groupoffice-development/src/master/.git/config --list
   /srv/claude-work/docker-groupoffice-development/kbot/run-tickets.sh --save-git-config
   ```

   Run it again after you add a repository to `MODULE_REPOS` or change a
   repository's config yourself. Otherwise `run-tickets.sh` overwrites your
   change.

7. **Cron**, in `/etc/cron.d/kbot`. `mail` must work for the failure e-mails.

   ```cron
   */15 * * * * claude-runner /srv/claude-work/docker-groupoffice-development/kbot/run-tickets.sh
   ```

### Existing volumes and the UID change

The image gives `www-data` a new UID and GID and hands over the files of the
old IDs (33). New volumes start with the right owner. Volumes that already
existed before the kbot image (for example `godata`) still contain files owned
by 33. Change them once:

```bash
docker compose exec groupoffice chown -R www-data:www-data /var/lib/groupoffice /etc/groupoffice/multi_instance
```

## Model and turn limit

Set these in the configuration block of `run-tickets.sh`:

- `MODEL`, default `claude-opus-5-5`. A full model ID, so a Claude Code update
  doesn't switch models unnoticed. An alias such as `opus` always follows the
  latest model.
- `MAX_TURNS`, default 200, for up to 3 tickets per run. A session that hits
  the limit stops, and you get the failure e-mail ("reached the limit of ...
  turns"). Tickets in that run may be half done: check them for a lock comment
  without a private note.

## Updating

- **Claude Code** updates only by rebuilding the image. The auto-updater is
  off in the container.

  ```bash
  cd /srv/claude-work/docker-groupoffice-development
  git pull
  docker compose build --no-cache groupoffice   # --no-cache fetches the latest Claude Code
  docker compose up -d
  ```

  `docker compose build --pull` also gets a new `intermesh/groupoffice` base
  image. Pin a version with `--build-arg CLAUDE_VERSION=<version>`, or add it to
  `args` in `compose.override.yaml`.

- **`src/master`** is reset to `origin/master` at the start of every run.
  Changes a session didn't commit are stashed first (`git stash list` shows
  them as "kbot autosave before run ...") and reported to `ALERT_EMAIL`, so
  they are never lost. Drop a stash once you have dealt with it. A
  new ticket branch starts at `origin/master`, and a ticket branch from an
  earlier round is rebased onto it before kbot continues (or left on its old
  base if the rebase conflicts; the private note says so). After
  a large change, for example new composer packages or frontend changes, rebuild
  in the container:

  ```bash
  docker compose exec -u www-data groupoffice ./scripts/build.sh
  ```

## Testing

```bash
cd /srv/claude-work/docker-groupoffice-development

# Shell as www-data, with Claude Code
docker compose exec -u www-data groupoffice bash
claude --version
id                     # uid and gid of claude-runner

# One phpunit path, the way kbot runs it
docker compose exec -u www-data -e XDEBUG_MODE=off groupoffice \
  php -d apc.enable_cli=1 ./www/vendor/phpunit/phpunit/phpunit -c tests/phpunit.xml tests/go/core/util/IpAddressTest.php

# A complete run with stream-json output in /var/log/claude/run-*.json
KBOT_DEBUG=1 ./kbot/run-tickets.sh
```

A debug run is a real run: it works the tickets assigned to `kbot`. To try
only the session without touching tickets, start it with your own prompt:

```bash
set -a; . /srv/claude-work/secrets.env; set +a
echo 'Call whoami and reply with the name only.' \
  | docker compose exec -T -u www-data -e CLAUDE_CODE_OAUTH_TOKEN -e ANTHROPIC_API_KEY -e GO_MCP_URL -e GO_MCP_API_KEY -e KBOT_DEBUG=1 \
      groupoffice kbot-session
```

## Reviewing kbot's branches from a developer machine

kbot commits to `claude/ticket-<id>` in the checkout on `tools` and never
pushes. Add that checkout as a git remote over ssh:

```bash
cd docker-groupoffice-development/src/master
git remote add kbot tools:/srv/claude-work/docker-groupoffice-development/src/master
git fetch kbot
git log --oneline master..kbot/claude/ticket-12345
git diff master...kbot/claude/ticket-12345
```

kbot rebases a ticket branch onto the latest `master` when it works the
ticket again, so `git fetch kbot` can show a forced update for that branch.

For a business module, add a remote to that module repository the same way,
with its path under `src/master/www/go/modules/business/`.

To take over a fix: check it out, adjust it, and push it from your own machine.
Delete old ticket branches on `tools` now and then with
`git branch -D claude/ticket-<id>`.
