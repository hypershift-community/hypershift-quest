# AGENTS.md

This file provides guidance to AI coding agents working in this repository.
`CLAUDE.md` is a symlink to this file so that Claude Code auto-loads it; the
`AGENTS.md` name is canonical.

HyperShift Quest is a Kahoot-style multiplayer quiz server: one host runs it
on the company network, players join from browsers, and everyone races tokens
across the 24-tile quest board by answering timed questions about HyperShift.
It owns the question bank in `bank/` (120 cards, six categories, four
formats) and this repository is its canonical home. Cards cite files in
[openshift/hypershift](https://github.com/openshift/hypershift) as their
source, but the bank itself is edited and reviewed here. See
`ARCHITECTURE.md` for the design reference, invariants and test-harness
details behind this guide.

## Repository map

| Path | Role |
|------|------|
| `ARCHITECTURE.md` | Design, invariants, testing facilities — the deep reference |
| `main.go` | TOML config, `-bank` flag, HTTP routes, embedded assets, entrypoint |
| `bank.go` | Question/Option/Rubric/Board types; `LoadBank` (a directory of YAML or embedded) |
| `game.go` | Hub/Room/Player, game state machine, SSE, scoring |
| `web/app.html` | The entire UI — one page, role picked by path (`/`, `/host`, `/board`) |
| `bank/` | Canonical question YAML + `board.yaml`; `local.yaml` holds community cards |
| `skills/quest-gamemaster/` | Grading rules for open-format rounds — implemented by `scripts/game-master.py`, usable manually |
| `scripts/` | `lint-bank.py`, `smoke.sh`, `gm` (server client), `game-master.py` (grading orchestrator), `gm-e2e.py` (orchestrator e2e), `ui-smoke.py` (browser smoke), `graders.py` (grader backends: claude, pi, command), `claude-gamemaster.sh` (launcher), `solo.sh` (single-player launcher) |

Deliberate constraints: Go stdlib plus only `BurntSushi/toml` and
`gopkg.in/yaml.v3`; the web UI is a single vanilla-JS file; no database —
state is in-memory. New dependencies need a reason.

## The rule that must never break

**Answers are server-side only.** `Option.Correct` is tagged `json:"-"` and
question data reaches clients exclusively through the `wireQuestion` /
`wireState` structs in `game.go`. Any new endpoint or event that exposes
question data must go through those wire structs — never marshal a `Question`
directly. `scripts/smoke.sh` asserts that the public state contains no
correct-answer information; run it after touching `game.go` or the web UI.

## Game state machine

```
lobby → question → ┬→ reveal → (host: next) → question … → finished
                   └→ grading → (game master grades) → reveal
```

- **mcq rounds** auto-grade when the deadline expires or everyone has
  answered. A multiple-choice card with more than one correct option is a
  select-all round: the wire question carries `multi: true`, the UI toggles
  options and locks the set in, and grading compares the submitted set with
  the correct set exactly (every correct option, nothing else — no partial
  credit). **Rubric rounds** (explain, code, scenario) enter the `grading`
  phase: answer texts are held host-only, and the game master — the
  launcher's external orchestrator — fetches the queue, grades each
  submission in an isolated session, and completes the round, which
  applies scores, advances tiles and reveals with per-player feedback.
  The closed round's reveal also publishes the teaching rubric — the
  `must_cover` points and each common mistake with its correction — on
  every screen.
- **The launcher** (`scripts/claude-gamemaster.sh --code … --host-key …`)
  is an external orchestrator (`scripts/game-master.py`). It polls the
  room through `scripts/gm`; for every submitted answer it runs a fresh
  headless grader session (Claude Code by default; `scripts/graders.py`
  also provides `pi` and a generic `command` backend, picked with
  `--grader`/`--model`/`--effort` or `[grader]` in `quest.toml`) that
  receives the question, the rubric and
  **only that one answer**. No grader ever sees another player's answer,
  and no model ever talks to the game server — the orchestrator posts
  every grade. Each grader returns per-rubric-item coverage with a
  quoted snippet; the orchestrator verifies the snippet against the
  answer and computes `base`/`half`/`0` itself, so independent sessions
  cannot drift across band boundaries. Claude graders have no tools, or
  Read access to the configured HyperShift checkout only; shell, writes,
  web, MCP servers and agents are denied outright. pi graders get no
  tools at all (pi cannot confine reads to a directory). A `command`
  grader sandboxes itself; the orchestrator still isolates each answer,
  scrubs `GM_*` from its environment and verifies its evidence. A new
  backend belongs in `scripts/graders.py` with a `gm-e2e` scenario that
  asserts its isolation flags. `--once` grades a single
  round and leaves the room at the reveal. In both modes the orchestrator
  **never advances**: it completes the round, leaves the reveal up, and
  the host advances from the host console. A player removed while a
  grading queue is in flight is tolerated: a grade posted for that player
  is treated as moot and the rest of the batch continues. Keep
  `scripts/gm`, the grading API and the orchestrator in sync.
- **Solo rooms** (`POST /api/solo`, page `/solo`) reuse the same engine
  with exactly one player and no host console. The room is marked
  `solo`, the player's own id authorises `solo/start`, `solo/next` and
  `solo/end` (the same locked transitions the host actions use), and the
  wire state carries `solo: true`. Normal rooms reject solo actions.
  Open-format rounds are still graded by the external game master:
  `scripts/solo.sh` creates the room, opens the page and runs the
  orchestrator against it, so the host key never reaches the browser.
  The launcher starts the server itself when the configured address is
  not already serving (prebuilt binary when fresh, otherwise `go build`)
  and stops only a server it started; `--server URL` attaches instead.
  The player advances from each reveal with a Continue button.
- **Messy game nights.** Normal rooms accept joins until the game
  finishes: a latecomer starts at tile 1 with 0 points and can answer the
  round already live (solo rooms stay lobby-only). The host removes a
  player by name with `POST /api/rooms/{code}/host/remove` (`hostId` and
  `name`, case-insensitive), from the button on each player row. Removal
  is refused after the game ends, and a live round closes only when the
  removed player was awaited and answers are being accepted (never during
  the format intro, and never just because an already-skipped player
  left). The removed browser returns to the join screen: the page checks
  its stored player id with `POST /api/rooms/{code}/identify` on every SSE
  reconnect, because a newcomer can take the freed name. A player who
  misses `idleSkipRounds` (2) consecutive rounds stops counting toward
  "everyone answered" until they answer again, so one closed laptop
  cannot hold every round to its full timer.
- All transitions happen under `Room.mu`; `broadcast()` sends a **full state
  snapshot** to every SSE subscriber (simple and reconnect-friendly — no
  diffing).
- The question phase has a server-side deadline; a `time.AfterFunc` closes
  the answering window if the timer expires, and `answer()` closes it early
  when every player has answered.
- Rooms are in-memory and expire after two idle hours; restarting the binary
  clears everything. This is a game-night tool, not a service.

Scoring (tuning knobs, in `evaluateLocked` and `completeGradingLocked`):
`depth × 10` base; mcq adds up to `+50%` speed bonus computed from each
player's own answer time (the fraction of the answering window still open
when they answered; the format intro does not count) — open rounds
deliberately have no speed bonus, typing speed is not the game; streak
bonus `2 × streak` capped at 10. **Full credit** (gained ≥ base) advances
the token 2 tiles (3 on a 🔥 streak of 3+); partial credit scores points
only. Open-format points are proportional to the rubric items covered
(rounded), and any common mistake caps them at half. First token to 24
wins, with ties broken on score (co-winners if still equal); otherwise
best position after the deck runs out.

