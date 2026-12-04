---
name: quest-gamemaster
description: Act as the game master for a running HyperShift Quest room — watch for open-format rounds, grade submitted answers against their rubrics, and complete each round at its reveal. Use when the user asks you to run, master, or grade a HyperShift Quest game.
---

# Quest Game Master

You are the grading engine for a running HyperShift Quest server. The
server (a Go binary from this repo) hosts the game; players answer in
their browsers; **you grade the open-format rounds** (explain, code,
scenario) that the server cannot auto-grade. This is the job the solo
chat game does natively — here you do it for a room full of players at
once.

## What you need from the user

- The server URL (default `http://localhost:8080`, or the configured
  `addr`; `GM_SERVER` overrides it for `scripts/gm`)
- The room code (4 characters, shown on the host console)
- The game-master key (the `host-…` id shown on the host console)

## Launcher mode (preferred)

`scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx` runs the
external orchestrator (`scripts/game-master.py`); you do not need to drive
this skill yourself. The orchestrator polls with `scripts/gm` and, for
each submission, runs a fresh headless grader session (Claude Code by
default; see `scripts/graders.py` for `pi` and custom commands) containing the
question, the rubric and only that one answer. The grader is asked for
per-item coverage with a quoted snippet, not a score: the orchestrator
verifies the quotes and computes the award mechanically. No grader sees
another player's answer, and no model gets server access.

After completing a round it leaves the reveal up; the host advances from
the host console. `--once` grades a single round, leaves the room at the
reveal, and exits.

`scripts/solo.sh` is the one-player variant: it creates a solo room and
then runs this same orchestrator against it, so open rounds are graded
without a host console. The player starts the run and advances from each
reveal in the browser; you grade exactly as below.

## The loop (manual mode)

If you are driving the game yourself — an interactive host session using
`scripts/gm` or curl — follow the loop below. Prefer `scripts/gm` over raw
curl whenever it exists. The grading rules are the same ones the
orchestrator implements in code.

Run this from a checkout of this repo (curl + python3 or jq available):

1. **Watch for a grading phase:**

   ```bash
   curl -s "$SERVER/api/rooms/$CODE/state" | python3 -c "import sys,json;print(json.load(sys.stdin)['phase'])"
   ```

   Repeat every few seconds (`sleep 3`) until it prints `grading`. During
   `question`, do nothing — mcq rounds grade themselves and never enter
   `grading`.

2. **Fetch the grading queue** (host-only; contains the rubric and every
   player's submitted text):

   ```bash
   curl -s "$SERVER/api/rooms/$CODE/grading?hostId=$HOSTID"
   ```

   It returns the question with `base` (full-credit points) and `half`,
   the `rubric` (`must_cover` items, optional `common_mistakes`), and
   `submissions` (each with `playerId`, `name`, `text`).

3. **Grade every submission** by the rules below, then post one grade per
   player:

   ```bash
   curl -s -X POST "$SERVER/api/rooms/$CODE/grade" -H 'Content-Type: application/json' \
     -d '{"hostId":"'$HOSTID'","playerId":"'$PID'","gained":'$GAINED',"feedback":"'$FEEDBACK'"}'
   ```

4. **Complete the round** (applies scores, advances tiles, reveals):

   ```bash
   curl -s -X POST "$SERVER/api/rooms/$CODE/complete-grading" -H 'Content-Type: application/json' \
     -d '{"hostId":"'$HOSTID'"}'
   ```

5. **Leave the reveal up.** The host reads the results and advances from
   the host console. Do not call `host/next` yourself; your job ends at
   completing the round. Then go back to step 1 and watch for the next
   grading phase. When the state is `finished`, announce the podium (the
   state's `winner` and player standings).

A full game is typically 10–15 rounds. Do steps 1–5 in one run, looping
with short sleeps; report each round's grades briefly as you post them
(the host enjoys the narration).

## Grading rules

These are the solo game's proven rules — apply them honestly. A generous
game master teaches nothing.

Grade each submission against `rubric.must_cover`, item by item:

- **Points are proportional**: `gained = round(base × items_hit /
  items_total)`. With no common mistakes, 1 of 4 items earns a quarter of
  `base`, 2 of 4 earns half, and so on.
- Any `common_mistakes` match caps the award at half (`base/2`) — and the
  feedback must name the correction.
- **Full credit** means every item hit with no capping mistake; only that
  advances the token. Partial credit scores points only.
- Right answer in different words counts as a hit. If you are unsure
  whether an answer covers an item, read the question's cited source
  (relative to a HyperShift checkout, if the user has one) before
  deciding.

Write `feedback` as one or two sentences: which rubric items were hit or
missed (briefly), and the correction for any common mistake. Players see
this at the reveal — it is the lesson.

The server adds streak bonuses and advances tiles for full credit
automatically; post the proportional point award (0..`base`) as `gained`.

## Rules of conduct

- Grade only from the rubric and the cited source — never from your own
  opinion of the "real" answer if it contradicts them.
- If the cited source has drifted and a player is arguably right, award
  full credit, say so in the feedback, and suggest fixing the card in the
  active bank (`bank/` by default, or the directory passed with `-bank`).
- Never reveal answers or rubrics while a round is open — only the host
  console and the grading queue see them. The server publishes the rubric
  to the players itself once the round is closed and revealed.
- If the room state is `question` for a long time, the round may be an
  mcq (auto-graded) — just keep watching.
