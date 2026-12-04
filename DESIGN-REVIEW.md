# Design Review

A critical review of HyperShift Quest as a tool for **team knowledge
upskilling** and **team building**. It is a working document: every item
has a stable id (`F#` flaw, `C#` constraint to revisit, `R#` roadmap item,
`Q#` open question) so it can be discussed and decided by reference.
Decisions are recorded in the log at the end; items change status rather
than disappear.

Status values: `open` · `agreed` · `rejected` · `deferred` · `superseded` · `done`.

Baseline: commit `ed2e8b5`, bank of 120 cards (113 upstream + 7 in
`bank/local.yaml`).

Usage context: **solo mode is the primary, most frequent use**; party mode
is for occasional team sessions. Prioritize accordingly.

## Summary

The engineering is sound: answer confidentiality, grader isolation with
evidence verification, and test coverage are well above what a game-night
tool needs. The weaknesses are in **game design**:

- several visible mechanics are inert (the board does nothing);
- the incentive structure rewards the wrong things (mcq answer-length
  tells, keyword stuffing, full-credit-only movement that ignores depth);
- nearly nothing serves learning retention or collaboration.

Today it is a well-built individual timed quiz wearing a board-game
costume. The architecture does not need to change to fix that — the rules
do.

## Bank snapshot (evidence)

| Measure | Value |
|---|---|
| Formats | mcq 48 · explain 27 · scenario 27 · code 18 |
| Depth | 1: 31 · 2: 54 · 3: 33 · 4: 2 |
| mcq by depth | 1: 13 · 2: 29 · 3: 6 · 4: 0 |
| mcq where the longest option is correct | **41 / 48** |
| Correct option length vs. mean distractor (median) | **2.3×** |
| Correct option listed first in YAML | 48 of 49 correct options |
| Select-all mcq cards | 1 |
| Open cards with any `common_mistakes` | **2 / 72** |
| Mean `must_cover` items per open card | 3.8 |

## 1. Flaws

### A. Learning effectiveness

| Id | Status | Flaw | Evidence | Suggested fix |
|---|---|---|---|---|
| F1 | done | **mcq answers are guessable by length.** "Pick the longest option" wins ~85% of mcq rounds without knowing anything. | Bank snapshot; display shuffle (`game.go` `beginRoundLocked`) does not address it. | Rewrite distractors to comparable length/specificity upstream; add a lint warning when the correct option is the longest by a wide margin. |
| F2 | done | **The reveal never shows the model answer.** Open-round players learn "you missed 2 items" but not which items. | `revealInfo` carries `why` and `source`, no rubric. | Include `must_cover` in the reveal (the round is closed, so this does not weaken invariant 1). |
| F3 | open | **Keyword stuffing is optimal.** Without common mistakes there is effectively no penalty for wrong claims; listing every term maximizes coverage. | 70/72 open cards have no `common_mistakes`. | Author common mistakes for every open card; consider a grader output for "contains an incorrect claim" that caps like a common mistake. |
| F4 | open | **No learning loop across games.** No per-topic weakness, no "everyone missed this card", no individual progress. | In-memory only by design (invariant 9). | Opt-in append-only results log (see C6, R11). |
| F5 | open | **Players cannot flag a bad card.** "A wrong question is a bug" but the people who find the bugs have no channel. | No such endpoint/UI. | "Flag this card" at reveal → host-side file (R12). |
| F6 | open | **Depth is shallow.** Two depth-4 cards in the bank; mcq tops out at depth 3. The board's "challenge = one depth deeper" is unsatisfiable. | Bank snapshot. | Upstream content push (R14). |

### B. Game design and fun

