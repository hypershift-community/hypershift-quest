#!/usr/bin/env bash
# End-to-end smoke test: build the server, boot it twice (an mcq-only
# config and an open-format config), and drive complete game rounds over
# HTTP. Asserts:
#   - the public state never contains correct-answer information or
#     other players' answer texts
#   - mcq rounds auto-grade with correct scoring and tile advancement
#   - the mcq speed bonus is computed from each player's own answer time
#   - a tile-24 tie is broken on score, not join order
#   - duplicate names are rejected and UTF-8 truncation keeps whole runes
#     (and a malformed join body is rejected as invalid, not nameless)
#   - a grade above the round's base is rejected
#   - mid-game joins are accepted, start at tile 1 with 0 points, and can
#     answer the live round; a player idle for two rounds stops holding
#     rounds open until they answer again
#   - the host can remove a player by name, and removing the last player a
#     live round waits for closes it like an answer; removal is refused
#     after the game and cannot close a round in the intro or when the
#     room is waiting for nobody; identify rejects a removed credential
#   - open-format rounds enter the grading phase, grade via the
#     game-master API, and reveal with feedback
#   - an autosaved open-format draft is graded when the round expires
#     before the player locks it in; a cleared draft is not
#   - timers are per format: mcq's legacy knob does not shorten open
#     formats, and seconds_per_format overrides them
#   - a timer left over from an early-closed round cannot close the next
#     round before its own timeout
#   - the format intro rejects answers until it ends
#   - the external game-master orchestrator hands each grader only one
#     answer, verifies quoted evidence, and computes the award itself
#   - the host view and grading queue are host-authenticated
set -euo pipefail
cd "$(dirname "$0")/.."

PORT="${SMOKE_PORT:-8199}"
DIR="$(mktemp -d)"
BIN="$DIR/quest-smoke"
go build -o "$BIN" .
# Clear any leftover instance from a previously failed run holding the port.
pkill -f "$BIN" 2>/dev/null || true
fuser -k "$PORT/tcp" 2>/dev/null || true
sleep 0.5

cat > "$DIR/mcq.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
formats = ["mcq"]
EOF
cat > "$DIR/open.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
seconds_per_question = 11
formats = ["explain"]
EOF
cat > "$DIR/seconds.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
formats = ["explain"]
[game.seconds_per_format]
explain = 7
EOF
cat > "$DIR/timer.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
rounds = 2
seconds_per_question = 5
formats = ["mcq"]
EOF
cat > "$DIR/intro.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 5
formats = ["mcq"]
EOF
# A short deck with a long enough intro to remove the last awaited player
# while the question is still unanswerable.
cat > "$DIR/intro-remove.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 5
rounds = 3
seconds_per_question = 30
formats = ["mcq"]
EOF
# A one-card bank with two correct options, so the multi-select path is
# exercised deterministically rather than by whichever card the shuffled
# embedded deck happens to deal.
mkdir -p "$DIR/multi-bank"
cat > "$DIR/multi-bank/multi.yaml" <<'EOF'
- id: smoke-multi
  topic: architecture
  depth: 2
  format: mcq
  question: |
    Which of these are correct? (Select all that apply.)
  options:
    - text: Alpha
      correct: true
    - text: Beta
      correct: true
    - text: Gamma
      correct: false
    - text: Delta
      correct: false
  source: ARCHITECTURE.md
  why: |
    Alpha and Beta are both correct; Gamma and Delta are not.
EOF
cat > "$DIR/multi.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
rounds = 1
formats = ["mcq"]
EOF
cat > "$DIR/solo.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
rounds = 1
formats = ["mcq"]
EOF
cat > "$DIR/speed.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
rounds = 1
seconds_per_question = 10
formats = ["mcq"]
EOF
# Six mcq rounds, but every round is closed by answers, removal or the
# host's next, so the 30s timer never dominates the messy-game-night run.
cat > "$DIR/messy.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
rounds = 6
seconds_per_question = 30
formats = ["mcq"]
EOF
# Nine identical mcq cards: nine full-credit rounds take a player from
# tile 1 to tile 24, so both players finish in the final round and the
# tie-break on score is exercised.
mkdir -p "$DIR/tie-bank"
for i in 1 2 3 4 5 6 7 8 9; do
  cat >> "$DIR/tie-bank/tie.yaml" <<EOF
- id: smoke-tie-$i
  topic: architecture
  depth: 1
  format: mcq
  question: |
    Pick the right answer.
  options:
    - text: Right
      correct: true
    - text: Wrong
      correct: false
  source: ARCHITECTURE.md
  why: |
    Right is correct and Wrong is not.
EOF
done
cat > "$DIR/tie.toml" <<EOF
addr = "127.0.0.1:$PORT"
[game]
intro_seconds = 0
rounds = 9
seconds_per_question = 6
formats = ["mcq"]
EOF

