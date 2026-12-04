#!/usr/bin/env bash
# Launch a single-player HyperShift Quest run.
#
# Starts the server when nothing is listening at the configured address,
# creates a solo room, opens the player page, and runs the existing game
# master against that room so the open-format rounds are graded
# automatically. A server this script started is stopped when the run
# ends; one that was already running is left alone.
#
# Usage:
#   scripts/solo.sh [--config PATH] [--server URL] [--hs-root PATH] [--no-open]
#                   [--grader claude|pi|command] [--model MODEL] [--effort LEVEL]
#
# Without --server, the address comes from --config/quest.toml (default
# :8080). If that address is already serving, the launcher attaches to it;
# otherwise it starts a local server, preferring a fresh prebuilt binary
# (./hypershift-quest or ./quest-server) and rebuilding with `go build`
# when Go is available. With --server URL, the server is assumed to be
# managed elsewhere: the launcher only attaches.
#
# --hs-root defaults to the HYPERSHIFT_ROOT environment variable, like
# scripts/claude-gamemaster.sh. --no-open only prints the room URL.
# --grader, --model and --effort choose the grader for open-format rounds,
# as for scripts/claude-gamemaster.sh; they override [grader] in the config.
set -euo pipefail
ORIG_PWD="$PWD"
cd "$(dirname "$0")/.."
REPO="$PWD"

SERVER="" HSROOT="" HSROOT_SET=0 OPEN=1 CONFIG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2 ;;
    --server) SERVER="$2"; shift 2 ;;
    --hs-root) HSROOT="$2"; HSROOT_SET=1; shift 2 ;;
    --no-open) OPEN=0; shift ;;
    --grader) export GM_GRADER="$2"; shift 2 ;;
    --model) export GM_MODEL="$2"; shift 2 ;;
    --effort) export GM_EFFORT="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "usage: scripts/solo.sh [--config PATH] [--server URL] [--hs-root PATH] [--no-open] [--grader NAME] [--model MODEL] [--effort LEVEL]" >&2; exit 2 ;;
  esac
done

if [ -n "$CONFIG" ]; then
  case "$CONFIG" in
    /*) ;;
    *) CONFIG="$ORIG_PWD/$CONFIG" ;;
  esac
  [ -f "$CONFIG" ] || { echo "config $CONFIG not found" >&2; exit 2; }
fi
CFG_FILE="${CONFIG:-$REPO/quest.toml}"

command -v curl >/dev/null || { echo "curl is required" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 2; }
# Validate the grader (backend, CLI in PATH, effort level) before starting
# anything, so a typo never surfaces in the middle of a run.
export GM_CONFIG="$CFG_FILE"
python3 "$REPO/scripts/game-master.py" --check >/dev/null || exit 2

WORK="$(mktemp -d)"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
  [ -n "$WORK" ] && rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Defaults from the config, when present.
cfg() {
  python3 - "$CFG_FILE" "$1" <<'PY' 2>/dev/null || true
import sys, tomllib, pathlib
try:
    data = tomllib.loads(pathlib.Path(sys.argv[1]).read_text())
except FileNotFoundError:
    sys.exit(0)
node = data
for part in sys.argv[2].split("."):
    node = node.get(part, {}) if isinstance(node, dict) else {}
print(node if isinstance(node, str) else "")
PY
}
EXTERNAL=1
if [ -z "$SERVER" ]; then
  EXTERNAL=0
  ADDR="$(cfg addr)"
  [ -n "$ADDR" ] || ADDR=":8080"
  case "$ADDR" in
    :*) SERVER="http://localhost$ADDR" ;;
    0.0.0.0:*) SERVER="http://localhost:${ADDR#0.0.0.0:}" ;;
    "[::]:"*) SERVER="http://localhost:${ADDR#\[::\]:}" ;;
    *) SERVER="http://$ADDR" ;;
  esac
fi
SERVER="${SERVER%/}"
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

# A prebuilt binary is preferred when it is newer than every embedded
# input (the Go sources, web/app.html, bank/*.yaml). Otherwise rebuild
# into the temp dir; fall back to the stale binary only when Go is absent.
is_stale() {
  local bin="$1"
  [ -n "$(find "$REPO" -maxdepth 1 \
      \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' \) \
      -newer "$bin" -print)" ] && return 0
  [ -n "$(find "$REPO/web" "$REPO/bank" -type f -newer "$bin" -print)" ] \
    && return 0
  return 1
}

if curl -sf "$SERVER/" >/dev/null 2>&1; then
  echo "Using the running server at $SERVER"
elif [ "$EXTERNAL" -eq 1 ]; then
  echo "could not reach the Quest server at $SERVER" >&2
  echo "start it there, or omit --server to let this script start one" >&2
  exit 1
else
  PREBUILT=""
  for candidate in "$REPO/hypershift-quest" "$REPO/quest-server"; do
    if [ -x "$candidate" ]; then PREBUILT="$candidate"; break; fi
  done
  if [ -n "$PREBUILT" ] && ! is_stale "$PREBUILT"; then
    BIN="$PREBUILT"
  elif command -v go >/dev/null 2>&1; then
    BIN="$WORK/quest-server"
    ( cd "$REPO" && go build -o "$BIN" . )
  elif [ -n "$PREBUILT" ]; then
    echo "warning: using $PREBUILT, which may be stale (Go not found to rebuild)" >&2
    BIN="$PREBUILT"
  else
    echo "no prebuilt binary and Go is not installed; run make build first" >&2
    exit 2
  fi

  echo "Starting the server at $SERVER"
  if [ -f "$CFG_FILE" ]; then
    "$BIN" -config "$CFG_FILE" >"$WORK/server.log" 2>&1 &
  else
    "$BIN" >"$WORK/server.log" 2>&1 &
  fi
  SERVER_PID=$!
  deadline=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "the server exited during startup:" >&2
      tail -n 20 "$WORK/server.log" >&2
      exit 1
    fi
    if curl -sf "$SERVER/" >/dev/null 2>&1; then break; fi
    sleep 0.2
  done
  if ! curl -sf "$SERVER/" >/dev/null 2>&1; then
    echo "the server did not become ready at $SERVER:" >&2
    tail -n 20 "$WORK/server.log" >&2
    exit 1
  fi
fi

if ! ROOM="$(curl -sf -X POST "$SERVER/api/solo" \
    -H 'Content-Type: application/json' -d '{}')"; then
  echo "could not create a solo room at $SERVER" >&2
  [ -n "$SERVER_PID" ] && tail -n 20 "$WORK/server.log" >&2
  exit 1
fi
CODE="$(printf '%s' "$ROOM" | python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])')"
HOSTID="$(printf '%s' "$ROOM" | python3 -c 'import json,sys; print(json.load(sys.stdin)["hostId"])')"
URL="$SERVER/solo?code=$CODE"

echo "Solo room: $CODE"
echo "Open:      $URL"
echo "Start the run in the page; the game master is connecting."
if [ "$OPEN" -eq 1 ]; then
  if command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$URL" >/dev/null 2>&1 || true
  elif command -v open >/dev/null 2>&1; then
    open "$URL" >/dev/null 2>&1 || true
  fi
fi

"$REPO/scripts/claude-gamemaster.sh" --server "$SERVER" \
  --code "$CODE" --host-key "$HOSTID" --hs-root "$HSROOT"