| Id | Status | Flaw | Evidence | Suggested fix |
|---|---|---|---|---|
| F7 | open | **The board is decorative.** Tile category, format, wild and challenge are drawn but ignored; the deck is a flat shuffle and position changes nothing. | `web/app.html` renders `?`/`!` markers; `newRoom` shuffles; `board.yaml` promises "double points, one depth deeper" that no code implements. | Tiles drive card selection (C1, R6). |
| F8 | open | **Two currencies; the decisive one ignores depth and partial knowledge.** Ranking is tile-first; only full credit moves. A depth-1 mcq and a depth-3 scenario both move 2 tiles; 3/4 rubric items moves 0. | `evaluateLocked`, `completeGradingLocked`. | Points-driven movement (C2, R7). |
| F9 | open | **Open rounds almost never move tokens and they reset streaks.** Full credit requires every item (≈3.8) under time pressure; partial credit sets streak to 0. mcq (with the F1 tell) decides the game. | `completeGradingLocked` `else { p.Streak = 0 }`. | Follows from C2; at minimum, partial credit should not reset the streak. |
| F10 | open | **The finish line is unreachable in practice.** Tile 1→24 needs ≥8 consecutive full-credit answers out of the default 15 rounds; games end on deck exhaustion. | Movement rules in `ARCHITECTURE.md` §5. | Shorter board, larger moves, or points-driven movement (C2). |
| F11 | done | **The speed bonus is not per player.** The time fraction is computed once when the round closes, so every correct player gets the same bonus, set by the slowest answerer. | `evaluateLocked` computes `frac` from `time.Until(r.deadline)` at close. | Record per-player answer time, or replace with wagering (C5). |
| F12 | done | **Ties are broken by join order.** Two players reaching tile 24 in the same round: the earlier joiner wins. | `evaluateLocked` iterates `r.order`, first sets `r.winner`. | Tie-break on score, or declare co-winners. |
| F13 | open | **Pacing has long dead-air stretches.** ~60% of the deck is open format: ~9 rounds of 2–3 minutes silent typing, then grading at 4 concurrent sessions (30 players ≈ 8 batches). | Default timers; `GM_GRADING_CONCURRENCY=4`. | Activity during grading (C9); deck mix control (R10). |

### C. Team building

| Id | Status | Flaw | Evidence | Suggested fix |
|---|---|---|---|---|
| F14 | open | **Purely individual and competitive.** With mixed seniority the same experts win every time; the newcomers who most need upskilling finish last, publicly. | No team concept anywhere. | Team mode and huddle rounds (C3, R8). |
| F15 | open | **Grader feedback is public to the whole room.** "Missed all rubric items" appears on everyone's screen, including the big board. | Reveal results render each player's `feedback` (`web/app.html`); `wirePlayer.LastFeedback` is public. | Private per-player feedback; aggregate on shared screens (C7). |
| F16 | done | **Late joiners are locked out; a dropped player stalls every round.** No kick, so every round runs to the full timer (180s for code). | `join` rejected outside `lobby`; `allAnsweredLocked` waited for everyone. | Mid-game joins at tile 1 with 0 points, host `host/remove`, auto-skip after two consecutive misses (C8). |
| F17 | open | **The host cannot play fairly.** The host console polls `/hostview`, which carries the answers. | Host UI polling. | A "host plays" mode that hides host material until reveal, with the GM handling open rounds. |

### D. Engineering

| Id | Status | Flaw | Evidence | Suggested fix |
|---|---|---|---|---|
| F18 | done | Duplicate names are allowed; the UI's "you" highlight matches by name. | `join` has no uniqueness check. | Reject or suffix duplicates. |
| F19 | done | Byte-slicing truncation can produce invalid UTF-8 (emoji/accented names). | `name[:24]`, `text[:8000]`, `feedback[:1000]`. | Truncate on rune boundaries. |
| F20 | done | Slow-consumer comment claims players "catch up via state polling"; players do not poll. | `broadcast` default branch. | Fix the comment, or resync on a missed sequence number. |
| F21 | done | IDs are generated with `math/rand`. | `randomID`, `newCodeLocked`. | Use `crypto/rand` for `host-`/`p-` ids. |
| F22 | done | `grade()` accepts `gained > base`. | `grade`. | Clamp or reject. |
| F23 | open | Losing the host process loses the game in progress. | Invariant 9. | Optional room snapshot to disk (R15). |
| F24 | open | `rounds` and `formats` are server-wide and need a restart to change. | `Config` read at startup. | Per-room lobby settings (R10). |