# Fake Claude CLI for the orchestrator phase. It records the prompt it was
# given and emits a result envelope claiming every rubric item is covered,
# with an exact snippet as evidence (plus a common mistake for the answer
# marked SMOKE_MISTAKE_ANSWER). The smoke driver then asserts each grader
# saw exactly one of the two answers.
mkdir -p "$DIR/bin"
cat > "$DIR/bin/claude" <<'FAKE'
#!/usr/bin/env python3
import json, os, re, sys

args = sys.argv[1:]
prompt = args[args.index("-p") + 1] if "-p" in args else ""

log = os.environ.get("FAKE_CLAUDE_LOG")
if log:
    with open(log, "a") as fh:
        fh.write(json.dumps({
            "prompt": prompt,
            "argv": args,
            "gm_hostid": os.environ.get("GM_HOSTID"),
            "gm_server": os.environ.get("GM_SERVER"),
        }) + "\n")

answer_match = re.search(r"ANSWER-BEGIN-([0-9a-f]+)\n(.*?)\nANSWER-END-\1",
                        prompt, re.S)
answer = answer_match.group(2) if answer_match else ""
rubric_match = re.search(r"RUBRIC-BEGIN\n(.*?)\nRUBRIC-END", prompt, re.S)
rubric = json.loads(rubric_match.group(1)) if rubric_match else {}
must = rubric.get("must_cover") or []
common = rubric.get("common_mistakes") or []
evidence = answer[:40]
covered = [{"index": i, "evidence": evidence} for i in range(len(must))] if answer else []
mistakes = []
if common and "SMOKE_MISTAKE_ANSWER" in answer:
    mistakes = [{"index": 0, "evidence": evidence}]
print(json.dumps({
    "type": "result", "subtype": "success", "is_error": False,
    "result": json.dumps({
        "covered": covered,
        "mistakes": mistakes,
        "feedback": "stub grader feedback",
    }),
}))
FAKE
chmod +x "$DIR/bin/claude"

