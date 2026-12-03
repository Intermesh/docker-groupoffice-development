#!/bin/bash
# kbot-session: runs one headless Claude Code session inside the groupoffice
# container. Installed as /usr/local/bin/kbot-session by kbot/Dockerfile.
#
# The host script (kbot/run-tickets.sh) starts it with
#   docker compose exec -T -u www-data \
#     -e CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY -e GO_MCP_URL -e GO_MCP_API_KEY [-e KBOT_DEBUG] \
#     groupoffice kbot-session < prompt.md
#
# The prompt comes in on stdin. Claude's output goes to stdout: one JSON result
# object, or stream-json lines when KBOT_DEBUG=1.
set -euo pipefail

SRC_DIR=/usr/local/share/src
# Root-owned managed settings with the allow and deny rules (kbot/Dockerfile)
MANAGED_SETTINGS=/etc/claude-code/managed-settings.json
# JSON Schema the final result must match; Claude Code validates it and puts
# the result in "structured_output"
RESULT_SCHEMA=/usr/local/share/kbot/result-schema.json
# Matches the Read deny rule in the managed settings
SECRETS_DIR=/home/kbot/.kbot-secrets
# Model and turn limit; run-tickets.sh passes its own values
MODEL=${KBOT_MODEL:-claude-opus-5-5}
MAX_TURNS=${KBOT_MAX_TURNS:-200}

die() { echo "kbot-session: $*" >&2; exit 1; }

[ "$(id -un)" = "www-data" ] || die "run as www-data (docker compose exec -u www-data)"
# Claude account token (`claude setup-token`) or API key
[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}" ] \
	|| die "set CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY"
[ -n "${GO_MCP_URL:-}" ] || die "GO_MCP_URL is not set"
[ -n "${GO_MCP_API_KEY:-}" ] || die "GO_MCP_API_KEY is not set"
[ ! -t 0 ] || die "pass the prompt on stdin"
[[ "$MAX_TURNS" =~ ^[1-9][0-9]*$ ]] || die "KBOT_MAX_TURNS must be a positive number"
# Without this file there are no allow or deny rules at all
[ -r "$MANAGED_SETTINGS" ] || die "$MANAGED_SETTINGS is missing"
# Without the schema there is no StructuredOutput tool and no structured_output
jq -e 'type == "object"' "$RESULT_SCHEMA" >/dev/null 2>&1 \
	|| die "$RESULT_SCHEMA is missing or not valid JSON; rebuild the image"

cd "$SRC_DIR"
# A checkout made with `git clone --recurse-submodules` has a .git *file* that
# points to ../../.git/modules/src/master. That path doesn't exist in the
# container, so every git command would fail. See kbot/README.md.
[ -d .git ] || die "$SRC_DIR/.git is not a directory; clone src/master as a normal repository"

# MCP config with the key, readable only by www-data, removed when the session
# ends. Generated per session so the key isn't on disk between runs.
umask 077
# A session that was killed (for example when the host's docker compose exec
# died) may have left its config behind. Sessions don't overlap: the host
# script holds a lock.
rm -f "$SECRETS_DIR"/mcp-*.json
MCP_CONFIG=$(mktemp "$SECRETS_DIR/mcp-XXXXXX.json")
trap 'rm -f "$MCP_CONFIG"' EXIT
trap 'exit 130' INT TERM HUP
# Read the values from the environment, not from argv, so they don't show up
# in the process list.
jq -n '{mcpServers: {groupoffice: {
	type: "http",
	url: $ENV.GO_MCP_URL,
	headers: {Authorization: ("Bearer " + $ENV.GO_MCP_API_KEY)}
}}}' > "$MCP_CONFIG"
unset GO_MCP_API_KEY

export HOME=/home/kbot
export XDEBUG_MODE=off
export DISABLE_AUTOUPDATER=1
# Credential scrubbing for subprocesses is off on purpose. It needs bubblewrap
# with user namespaces, which Docker's default seccomp profile doesn't allow,
# and with it on Claude Code also overrides --permission-mode. So commands
# Claude runs (including phpunit with PHP code it wrote) can see
# ANTHROPIC_API_KEY. See "Security model" in kbot/README.md.
export CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0

# Commit identity, and git settings that the repository's own .git/config
# can't override (GIT_CONFIG_COUNT has the highest precedence): no hooks, no
# pager, no credential helper, never prompt.
export GIT_AUTHOR_NAME="${KBOT_GIT_NAME:-kbot}"
export GIT_AUTHOR_EMAIL="${KBOT_GIT_EMAIL:-kbot@intermesh.nl}"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_TERMINAL_PROMPT=0
# No editor: `git rebase --continue` would otherwise open one without a
# terminal and hang the session.
export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true
export GIT_CONFIG_COUNT=3
export GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null
export GIT_CONFIG_KEY_1=core.pager GIT_CONFIG_VALUE_1=cat
export GIT_CONFIG_KEY_2=credential.helper GIT_CONFIG_VALUE_2=

if [ "${KBOT_DEBUG:-0}" = "1" ]; then
	OUTPUT=(--output-format stream-json --verbose)
else
	OUTPUT=(--output-format json)
fi

# Permissions come only from the root-owned managed settings
# (allowManagedPermissionRulesOnly); rules and hooks from other sources are
# ignored. --setting-sources user also skips .claude/ settings in the
# repository. dontAsk denies every tool call that no allow rule covers instead
# of waiting for a prompt nobody answers. --max-turns ends a session that runs
# away; the result then has subtype error_max_turns. --json-schema makes
# Claude return the result through the StructuredOutput tool, validated against
# the schema; it takes the schema inline, not as a file.
# Not exec: the EXIT trap must still remove the MCP config afterwards.
set +e
claude -p \
	--model "$MODEL" \
	--max-turns "$MAX_TURNS" \
	--json-schema "$(jq -c . "$RESULT_SCHEMA")" \
	--setting-sources user \
	--permission-mode dontAsk \
	--mcp-config "$MCP_CONFIG" --strict-mcp-config \
	"${OUTPUT[@]}"
rc=$?
set -e
exit "$rc"