The deck is shuffled and sized by `[game].rounds`; `[game].formats` filters
it (e.g. `["mcq"]` for an auto-graded-only night — empty means all formats,
with rubric rounds waiting for the game master).

## The question bank

Schema (one YAML list per file):

```yaml
- id: unique-kebab-id
  topic: architecture | networking | data-plane | control-plane | lifecycle | kubevirt
  depth: 1..4        # 1 orient · 2 mechanism · 3 wiring · 4 invariants & failure
  format: mcq | explain | code | scenario
  question: |
    ...
  options:           # mcq only, 2-4
    - text: ...
      correct: true
  rubric:            # non-mcq only
    must_cover: [ ... ]      # each item = one grading point
    common_mistakes:
      - mistake: ...
        correction: ...
  source: path/in/hypershift/repo     # relative to openshift/hypershift
  why: |              # the lesson shown after the reveal
```

Authoring rules, enforced by review:

- **Cite files and symbols, never line numbers** — lines rot, symbols survive.
  Write repo-relative paths in full (from the repository root): `web/app.html`
  and the reveal turn them into links to `openshift/hypershift`. Partial
  paths such as `nodepool/kubevirt/kubevirt.go` deliberately stay plain text.
- Every question must be **answerable from its cited source alone**.
- Every `why` must teach something beyond the answer.
- A wrong question is a bug, not a typo.
- `depth` measures how many moving parts the answer connects, not how
  surprising the fact is. Single-mechanism facts are depth ≤ 2; cross-owner
  reasoning, invariants and debugging ladders are depth 3+.