run_phase () {
  local CFG="$1" SCRIPT="$2" START="${3:-yes}" BANK="${4:-}"
  PID=""
  B="http://127.0.0.1:$PORT"
  if [ "$START" = "yes" ]; then
    local args=(-config "$CFG")
    if [ -n "$BANK" ]; then args+=(-bank "$BANK"); fi
    "$BIN" "${args[@]}" >/dev/null 2>&1 &
    PID=$!
    trap 'kill $PID 2>/dev/null || true' EXIT
    sleep 1
    if ! curl -sf "$B/" -o /dev/null; then
      echo "server did not come up"; exit 1
    fi
  fi
  python3 - "$B" "$SCRIPT" "$DIR/bin" "$DIR/prompts.jsonl" "$CFG" <<'PYEOF'
import json, os, re, subprocess, sys, time, urllib.request, urllib.error

B = sys.argv[1]
MODE = sys.argv[2]
FAKE_BIN = sys.argv[3]
PROMPT_LOG = sys.argv[4]
CFG = sys.argv[5]

def call(path, body=None):
    if body is None:
        r = urllib.request.urlopen(B + path)
    else:
        r = urllib.request.urlopen(urllib.request.Request(
            B + path, json.dumps(body).encode(), {"Content-Type": "application/json"}))
    return json.loads(r.read())

LEAKS = ('"correct": true', '"correct":true', '"correctid', '"rubric"', '"mustcover"', '"mistakes"', 'answertext')

if MODE == "solo":
    solo = call("/api/solo", {})
    code, host_id = solo["code"], solo["hostId"]
    st = call(f"/api/rooms/{code}/state")
    assert st["solo"] is True, "solo room did not mark itself solo"
    assert st["phase"] == "lobby" and st["players"] == []
    p = call(f"/api/rooms/{code}/join", {"name": "Solo One"})["playerId"]
    try:
        call(f"/api/rooms/{code}/join", {"name": "Second"})
        sys.exit("a solo room accepted a second player")
    except urllib.error.HTTPError:
        pass
    try:
        call(f"/api/rooms/{code}/solo/start", {"playerId": "p-nope"})
        sys.exit("solo start accepted an unknown player")
    except urllib.error.HTTPError:
        pass
    call(f"/api/rooms/{code}/solo/start", {"playerId": p})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", st["phase"]
    q = st["question"]
    assert q["format"] == "mcq"
    blob = json.dumps(st).lower()
    for leak in LEAKS:
        assert leak not in blob, f"leak in solo state: {leak}"

    hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
    correct_ids = hv["host"]["correctIds"]
    assert correct_ids, "host view lacks the answer"
    call(f"/api/rooms/{code}/answer", {"playerId": p, "optionIds": correct_ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["reveal"]["correctIds"] == correct_ids
    call(f"/api/rooms/{code}/solo/next", {"playerId": p})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "finished", st["phase"]

    # The player-authorised controls must not work on a normal room.
    normal = call("/api/rooms", {})
    try:
        call(f"/api/rooms/{normal['code']}/solo/next", {"playerId": p})
        sys.exit("solo action accepted on a normal room")
    except urllib.error.HTTPError:
        pass
    print("SMOKE OK (solo): one player, player-authorised start/continue, no leak")
    sys.exit(0)

def launch_solo(extra):
    env = dict(os.environ)
    env["PATH"] = FAKE_BIN + ":" + env.get("PATH", "")
    env["FAKE_CLAUDE_LOG"] = PROMPT_LOG
    proc = subprocess.Popen(
        ["./scripts/solo.sh", *extra],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    code, seen = None, []
    deadline = time.time() + 40
    while time.time() < deadline:
        line = proc.stdout.readline()
        if not line:
            break
        seen.append(line)
        match = re.search(r"/solo\?code=([A-Z0-9]{4})", line)
        if match:
            code = match.group(1)
            break
    return proc, code, "".join(seen)

def finish_solo_round(code, name):
    p = call(f"/api/rooms/{code}/join", {"name": name})["playerId"]
    call(f"/api/rooms/{code}/solo/start", {"playerId": p})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", st["phase"]
    # Any option closes the only round; the game master is not needed for mcq.
    call(f"/api/rooms/{code}/answer",
         {"playerId": p, "optionId": st["question"]["options"][0]["id"]})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    call(f"/api/rooms/{code}/solo/next", {"playerId": p})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "finished", st["phase"]

if MODE in ("solo-launcher", "solo-autostart"):
    if MODE == "solo-launcher":
        proc, code, seen = launch_solo(["--server", B, "--no-open"])
    else:
        # No server is listening: the launcher must start one from the
        # supplied config and shut it down when the run ends.
        proc, code, seen = launch_solo(["--config", CFG, "--no-open"])
    assert code, "solo.sh did not print the room URL: " + seen
    finish_solo_round(code, "Solo Launcher" if MODE == "solo-launcher"
                      else "Solo Autostart")

    out, _ = proc.communicate(timeout=60)
    out = seen + out
    assert proc.returncode == 0, \
        "solo.sh exited " + str(proc.returncode) + ": " + out
    assert "Game over" in out, "game master did not report the podium: " + out
    if MODE == "solo-autostart":
        assert "Starting the server at" in out, \
            "launcher did not start its own server: " + out
        stopped = False
        try:
            urllib.request.urlopen(B + "/", timeout=2)
        except (urllib.error.URLError, ConnectionError, OSError):
            stopped = True
        assert stopped, "solo.sh left its server running"
        print("SMOKE OK (solo-autostart): launcher starts and stops the server")
    else:
        print("SMOKE OK (solo-launcher): launcher creates the room and runs the game master")
    sys.exit(0)

room = call("/api/rooms", {})
code, host_id = room["code"], room["hostId"]
# An empty room must marshal its player list as [] (not null): the host UI
# renders state.players.length before anyone has joined.
st0 = call(f"/api/rooms/{code}/state")
assert st0["players"] == [], f"empty room players is {st0['players']!r}"
p1 = call(f"/api/rooms/{code}/join", {"name": "Smoke One"})["playerId"]
# Names identify players in the UI, so duplicates (case-insensitive) are refused.
try:
    call(f"/api/rooms/{code}/join", {"name": "smoke one"})
    sys.exit("a duplicate player name was accepted")
except urllib.error.HTTPError:
    pass
p2 = call(f"/api/rooms/{code}/join", {"name": "Smoke Two"})["playerId"]
call(f"/api/rooms/{code}/host/start", {"hostId": host_id})

st = call(f"/api/rooms/{code}/state")
assert st["phase"] == "question", st["phase"]
q = st["question"]
blob = json.dumps(st).lower()
for leak in ('"correct": true', '"correct":true', '"correctid', '"rubric"',
             '"mustcover"', '"mistakes"', 'answertext'):
    assert leak not in blob, f"leak in public state: {leak}"

# host-only endpoints reject bad keys
for path in (f"/api/rooms/{code}/hostview?hostId=wrong",
             f"/api/rooms/{code}/grading?hostId=wrong"):
    try:
        urllib.request.urlopen(B + path)
        sys.exit(f"{path} accepted a bad host key")
    except urllib.error.HTTPError:
        pass

if MODE == "mcq":
    assert q["format"] == "mcq" and len(q["options"]) >= 2
    assert q["seconds"] == 30, q["seconds"]
    hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
    correct_ids = hv["host"]["correctIds"]
    assert correct_ids, "host view lacks the answer"
    wrong_id = next(o["id"] for o in q["options"] if o["id"] not in correct_ids)
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": correct_ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionId": wrong_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    rev = st["reveal"]
    assert rev["format"] == "mcq" and rev["correctIds"] == correct_ids
    assert rev["why"] and rev["source"]
    by = {r["name"]: r for r in rev["results"]}
    assert by["Smoke One"]["correct"] and by["Smoke One"]["gained"] > 0
    assert not by["Smoke Two"]["correct"]
    assert by["Smoke One"]["advanced"] == 2
    assert by["Smoke Two"]["advanced"] == 0
    players = {p["name"]: p for p in st["players"]}
    assert players["Smoke One"]["tile"] >= 3 and players["Smoke One"]["score"] > 0
    assert players["Smoke Two"]["tile"] == 1
    try:
        call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": correct_ids})
        sys.exit("double answer accepted")
    except urllib.error.HTTPError:
        pass
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 1
    print("SMOKE OK (mcq): auto-grade, scoring, tiles, no leak, advance")

elif MODE == "multi":
    assert q["format"] == "mcq", q["format"]
    assert q.get("multi") is True, "multi-select flag missing from the wire question"
    hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
    correct_ids = hv["host"]["correctIds"]
    assert sorted(correct_ids) == [0, 1], correct_ids
    # A proper subset is not the full answer; the complete set is.
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": correct_ids[:1]})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": correct_ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    rev = st["reveal"]
    assert sorted(rev["correctIds"]) == [0, 1], rev["correctIds"]
    by = {r["name"]: r for r in rev["results"]}
    assert not by["Smoke One"]["correct"], "a subset of the correct set was accepted"
    assert by["Smoke Two"]["correct"], "the complete set was not accepted"
    assert by["Smoke One"]["advanced"] == 0
    assert by["Smoke Two"]["advanced"] == 2
    print("SMOKE OK (multi): select-all answers grade as a set")

elif MODE == "open":
    assert q["format"] != "mcq", "expected an open-format round"
    # The explain default (120) beats seconds_per_question=11.
    assert q["seconds"] == 120, q["seconds"]
    SECRET1, SECRET2 = "konnectivity reverse tunnel answer one", "a different take two"
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "text": SECRET1})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "text": SECRET2})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "grading", st["phase"]
    # answer texts and rubric teaching content must not leak before reveal
    assert SECRET1 not in json.dumps(st) and SECRET2 not in json.dumps(st)
    blob = json.dumps(st).lower()
    for leak in ('"mustcover"', '"mistakes"', '"rubric"'):
        assert leak not in blob, f"leak in grading state: {leak}"

    gq = call(f"/api/rooms/{code}/grading?hostId={host_id}")
    assert gq["rubric"] and gq["rubric"]["must_cover"], "grading queue lacks rubric"
    subs = {s["playerId"]: s for s in gq["submissions"]}
    assert subs[p1]["text"] == SECRET1 and subs[p2]["text"] == SECRET2
    base = gq["question"]["base"]
    assert base > 0 and gq["question"]["half"] == base // 2

    # A grader cannot award more than the round's base, and a rejected
    # grade must not mark the player graded.
    try:
        call(f"/api/rooms/{code}/grade", {"hostId": host_id, "playerId": p1,
            "gained": base + 1, "feedback": "over base"})
        sys.exit("grade above the round base was accepted")
    except urllib.error.HTTPError:
        pass
    subs = {s["playerId"]: s for s in
            call(f"/api/rooms/{code}/grading?hostId={host_id}")["submissions"]}
    assert subs[p1]["graded"] is False, "a rejected grade marked the player graded"

    call(f"/api/rooms/{code}/grade", {"hostId": host_id, "playerId": p1,
        "gained": base, "feedback": "hit 4/4 rubric items"})
    call(f"/api/rooms/{code}/grade", {"hostId": host_id, "playerId": p2,
        "gained": base // 2, "feedback": "hit 2/4 rubric items"})
    call(f"/api/rooms/{code}/complete-grading", {"hostId": host_id})

    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    rev = st["reveal"]
    assert rev["format"] != "mcq" and not rev["correctIds"]
    # The closed round now teaches the rubric: every must_cover item, and
    # each common mistake paired with its correction, straight from the card.
    assert rev["mustCover"] == gq["rubric"]["must_cover"], rev.get("mustCover")
    expected_mistakes = [{"mistake": m["mistake"], "correction": m["correction"]}
                         for m in (gq["rubric"].get("common_mistakes") or [])
                         if m.get("correction")]
    assert (rev.get("mistakes") or []) == expected_mistakes, rev.get("mistakes")
    by = {r["name"]: r for r in rev["results"]}
    assert by["Smoke One"]["correct"] and by["Smoke One"]["feedback"].startswith("hit 4/4")
    assert not by["Smoke Two"]["correct"] and by["Smoke Two"]["gained"] == base // 2
    assert by["Smoke One"]["advanced"] == 2
    assert by["Smoke Two"]["advanced"] == 0
    players = {p["name"]: p for p in st["players"]}
    assert players["Smoke One"]["tile"] >= 3, "full credit must advance the token"
    assert players["Smoke Two"]["tile"] == 1, "half credit must not advance"
    print("SMOKE OK (open): grading phase, rubric queue, grades, feedback reveal")

elif MODE == "draft":
    # The browser autosaves open answers as they are typed. A draft is
    # not a submission, but when the window closes without a click it
    # becomes the answer, so a player who ran out of time is graded on
    # what they wrote.
    assert q["format"] != "mcq", q["format"]
    assert q["seconds"] == 7, q["seconds"]
    DRAFT = "an autosaved explain answer about konnectivity"
    call(f"/api/rooms/{code}/draft", {"playerId": p1, "text": DRAFT})
    # A draft does not close the round and never reaches the public state.
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", st["phase"]
    assert DRAFT not in json.dumps(st)
    # The last draft wins, and clearing the textarea clears the draft.
    call(f"/api/rooms/{code}/draft", {"playerId": p2, "text": "a different take"})
    call(f"/api/rooms/{code}/draft", {"playerId": p2, "text": "   "})
    # Let the round timer expire without anyone clicking "lock in".
    wait = st["deadlineMs"] / 1000.0 + 0.3 - time.time()
    if wait > 0:
        time.sleep(wait)
    give_up = time.time() + 3
    while time.time() < give_up:
        st = call(f"/api/rooms/{code}/state")
        if st["phase"] == "grading":
            break
        time.sleep(0.1)
    assert st["phase"] == "grading", st["phase"]
    assert DRAFT not in json.dumps(st)
    gq = call(f"/api/rooms/{code}/grading?hostId={host_id}")
    subs = {s["playerId"]: s for s in gq["submissions"]}
    assert subs[p1]["answered"] and subs[p1]["text"] == DRAFT, subs[p1]
    assert subs[p1]["autoSubmitted"] is True, subs[p1]
    assert not subs[p2]["answered"] and not subs[p2]["text"], subs[p2]
    # Drafts close with the round.
    try:
        call(f"/api/rooms/{code}/draft", {"playerId": p2, "text": "too late"})
        sys.exit("draft accepted after the answering window closed")
    except urllib.error.HTTPError:
        pass
    base = gq["question"]["base"]
    call(f"/api/rooms/{code}/grade", {"hostId": host_id, "playerId": p1,
        "gained": base, "feedback": "graded from the autosaved draft"})
    call(f"/api/rooms/{code}/grade", {"hostId": host_id, "playerId": p2,
        "gained": 0, "feedback": "no answer"})
    call(f"/api/rooms/{code}/complete-grading", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    by = {r["name"]: r for r in st["reveal"]["results"]}
    assert by["Smoke One"]["correct"], by["Smoke One"]
    print("SMOKE OK (draft): an autosaved answer is graded when time runs out")

elif MODE == "seconds":
    assert q["format"] == "explain", q["format"]
    assert q["seconds"] == 7, q["seconds"]
    print("SMOKE OK (seconds): [game.seconds_per_format] override")

elif MODE == "timer":
    assert q["format"] == "mcq", q["format"]
    r1_deadline = st["deadlineMs"] / 1000.0
    hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
    correct_ids = hv["host"]["correctIds"]
    wrong_id = next(o["id"] for o in q["options"] if o["id"] not in correct_ids)
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": correct_ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionId": wrong_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]

    # Start round 2 well before round 1's original deadline, then wait
    # until just after that deadline but before round 2's own. A stale
    # round-1 timer must not close round 2.
    time.sleep(1.0)
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", st["phase"]
    r2_deadline = st["deadlineMs"] / 1000.0
    assert r2_deadline - r1_deadline > 0.5, (r1_deadline, r2_deadline)
    wait = r1_deadline + 0.25 - time.time()
    if wait > 0:
        time.sleep(wait)
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", \
        "a stale round timer closed the next round"
    print("SMOKE OK (timer): stale round timer cannot close the next round")

elif MODE == "intro":
    assert st["phase"] == "question", st["phase"]
    assert st.get("introUntilMs", 0) > time.time() * 1000, st
    accepted = True
    try:
        call(f"/api/rooms/{code}/answer",
             {"playerId": p1, "optionId": q["options"][0]["id"]})
    except urllib.error.HTTPError as exc:
        accepted = False
        body = exc.read().decode("utf-8", "replace")
        assert "not live" in body, body
    assert not accepted, "answer accepted during the format intro"
    print("SMOKE OK (intro): answers wait for the format intro")

elif MODE == "intro-remove":
    assert st["phase"] == "question", st["phase"]
    # Answer round 0 as Smoke Two so only Smoke One starts accumulating
    # misses. The intro must be over before the answer is accepted.
    wait = st.get("introUntilMs", 0) / 1000.0 + 0.05 - time.time()
    if wait > 0:
        time.sleep(wait)
    hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
    call(f"/api/rooms/{code}/answer",
         {"playerId": p2, "optionIds": hv["host"]["correctIds"]})
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})  # close round 0
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["round"] == 0, st["phase"]
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})  # round 1
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 1, st["phase"]
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})  # both miss
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["round"] == 1, st["phase"]
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})  # round 2
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 2, st["phase"]
    assert st.get("introUntilMs", 0) > time.time() * 1000, st
    # Smoke One is idle; Smoke Two is awaited but cannot answer during
    # the intro. Removing the last awaited player must not close a
    # question that is not answerable yet.
    call(f"/api/rooms/{code}/host/remove", {"hostId": host_id, "name": "Smoke Two"})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", \
        "removal closed the round during the format intro"
    print("SMOKE OK (intro-remove): removal waits for the answering window")

