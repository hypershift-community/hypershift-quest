# HyperShift Quest 🎲

A Kahoot-style multiplayer quiz for learning HyperShift — a team game
where players race tokens across the HyperShift Quest board by answering
questions about HyperShift architecture, networking, CAPI, and the
OpenShift components HyperShift runs.

The question bank lives in this repository's `bank/` directory: 120
curated, citation-backed questions across six categories — architecture,
networking, data-plane, control-plane, lifecycle, and KubeVirt — each with
a source file (in
[openshift/hypershift](https://github.com/openshift/hypershift)) and a
why-explanation revealed after the round.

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
  creates a one-player room, opens it in the browser and runs the game
  master (Claude Code by default, or [another grader
  CLI](#choosing-the-grader)) to grade the open-format rounds.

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

The question bank is `bank/`, embedded in the binary at build time. To load
the YAML live while editing cards, point the server at the directory:

```bash
go run . -bank bank/
```

`-bank` is a flag, not a config field, so a checked-in or leftover
`quest.toml` can never make the server serve an older copy of the bank.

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
`GM_GRADE_TIMEOUT` (180 seconds) and `GM_POLL_SECONDS` (3). The grader
CLI, model and effort are chosen as described in
[Choosing the grader](#choosing-the-grader).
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
these restrictions is enforced and tested for the built-in backends.

### Choosing the grader

Claude Code is the default grader. Any other model can grade instead,
through one of three backends:

| Backend | CLI | Sandbox | Source access |
|---------|-----|---------|---------------|
| `claude` (default) | `claude -p` | tools denied; MCP disabled | Read, confined to `--hs-root` |
| `pi` | [`pi -p`](https://github.com/earendil-works/pi), any model it can reach | no tools, extensions, skills, MCP, context files or session | none — pi cannot confine reads to one directory |
| `command` | any CLI you configure | **the command's responsibility** | none |

Pick one with the launcher flags — the same on `scripts/solo.sh` and
`scripts/claude-gamemaster.sh`:

```bash
scripts/solo.sh --grader pi --model provider/model-id --effort high
scripts/claude-gamemaster.sh --code ABCD --host-key host-xxxx --effort high
```

or in the `[grader]` table of `quest.toml`, or with the `GM_GRADER`,
`GM_MODEL`, `GM_EFFORT` and `GM_GRADER_COMMAND` environment variables.
Flags win over the environment, which wins over the config. The effort
is the CLI's thinking level (`claude --effort`: low…max; `pi --thinking`:
off…max); a weak setting grades noticeably worse on some models. The
launchers validate the backend, the effort and that the CLI is installed
before a game starts.

The `command` backend wires in any other CLI. The orchestrator writes the
prompt to the command's stdin — or substitutes it for an argument that is
exactly `{prompt}` — and exports the model and effort as
`QUEST_GRADER_MODEL` and `QUEST_GRADER_EFFORT`. stdout must contain the
grader's JSON verdict (surrounding prose or a code fence is tolerated); a
non-zero exit is a failed grade and is retried once.

```toml
[grader]
backend = "command"
command = ["my-grader", "--no-tools", "{prompt}"]
```

Per-answer isolation, the scrubbed environment (no host key), evidence
verification and the score arithmetic are the same for every backend.
What a custom command cannot inherit is the tool sandbox: configure it so
the model cannot run shell commands, write files or fetch the web.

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
graded by the configured grader — the `claude` CLI by default, so it must
be authenticated, exactly as for a multiplayer night. `--grader`,
`--model` and `--effort` pick another one (see
[Choosing the grader](#choosing-the-grader)).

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

Question cards live in `bank/` in this repository — see [AGENTS.md](AGENTS.md)
for the schema and authoring rules (cite files and symbols, never line
numbers; every question must be answerable from its cited source; a wrong
question is a bug). Cards cite files in
[openshift/hypershift](https://github.com/openshift/hypershift), but the
bank itself is edited and reviewed here. Community-authored cards can
start life in `bank/local.yaml`.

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
