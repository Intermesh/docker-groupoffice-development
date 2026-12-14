#!/bin/bash
# Works GroupOffice support tickets assigned to kbot.
# The host prepares the git checkouts; Claude Code runs inside the persistent
# groupoffice container of the dev stack (see kbot/README.md), as www-data.
# Only this script uses Docker; Claude has no Docker or host access.
# Run as claude-runner from cron, for example every 15 minutes.
set -euo pipefail

# --- Configuration ---------------------------------------------------------
WORK_DIR=/srv/claude-work
DEV_DIR=$WORK_DIR/docker-groupoffice-development
REPO_DIR=$DEV_DIR/src/master
PROMPT_FILE=$WORK_DIR/ticket-prompt.md
# Secrets and personal settings, kept out of this public repository (chmod 600):
#   CLAUDE_CODE_OAUTH_TOKEN (Claude account, from `claude setup-token`) or
#   ANTHROPIC_API_KEY; GO_MCP_URL and GO_MCP_API_KEY;
#   DEFAULT_USERNAME (GroupOffice user to notify when no colleague handed the
#   ticket over) and ALERT_EMAIL (receives the failure e-mails)
SECRETS_FILE=$WORK_DIR/secrets.env
RUN_DIR=$WORK_DIR/run
# Trusted copies of the .git/config of every repository, outside the
# directories the container can write to. Saved with --save-git-config.
GIT_CONFIG_DIR=$WORK_DIR/git-config
LOG_DIR=/var/log/claude

BASE_BRANCH=master
# Business module repositories inside the checkout, as "path:branch"
# (path relative to src/master). They are reset to their branch every run.
MODULE_REPOS=(
   "www/go/modules/business:master"
   "www/promodules:master"
)

SIGNATURE="Best regards,<br>Intermesh support"

# Claude model (a full model ID, so updates don't switch models unnoticed) and
# the maximum number of agent turns per run. A run handles up to 3 tickets.
MODEL=claude-opus-5-5
MAX_TURNS=200

# How long to wait for the stack after starting it. The first start runs
# composer and npm (scripts/build.sh) and can take a long time.
STACK_TIMEOUT=1800
# ---------------------------------------------------------------------------

export PATH="/usr/local/bin:/usr/bin:/bin"

exec 9>/tmp/claude-tickets.lock
flock -n 9 || exit 0

# --- Git on the host ---------------------------------------------------------
# The container (www-data, the same UID as claude-runner) can write to every
# file in src/master, including .git. Code that Claude runs there could plant a
# hook, or a .git/config entry that runs a command (core.sshCommand,
# core.fsmonitor, a filter driver, remote.*.uploadpack, include.path, ...).
# Git commands this script runs would then run that command on the host, as
# claude-runner. So host_git:
# - refuses a repository whose path or .git is a symlink, or whose .git
#   points elsewhere (a .git file, .git/commondir),
# - replaces .git/config with the trusted copy in GIT_CONFIG_DIR before every
#   call (rename, so a planted symlink is replaced, not followed),
# - and switches hooks, fsmonitor, credential helpers and the ext transport off
#   through GIT_CONFIG_COUNT, which outranks every config file.