- All four formats play: `mcq` auto-grades; `explain`, `code` and
  `scenario` are graded by the game master against `rubric.must_cover`
  (see `skills/quest-gamemaster/SKILL.md` for the proportional credit
  rules and the common-mistake cap).
- A multi-correct `mcq` must say **"(Select all that apply.)"** in the
  question text (lint enforces this) and is graded as an exact choice set.
  This keeps the wire `multi` flag from revealing anything the prompt does
  not already say.
- **Distractors must not give the answer away by length.** Write wrong
  options as long and as specific as the right one, and keep each one
  clearly wrong according to the cited source. Lint warns when a correct
  option is more than 20% longer than every distractor, and when the
  correct option is the longest in more than 40% of single-answer cards.

### Where cards live

1. **Canonical:** `bank/*.yaml` in this repository. Edit them here; cards
   are reviewed like code. `bank/board.yaml` is the 24-tile layout and the
   loader reads every other `*.yaml` file, so adding a category file needs
   no code change.
2. **Community cards:** `bank/local.yaml` — use it for team-specific or
   experimental cards. Nothing syncs or overwrites it; promote good cards
   into the category files when they mature.
3. **Source, not copy:** `source:` points at a file in
   `openshift/hypershift`, and the server links it from the reveal. The
   HyperShift repository is the source of truth for the **code and docs the
   cards teach**, not for the cards themselves.

`source:` paths are relative to the **hypershift** repo, so citation
checking needs a checkout of it: `make lint HS_ROOT=/path/to/hs-main`
(skipped, with a warning, when not provided).

## Build, test, verify

```bash
make build   # go build .
make vet     # go vet
make fmt     # gofmt -l -w .
make lint    # scripts/lint-bank.py [HS_ROOT=...] — schema + citation checks
make smoke   # end-to-end: build, boot, drive mcq, open-format, solo,
             # solo-launcher (attach) and solo-autostart (the launcher
             # starts and stops the server) plus orchestrated rounds over
             # HTTP; assert scoring, one answer per grader,
             # evidence-checked awards and no answer leakage
make gm-e2e  # orchestrator e2e with a deterministic fake grader: isolation,
             # permissions, proportional awards, adversarial prompts,
             # unanswered players, stale evidence, timeouts, failure/resume
make ui-smoke # headless-Chrome browser smoke: empty-room host console,
             # player join, /board?code and the /solo start flow (skips
             # when Chrome is absent)
make run     # go run .
```