elif MODE == "speed":
    assert q["format"] == "mcq", q["format"]
    assert q["seconds"] == 10, q["seconds"]
    hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
    correct_ids = hv["host"]["correctIds"]
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": correct_ids})
    # Answer late in the window, anchored to the round deadline rather
    # than a fixed sleep from an unknown point, so a slow runner cannot
    # push the answer past the wire.
    wait = st["deadlineMs"] / 1000.0 - 1.0 - time.time()
    if wait > 0:
        time.sleep(wait)
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": correct_ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    by = {r["name"]: r for r in st["reveal"]["results"]}
    assert by["Smoke One"]["correct"] and by["Smoke Two"]["correct"]
    base = q["depth"] * 10
    # First correct answer of the round => streak bonus 2; the rest is speed.
    early = by["Smoke One"]["gained"] - base - 2
    late = by["Smoke Two"]["gained"] - base - 2
    assert early > late, (early, late)
    assert early > 0, early
    assert late <= base // 10, (late, base)
    print("SMOKE OK (speed): the mcq speed bonus follows each player's answer time")

elif MODE == "tie":
    # Nine full-credit rounds take both players to tile 24 in the final
    # round. Smoke Two (joined second) answers first in round 1 and banks a
    # larger speed bonus, so its score must win the tile tie: join order,
    # which would pick Smoke One, must not decide it.
    for rnd in range(9):
        st = call(f"/api/rooms/{code}/state")
        assert st["phase"] == "question", (rnd, st["phase"])
        hv = call(f"/api/rooms/{code}/hostview?hostId={host_id}")
        correct_ids = hv["host"]["correctIds"]
        call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": correct_ids})
        if rnd == 0:
            # A slower first answer for Smoke One, anchored to the round
            # deadline so a slow runner cannot push it past the wire.
            wait = st["deadlineMs"] / 1000.0 - 0.75 - time.time()
            if wait > 0:
                time.sleep(wait)
        call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": correct_ids})
        st = call(f"/api/rooms/{code}/state")
        assert st["phase"] == "reveal", (rnd, st["phase"])
        if rnd < 8:
            assert all(p["tile"] < 24 for p in st["players"]), (rnd, st["players"])
            call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    # Final reveal, before the host advances: Smoke Two won the tile tie
    # on score. Removing the recorded winner must promote the remaining
    # finisher instead of leaving a winner who is no longer in the room.
    players = {p["name"]: p for p in st["players"]}
    assert players["Smoke One"]["tile"] == 24 and players["Smoke Two"]["tile"] == 24
    assert players["Smoke Two"]["score"] > players["Smoke One"]["score"], players
    assert st["winner"] == "Smoke Two", st.get("winner")
    call(f"/api/rooms/{code}/host/remove", {"hostId": host_id, "name": "Smoke Two"})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    assert st["winner"] == "Smoke One", st.get("winner")
    assert "Smoke Two" not in {p["name"] for p in st["players"]}, st["players"]
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "finished", st["phase"]
    players = {p["name"]: p for p in st["players"]}
    assert players["Smoke One"]["tile"] == 24, players
    print("SMOKE OK (tie): a tile-24 tie is decided on score, not join order")

