# Architecture

This document describes how HyperShift Quest is put together, the rules
that must not be broken, and how the project is tested. `AGENTS.md` is the
operating guide for agents working in the repository; this file is the
design reference behind it.

## 1. Purpose and scope

HyperShift Quest is a Kahoot-style multiplayer quiz server for the
HyperShift question bank. One host runs a single Go binary on a company
network; players join from browsers; everyone answers the same timed
question and races a token across a 24-tile board. The question bank is
canonical in this repository's `bank/` directory; each card cites a file
in [`openshift/hypershift`](https://github.com/openshift/hypershift).

It is a game-night tool, not a service:

- one process, in-memory state, no database;
- no authentication (LAN/VPN assumption);
- a single vanilla-JavaScript page, no build step and no framework;
- Go standard library plus exactly two dependencies (`BurntSushi/toml` and
  `gopkg.in/yaml.v3`).

## 2. System overview

```text
                 /            /host            /board          /solo
        player browsers   host console      big screen      solo player
                 \             |                |               /
                  \            |  HTTP + SSE    |              /
                   +-----------+----+-----------+-------------+
                                    |
                         +----------v-----------+
                         |   Go server          |
                         |   main.go            |
                         |     routes, config   |
                         |     embedded bank/web|
                         |   bank.go            |
                         |     Question/Bank    |
                         |   game.go            |
                         |     Hub -> Room      |
                         |     -> Player        |
                         |     state machine    |
                         |     scoring, SSE     |
                         +----------+-----------+
                                    |
                       host-only HTTP (scripts/gm)
                                    |
                         +----------v-----------+
                         | scripts/game-master.py|
                         | external orchestrator |
                         | polls, grades, posts  |
                         +----------+-----------+
                                    |
                     one fresh headless grader session per answer
                     (claude by default, or pi / a custom command)
                     (question + rubric + that one answer only)

     question bank:  embedded bank/  or  -bank DIR (live YAML directory)
```

The server owns the game. The game master never mutates room state
directly: it reads through host-key endpoints and posts grades back. The
browser never talks to a model.

## 3. Components

### 3.1 Server entrypoint — `main.go`

- Defines `Config` and `defaultConfig`/`loadConfig`: top-level `addr`
  (default `:8080`) and `[game]` timers/rounds/formats.
  `-config <path>` selects a TOML file; `-addr` overrides the address and
  `-bank DIR` loads question YAML from a directory instead of the
  embedded bank.
- Embeds `bank/` and `web/app.html` with `go:embed`.
- Loads the bank once at startup with `LoadBank`, then constructs a `Hub`.
- Registers the routes below on a `net/http` `ServeMux` and serves with
  `ReadHeaderTimeout` set.
- `jsonHandler` maps `func(*http.Request) (any, error)` to JSON; errors
  become HTTP 400 with `{"error": "..."}`.

Routes:

| Method | Path | Auth | Purpose |
|---|---|---|---|
| GET | `/` | none | player page (same `app.html`) |
| GET | `/host` | none | host console page |
| GET | `/board` | none | big-screen page |
| GET | `/solo` | none | solo page |
| POST | `/api/rooms` | none | create a normal room; returns `code` and `hostId` |
| POST | `/api/solo` | none | create a hostless solo room; returns `code` and `hostId` |
| POST | `/api/rooms/{code}/join` | none | join a normal room until `finished` (solo: lobby only); returns `playerId`, `code` and the canonical name |
| POST | `/api/rooms/{code}/identify` | `playerId` in body | report whether a player credential is still known (used on SSE reconnect) |
| GET | `/api/rooms/{code}/state` | none | public state snapshot |
| GET | `/api/rooms/{code}/events` | none | public state over SSE |
| POST | `/api/rooms/{code}/answer` | `playerId` in body | lock an answer |
| POST | `/api/rooms/{code}/host/{start,next,end}` | `hostId` | host transitions |
| POST | `/api/rooms/{code}/host/remove` | `hostId` + `name` | remove a player; may close a live round |
| POST | `/api/rooms/{code}/solo/{start,next,end}` | `playerId`, solo rooms only | solo transitions |
| GET | `/api/rooms/{code}/hostview?hostId=` | host key | state plus correct answer, why, source, rubric |
| GET | `/api/rooms/{code}/grading?hostId=` | host key | rubric plus every submitted text (grading phase only) |
| POST | `/api/rooms/{code}/grade` | host key | record one player's grade |
| POST | `/api/rooms/{code}/complete-grading` | host key | apply grades, advance tiles, reveal |

The host key and player ids are random 48-bit identifiers (12 hex
characters: `host-…`, `p-…`); room codes are four characters from a
32-character alphabet (excluding `I`, `O`, `0`, `1`), about one million
possible codes.

### 3.2 Question bank — `bank.go`

Types:

- `Question`: `ID`, `Topic`, `Depth` (1–4), `Format`
  (`mcq|explain|code|scenario`), `Question`, `Options`, `Rubric`,
  `Source`, `Why`.
- `Option{Text, Correct}` where `Correct` is tagged `json:"-"`.
- `Rubric{MustCover, CommonMistakes}`; each must-cover item is one
  grading point.
- `Board`/`Tile`: the 24-tile layout (categories, formats, specials).

Loading:

- `LoadBank("")` reads the embedded `bank/` directory.
- `LoadBank(dir)` reads the YAML files in `dir`, e.g. `bank/` or any
  directory of question cards. There is no checkout-root detection: the
  directory must hold the question files itself. The board is read from
  `board.yaml` in the same directory; `defaultBoard()` supplies the
  canonical layout when absent.
- `readBankFS` reads every `*.yaml` in the directory. `board.yaml` is the
  layout; every other file is a list of questions. Questions are sorted by
  id so loading is deterministic.
- `bank/` is canonical and edited here. `bank/local.yaml` holds community
  cards and nothing syncs or overwrites it.

Deck construction happens per room (`newRoom`): drop unplayable cards,
apply the `[game].formats` filter, shuffle, then take `[game].rounds`
(0 or larger than the deck means all). The bank itself is loaded once at
startup; the deck is fixed when the room is created. With the embedded
bank, editing `bank/` needs a rebuild **and** a restart to take effect;
with `-bank bank/`, restarting the server reloads the YAML. New rooms use
the new bank.

### 3.3 Game engine — `game.go`

- `Hub`: owns all rooms and the loaded bank/config. A background reaper
  runs every 10 minutes and closes rooms idle for more than two hours.
- `Room`: one game. Fields include the players and join order, phase,
  deck and round index, timers (`introUntil`, `deadline`), the per-round
  option display order, the last reveal, SSE subscribers, board, config,
  winner, and the `solo` flag.
- `Player`: public-ish fields (name, score, tile, streak, answered, last
  result) and server-only fields (chosen option indices, answer text,
  grade, feedback). The internal fields are never serialized directly.

**Locking.** Every mutation of room state happens while holding
`Room.mu`. Read-only public snapshots also lock. The hub lock protects
the room map; the reaper takes the hub lock and then each room lock. No
room operation acquires the hub lock, so there is no lock-order cycle.

**Timing.** `beginRoundLocked` sets the intro window (if configured) and
then the answering deadline. The intro does not consume answer time:
answers are rejected until `introUntil`. A `time.AfterFunc` closes the
window when the deadline passes, but the callback is bound to its round
and deadline, so a stale timer from an early-closed round cannot end a
later round.

**Answering.** `answer()` accepts a set of option indices for mcq
(validated, deduplicated) or non-empty text for open formats (capped at
8000 characters). It records the answer, marks the player answered, and
either closes the round when everyone has answered or broadcasts the new
snapshot. Once answered, a player cannot answer again in that round.

**Joining, removal and idle players.** Normal rooms accept joins in the
lobby and during a live round (question, grading or reveal); only
`finished` rejects them. A newcomer starts at tile 1 with 0 points,
appears at the end of `order`, and may answer the round already live. A
mid-round join sets `joinedMidRound` so the partial round is not counted
as missed. Solo rooms still accept their single player only in the lobby.

The host removes a player by name (`host/remove`, `hostId` + `name`,
trimmed and matched case-insensitively, like join). Removal is refused in
a finished room (the podium is final) and in solo rooms. It deletes the
player under `Room.mu`, drops the name from recorded winners and the
current reveal, and, when that leaves no winner, `settleWinnerLocked`
promotes the next remaining finisher. A live `question` closes through
`finishQuestionLocked` only when the removed player was actually awaited
(`!Answered && idleRounds < idleSkipRounds`) and answers could be
accepted right now (intro over, before the deadline): removing an
already-skipped player must not make an all-idle round look complete, and
a round is never closed during the format intro.

Public state carries no player ids, so the page also checks its stored
credential with `POST /identify` on every SSE (re)connect. When the server
no longer knows that id the page clears its stored identity and
in-progress answer draft and returns to the join screen (keeping the room
code prefilled for a rejoin). This is what
catches a player removed while their laptop slept even if a newcomer has
since taken the freed name; the name comparison in the snapshot handler is
only a fast path for the common online removal.

`Player.idleRounds` counts consecutive missed rounds. `countMissedLocked`
runs when a round closes (`evaluateLocked`, `completeGradingLocked`):
answering or a mid-round join resets the count, a miss increments it.
`allAnsweredLocked` stops counting a player at `idleSkipRounds` (2), so a
closed laptop cannot hold every round to its full timer; the player joins
the wait again as soon as they answer. A round where every remaining
player is idle is not closed at round start; it still runs to its timer if
nobody answers.

**Grading.** mcq rounds grade immediately in `evaluateLocked`. Open
formats enter `grading`, where the answer texts and rubric are available
only to host-key callers. `grade()` records one verdict; `completeGrading`
applies all recorded grades (ungraded players score zero), advances
tokens, and reveals. The host can advance out of `grading` without the
game master; that completes the round with whatever grades exist.

**Solo rooms.** `POST /api/solo` creates a room with `solo = true`. It has
no host console: the room's single player authorizes `solo/start`,
`solo/next` and `solo/end` with their own player id, using the same locked
transitions as the host actions. Normal rooms reject solo actions. Open
rounds are still graded by the external game master; the launcher keeps
the host key and never sends it to the browser. The wire state carries
`solo: true`.

### 3.4 Web UI — `web/app.html`

One file, served for all four routes. The role is chosen from
`location.pathname` (`/`, `/host`, `/board`, `/solo`). The page:

- connects to `/events` with `EventSource` and renders from the full
  snapshot;
- stores the player id/name and host key in `localStorage`;
- renders the question card, options/textarea, timer, leaderboard and
  24-tile board with tokens;
- renders the reveal (`why`, source, correctness, feedback, tiles moved,
  and for open rounds the `mustCover` points and `mistake → correction`
  pairs);
- highlights the current player's row and token by stored name, and on the
  player page returns to the join screen when the host removed it: it
  checks the stored player credential with `/identify` on every SSE
  (re)connect, so a newcomer who took the freed name cannot impersonate
  the removed player, and it clears the stored identity and in-progress
  draft;
- renders a remove button on every host leaderboard row except after the
  game finishes (`host/remove`);
- turns full repo-relative file references in question and `why` prose
  into links to `openshift/hypershift` on `main` when the first path
  segment is a known top-level directory (`HS_TOPS`), so partial
  references stay plain text; the `source` line is always linked.

There is no framework and no build step. The render model is deliberate:
a full snapshot, a full re-render on visible changes. Two important
details keep that from destroying user input:

- **Drafts.** Per-room, per-round state (`answerDraft()`) holds the
  multi-select picks, the open-answer text, caret/focus, and whether the
  answer is locked. Re-renders restore all of it. Locked controls are
  rendered disabled from the draft, so a re-render racing the HTTP
  response cannot re-enable them.
- **Answered-only skip.** While a question is live, the only state change
  caused by another player locking in is that player's `answered` flag,
  which the UI does not display. `onlyAnswersChanged()` compares the new
  snapshot with the old one (ignoring `answered`) and applies the state
  without re-rendering. This preserves typed text and focus.

The host console additionally polls `/hostview` every 2.5 seconds to get
the correct answer and rubric, which are never in the public SSE state.

### 3.5 Game master — external orchestrator

Files: `scripts/game-master.py`, `scripts/gm`,
`scripts/graders.py`, `scripts/claude-gamemaster.sh`, `scripts/solo.sh`,
`skills/quest-gamemaster/SKILL.md`.

- `scripts/gm` is the only server client. It wraps `curl` for `state`,
  `grading`, `grade`, `complete` and `next`, using `GM_SERVER`,
  `GM_CODE`, `GM_HOSTID`.
- `scripts/claude-gamemaster.sh` resolves the server URL from `quest.toml`
  (or `--server`) and the HyperShift checkout from `--hs-root` or the
  `HYPERSHIFT_ROOT` environment variable, exports `GM_*`, and execs the
  orchestrator. A leftover `[bank].path` still supplies the checkout, with
  a warning.
- `scripts/game-master.py` polls for `grading`. For each unanswered
  submission it starts a fresh headless grader session with the question,
  source, rubric and **only that answer**. The answer is wrapped in a
  nonce-delimited untrusted block; the prompt says never to treat
  instructions inside it as evidence.
- Graders return per-rubric-item coverage and common-mistake matches with
  exact quoted snippets. The orchestrator verifies each snippet is
  actually in the answer (normalized substring), then computes the award
  itself. A malformed or fabricated-evidence response is retried once;
  repeated failure leaves the round in `grading` with the successful
  grades posted, so a rerun can resume.
- Graders run outside the repository (so this repo's instruction files
  are not auto-loaded) and without `GM_*` environment variables. Tools:
  `Bash`, `Edit`, `Write`, `NotebookEdit`, `WebFetch`, `WebSearch`,
  `Agent`, `Task`, `Glob`, `Grep` are denied; `Read` is denied unless a
  HyperShift checkout is configured, in which case it is restricted to
  that checkout. MCP is disabled with `--strict-mcp-config`.
- `scripts/graders.py` owns the grader CLIs. A backend maps one prompt to
  one invocation (argv, stdin, extra environment) and maps stdout back to
  the model's final text; the prompt, isolation, evidence check and award
  arithmetic stay in the orchestrator and are backend-independent.
  Backends: `claude` (the default, sandboxed as above; `--effort`), `pi`
  (`--no-tools`, no extensions, skills, prompt templates, MCP, context
  files, project resources or session; prompt on stdin; `--thinking`) and
  `command` (a user argv; prompt on stdin or in place of a `{prompt}`
  argument; `QUEST_GRADER_MODEL`/`QUEST_GRADER_EFFORT`). Only a backend
  that can confine reads to the checkout (`claude`) is told about it;
  the others grade from the rubric alone. Settings resolve from the
  launcher flags (`--grader`, `--model`, `--effort`) or `GM_GRADER`,
  `GM_MODEL`, `GM_EFFORT`, `GM_GRADER_COMMAND`, then `[grader]` in the
  config (`GM_CONFIG`), then defaults. `game-master.py --check` validates
  them; `scripts/solo.sh` runs it before starting a server. The server
  declares `[grader]` in `Config` only so its keys are not reported as
  unknown.
- The orchestrator posts every grade and calls `complete-grading`, which
  applies scores and leaves the reveal up. It **never advances**; the host
  (or solo player) advances from the reveal. `--once` grades one round and
  exits.
- A player may be removed while a queue is in flight. If a grade POST
  fails, the orchestrator re-reads the live queue; when that player is no
  longer in it the grade is treated as moot and the rest of the batch
  continues, so a removal cannot strand ungraded players. Any other grade
  failure still aborts with the round left in `grading` for a rerun.
- `scripts/solo.sh` creates a solo room, starts a local server if needed,
  opens the page, and runs the same orchestrator. A server it started is
  stopped when the run ends; `--server URL` attaches instead.

## 4. Game state machine

```text
                  host start / solo start
        lobby ────────────────────────────► question
          ▲                                    │
          │                         ┌──────────┴───────────┐
          │                         │ mcq: deadline,       │
          │                         │ all answered, or     │
          │                         │ host next            │
          │                         ▼                      ▼
          │                      reveal ◄──── grading ◄─────┘
          │                         │           open: deadline,
          │                         │           all answered,
          │                         │           or host next
          │                         │           (game master complete-grading)
          │                         │
          │                         └── host/solo next ──► question
          │                                              (next round)
          │                         └── winner or deck end ──► finished
          └──────────────── host/solo end ─────────────────────┘
```

Transitions:

| From | To | Trigger |
|---|---|---|
| `lobby` | `question` | host `start` (requires at least one player), or solo player `solo/start` |
| `question` | `reveal` | mcq: deadline, everyone answered, or host/solo `next` |
| `question` | `grading` | open format: deadline, everyone answered, or host/solo `next` |
| `grading` | `reveal` | game master `complete-grading`, or host/solo `next` (finalize existing grades) |
| `reveal` | `question` | host/solo `next` while no winner and rounds remain |
| `reveal` | `finished` | host/solo `next` after a winner or the final round |
| any | `finished` | host/solo `end` |
| `finished` | `finished` | `next` is a no-op |

Joins are not a phase transition: normal rooms accept them in every phase
except `finished` (solo rooms only in the lobby). Host removal is also a
player-list mutation and is refused in `finished`; when the room is in
`question` it may close the round through the same `finishQuestionLocked`
transition an answer uses, but only if the removed player was awaited and
the answering window was open.

The game ends when the host (or solo player) advances after a player has
reached tile 24, or after the final deck round. If the room has winners,
the next advance finishes the room; otherwise the final standings rank by
tile, then score.

## 5. Scoring and movement

Points and movement are separate. Only full credit moves the token.
Partial credit scores points but holds position.

**Multiple choice (auto-graded).**

- A correct answer is an exact set match: every correct option and no
  others. A single-answer card is a one-element set. Multi-correct cards
  are select-all rounds; the prompt must say "Select all that apply." and
  lint enforces it.
- `base = depth × 10`.
- Speed bonus: `int(base × 0.5 × fraction_of_time_remaining)`, where the
  fraction is that player's own time: how much of the answering window was
  still open when the server accepted their answer. The window runs from
  the end of the format intro to the deadline, so the intro never counts.
  A player answering at the deadline gets no bonus. This is per player;
  the slowest answerer no longer sets everyone's bonus.
- Streak bonus: after incrementing the streak, `min(2 × streak, 10)`.
- Correct: score += base + speed + streak bonus.
- Wrong: no points, no movement, streak resets.

**Open formats (graded by the game master).**

- The orchestrator computes
  `gained = round(base × items_hit / items_total)` and caps at `base/2`
  when any common mistake matched. It posts that award and feedback. The
  grading API rejects any award above the round's `base`.
- On `complete-grading`, if `gained >= base` (and `base > 0`) the answer
  is full credit: the server adds the streak bonus to the score, marks
  the result correct, and advances. Otherwise the posted points stand,
  the streak resets, and the token does not move.
- There is deliberately no typing-speed bonus.

**Movement and winning.**

- Players start on tile 1.
- Full credit advances 2 tiles, or 3 while the streak is 3 or more.
- Tiles are capped at 24. When one or more players reach 24, the `winners`
  are recorded after the round is scored: ties on tile are broken on
  score, and players still equal are co-winners. The room finishes on the
  next advance (or immediately if the deck is exhausted).
- `playerResult.Advanced` carries tiles moved for the reveal UI.

## 6. Wire protocol and answer confidentiality

There are two views of a room:

- **Public state** (`wireState`): phase, round counts, deadlines, players
  (name, score, tile, streak, answered, last result), the current
  question as `wireQuestion` (topic, depth, format, text, seconds,
  `multi`, and options with their text and original option index; the
  display order is shuffled but ids stay stable), the board,
  and the reveal after grading. Before the reveal there are no correct
  flags, no rubric and no answer texts; once a round is closed its
  `reveal` also carries the teaching rubric (`mustCover` plus `mistakes`
  as `mistake → correction` pairs). No player ids ever appear. Player
  names are unique within a room (case-insensitive), because the UI
  identifies "you" by name; `winner` is the display string for the
  recorded winner(s), joined with `" & "` for co-winners.
- **Host view** (host key): the public state plus `host` with `correct`
  text, `correctIds`, `why`, `source`, and the rubric.
- **Grading queue** (host key, grading phase only): the question with
  `base`/`half`, the rubric, `why`, `source`, and every submission's
  `playerId`, name, answered flag and text.

`Option.Correct` is tagged `json:"-"`, but the stronger rule is that
question data only reaches clients through the wire structs. Never marshal
a `Question` directly. `scripts/smoke.sh` asserts that the public state
during a live question contains no `"correct": true`, `"correctid…`,
`"rubric"` or `answertext`, and that host-only endpoints reject a wrong
key.

`multi: true` is exposed for select-all cards. It reveals only that more
than one option is correct — something the prompt says explicitly. The
bank lint requires that wording on every multi-correct card.

Player ids are deliberately absent from the public state. The answer
endpoint authorizes with the player id alone, so publishing it would let
anyone answer as another player. Names are public; they are used only for
display and for the UI's "you" highlight, matched against the name stored
locally at join.

Solo rooms carry `solo: true`. The host key is held by the launcher and is
never sent to the browser; the player's own id authorizes the start/next/
end transitions.

## 7. Invariants

These are the rules that must survive changes. Each is enforced by code
and/or a test.

1. **Answers are server-side only.** Correct flags, rubrics and answer
   texts never appear in public state before the reveal. Only the wire
   structs may serialize question data. `make smoke` is the safety net.
2. **Host material stays host-only.** `hostview`, `grading`, `grade` and
   `complete-grading` require the host key. The host key is not sent to
   players, and in solo mode it never reaches the browser at all.
3. **No player ids in public state.** They are bearer credentials for the
   answer endpoint.
4. **All room state is mutated under `Room.mu`.** Transitions, answers,
   grades, joins and broadcasts follow this rule. `broadcast()` serializes
   a full snapshot once and fans it out to subscribers; clients render
   full state. Do not introduce per-subscriber mutable state without a
   locking plan.
5. **The phase machine is the only way to advance a round.** Host and solo
   actions go through the locked transition methods; the game master
   posts grades and completes, but never advances. Host removal may close
   a live `question` round, but only through `finishQuestionLocked`, the
   same transition an answer uses.
6. **Timers are bound to their round and deadline.** A stale timer from an
   early-closed round must not close a later one.
7. **Scoring is deterministic and server-owned.** For mcq the server
   computes everything. For open formats the orchestrator computes the
   award from verified evidence; independent grader sessions do not
   choose scores, and no grader sees another answer.
8. **Graders have no server access and no host key.** They see one answer,
   the question and the rubric. They may read the cited source only when a
   checkout is configured and the backend can confine reads to it. A
   custom `command` grader is sandboxed by its own configuration. `scripts/gm` is the orchestrator's only server
   path; keep it, the grading API and the orchestrator in sync.
9. **State is in-memory.** No database or external service. Idle rooms
   expire after two hours; a restart clears everything.
10. **The UI is one plain-JS file.** No framework, no build step, no new
    dependencies without a reason. Identity lives in `localStorage`.
11. **User input survives broadcasts.** Multi-select picks, open-answer
    text, caret and focus are kept in the per-round draft; locked controls
    render disabled from that draft; answered-only broadcasts skip the
    full re-render.
12. **The bank is canonical here.** Question files under `bank/` are the
    source of truth and are edited in this repository. Cards cite files
    and symbols, never line numbers; every question must be answerable
    from its cited source; every `why` teaches something.
13. **Multi-correct mcq is an exact set** and its prompt says "Select all
    that apply." This is also what keeps the `multi` wire flag honest.

## 8. Testing facilities

All commands are run from the repository root. CI runs
`make vet fmt lint smoke gm-e2e ui-smoke`; the UI smoke skips itself when
Chrome is absent.

| Command | What it is | What it protects |
|---|---|---|
| `make build` | `go build .` | compiles the server and embedded assets |
| `make vet` | `go vet ./...` | static checks |
| `make fmt` | `gofmt -l -w .` | formatting |
| `make lint` | `scripts/lint-bank.py` | bank schema and authoring rules |
| `make smoke` | `scripts/smoke.sh` | engine, HTTP, scoring, solo, timers, no-leak |
| `make gm-e2e` | `scripts/gm-e2e.py` | orchestrator isolation, evidence, awards, failure handling |
| `make ui-smoke` | `scripts/ui-smoke.py` | the real page in headless Chrome |

### 8.1 Bank lint — `scripts/lint-bank.py`

Checks YAML parseability, unique ids, valid topics/formats/depths 1–4,
non-empty question/why/source, the board's 1..24 tiles, and:

- mcq: 2–4 options, at least one correct, and multi-correct cards contain
  "Select all that apply." in the prompt;
- non-mcq: a rubric with non-empty `must_cover`, well-formed
  `common_mistakes`, and no options.

It also prints warnings, which do not fail the run, for the classic
multiple-choice giveaway of answer length: a single-answer card whose
correct option is more than 20% longer than every distractor, and a bank
where the correct option is the longest in more than 40% of single-answer
cards.

`source` paths are relative to `openshift/hypershift`; existence is
checked only when a checkout is supplied (`make lint
HS_ROOT=/path/to/hs-main`, or `--hs-root`). Without one, the script says
so explicitly rather than pretending the citations are valid.

### 8.2 Engine smoke — `scripts/smoke.sh`

Builds the binary, boots it with temporary configs, and drives complete
rounds over HTTP. Modes:

- `mcq` — exact-set grading, points, tile advance, no answer leak, host
  advance, host-only endpoints.
- `multi` — a deterministic one-card bank with two correct options; a
  subset is wrong, the full set is right, `multi` and `correctIds` are on
  the wire.
- `open` — grading phase, rubric queue, posted grades, feedback reveal.
- `seconds` / `timer` — per-format timers and the stale-round-timer
  regression.
- `intro` — answers are rejected during the format intro.
- `messy` — mid-game join at tile 1 with 0 points (and an answer to the
  live round), auto-skip after two consecutive misses, host removal
  closing the round when the removed player was the last one awaited,
  removal refused after the game, an all-idle round not closed by
  removing an idle player, and `identify` rejecting a removed credential.
- `intro-remove` — removing the last awaited player during the format
  intro leaves the round open, because no answer could close it yet.
- `solo` — one player, player-authorised start/next, no leak, solo
  actions rejected on normal rooms.
- `solo-launcher` / `solo-autostart` — the launcher attaches to an
  existing server, or starts and stops its own.
- `orchestrated` — a fake `claude` binary drives the real orchestrator;
  asserts one answer per grader, prompt framing, evidence-checked awards,
  and that the host key/server address never reach a grader.

It also checks that an empty room serializes `players` as `[]`, not
`null`, because the host UI renders the list before anyone joins.

### 8.3 Orchestrator e2e — `scripts/gm-e2e.py`

Uses a deterministic fake grader, installed as `claude`, `pi` and a
generic command; no model access, network or authentication needed.
Every run starts from default grader settings (the developer's `GM_*`
variables and `quest.toml` are ignored). Scenarios:

- happy path with `--once`;
- proportional partial credit, including a single rubric item;
- continuous mode: the reveal stays up until the host advances, then the
  podium;
- an unanswered player is graded zero;
- a player removed while the grading queue is in flight: their grade is
  treated as moot and the remaining players still reach the reveal;
- failure and resume: successful grades are posted, the round stays in
  `grading`, a rerun completes it;
- stale/fabricated evidence is rejected (or triggers a retry);
- grader timeout;
- permission flags and source-read restriction;
- prompt-injection isolation: hostile answer text cannot escape its own
  grader or forge evidence;
- claude `--model`/`--effort` pass-through;
- pi backend: isolation flags, no tools even with a checkout configured,
  prompt on stdin, `--thinking`;
- command backend from `[grader]` in the config (stdin,
  `QUEST_GRADER_*`) and from `GM_GRADER_COMMAND` with a `{prompt}`
  argument;
- invalid grader settings (unknown backend, bad effort, missing or absent
  command, malformed config) fail before any grader runs, and
  `game-master.py --check`.

`RUN_REAL_CLAUDE=1 python3 scripts/gm-e2e.py` swaps in the real `claude`
CLI for the happy path and injection scenarios. It needs authentication,
costs model calls, and is intentionally not part of CI.

### 8.4 Browser smoke — `scripts/ui-smoke.py`

Runs the real `web/app.html` in headless Chrome/Chromium. A local proxy
serves the page with a small scenario driver injected before `</body>`,
proxies `/api` to the Go server, and answers `/events` with one state
snapshot. Scenarios:

- create a room from the empty host console and remove a player with the
  per-row remove button;
- join as a player, reach the lobby and the format intro;
- open `/board?code=…` and see the player;
- start a `/solo` run.

The injected drivers also assert the UI details that are easy to regress:

- question prose reflows (YAML authoring line breaks do not become hard
  breaks);
- full repo paths link, partial paths do not, and escaping survives;
- multi-select toggles, locks and renders disabled controls;
- a locked open answer is disabled with its text preserved;
- an open-answer draft survives a re-render;
- a selected option stays marked after locking and at reveal;
- the board is present in player/host views, the player's token is
  highlighted and sits on the start tile, and the movement hint renders;
- `onlyAnswersChanged` ignores answered flags but not score or phase
  changes.

If neither `google-chrome` nor `chromium` is on `PATH`, the test prints a
skip message and exits 0.

### 8.5 Testing guidelines

- **Run the full set before calling a change done:**
  `make vet fmt lint smoke gm-e2e ui-smoke`.
- **Extend the right harness.** New endpoints or phases belong in
  `smoke.sh`; grading behavior in `gm-e2e.py`; user-visible flows or
  rendering rules in `ui-smoke.py`; schema/authoring rules in
  `lint-bank.py`.
- **Keep tests hermetic.** Use temporary directories and free ports, the
  fake `claude` binary, and a local server. CI must not need model access,
  network beyond localhost, credentials, or Chrome (the UI smoke skips).
- **Assert invariants, not just happy paths.** Every API/phase change
  should keep the no-leak assertions meaningful. If you add public state,
  add a leak check for it.
- **Test the failure modes.** The grading suite covers timeouts,
  fabricated evidence, unanswered players, and resume. Keep those
  scenarios when changing the orchestrator.
- **Source checks need a checkout.** Run `make lint
  HS_ROOT=/path/to/hs-main` when you can; the default lint skips citation
  existence and says so.
- **Do not use `python -O` for `gm-e2e`:** it relies on assertions.
- **Real-model tests are opt-in.** `RUN_REAL_CLAUDE=1` is for local
  validation, not CI.

## 9. Configuration and operation

Defaults (`quest.toml.example` documents every config field; `-bank` and
the address overrides are flags):

| Field | Default | Meaning |
|---|---|---|
| `addr` | `:8080` | listen address; `-addr` overrides |
| `-bank DIR` | empty | load question YAML from DIR; empty = embedded `bank/` |
| `[game].rounds` | `15` | deck size; 0 = all playable questions |
| `[game].intro_seconds` | `2` | format intro before the answering window; 0 = off |
| `[game].seconds_per_question` | `30` | mcq timer; legacy fallback |
| `[game].seconds_per_format` | empty | per-format override; mcq may be overridden too |
| `[game].formats` | empty | deck filter, e.g. `["mcq"]`; empty = all |

Open-format defaults are explain 120s, code 180s, scenario 150s. Unknown
formats fall back to `seconds_per_question`. `Config.questionSeconds` is
the single source of truth for the deadline, the wire `seconds` field and
the mcq speed-bonus denominator.

The launchers read `addr` from the config; `--server URL` overrides.
`scripts/gm`/`scripts/game-master.py` default to
`http://localhost:8080` and honor `GM_SERVER` (the launchers set it).

**Lifecycle and capacity.** Rooms are in memory; the reaper removes rooms
idle for two hours, and a restart clears everything. There is no hard
player cap: normal rooms accept joins until the game finishes, solo rooms
cap at one. Practical limits are the full-state broadcast (each answer
marshals a snapshot containing all players and pushes it to every
subscriber; a round with N answers is O(N²) work), the per-client
full-page re-render on visible changes (answered-only snapshots are
skipped), the 24-tile token display, and the 10-color token palette. A
comfortable game night is tens of players (roughly 20–40);
open-format rounds also depend on grader throughput
(`GM_GRADING_CONCURRENCY`, default 4). Each SSE client holds one
connection, so OS file-descriptor limits cap the absolute number of open
browsers, not the game logic.

**Security posture.** There is no authentication or TLS. The host key and
player ids are bearer credentials; they are random but travel in query
strings or JSON over the LAN. Do not expose this server to the public
internet. Graders are sandboxed as described above, but the game itself
assumes a trusted network.

## 10. Extending the system

- Extend the wire structs and the existing state machine rather than
  adding parallel mechanisms. New question data must go through the wire
  structs; never marshal a `Question`.
- Keep public state free of answer data, player ids and host material.
  Add a smoke leak check if you add fields.
- Mutate room state under `Room.mu`, bind timers to a round, and broadcast
  a snapshot.
- Keep `scripts/gm`, the grading API and the orchestrator in sync. If you
  add a grading endpoint or change the queue shape, update both and
  extend `gm-e2e.py`.
- Keep the UI to one file with no build step. If a change needs a
  component or a framework, it probably needs a design discussion first.
- Question changes belong in `bank/` in this repository; `bank/local.yaml`
  is for community cards, and a bad or stale card is a bug to fix here.
  Source citations still point at `openshift/hypershift`.
- Prefer small, focused improvements from the roadmap (depth-aware decks,
  a season leaderboard, a container image/manifest, lobby settings, a
  manual grading console) over broad rewrites.