Run `make vet fmt lint smoke gm-e2e ui-smoke` before considering any
change done — CI runs the same set (the UI smoke skips itself when Chrome
is unavailable). The smoke test is the safety net for game-engine and UI
changes; `gm-e2e` is the safety net for grading changes; `ui-smoke`
exercises the actual page in a browser. Extend them when adding
endpoints, phases, grader behavior or UI flows.

`RUN_REAL_CLAUDE=1 python3 scripts/gm-e2e.py` swaps the fake grader for
the real `claude` CLI and runs the happy-path and prompt-injection
scenarios. It needs authentication, costs model calls, and is not part of
CI.

## Configuration

`quest.toml` (gitignored) or `-config <path>`; see `quest.toml.example`.
The top-level `addr` is the listen address (default `:8080`) and the
`-addr` flag overrides it; any `net/http` form works (`:9000`,
`127.0.0.1:9000`, `0.0.0.0:9000`, `[::]:9000`). The solo and game-master
launchers read it from the config, and `GM_SERVER` overrides the address
used by `scripts/gm`/`scripts/game-master.py`.
The bank is this repository's `bank/`, embedded at build time, so there is
no config field that can point it somewhere else. To edit cards live, start
the server with `-bank bank/` (or any directory of question YAML); the flag
is deliberately not in `quest.toml`.
The solo and game-master launchers take `--hs-root` for grader source
verification, defaulting to the `HYPERSHIFT_ROOT` environment variable. A
leftover `[bank].path` in `quest.toml` is ignored by the server (it warns)
but still supplies the checkout for the launchers, with a warning.

Timers are per format. `[game].seconds_per_question` sets the mcq window
(30s default) and is the fallback for unknown formats; the open formats
default to explain 120s, code 180s, scenario 150s and ignore that legacy
knob. `[game].intro_seconds` (default 2, 0 disables) shows a format
intro before each question; the answering deadline starts after it, so
the intro never consumes answer time. `[game.seconds_per_format]`
overrides any format, and `Config.questionSeconds` in `game.go` is the
single source of truth for the deadline, the wire `seconds` field and
the mcq speed bonus.

## Web UI conventions

One file, `web/app.html`: dark theme with CSS custom properties on `:root`,
category colors as `--arch`/`--net`/… classes, roles picked from
`location.pathname` (`/`, `/host`, `/board`, `/solo`), SSE with full-state
snapshots and a full re-render on visible changes, `localStorage` for
player/host identity. While a question is live, a snapshot whose only
change is another player's `answered` flag is applied without re-rendering,
so textareas being typed into keep their text and focus. `/board`
takes its room code from `?code=…` (the host console shows the link) and
`/solo` does the same (the solo launcher prints the link). On reload the UI
resumes the stored room, and clears the stored identity when the server no
longer has it. Keep it one file until that genuinely hurts; no framework, no build
step. File references in question text, `why` and `source` are linkified to
`https://github.com/openshift/hypershift/blob/main/`; prose paths are only
linked when their first segment is one of the repository's top-level entries
(`HS_TOPS` in the file — update it when upstream gains a top-level directory),
so partial references stay readable instead of pointing at a 404.

## Roadmap

Ordered by leverage; each is a self-contained improvement:

1. **Depth-aware decks** — host picks a depth mix or per-round category;
   currently the deck is a flat shuffle filtered only by format.
2. **Season leaderboard** — append-only JSON file of finished games.
3. **Container image + OpenShift manifest** — run game night on a hosted
   control plane, for maximum thematic correctness.
4. **Reveal pacing / lobby settings** — per-room time limit, rounds.
5. **Manual grading console** — the grading API already supports it; a
   host-side UI with `must_cover` checkboxes would let a human grade when
   no grader CLI is available.

When making changes, prefer extending the wire structs and the state machine
over parallel mechanisms, and keep the public state free of answer data.
