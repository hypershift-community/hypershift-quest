# HyperShift Quest 🎲

A Kahoot-style multiplayer quiz for learning HyperShift — a team game
where players race tokens across the HyperShift Quest board by answering
questions about HyperShift architecture, networking, CAPI, and the
OpenShift components HyperShift runs.

The question bank comes from
[openshift/hypershift](https://github.com/openshift/hypershift)
(`skills/hypershift-quiz/`): 113 curated, citation-backed questions across
six categories — architecture, networking, data-plane, control-plane,
lifecycle, and KubeVirt — each with a source file and a
why-explanation revealed after the round. The same bank also powers the
chat-native solo game (`/hypershift-quiz` skill in the HyperShift repo).

## Quickstart

```bash
go run .
```

Then, on the company network:

- **Host:** open `http://<host>:8080/host`, create a room, share the code.
- **Players:** open `http://<host>:8080/` on a phone or laptop, enter the
  room code and a name.
- **Big screen (optional):** open
  `http://<host>:8080/board?code=ABCD` (the host console shows the exact
  link) — the shared 24-tile board with every player's token and the live
  leaderboard.
- **Solo:** run `scripts/solo.sh` — it starts the server if needed,
  creates a one-player room, opens it in the browser and runs the Claude
  game master to grade the open-format rounds.

The examples use the default port `8080`. To use another, set `addr` in
`quest.toml` (or pass `-addr :9000`) and substitute that port in the URLs.

No accounts, no database, no infrastructure — one process, in-memory
state, everything stays on your network.

Multiple-choice rounds need nothing else. For rubric-format rounds
(explain, code, scenario), start the game master in a second terminal —
see [The game master](#the-game-master-grading-with-the-hosts-claude-session).

## How the game works

- Everyone gets the **same question** each round, preceded by a short
  format intro (2s by default), then a countdown: 30s for mcq, and 120s /
  180s / 150s for explain / code / scenario by default (all configurable
  per format).
- Answer faster for more points: `depth × 10` base, up to `+50%` speed
  bonus, plus a streak bonus (🔥 3+ correct in a row also advances you an
  extra tile).
- A correct answer advances your token **2 tiles** toward **tile 24**;
  first to 24 wins (or best position after the final round).
- After each round: the answer, the why-explanation, and the source in
  the HyperShift repo.
- Answers are graded **server-side only** — the correct answer never
  reaches a player's browser before the reveal.

## Configuration

Configuration is optional TOML (`quest.toml`, or `-config <path>`); see
[`quest.toml.example`](quest.toml.example).

The listen address is the top-level `addr` (default `:8080`); the
`-addr` flag overrides it. Any `net/http` address form works — `:9000`,
`127.0.0.1:9000`, `0.0.0.0:9000` or `[::]:9000`. `scripts/solo.sh` and
`scripts/claude-gamemaster.sh` read `addr` from the config; pass
`--server URL` to point them at a server managed elsewhere. The
low-level `scripts/gm` client used by `scripts/game-master.py` defaults
to `http://localhost:8080` and honors `GM_SERVER`, which the launchers
set from `addr`.

The interesting bank setting:

```toml
[bank]
# Load the question bank live from a local HyperShift checkout —
# the server then always quizzes whatever branch you have checked out.
path = "/home/you/code/github.com/openshift/hs-main"
```

The path accepts either the repository root or the questions directory
itself. Without it, the bank embedded in the binary is used — keep it
current with:

```bash
scripts/sync-bank.sh /path/to/hs-main && go build .
```

Timers are per format. `seconds_per_question` sets the mcq window (30s
by default) and is the fallback for unknown formats; the open formats
default to explain 120s, code 180s, scenario 150s. `intro_seconds`
(default 2, 0 disables) shows the format intro before each question
without consuming answer time. Override any format under
`[game.seconds_per_format]`:

```toml
[game.seconds_per_format]
explain = 90
code = 240
```

## Views

| Path | Who | What |
|------|-----|------|
| `/` | players | join, answer, personal results |
| `/host` | game master | room code, roster, start/next/end, answer preview |
| `/board?code=ABCD` | big screen | all tokens on the quest board + leaderboard + question |
| `/solo?code=ABCD` | solo player | one-player run; Continue replaces the host's Next |

## The game master: grading with the host's Claude session

Multiple-choice rounds grade themselves. The rubric rounds — explain-why,
code reading, scenario — are graded by a game master: **the host's Claude
session**. With the server already running, in another terminal:

```bash
scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx
```

The room code and the `host-…` game-master key are shown on the host
console. Prerequisites: the `claude` CLI installed and authenticated,
plus `python3` and `curl` (used by the launcher and `scripts/gm`).
`--server` and `--hs-root` default to the `quest.toml` values; pass
`--hs-root ''` to force graders to run without source access.

In the default mode the orchestrator grades rubric rounds until the game
ends. `--once` grades a single round, leaves the room at the reveal, and
exits. Optional tuning: `GM_GRADING_CONCURRENCY` (default 4),
`GM_GRADE_TIMEOUT` (180 seconds), `GM_POLL_SECONDS` (3), and `GM_MODEL`.
After every round — multiple-choice or rubric — the reveal stays on
screen. The **host advances** from the host console when everyone has
read it, and the orchestrator picks up the next grading phase after that.

The launcher is an external orchestrator: it polls the room through
`scripts/gm`, and for every submission runs a fresh headless Claude
session that is handed the question, the rubric and **only that player's
answer**. One answer can never influence another's grade, and no model
ever talks to the server — the orchestrator posts every score itself.

Each grader returns which `must_cover` items the answer hits and which
common mistakes it makes, quoting an exact snippet as evidence. The
orchestrator checks each quote against the answer, then computes the
award itself: proportional to the items covered (rounded), with any
common mistake capping the award at half and the correction named. Full
coverage advances the token; partial coverage scores points only.
Because the arithmetic is shared, the independent sessions cannot drift
across boundaries.

Graders have no tools at all, or read-only access to the configured
HyperShift checkout to verify a cited source. They cannot write, run
shell commands, fetch the web, load MCP servers or spawn agents — each of
these restrictions is enforced and tested.

`make gm-e2e` exercises the orchestrator with a deterministic fake grader
(isolation, permissions, proportional awards, adversarial prompts,
unanswered players, stale evidence, timeouts, resume).
`RUN_REAL_CLAUDE=1 python3 scripts/gm-e2e.py` runs the real-model
happy-path and prompt-injection scenarios instead.

Answer texts and rubrics are host-only — the public game state never
contains them, and the smoke and orchestrator e2e tests assert it.

To run an auto-graded-only night instead, set `formats = ["mcq"]` in the
config.

## Playing solo

`scripts/solo.sh` wraps the same engine for one player:

```bash
scripts/solo.sh
```

It is self-contained. If the address from `quest.toml` (default
`http://localhost:8080`) is already serving, the launcher attaches to that
server and leaves it running. Otherwise it starts a local server —
preferring a fresh prebuilt `./hypershift-quest` or `./quest-server`, and
building with `go build` when Go is available — and stops it when the run
ends.

It then creates a hostless solo room, prints its URL (and opens it when a
desktop is available), and runs the same external game master against
that room. The page asks for a name and starts the run when you click
Start, so the first question's timer never runs while the page is
loading. Multiple-choice rounds grade themselves; open-format rounds are
graded by Claude, so the `claude` CLI must be authenticated, exactly as
for a multiplayer night.

A solo run uses the normal deck, timers, scoring and 24-tile board. After
each reveal, **Continue** takes the place of the host's Next button. The
host key stays in the launcher's terminal — the browser never receives
it — so answers and rubrics remain server-side until the reveal. Pass
`--config PATH` to use a different TOML file (its `addr` is where the
server starts), `--server URL` to attach to a server managed elsewhere
(no local server is started), `--hs-root PATH` as for the game master,
or `--no-open` to only print the room URL.

## Notes and limits

- Deliberately **no authentication** — this is a LAN/VPN game night tool,
  not a service. Rooms expire after two idle hours; restarting the binary
  clears everything.
- Roadmap: depth-aware decks, season leaderboards, container image for
  running on an internal OpenShift cluster (playing the HyperShift quiz on
  a hosted control plane is encouraged).

## Contributing questions

Questions live in and are reviewed with
[openshift/hypershift](https://github.com/openshift/hypershift) — see
`skills/hypershift-quiz/SKILL.md` there for the schema and authoring
rules (cite files and symbols, never line numbers; every question must be
answerable from its cited source; a wrong question is a bug). This repo
consumes the bank, and community-authored cards can start life in
`bank/local.yaml` (never touched by sync) before being upstreamed.

## Developing

See [AGENTS.md](AGENTS.md) for the working guide — the never-leak-answers
rule, the question schema and authoring conventions, and the roadmap — and
[ARCHITECTURE.md](ARCHITECTURE.md) for the design, invariants and the
testing facilities. Before considering a change done:

```bash
make vet fmt lint smoke gm-e2e ui-smoke
```

`make smoke` drives the game engine and UI over HTTP; `make gm-e2e`
exercises the grading orchestrator with a deterministic fake grader
(isolation, permissions, proportional awards, timeouts, resume);
`make ui-smoke` drives the empty-room host create flow, a player join and
`/board?code` in headless Chrome, and skips itself when Chrome/Chromium is
not installed. `.github/workflows/ci.yml` runs the same set on every push
and pull request.

`RUN_REAL_CLAUDE=1 python3 scripts/gm-e2e.py` swaps in the real `claude`
CLI for the happy-path and prompt-injection scenarios. It needs
authentication, costs model calls, and is not part of CI.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
