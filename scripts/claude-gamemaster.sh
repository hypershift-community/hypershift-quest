#!/usr/bin/env bash
# Launch a strictly-permissioned Claude Code session as the HyperShift
# Quest game master.
#
# The session can:
#   - read this repository and the configured HyperShift checkout
#     (to verify answers against cited sources)
#   - run scripts/gm (the only server access) and sleep (poll pacing)
#
# It cannot: edit or write anything, fetch the web, use MCP servers,
# spawn agents, or run any other command.
#
# Usage:
#   scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx [--server URL] [--hs-root PATH]
#
# --server and --hs-root default to the quest.toml values (addr and
# bank.path); the bank path is also the source-verification checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

CODE="" HOSTKEY="" SERVER="" HSROOT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --code) CODE="$2"; shift 2 ;;
    --host-key) HOSTKEY="$2"; shift 2 ;;
    --server) SERVER="$2"; shift 2 ;;
    --hs-root) HSROOT="$2"; shift 2 ;;
    *) echo "unknown flag $1" >&2; exit 2 ;;
  esac
done
[ -n "$CODE" ] && [ -n "$HOSTKEY" ] || {
  echo "usage: scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx [--server URL] [--hs-root PATH]" >&2
  exit 2
}

# Defaults from quest.toml, when present.
cfg() {
  python3 - "$1" <<'PY' 2>/dev/null || true
import sys, tomllib, pathlib
try:
    data = tomllib.loads(pathlib.Path("quest.toml").read_text())
except FileNotFoundError:
    sys.exit(0)
node = data
for part in sys.argv[1].split("."):
    node = node.get(part, {}) if isinstance(node, dict) else {}
print(node if isinstance(node, str) else "")
PY
}
if [ -z "$SERVER" ]; then
  ADDR="$(cfg addr)"
  [ -n "$ADDR" ] || ADDR=":8080"
  SERVER="http://localhost${ADDR}"
fi
if [ -z "$HSROOT" ]; then
  HSROOT="$(cfg bank.path)"
fi
if [ -n "$HSROOT" ] && [ ! -d "$HSROOT" ]; then
  echo "hs-root $HSROOT is not a directory" >&2; exit 2
fi

export GM_SERVER="$SERVER" GM_CODE="$CODE" GM_HOSTID="$HOSTKEY"

# Permission profile. Allowed: reads scoped to the two trees, search,
# the gm client (relative and absolute spellings), and sleep. Everything
# else is unapproved and therefore denied in headless mode; writes, web
# access, MCP and agents are denied explicitly as belt and braces.
ALLOW="Read(//$REPO/**),Grep,Glob,Bash(scripts/gm:*),Bash(./scripts/gm:*),Bash($REPO/scripts/gm:*),Bash(sleep:*)"
DENY="WebFetch,WebSearch,Edit,Write,NotebookEdit,Agent,Task"
if [ -n "$HSROOT" ]; then
  ALLOW="$ALLOW,Read(//$HSROOT/**)"
fi

PROMPT="You are the game master for a HyperShift Quest room.

Working directory: this repository (read skills/quest-gamemaster/SKILL.md
first and follow it). Talk to the game server ONLY through the
scripts/gm client — configuration is already in your environment
(GM_SERVER, GM_CODE, GM_HOSTID). Invoke it exactly like: scripts/gm state
(subcommands: state, grading, grade <playerId> <gained> [feedback],
complete, next). Do not use curl directly.

Loop: poll the state every few seconds (sleep between checks). When the
phase is \"grading\", fetch the grading queue, grade every submission
honestly against the rubric (the bands are in the skill), post one grade
per player with a short feedback line, then complete and advance. When
the phase is \"finished\", print the podium and stop.
$(if [ -n "$HSROOT" ]; then
  echo "You may read the HyperShift repository at $HSROOT to verify an answer against its cited source before deciding a borderline grade."
else
  echo "No HyperShift checkout is configured; grade strictly from the rubric."
fi)
You have no other tools. Do not attempt anything else."

echo "Launching game master: room $CODE at $SERVER"
[ -n "$HSROOT" ] && echo "  source verification: $HSROOT"
echo "  permissions: read-only (repo + hs checkout), scripts/gm, sleep"

ADD_DIR=()
[ -n "$HSROOT" ] && ADD_DIR=(--add-dir "$HSROOT")

exec claude -p "$PROMPT" \
  --strict-mcp-config \
  "${ADD_DIR[@]+"${ADD_DIR[@]}"}" \
  --allowedTools "$ALLOW" \
  --disallowedTools "$DENY"