# Path of the trusted config for a repository directory
trusted_config() {
  local rel=${1#"$REPO_DIR"}
  rel=${rel#/}
  echo "$GIT_CONFIG_DIR/$(tr / _ <<<"${rel:-main}").config"
}

# Fail unless dir is a plain git work tree: no symlink in its path, .git a
# real directory that holds its own config.
check_repo_dir() {
  local dir=$1
  [ "$(realpath -e -- "$dir" 2>/dev/null)" = "$dir" ] \
    || fail "$dir does not exist or its path contains a symlink"
  [ -d "$dir/.git" ] && [ ! -L "$dir/.git" ] \
    || fail "$dir/.git is not a directory"
  [ ! -e "$dir/.git/commondir" ] && [ ! -L "$dir/.git/commondir" ] \
    || fail "$dir/.git/commondir exists; kbot repositories can't be linked work trees"
  # A symlink in .git (objects, refs, ...) would make fetch write elsewhere
  [ -z "$(find "$dir/.git" -type l -print -quit)" ] \
    || fail "$dir/.git contains a symlink"
}

host_git() {
  local dir=$1 trusted tmp
  shift
  check_repo_dir "$dir"
  trusted=$(trusted_config "$dir")
  [ -f "$trusted" ] \
    || fail "no trusted git config for $dir: check its .git/config, then run $0 --save-git-config"
  tmp=$(mktemp "$dir/.git/config.kbot-XXXXXX") || fail "can't write to $dir/.git"
  cat "$trusted" > "$tmp"
  mv -fT -- "$tmp" "$dir/.git/config" || fail "can't restore $dir/.git/config"
  GIT_CONFIG_COUNT=5 \
  GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null \
  GIT_CONFIG_KEY_1=core.fsmonitor GIT_CONFIG_VALUE_1=false \
  GIT_CONFIG_KEY_2=credential.helper GIT_CONFIG_VALUE_2= \
  GIT_CONFIG_KEY_3=protocol.ext.allow GIT_CONFIG_VALUE_3=never \
  GIT_CONFIG_KEY_4=core.pager GIT_CONFIG_VALUE_4=cat \
  GIT_TERMINAL_PROMPT=0 \
    git -C "$dir" "$@"
}

# All repositories this script runs git in
REPO_DIR=$(realpath -e -- "$REPO_DIR") || { echo "$REPO_DIR does not exist" >&2; exit 1; }
REPO_DIRS=("$REPO_DIR")
for entry in "${MODULE_REPOS[@]}"; do
  REPO_DIRS+=("$REPO_DIR/${entry%%:*}")
done

# One-time setup, and after you change a repository's config on purpose:
# save the current .git/config of every repository as the trusted copy.
# Check them first (git config --file <repo>/.git/config --list).
if [ "${1:-}" = "--save-git-config" ]; then
  fail() { echo "$1" >&2; exit 1; }
  install -d -m 700 "$GIT_CONFIG_DIR"
  for dir in "${REPO_DIRS[@]}"; do
    check_repo_dir "$dir"
    # A symlink could point to any file of claude-runner, such as an ssh key
    [ -f "$dir/.git/config" ] && [ ! -L "$dir/.git/config" ] \
      || fail "$dir/.git/config is not a regular file"
    install -m 600 -- "$dir/.git/config" "$(trusted_config "$dir")"
    echo "Saved $(trusted_config "$dir") from $dir/.git/config"
  done
  exit 0
fi
# ---------------------------------------------------------------------------

RUN_ID=$(date +%Y%m%d-%H%M%S)
OUT=$LOG_DIR/run-$RUN_ID.json
mkdir -p "$RUN_DIR" "$LOG_DIR"

# ALERT_EMAIL comes from the secrets file. Until it is known (or when it is
# missing), the message goes to stderr, which cron mails to the crontab user,
# and to runs.log.
ALERT_EMAIL=
fail() {
  local msg="Claude ticket run $RUN_ID failed: $1. See $OUT"
  if [ -n "$ALERT_EMAIL" ]; then
    echo "$msg" | mail -s "Claude tickets: run failed" "$ALERT_EMAIL"
  else
    echo "$msg" >&2
  fi
  echo "$(date -Is) $msg" >> "$LOG_DIR/runs.log"
  exit 1
}
# Like fail, but the run continues
warn() {
  local msg="Claude ticket run $RUN_ID: $1"
  if [ -n "$ALERT_EMAIL" ]; then
    echo "$msg" | mail -s "Claude tickets: warning" "$ALERT_EMAIL"
  else
    echo "$msg" >&2
  fi
  echo "$(date -Is) $msg" >> "$LOG_DIR/runs.log"
}

# Secrets. Read into shell variables but not exported: they are passed only
# to the docker compose exec call below, not to git or other commands.
[ -f "$SECRETS_FILE" ] || fail "$SECRETS_FILE is missing"
[ "$(stat -c %a "$SECRETS_FILE")" = "600" ] || fail "$SECRETS_FILE must be chmod 600"
# shellcheck source=/dev/null
. "$SECRETS_FILE"
ALERT_EMAIL=${ALERT_EMAIL:-}
for var in GO_MCP_URL GO_MCP_API_KEY DEFAULT_USERNAME ALERT_EMAIL; do
  [ -n "${!var:-}" ] || fail "$var is not set in $SECRETS_FILE"
done
# DEFAULT_USERNAME goes into the prompt through sed below: allow only
# characters that are safe there and valid in a username.
[[ "$DEFAULT_USERNAME" =~ ^[A-Za-z0-9._@-]+$ ]] \
  || fail "DEFAULT_USERNAME in $SECRETS_FILE contains invalid characters"
# Log in with the Claude account (CLAUDE_CODE_OAUTH_TOKEN) or an API key.
# Exactly one: Claude Code prefers ANTHROPIC_API_KEY when both are set.
CLAUDE_CODE_OAUTH_TOKEN=${CLAUDE_CODE_OAUTH_TOKEN:-}
ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:-}
if [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ] && [ -n "$ANTHROPIC_API_KEY" ]; then
  fail "set CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY in $SECRETS_FILE, not both"
elif [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]; then
  AUTH_VAR=CLAUDE_CODE_OAUTH_TOKEN
elif [ -n "$ANTHROPIC_API_KEY" ]; then
  AUTH_VAR=ANTHROPIC_API_KEY
else
  fail "neither CLAUDE_CODE_OAUTH_TOKEN nor ANTHROPIC_API_KEY is set in $SECRETS_FILE"
fi

# Clean, current checkout. Ticket branches (claude/ticket-*) are kept.
# clean -fd without -x keeps ignored files such as www/vendor and
# node_modules, which the running stack needs.
# Changes a session didn't commit are stashed first, never thrown away, and
# reported (#38474: a denied commit was wiped by the next run). Submodules are
# left out: reset doesn't touch their work trees, and in src/master they often
# point to another commit than the one recorded.
reset_repo() {
  local dir=$1 branch=$2 head
  host_git "$dir" fetch -q origin || fail "git fetch failed in $dir"
  if [ -n "$(host_git "$dir" status --porcelain --ignore-submodules=all)" ]; then
    head=$(host_git "$dir" rev-parse --abbrev-ref HEAD)
    GIT_AUTHOR_NAME=kbot GIT_AUTHOR_EMAIL=kbot@intermesh.nl \
    GIT_COMMITTER_NAME=kbot GIT_COMMITTER_EMAIL=kbot@intermesh.nl \
      host_git "$dir" stash push -q --include-untracked \
        -m "kbot autosave before run $RUN_ID, on $head" \
      || fail "uncommitted changes in $dir (on $head) could not be stashed; the checkout was not reset"
    warn "uncommitted changes in $dir (on $head) were stashed before the reset as \"kbot autosave before run $RUN_ID\". See them with: git -C $dir stash list, then git -C $dir stash show -p --include-untracked stash@{N}"
  fi
  host_git "$dir" reset -q --hard
  host_git "$dir" clean -q -fd
  host_git "$dir" checkout -q --detach "origin/$branch"
}

reset_repo "$REPO_DIR" "$BASE_BRANCH"
for entry in "${MODULE_REPOS[@]}"; do
  reset_repo "$REPO_DIR/${entry%%:*}" "${entry##*:}"
done

# Fill in the prompt for this run. It stays outside the checkout and goes to
# the container on stdin.
PROMPT_RUN=$RUN_DIR/prompt-$RUN_ID.md
trap 'rm -f "$PROMPT_RUN"' EXIT
MODULE_BRANCHES=
for entry in "${MODULE_REPOS[@]}"; do
  MODULE_BRANCHES+="${MODULE_BRANCHES:+, }\`${entry%%:*}\`: \`origin/${entry##*:}\`"
done
MODULE_BRANCHES=${MODULE_BRANCHES:-\`origin/$BASE_BRANCH\`}
sed -e "s|{{BASE_BRANCH}}|$BASE_BRANCH|g" \
    -e "s|{{MODULE_BRANCHES}}|$MODULE_BRANCHES|g" \
    -e "s|{{RUN_ID}}|$RUN_ID|g" \
    -e "s|{{DEFAULT_USERNAME}}|$DEFAULT_USERNAME|g" \
    -e "s|{{SIGNATURE}}|$SIGNATURE|g" \
    "$PROMPT_FILE" > "$PROMPT_RUN"

# Use the stack in DEV_DIR, including the server's compose.override.yaml.
cd "$DEV_DIR"

# Start the stack if groupoffice or db isn't running. `up -d` is a no-op for
# services that already run.
RUNNING=$(docker compose ps --status running --services 2>/dev/null || true)
if ! grep -qx groupoffice <<<"$RUNNING" || ! grep -qx db <<<"$RUNNING"; then
  docker compose up -d >/dev/null 2>&1 || fail "docker compose up -d failed"
fi

# Wait until the database answers, the vendor dir is built and Apache serves.
stack_ready() {
  docker compose exec -T db sh -c 'mariadb-admin ping -h localhost --silent' >/dev/null 2>&1 \
    && docker compose exec -T groupoffice test -f /usr/local/share/src/www/vendor/autoload.php \
    && docker compose exec -T groupoffice curl -fsS -o /dev/null http://localhost/ >/dev/null 2>&1
}
deadline=$(( $(date +%s) + STACK_TIMEOUT ))
until stack_ready; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "the stack was not ready after ${STACK_TIMEOUT}s"
  sleep 10
done

# kbot-session, the result schema and the managed settings are baked into the
# image. If the image predates kbot/result-schema.json, the session runs
# without --json-schema and returns no structured_output. If it predates
# rebasing ticket branches, `git rebase` is denied or hangs on an editor. If it
# predates git-guard, a commit whose message contains push, remote or config
# is denied.
# Rebuild with `docker compose build groupoffice` and `docker compose up -d`.
docker compose exec -T groupoffice sh -c \
  'test -r /usr/local/share/kbot/result-schema.json && grep -q -- --json-schema /usr/local/bin/kbot-session \
   && grep -q GIT_EDITOR /usr/local/bin/kbot-session && grep -q "git rebase" /etc/claude-code/managed-settings.json \
   && test -r /usr/local/share/kbot/git-guard.php && grep -q git-guard /etc/claude-code/managed-settings.json' \
  || fail "the groupoffice image is out of date (kbot-session or managed settings); run docker compose build groupoffice && docker compose up -d"

# Run the session. `-e NAME` without a value takes the value from this
# command's environment, so the keys don't appear in the host's process list.
# The prefix assignments put them in that environment for this command only.
DEBUG_ENV=()
[ "${KBOT_DEBUG:-0}" = "1" ] && DEBUG_ENV=(-e KBOT_DEBUG=1)
rc=0
CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY \
GO_MCP_URL=$GO_MCP_URL GO_MCP_API_KEY=$GO_MCP_API_KEY \
KBOT_MODEL=$MODEL KBOT_MAX_TURNS=$MAX_TURNS \
  docker compose exec -T -u www-data \
    -e "$AUTH_VAR" -e GO_MCP_URL -e GO_MCP_API_KEY \
    -e KBOT_MODEL -e KBOT_MAX_TURNS "${DEBUG_ENV[@]}" \
    groupoffice kbot-session < "$PROMPT_RUN" > "$OUT" \
  || rc=$?

# The last line is the result object, in json and stream-json output alike.
# Check for the turn limit first: that session also exits with an error.
SUBTYPE=$(tail -n 1 "$OUT" | jq -r '.subtype // empty' 2>/dev/null || true)
[ "$SUBTYPE" = "error_max_turns" ] \
  && fail "the session reached the limit of $MAX_TURNS turns; tickets may be half done"
[ "$SUBTYPE" = "error_max_structured_output_retries" ] \
  && fail "Claude did not return a result that matches kbot/result-schema.json; the tickets were probably handled, check them"
[ "$rc" -eq 0 ] || fail "the kbot session exited with an error ($rc)"

# Debug runs (KBOT_DEBUG=1) write stream-json; skip the summary for those
if [ "${KBOT_DEBUG:-0}" = "1" ]; then
  echo "Debug run written to $OUT"
  exit 0
fi

jq -e . "$OUT" >/dev/null 2>&1 || fail "output is not valid JSON"

# Fallback for a result without structured_output (see below): the prompt
# used to ask for only a JSON array as the final message, but Claude
# sometimes added an explanation before or after it, or wrapped it in a
# ```json fence. Find the last complete JSON array, or {"tickets": [...]}
# object, that starts at the beginning of a line: for each such line, from the
# last one up, try the lines from there to each line that ends with "]" or "}"
# until jq accepts them.
extract_tickets() {
  local -a lines
  local n i j cand
  # Drop fence lines and trailing whitespace
  mapfile -t lines < <(grep -v '^[[:space:]]*```' | sed 's/[[:space:]]*$//' || true)
  n=${#lines[@]}
  for (( i = n - 1; i >= 0; i-- )); do
    [[ ${lines[i]} == "["* || ${lines[i]} == "{"* ]] || continue
    cand=
    for (( j = i; j < n; j++ )); do
      cand+="${lines[j]}"$'\n'
      [[ ${lines[j]} == *"]" || ${lines[j]} == *"}" ]] || continue
      # A bare array, or the {"tickets": [...]} object of result-schema.json
      if jq -e 'if type == "object" then .tickets else . end | type == "array"' <<<"$cand" >/dev/null 2>&1; then
        jq 'if type == "object" then .tickets else . end' <<<"$cand"
        return 0
      fi
    done
  done
  return 1
}
# The result, validated by Claude Code against kbot/result-schema.json
# (--json-schema in kbot-session). If it is missing, fall back to the JSON
# array in the final message and note that in runs.log.
if jq -e '.structured_output.tickets | type == "array"' "$OUT" >/dev/null 2>&1; then
  TICKETS=$(jq '.structured_output.tickets' "$OUT")
else
  echo "$(date -Is) run $RUN_ID: no structured_output, using the final message" >> "$LOG_DIR/runs.log"
  TICKETS=$(jq -r '.result // empty' "$OUT" | extract_tickets) \
    || fail "the result has no structured_output and the final message contains no JSON array"
fi
COUNT=$(jq -e 'if type == "array" then length else error("not an array") end' <<<"$TICKETS" 2>/dev/null) \
  || fail "the result is not a JSON array"

echo "$(date -Is) run $RUN_ID: $COUNT ticket(s)" >> "$LOG_DIR/runs.log"
if [ "$COUNT" -gt 0 ]; then
  jq -r '.[] | "  #\(.ticketId) case \(.case), \(.confidence), \(if (.notifiedUser // "") == "" then "nothing to do, no note" else "@" + .notifiedUser end), \(.repository // "-") \(.branch // "-")"' <<<"$TICKETS" \
    >> "$LOG_DIR/runs.log"
fi