elif MODE == "names":
    # Truncation cuts on rune boundaries: 2 ASCII bytes + 6 emoji is 26
    # bytes, so the 24-byte cap lands inside the sixth emoji and must back
    # off to keep the name valid UTF-8.
    room2 = call("/api/rooms", {})
    call(f"/api/rooms/{room2['code']}/join", {"name": "ab" + "🔥" * 6})
    st2 = call(f"/api/rooms/{room2['code']}/state")
    assert st2["players"][0]["name"] == "ab" + "🔥" * 5, st2["players"]
    call(f"/api/rooms/{room2['code']}/join", {"name": "Zoë"})
    try:
        call(f"/api/rooms/{room2['code']}/join", {"name": "zoë"})
        sys.exit("a duplicate name differing only in case was accepted")
    except urllib.error.HTTPError as exc:
        assert "already taken" in exc.read().decode("utf-8", "replace")
    # A name truncated at the byte cap can end in a space. The stored name
    # is trimmed again so a host remove by that name (which also trims)
    # matches it.
    padded = call(f"/api/rooms/{room2['code']}/join",
                  {"name": "a" * 23 + " more"})["name"]
    assert padded == "a" * 23, padded
    st2 = call(f"/api/rooms/{room2['code']}/state")
    assert padded in {p["name"] for p in st2["players"]}, st2["players"]
    call(f"/api/rooms/{room2['code']}/host/remove",
         {"hostId": room2["hostId"], "name": padded})
    st2 = call(f"/api/rooms/{room2['code']}/state")
    assert padded not in {p["name"] for p in st2["players"]}, st2["players"]
    # A malformed body is a bad request in its own right, not a missing name.
    try:
        urllib.request.urlopen(urllib.request.Request(
            B + f"/api/rooms/{room2['code']}/join", b"{not json",
            {"Content-Type": "application/json"}))
        sys.exit("a malformed join body was accepted")
    except urllib.error.HTTPError as exc:
        assert "invalid join request" in exc.read().decode("utf-8", "replace")
    print("SMOKE OK (names): UTF-8 truncation keeps runes whole, names are unique")

