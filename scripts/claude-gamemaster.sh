#!/usr/bin/env bash
# Launch the HyperShift Quest game master.
#
# This is an external orchestrator. It polls the room through scripts/gm
# and, for every open-format submission, runs a fresh headless Claude
# session that sees only that one answer and the rubric. A grader can
# never see another player's answer, and no model ever talks to the game
# server: the orchestrator posts every grade itself and computes the
# score mechanically from the rubric.
#
# Graders have no tools, or read-only access to the configured HyperShift
# checkout to verify a cited source. Writes, shell access, web access,
# MCP servers and agents are denied.
#
# Usage:
#   scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx \
#       [--server URL] [--hs-root PATH] [--once]
#
# --server defaults to quest.toml's addr; --hs-root defaults to the
# HYPERSHIFT_ROOT environment variable. The checkout is only for
# source verification by graders. Pass --hs-root '' to disable it
# explicitly.
# --once grades a single round, leaves the room at the reveal, and exits.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

CODE="" HOSTKEY="" SERVER="" HSROOT="" ONCE="" HSROOT_SET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --code) CODE="$2"; shift 2 ;;
    --host-key) HOSTKEY="$2"; shift 2 ;;
    --server) SERVER="$2"; shift 2 ;;
    --hs-root) HSROOT="$2"; HSROOT_SET=1; shift 2 ;;
    --once) ONCE=1; shift ;;
    *) echo "unknown flag $1" >&2; exit 2 ;;
  esac
done
[ -n "$CODE" ] && [ -n "$HOSTKEY" ] || {
  echo "usage: scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx [--server URL] [--hs-root PATH] [--once]" >&2
  exit 2
}

command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 2; }
command -v claude >/dev/null || { echo "claude CLI not found in PATH" >&2; exit 2; }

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
  case "$ADDR" in
    :*) SERVER="http://localhost$ADDR" ;;
    0.0.0.0:*) SERVER="http://localhost:${ADDR#0.0.0.0:}" ;;
    "[::]:"*) SERVER="http://localhost:${ADDR#\[::\]:}" ;;
    *) SERVER="http://$ADDR" ;;
  esac
fi
if [ -z "$HSROOT" ] && [ "$HSROOT_SET" -eq 0 ]; then
  HSROOT="${HYPERSHIFT_ROOT:-}"
fi
# A leftover [bank].path is no longer a server setting. Keep it working
# for grader source verification and say where the setting moved.
if [ -z "$HSROOT" ] && [ "$HSROOT_SET" -eq 0 ]; then
  LEGACY="$(cfg bank.path)"
  if [ -n "$LEGACY" ]; then
    echo "warning: quest.toml [bank].path is no longer a server setting;" \
      "using it for grader source verification only." \
      "Set HYPERSHIFT_ROOT or pass --hs-root." >&2
    HSROOT="$LEGACY"
  fi
fi
if [ -n "$HSROOT" ]; then
  [ -d "$HSROOT" ] || { echo "hs-root $HSROOT is not a directory" >&2; exit 2; }
  HSROOT="$(cd "$HSROOT" && pwd)"
fi

export GM_SERVER="$SERVER" GM_CODE="$CODE" GM_HOSTID="$HOSTKEY" GM_HS_ROOT="$HSROOT"
export GM_ONCE="${ONCE:+1}"

exec python3 "$REPO/scripts/game-master.py"