## 2. Constraints and design decisions to revisit

| Id | Status | Today | Proposal | Rationale | Cost / risk |
|---|---|---|---|---|---|
| C1 | superseded (C10) | Board is cosmetic; deck is a flat shuffle. | The current player's tile selects the next card: category + format; challenge = depth+1 at ×2; wild = player picks. In a shared-question game, the **leader's** (or a rotating player's) tile chooses for everyone. | The board becomes a game; the host can steer the curriculum. | Needs a deck indexed by topic/format/depth; thin cells in the bank (F6). |
| C2 | superseded (C10) | Only full credit moves tokens; tile ranks first. | Movement from points, e.g. `floor(points / 10)` tiles; full credit keeps a bonus tile. | One currency; depth and partial knowledge matter. | Retune board length and win rate. |
| C3 | deferred | Individual only. | Team mode (host-balanced by seniority) plus **huddle rounds**: 60s team discussion, one answer per team. | Team building; experts teach in-game. | New entity (team) in state and wire; UI for team answers. |
| C4 | open | The AI grader decides alone. | Peer layer: at reveal the room votes for the best anonymized answer, shown as the exemplar; host can override any grade. | Disputes are memorable and social; hedges grader error. | Anonymization must not leak identity; extends the grading API. |
| C5 | open | Speed bonus. | **Confidence wagering**: bet 1–3 tiles before the reveal. | Metacognition is a proven learning effect, and it is more fun than speed. | Extra input per round; wire field for wager. |
| C6 | open | No persistence (invariant 9). | Opt-in append-only JSONL results log: card, topic, depth, player (or pseudonym), outcome. | Makes upskilling measurable; generalizes the season leaderboard. | Privacy expectations; invariant 9 needs rewording. |
| C7 | open | Per-player feedback is public. | Feedback private to each player; shared screens show aggregates ("7/12 covered the CPO→HCCO handoff"). | Psychological safety. | Wire state must split per-player data — conflicts with the single-snapshot broadcast (invariant 4). |
| C8 | done | Lobby-only joins; no kick. | Mid-game join at tile 1 with 0 points, host remove by name, auto-skip after two consecutive unanswered rounds. | Real game nights are messy. | Small state-machine change. |
| C9 | open | Silent grading wait. | While grading runs, show the rubric and (after C4) the anonymized answer gallery. | Turns dead air into the teaching moment. | Depends on C4/F2. |
| C10 | agreed | Deck order is a hidden shuffle; players have no agency; the board is decorative. | **Party board**: one shared token on a graph board, dice-driven, tiles set format and depth band, the room votes on topic. Full spec in §2a. | Agency, anticipation and shared journey; the board finally matters; lane choice creates a natural catch-up dynamic. | Board schema, SVG rendering, new state-machine steps (roll, fork choice, vote); the bank is thin at depth 3–4 (R14). |

## 2a. Party board design (C10)

Agreed in discussion on 2026-12-03. Applies to party mode; solo is a
party of one.

### Decided

**Board and movement**

- One **shared token**: everyone travels together on the same tile.
- The board is a **connected graph**: a loop with forks and side paths,
  no dead ends, so the token never runs out of board.
- The token moves by a **six-sided die**, rolled by a **rotating player**
  each turn.
- At a fork, **the roller picks the branch**.
- Lanes differ by **difficulty, not length**. The easier lane has more
  low-depth tiles, salted with **hazard tiles**. Harder lanes pay more
  (base points are `depth × 10`) and spread the scores. Leaders want the
  easy lane and trailing players the hard one, so with a rotating roller
  every fork is a negotiation and a built-in catch-up mechanic.

**Choosing the question**

- Each tile sets the **format** and a **depth band**.
- The room **votes on the topic** (and depth inside the band) from a few
  random options drawn from cards left in the deck. Only non-empty
  (format, topic, depth) combinations are offered.
- **Vote rules:**
  - 3 options, each shown as topic + depth, never the question text;
  - drawn from cards left in the deck that match the tile's format and
    depth band, preferring three distinct topics and leaning away from
    topics played in the last couple of rounds;
  - everyone votes, roller included, one vote each;
  - 10-second timer, closing early once everyone has voted;
  - live tally visible while voting;
  - ties are broken by the roller (random if the roller did not vote);
    no votes at all means a random pick;
  - only one option available: skip the vote and announce it;
  - solo: the player picks directly, with no timer, and can also choose
    **Random**.
- **Hazard tiles** force the format and depth (e.g. a depth-4 scenario);
  the room still votes on the topic. When no depth-4 card of that format
  is left, a depth-3 card of the same format is used.

**Special tiles**

- **Double**: the round's points are doubled.
- **Steal**:
  - each player who scored 0 loses half the round's base, never going
    below 0;
  - the lost points are split evenly among full-credit players, rounded
    down, remainder dropped;
  - partial credit neither loses nor receives;
  - nobody right: everybody loses 10 points, never below 0;
  - everybody right: plays as a normal tile;
  - solo: plays as a double tile.

**Scoring**

- Streak bonus: a flat **+5** on each subsequent correct answer.
- **End-of-game awards** for: longest streak; fewest mistakes; highest
  rolled number; best score on the deepest questions (depth 3–4). Each award is worth **half
  the base of the average depth played that game**; everyone tied gets
  the full award. Highest roll means the highest single roll.
- A **mistake** is: on multiple choice, not getting full points; on open
  formats, missing more than half the rubric items. An unanswered round
  counts as a mistake. (A steal tile's "miss" stays "scored 0".)
- **Speed bonus stays, multiple choice only** (as today), but per player:
  it must be computed from each player's own answer time (fixes F11, R5).
- Ranking is by score (individual tiles no longer exist).

**Game length**

- The host picks the number of rounds (target 8–12).
- **Minimum: one turn per player**, so everyone rolls at least once:
  rounds = max(host choice, player count), rounded up to whole rotations
  so everyone rolls equally often.
- The game ends when the rounds run out.
- **Board choice is the group's first vote:** all three board shapes
  ship (A Twin Lanes, B Two Crossroads, C Clover, see
  `design/board-candidates.html`), and the room picks one before round 1.
  The options are the three boards plus **Random board**; each shows a
  one-line description. The vote otherwise follows the topic-vote rules
  (10 seconds, live tally, closes early), but **the host breaks ties**.
  Solo players pick directly, Random included.
- Party v1 targets groups of up to ~12; larger groups get teams in a
  later version (C3, deferred).

### Open

Nothing open. The tile lists in `design/boards.py` were signed off on
2026-12-04; rebuild the comparison page with `make boards` after any
change.

### Implementation notes

- Several boards ship side by side (e.g. `bank/boards/*.yaml`); the
  chosen board is per room.
- `board.yaml` becomes a graph: nodes (format, depth band, special) with
  edges and layout coordinates. The 24-tile assumption is hard-coded in
  the engine, UI, lint and `defaultBoard()`.
- The UI draws the board as inline SVG (still one vanilla-JS file).
- Lint: every node reachable, no dead ends, every format reachable,
  every tile's (format, depth band) backed by enough cards.
- State machine gains steps before each question: roll → (fork choice)
  → move → vote → question. Fork choice before the roll keeps a move
  from pausing midway.

## 3. Roadmap

Supersedes the roadmap in `AGENTS.md` once agreed; existing items are
mapped where they fit.

### Now — cheap, high leverage

| Id | Status | Item | Addresses |
|---|---|---|---|
| R1 | done | Rewrite length-tell mcq distractors; add a lint warning. Done here on 2026-12-04 (36 cards; correct option now longest in 13/47). | F1 |
| R2 | done | Show `must_cover` at the reveal. | F2 |
| R3 | open | Private feedback; aggregate on shared screens. | F15, C7 |
| R4 | done | Fix ties, duplicate names, UTF-8 truncation, `gained` clamp, `crypto/rand`, and add the host's "remove player". | F12, F16, F18, F19, F21, F22 |
| R5 | done | Per-player answer timestamps for the mcq speed bonus. | F11 |

### Next — game design

| Id | Status | Item | Addresses | Existing roadmap |
|---|---|---|---|---|
| R6 | agreed | Party board (§2a): graph board, shared token, dice, fork choice, tile-driven format/depth band, topic vote, double/steal/hazard tiles, new scoring and end-of-game awards. Also applies to solo. | F7, F8, F9, F10, C10 | #1 depth-aware decks |
| R7 | superseded (R6) | Points-driven movement; catch-up mechanic; partial credit keeps streak. | F8, F9, F10, C2 | — |
| R8 | deferred | Team mode and huddle rounds. | F14, C3 | — |
| R9 | open | Manual grading console with host override and room voting. | C4 | #5 manual grading console |
| R10 | open | Per-room lobby settings: rounds, formats, timers, depth range. | F13, F24 | #4 lobby settings |

### Later — learning platform

| Id | Status | Item | Addresses | Existing roadmap |
|---|---|---|---|---|
| R11 | open | Opt-in results log, post-game host report (weak topics, universally missed cards), season leaderboard. | F4, C6 | #2 season leaderboard |
| R12 | open | "Flag this card" at the reveal, collected into an upstream-ready file. | F5 | — |
| R13 | open | Adaptive / spaced-repetition decks for `/solo` from the results log. | F4 | — |
| R14 | open | Content push: depth-3/4 cards, `common_mistakes` everywhere, more select-all. | F3, F6 | — |
| R15 | open | Room snapshot to disk; container image + OpenShift manifest. | F23 | #3 container image |

### Keep as is

- The wire-struct boundary and answer confidentiality.
- Isolated, evidence-verified grading.
- Full-snapshot SSE (C7 is the one proposal that pressures it).
- The single-file, no-build UI.

## 4. Open questions

| Id | Question |
|---|---|
| Q1 | Which goal wins when they conflict — upskilling or team building? (e.g. private feedback vs. public banter, teams vs. individual tracking.) |
| Q2 | Typical session: co-located, remote over a video call with `/board` screen-shared, or hybrid? This changes pacing and hosting priorities. |
| Q3 | Typical group size and seniority spread? Partly answered: solo is the main use; party v1 targets up to ~12 players. |
| Q4 | Is an opt-in results log acceptable to the team, and at what granularity (named, pseudonymous, aggregate only)? |
| Q5 | ~~Shared question vs. per-player tile-driven questions?~~ Answered: shared question, shared token (§2a). |
| Q6 | How much should the game depend on Claude being available on the host's machine? |

## 5. Decision log

| Date | Items | Decision | Notes |
|---|---|---|---|
| 2026-12-03 | C10, Q5 | Party mode direction: one shared token; the tile sets the format; players vote topic/depth from a random selection; the token moves by a dice roll from a rotating player. | Details (end condition, roller powers) open. Solo is a party of one. |
| 2026-12-03 | C10 | Six-sided die; board enlarged so games average 8–12 rounds (34–36 tiles). | Board size is currently hard-coded to 24 in the engine, UI, lint and `board.yaml`. |
| 2026-12-03 | C10 | Direction shifts to a graph board (loop with forks, game length = host-chosen rounds). The roller picks the branch at forks. Lanes carry risk/reward via hazard tiles; bonus tiles double points or steal points from players who miss. | Supersedes the 34–36 tile sizing if confirmed. Open questions listed in C10. |
| 2026-12-03 | C10 | Lanes differ by difficulty (easier lane = more low-depth tiles, plus hazards). Steal: points lost by those who miss go to those who got it right. Hazard tiles keep the room's topic vote. | Steal amount and edge cases open. |
| 2026-12-03 | C10 | Steal rules: misses (0 points) lose half the base, never below 0; split evenly among full-credit players, rounded down; partial credit is neutral; nobody right → everybody loses 10 (floor 0); everybody right → normal tile; solo → double points. Hazard fallback: depth-3 card of the same format. | |
| 2026-12-03 | C10 | Scoring: streak +5 on subsequent correct answers; end-of-game awards (longest streak, fewest mistakes, highest roll, best score on lower depths). Minimum game length is one turn per player. | Award details open. |
| 2026-12-03 | C10 | Flat +5 streak. Awards worth half the score of a question. Mistake = mcq not full points, or open answer missing more than half the rubric items. | Mistake counting needs rubric items hit from the grader, not just points (the common-mistake cap blurs points). |
| 2026-12-03 | C10 | Vote rules: 3 topic+depth options, 10s, live tally, roller breaks ties, random if nobody votes; solo picks directly or chooses Random. | |
| 2026-12-03 | C10, R5 | "Lower depths" award means the deepest questions (depth 3–4). Speed bonus stays for multiple choice only, computed per player. | |
| 2026-12-03 | C10 | Accepted defaults: award = half the base of the average depth played; ties share awards; unanswered = mistake; steal miss stays "scored 0"; highest single roll; rounds rounded up to whole rotations. | Only the board graph remains open. |
| 2026-12-04 | C10 | Ship all three board shapes; choosing the board is the group's first vote (solo picks directly). | Replaces picking a single board. |
| 2026-12-04 | C10 | Board vote: three boards plus Random board, topic-vote rules, the host breaks ties; solo picks directly (Random included). | |
| 2026-12-04 | C10 | Tile lists for all three boards signed off as drafted in `design/boards.py`. | The party-board design is complete. |
| 2026-12-04 | F1, R1 | Fixed the length giveaway in this repo's bank ahead of the party session. Lint now warns on length tells. | The `hs-quest` branch is superseded by this repo and will be deleted. |
| 2026-12-04 | — | This repo is the canonical home of the bank: `bank/` is edited directly, and `scripts/sync-bank.sh`/`make sync-bank` plus the `[bank].path` config are removed. A `-bank DIR` server flag replaces `path` for live editing and the tests. Source citations still point at `openshift/hypershift`. | Closes #1. |
| 2026-12-04 | F2, R2 | The open-round reveal publishes the teaching rubric: `mustCover` and each common mistake as a `mistake → correction` pair, rendered on player, solo, host and board. It stays out of public state until the round closes. | Closes #2. |
| 2026-12-04 | F11, F12, F18–F22, R5 | The mcq speed bonus uses each player's own answer time (window starts after the intro). Tile-24 ties break on score, with co-winners when still equal. Names are unique case-insensitively, truncation is rune-safe, host/player ids come from `crypto/rand`, and grades above the round base are rejected. | Closes #3 and #4; the host remove-player half of R4 (F16) stays open. |
| 2026-12-04 | F16, C8, R4 | Messy game nights: normal rooms accept joins until the game finishes, with latecomers at tile 1 and 0 points; the host removes a player by name (`host/remove`, case-insensitive), and removing the last player a live round waits for closes it through the normal transition; a player idle for two consecutive rounds stops counting toward "everyone answered" until they answer again. The removed browser returns to the join screen. | Closes #5. R4, C8 and F16 are done. |
| 2026-12-04 | F16, C8, R4 | Review follow-ups: removal is refused after the game ends and only closes a live question when an answer could (awaited player, intro over, before the deadline); removing an idle player does not close an all-idle round; dropping a recorded winner promotes the next finisher; the browser re-checks its stored credential (`identify`) on every SSE reconnect, so a reused name cannot impersonate a removed player, and a rejoin cannot inherit the locked answer; the orchestrator treats a grade for a player removed mid-grading as moot and finishes the rest. | Addresses review feedback on #25. |
| 2026-12-03 | C3, R8 | Teams deferred to a later version; they are the answer for large groups. First version targets up to ~12 players. | |