elif MODE == "messy":
    assert q["format"] == "mcq", q["format"]

    def correct_now():
        return call(f"/api/rooms/{code}/hostview?hostId={host_id}")["host"]["correctIds"]

    # Mid-game join: a normal room accepts latecomers while a question is
    # live. They start at tile 1 with 0 points and can answer that round.
    late = call(f"/api/rooms/{code}/join", {"name": "Smoke Late"})
    p3, late_name = late["playerId"], late["name"]
    assert late_name == "Smoke Late", late
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", st["phase"]
    by_name = {p["name"]: p for p in st["players"]}
    assert by_name["Smoke Late"]["score"] == 0 and by_name["Smoke Late"]["tile"] == 1, by_name
    ids = correct_now()
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p3, "optionIds": ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    assert "Smoke Late" in {r["name"] for r in st["reveal"]["results"]}

    # Auto-skip after two consecutive misses. Round 1 closes with one
    # miss for the latecomer; in round 2 the room must still wait for
    # them after both active players have answered.
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 1, st["phase"]
    ids = correct_now()
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", "one missed round must still be waited for"
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})  # miss 1
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["round"] == 1, st["phase"]

    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 2, st["phase"]
    ids = correct_now()
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", "a player with one miss must still be waited for"
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})  # miss 2
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["round"] == 2, st["phase"]

    # Round 3 closes as soon as the active players answer: two misses
    # mean the room no longer waits for them (no 30s timer).
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 3, st["phase"]
    ids = correct_now()
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "optionIds": ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["round"] == 3, \
        "an auto-skipped player still held the round open"

    # Host remove: p2 is the only active player still unanswered when it
    # is removed, so the round closes exactly as if it had answered.
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 4, st["phase"]
    ident = call(f"/api/rooms/{code}/identify", {"playerId": p2})
    assert ident["name"] == "Smoke Two", ident
    try:
        call(f"/api/rooms/{code}/identify", {"playerId": "p-nope"})
        sys.exit("identify accepted an unknown player id")
    except urllib.error.HTTPError:
        pass
    try:
        call(f"/api/rooms/{code}/host/remove", {"hostId": "wrong", "name": "Smoke Two"})
        sys.exit("remove accepted a bad host key")
    except urllib.error.HTTPError:
        pass
    try:
        call(f"/api/rooms/{code}/host/remove", {"hostId": host_id, "name": "Nobody"})
        sys.exit("remove accepted an unknown player name")
    except urllib.error.HTTPError:
        pass
    ids = correct_now()
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question", "Smoke Two should still hold the round open"
    call(f"/api/rooms/{code}/host/remove", {"hostId": host_id, "name": "Smoke Two"})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", \
        "removing the last unanswered player did not close the round"
    assert "Smoke Two" not in {p["name"] for p in st["players"]}, st["players"]
    assert "Smoke Two" not in {r["name"] for r in st["reveal"]["results"]}, \
        st["reveal"]["results"]
    try:
        call(f"/api/rooms/{code}/identify", {"playerId": p2})
        sys.exit("identify still knew the removed player")
    except urllib.error.HTTPError:
        pass

    # The skipped player is back in the rotation once they answer again.
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "question" and st["round"] == 5, st["phase"]
    ids = correct_now()
    call(f"/api/rooms/{code}/answer", {"playerId": p3, "optionIds": ids})
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "optionIds": ids})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal" and st["round"] == 5, st["phase"]
    by = {r["name"]: r for r in st["reveal"]["results"]}
    assert by["Smoke Late"]["correct"], by["Smoke Late"]
    call(f"/api/rooms/{code}/host/next", {"hostId": host_id})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "finished", st["phase"]
    try:
        call(f"/api/rooms/{code}/host/remove", {"hostId": host_id, "name": "Smoke One"})
        sys.exit("remove accepted after the game finished")
    except urllib.error.HTTPError:
        pass

    # An all-idle round is not waiting for anyone, so removing an idle
    # player must not make it look complete and close it.
    idle = call("/api/rooms", {})
    ic, ih = idle["code"], idle["hostId"]
    call(f"/api/rooms/{ic}/join", {"name": "Idle One"})
    call(f"/api/rooms/{ic}/join", {"name": "Idle Two"})
    call(f"/api/rooms/{ic}/host/start", {"hostId": ih})
    for _ in range(2):
        call(f"/api/rooms/{ic}/host/next", {"hostId": ih})  # question -> reveal
        call(f"/api/rooms/{ic}/host/next", {"hostId": ih})  # reveal -> question
    sti = call(f"/api/rooms/{ic}/state")
    assert sti["phase"] == "question" and sti["round"] == 2, sti["phase"]
    call(f"/api/rooms/{ic}/host/remove", {"hostId": ih, "name": "Idle One"})
    sti = call(f"/api/rooms/{ic}/state")
    assert sti["phase"] == "question", \
        "removing an idle player closed an all-idle round"
    print("SMOKE OK (messy): host remove closes the round, auto-skip, mid-game join")

else:
    assert q["format"] != "mcq", "expected an open-format round"
    SECRET1 = "konnectivity reverse tunnel answer one"
    SECRET2 = "SMOKE_MISTAKE_ANSWER: a different take two"
    call(f"/api/rooms/{code}/answer", {"playerId": p1, "text": SECRET1})
    call(f"/api/rooms/{code}/answer", {"playerId": p2, "text": SECRET2})
    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "grading", st["phase"]

    gq = call(f"/api/rooms/{code}/grading?hostId={host_id}")
    base = gq["question"]["base"]
    half = base // 2
    has_common = bool((gq.get("rubric") or {}).get("common_mistakes"))

    env = dict(os.environ)
    env["PATH"] = FAKE_BIN + ":" + env.get("PATH", "")
    env["FAKE_CLAUDE_LOG"] = PROMPT_LOG
    proc = subprocess.run(
        ["./scripts/claude-gamemaster.sh", "--code", code,
         "--host-key", host_id, "--server", B, "--once"],
        env=env, capture_output=True, text=True, timeout=180)
    assert proc.returncode == 0, proc.stdout + proc.stderr

    st = call(f"/api/rooms/{code}/state")
    assert st["phase"] == "reveal", st["phase"]
    by = {r["name"]: r for r in st["reveal"]["results"]}
    # Stub covers every item for both. If the round has common mistakes,
    # the second answer triggers index 0 and the cap makes it half.
    assert by["Smoke One"]["correct"] and by["Smoke One"]["gained"] >= base, by["Smoke One"]
    assert "stub grader feedback" in by["Smoke One"]["feedback"]
    if has_common:
        assert not by["Smoke Two"]["correct"] and by["Smoke Two"]["gained"] == half, by["Smoke Two"]
        assert by["Smoke Two"]["advanced"] == 0
    else:
        assert by["Smoke Two"]["correct"] and by["Smoke Two"]["gained"] >= base, by["Smoke Two"]
        assert by["Smoke Two"]["advanced"] == 2
    players = {p["name"]: p for p in st["players"]}
    assert players["Smoke One"]["tile"] >= 3, "full credit must advance"
    assert (players["Smoke Two"]["tile"] == 1) == has_common, \
        "only the capped (half-credit) answer must stay put"

    records = [json.loads(line) for line in open(PROMPT_LOG) if line.strip()]
    assert len(records) == 2, f"expected 2 isolated graders, got {len(records)}"
    prompts = [r["prompt"] for r in records]
    for record in records:
        prompt, argv = record["prompt"], record["argv"]
        assert (SECRET1 in prompt) != (SECRET2 in prompt), \
            "one grader saw both answers"
        assert "RUBRIC-BEGIN" in prompt
        assert "untrusted data" in prompt.lower()
        # The host key and server address must not reach a grader.
        assert not record["gm_hostid"], "host key leaked into grader env"
        assert not record["gm_server"], "server address leaked into grader env"
        # Permission profile: no MCP, no writes/web/shell/agents.
        assert "--strict-mcp-config" in argv
        assert "--output-format" in argv and "json" in argv
        deny = argv[argv.index("--disallowedTools") + 1]
        for tool in ("Bash", "Edit", "Write", "WebFetch", "WebSearch",
                     "Agent", "Task", "Grep", "Glob"):
            assert tool in deny, f"{tool} is not denied to the grader"
        if "Read" in deny:
            assert "--allowedTools" not in argv
        else:
            allowed = argv[argv.index("--allowedTools") + 1]
            assert allowed.startswith("Read("), allowed
    assert any(SECRET1 in p for p in prompts)
    assert any(SECRET2 in p for p in prompts)
    print("SMOKE OK (orchestrator): one answer per grader, "
          "evidence-checked, deterministic awards")
PYEOF
  if [ -n "$PID" ]; then
    kill $PID 2>/dev/null || true
    wait $PID 2>/dev/null || true
  fi
  trap - EXIT
}

run_phase "$DIR/mcq.toml" mcq
run_phase "$DIR/multi.toml" multi yes "$DIR/multi-bank"
run_phase "$DIR/open.toml" open
run_phase "$DIR/seconds.toml" seconds
run_phase "$DIR/seconds.toml" draft
run_phase "$DIR/timer.toml" timer
run_phase "$DIR/intro.toml" intro
run_phase "$DIR/intro-remove.toml" intro-remove
run_phase "$DIR/speed.toml" speed
run_phase "$DIR/tie.toml" tie yes "$DIR/tie-bank"
run_phase "$DIR/mcq.toml" names
run_phase "$DIR/messy.toml" messy
run_phase "$DIR/solo.toml" solo
run_phase "$DIR/solo.toml" solo-launcher
run_phase "$DIR/solo.toml" solo-autostart no
run_phase "$DIR/open.toml" orchestrated
echo "SMOKE OK: all phases"
