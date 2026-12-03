#!/usr/bin/env python3
"""Party-board candidates for HyperShift Quest (DESIGN-REVIEW.md, section 2a).

Defines the three board shapes as data, simulates games on them against the
real question bank, and renders design/board-candidates.html from
design/board-candidates.tmpl.html.

    python3 design/boards.py            # print stats and rebuild the page
    python3 design/boards.py --stats    # print stats only

Simulation model (matches the agreed rules): one shared token, a six-sided
die, the roller picks the branch at forks, each tile sets a format and a
depth band, cards are drawn without replacement from the whole bank, hazard
tiles want depth 4 and fall back to depth 3 of the same format.
"""
import argparse
import glob
import math
import os
import random
import sys
from collections import Counter, defaultdict

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
GAMES = 20000

# ------------------------------------------------------------- bank ---

def load_supply():
    """Card counts by (format letter, depth) from bank/*.yaml."""
    letter = {"mcq": "M", "explain": "E", "code": "C", "scenario": "S"}
    supply = Counter()
    for f in glob.glob(os.path.join(ROOT, "bank", "*.yaml")):
        if f.endswith("board.yaml"):
            continue
        for q in yaml.safe_load(open(f)) or []:
            supply[(letter[q["format"]], q["depth"])] += 1
    return supply

BANDS = {"1-2": (1, 2), "2": (2,), "2-3": (2, 3), "3": (3,), "4": (4,), "—": (1, 2, 3)}

# ------------------------------------------------------------ boards ---

def T(f, b, sp=None):
    """Tile: format M/E/C/S/W (wild), depth band, optional special."""
    return {"f": f, "b": b, "sp": sp}


def along(points, n, include_start=False, include_end=False):
    """n positions evenly spaced by arc length along a polyline."""
    seg = [math.dist(points[i], points[i + 1]) for i in range(len(points) - 1)]
    total = sum(seg)
    k = n + include_start + include_end
    if include_start and include_end:
        ts = [total * i / (k - 1) for i in range(k)]
    elif include_start:
        ts = [total * i / k for i in range(k)]
    elif include_end:
        ts = [total * (i + 1) / k for i in range(k)]
    else:
        ts = [total * (i + 1) / (k + 1) for i in range(k)]
    out = []
    for t in ts:
        acc = 0.0
        for i, s in enumerate(seg):
            if acc + s >= t - 1e-9 or i == len(seg) - 1:
                u = (t - acc) / s if s else 0
                p, q = points[i], points[i + 1]
                out.append((p[0] + (q[0] - p[0]) * u, p[1] + (q[1] - p[1]) * u))
                break
            acc += s
    return out


class Board:
    def __init__(self, key, name):
        self.key, self.name = key, name
        self.nodes, self.edges, self.forks, self.labels = [], defaultdict(list), {}, []

    def add(self, spec, pos, lane):
        spec = dict(spec, id=len(self.nodes), x=round(pos[0], 1), y=round(pos[1], 1), lane=lane)
        self.nodes.append(spec)
        return spec["id"]

    def chain(self, ids):
        for a, b in zip(ids, ids[1:]):
            self.edges[a].append(b)


def board_a():
    b = Board("A", "Twin Lanes")
    L, R, TOP_O, TOP_I, BOT = 70, 570, 52, 162, 372
    F, M = (L, 107), (R, 107)
    trunk_specs = [  # merge M, down the right side, along the bottom, up to fork F
        T("M", "2"), T("E", "2"), T("C", "2"), T("M", "1-2", "steal"),
        T("W", "—", "start"), T("S", "2"), T("M", "2"), T("E", "2", "double"),
        T("C", "2"), T("M", "1-2"), T("S", "2"), T("E", "2")]
    pts = along([M, (R, BOT), (L, BOT), F], len(trunk_specs) - 2, True, True)
    trunk = [b.add(sp, p, "trunk") for sp, p in zip(trunk_specs, pts)]
    easy_specs = [T("M", "1-2"), T("S", "1-2"), T("E", "1-2"), T("S", "4", "hazard"),
                  T("M", "1-2"), T("C", "1-2"), T("M", "1-2"), T("E", "1-2")]
    hard_specs = [T("S", "3"), T("E", "3"), T("C", "2-3"), T("S", "3", "double"),
                  T("E", "3"), T("M", "2-3"), T("C", "2-3"), T("E", "3")]
    easy = [b.add(sp, p, "easy") for sp, p in
            zip(easy_specs, along([F, (L + 45, TOP_O), (R - 45, TOP_O), M], len(easy_specs)))]
    hard = [b.add(sp, p, "hard") for sp, p in
            zip(hard_specs, along([F, (L + 45, TOP_I), (R - 45, TOP_I), M], len(hard_specs)))]
    b.chain(trunk)
    b.chain([trunk[-1]] + easy + [trunk[0]])
    b.chain([trunk[-1]] + hard + [trunk[0]])
    b.forks = {trunk[-1]: {"easy": easy[0], "hard": hard[0]}}
    b.start, b.vb, b.lap = trunk[4], (640, 420), "20"
    b.labels = [("easier lane", 320, 30), ("harder lane", 320, 196),
                ("FORK", 26, 111), ("MERGE", 614, 111)]
    return b


def board_b():
    b = Board("B", "Two Crossroads")
    L, R, TOP_O, TOP_I, BOT_I, BOT_O = 70, 570, 52, 162, 312, 422
    F1, M1, F2, M2 = (L, 107), (R, 107), (R, 367), (L, 367)
    right_specs = [T("M", "2"), T("E", "2"), T("W", "—", "start"), T("C", "2"), T("S", "2")]
    left_specs = [T("S", "2"), T("M", "1-2"), T("E", "2"), T("C", "2"), T("M", "2")]
    right = [b.add(sp, p, "trunk") for sp, p in zip(right_specs, along([M1, F2], 3, True, True))]
    left = [b.add(sp, p, "trunk") for sp, p in zip(left_specs, along([M2, F1], 3, True, True))]
    easy = [T("M", "1-2"), T("E", "1-2"), T("S", "4", "hazard"), T("S", "1-2"), T("C", "1-2"), T("M", "1-2")]
    hard = [T("S", "3"), T("E", "3"), T("C", "2-3"), T("S", "3"), T("E", "3"), T("M", "2-3")]
    calm = [T("M", "2"), T("E", "2"), T("S", "2"), T("C", "2"), T("E", "2"), T("M", "2")]
    stakes = [T("E", "2", "double"), T("M", "2", "steal"), T("S", "2-3", "double"),
              T("M", "2", "steal"), T("C", "2", "double"), T("E", "2", "steal")]
    tE = [b.add(sp, p, "easy") for sp, p in zip(easy, along([F1, (L + 45, TOP_O), (R - 45, TOP_O), M1], 6))]
    tH = [b.add(sp, p, "hard") for sp, p in zip(hard, along([F1, (L + 45, TOP_I), (R - 45, TOP_I), M1], 6))]
    bC = [b.add(sp, p, "calm") for sp, p in zip(calm, along([F2, (R - 45, BOT_I), (L + 45, BOT_I), M2], 6))]
    bS = [b.add(sp, p, "stakes") for sp, p in zip(stakes, along([F2, (R - 45, BOT_O), (L + 45, BOT_O), M2], 6))]
    b.chain(right)
    b.chain(left)
    b.chain([left[-1]] + tE + [right[0]])
    b.chain([left[-1]] + tH + [right[0]])
    b.chain([right[-1]] + bC + [left[0]])
    b.chain([right[-1]] + bS + [left[0]])
    b.forks = {left[-1]: {"easy": tE[0], "hard": tH[0]},
               right[-1]: {"calm": bC[0], "stakes": bS[0]}}
    b.start, b.vb, b.lap = right[2], (640, 480), "22"
    b.labels = [("easier lane", 320, 30), ("harder lane", 320, 196), ("calm lane", 320, 280),
                ("high-stakes lane", 320, 466), ("FORK", 26, 111), ("FORK", 614, 371)]
    return b


def board_c():
    b = Board("C", "Clover")
    H = (320, 250)
    hub = b.add(T("W", "—", "start"), H, "hub")
    petals = {
        "sprint": (-150, [T("M", "1-2"), T("E", "1-2"), T("M", "1-2"), T("S", "4", "hazard"),
                          T("C", "1-2"), T("M", "1-2"), T("S", "1-2")]),
        "workshop": (-30, [T("C", "2"), T("M", "2"), T("E", "2", "steal"), T("S", "2"),
                           T("M", "2", "double"), T("C", "2"), T("E", "2")]),
        "deep end": (90, [T("S", "3"), T("E", "3"), T("C", "2-3", "double"), T("M", "2-3"),
                          T("S", "3"), T("E", "3"), T("S", "2-3")]),
    }
    a, bb = 126, 44
    b.forks = {hub: {}}
    for name, (ang, specs) in petals.items():
        th = math.radians(ang)
        cx, cy = H[0] + a * math.cos(th), H[1] + a * math.sin(th)
        pts = []
        for i in range(2001):  # dense ellipse sample starting at the hub end
            t = math.pi + 2 * math.pi * i / 2000
            ex, ey = a * math.cos(t), bb * math.sin(t)
            pts.append((cx + ex * math.cos(th) - ey * math.sin(th),
                        cy + ex * math.sin(th) + ey * math.cos(th)))
        cum = [0.0]
        for p, q in zip(pts, pts[1:]):
            cum.append(cum[-1] + math.dist(p, q))
        ids, j = [], 0
        for k in range(1, 8):  # 7 tiles evenly by arc length; the hub is the 8th point
            while cum[j] < cum[-1] * k / 8:
                j += 1
            ids.append(b.add(specs[k - 1], pts[j], name))
        b.chain([hub] + ids + [hub])
        b.forks[hub][name] = ids[0]
        b.labels.append((name, H[0] + (2 * a + 54) * math.cos(th),
                         H[1] + (2 * a + 54) * math.sin(th) + 4))
    b.start, b.vb, b.lap = hub, (640, 580), "8 per petal"
    return b


BOARDS = (board_a, board_b, board_c)
# Route policies: which fork option to always take ("random" flips a coin).
POLICIES = {"A": {"random": None, "easy": "easy", "hard": "hard"},
            "B": {"random": None, "easy": "easy", "hard": "hard"},
            "C": {"random": None, "easy": "sprint", "hard": "deep end"}}

# ---------------------------------------------------------- simulate ---

def draw(deck, tile, rng):
    """Draw a card for a tile. Returns (depth, fallback) and mutates deck."""
    f, band = tile["f"], BANDS[tile["b"]]
    fmts = "MECS" if f == "W" else f
    tiers = [band]  # hazard tiles want depth 4, then depth 3 of the same format
    if tile["sp"] == "hazard":
        tiers.append((3,))
    for i, depths in enumerate(tiers):
        cells = [(x, d) for x in fmts for d in depths if deck[(x, d)] > 0]
        if cells:
            cell = rng.choices(cells, weights=[deck[c] for c in cells])[0]
            deck[cell] -= 1
            return cell[1], ("hazard" if i else None)
    # Nothing in band: widen by one depth, same format(s); then anything.
    wide = sorted({d + o for d in band for o in (-1, 1) if 1 <= d + o <= 4} - set(band))
    for depths, kind in ((wide, "widened"), ((1, 2, 3, 4), "any depth")):
        cells = [(x, d) for x in fmts for d in depths if deck[(x, d)] > 0]
        if cells:
            cell = rng.choices(cells, weights=[deck[c] for c in cells])[0]
            deck[cell] -= 1
            return cell[1], kind
    cells = [c for c in deck if deck[c] > 0]
    cell = rng.choice(cells)
    deck[cell] -= 1
    return cell[1], "other format"


def simulate(b, policy, supply, rounds=10, games=GAMES, seed=1):
    rng = random.Random(seed)
    tot = Counter()
    fmt, special, falls = Counter(), Counter(), Counter()
    first = []
    for _ in range(games):
        deck = Counter(supply)
        pos, hazard_seen, fd = b.start, False, None
        for r in range(rounds):
            for _s in range(rng.randint(1, 6)):
                if len(b.edges[pos]) > 1:
                    opts = b.forks[pos]
                    pos = opts[policy] if policy in opts else opts[rng.choice(list(opts))]
                    tot["decisions"] += 1
                    fd = fd or r + 1
                else:
                    pos = b.edges[pos][0]
            t = b.nodes[pos]
            depth, fb = draw(deck, t, rng)
            tot["depth"] += depth
            fmt[t["f"]] += 1
            if t["sp"] in ("hazard", "double", "steal"):
                special[t["sp"]] += 1
            hazard_seen |= t["sp"] == "hazard"
            if fb in ("widened", "any depth", "other format"):
                falls[fb] += 1
        tot["hazard_games"] += hazard_seen
        first.append(fd or rounds + 1)
    n = games * rounds
    first.sort()
    return {"decisions": tot["decisions"] / games, "depth": tot["depth"] / n,
            "p_hazard": tot["hazard_games"] / games,
            "fmt": {k: v / n for k, v in fmt.items()},
            "specials": {k: v / games for k, v in special.items()},
            "fallbacks": sum(falls.values()) / games,
            "first_decision": first[len(first) // 2]}


def min_tile_distance(b):
    return min(math.dist((p["x"], p["y"]), (q["x"], q["y"]))
               for i, p in enumerate(b.nodes) for q in b.nodes[i + 1:])

# ------------------------------------------------------------ render ---

LETTER = {"M": "M", "E": "E", "C": "C", "S": "S", "W": "?"}
BAND_LABEL = {"1-2": "1–2", "2": "2", "2-3": "2–3", "3": "3", "4": "4", "—": ""}
GLYPH = {"hazard": "!", "double": "×2", "steal": "⇄"}
TITLES = {
    "A": "Board A, Twin Lanes: a 28-tile loop with one fork into an easier lane and a harder lane",
    "B": "Board B, Two Crossroads: a 34-tile loop with a difficulty fork at the top and a stakes fork at the bottom",
    "C": "Board C, Clover: a hub with three 7-tile petals, sprint, workshop and deep end",
}


def svg(b):
    W, H = b.vb
    r = 18
    out = [f'<svg viewBox="0 0 {W} {H}" role="img" aria-label="{TITLES[b.key]}" class="board-svg">',
           f'<defs><marker id="ar-{b.key}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" '
           'markerHeight="7" orient="auto-start-reverse"><path d="M0,1 L9,5 L0,9 z" class="arrowhead"/>'
           '</marker></defs>']
    N = b.nodes
    for a, outs in b.edges.items():
        for c in outs:
            p, q = N[a], N[c]
            dx, dy = q["x"] - p["x"], q["y"] - p["y"]
            d = math.hypot(dx, dy)
            ux, uy = dx / d, dy / d
            out.append(f'<line x1="{p["x"] + ux * (r + 2):.1f}" y1="{p["y"] + uy * (r + 2):.1f}" '
                       f'x2="{q["x"] - ux * (r + 4):.1f}" y2="{q["y"] - uy * (r + 4):.1f}" '
                       f'class="edge" marker-end="url(#ar-{b.key})"/>')
    for t, x, y in b.labels:
        cls = "lbl-strong" if t in ("FORK", "MERGE") else "lbl"
        out.append(f'<text x="{x:.0f}" y="{y:.0f}" text-anchor="middle" class="{cls}">{t}</text>')
    for n in N:
        x, y, f, sp = n["x"], n["y"], n["f"], n["sp"]
        out.append(f'<g class="tile t-{f}' + (f' sp-{sp}' if sp else '') + '">')
        out.append(f'<rect x="{x - r:.1f}" y="{y - r:.1f}" width="{2 * r}" height="{2 * r}" rx="7" class="tile-bg"/>')
        if sp == "start":
            out.append(f'<text x="{x:.1f}" y="{y + 4:.1f}" text-anchor="middle" class="tile-go">GO</text>')
        else:
            band = BAND_LABEL[n["b"]]
            out.append(f'<text x="{x:.1f}" y="{y + (1 if band else 5):.1f}" text-anchor="middle" class="tile-f">{LETTER[f]}</text>')
            if band:
                out.append(f'<text x="{x:.1f}" y="{y + 13:.1f}" text-anchor="middle" class="tile-b">{band}</text>')
        if sp in GLYPH:
            out.append(f'<circle cx="{x + r - 2:.1f}" cy="{y - r + 2:.1f}" r="9" class="badge badge-{sp}"/>')
            out.append(f'<text x="{x + r - 2:.1f}" y="{y - r + 5.5:.1f}" text-anchor="middle" class="badge-t">{GLYPH[sp]}</text>')
        out.append('</g>')
    out.append('</svg>')
    return "\n".join(out)


def legend_tile(f, letter, band, sp=None):
    badge = ""
    if sp in GLYPH:
        badge = (f'<circle cx="25" cy="5" r="5.5" class="badge badge-{sp}"/><text x="25" y="7.6" '
                 f'text-anchor="middle" class="badge-t" style="font-size:7px">{GLYPH[sp]}</text>')
    cls = "tile-go" if letter == "GO" else "tile-f"
    text = f'<text x="15" y="{16 if band else 19}" text-anchor="middle" class="{cls}">{letter}</text>'
    if band:
        text += f'<text x="15" y="25" text-anchor="middle" class="tile-b" style="font-size:7px">{band}</text>'
    spc = f" sp-{sp}" if sp else ""
    return (f'<svg viewBox="0 0 30 30" aria-hidden="true"><g class="tile t-{f}{spc}">'
            f'<rect x="2" y="3" width="24" height="24" rx="5" class="tile-bg"/>{text}</g>{badge}</svg>')


LEGEND = [
    (("M", "M", "1–2"), "Multiple choice, depth band 1–2"),
    (("E", "E", "3"), "Explain"),
    (("C", "C", "2"), "Code reading"),
    (("S", "S", "2–3"), "Scenario"),
    (("W", "?", ""), "Wild: the room also votes the format"),
    (("W", "GO", ""), "Start"),
    (("S", "S", "4", "hazard"), "Hazard: forced depth 4"),
    (("E", "E", "2", "double"), "Double points"),
    (("M", "M", "2", "steal"), "Steal"),
]


def stats_cells(b, s):
    cells = [(str(len(b.nodes)), "tiles"),
             (b.lap, "tiles per lap"),
             (f'{s["random"]["decisions"]:.1f}', "fork decisions per 10 rounds"),
             (f'{s["easy"]["depth"]:.1f} → {s["hard"]["depth"]:.1f}', "average depth, easiest → hardest route"),
             (f'{100 * s["easy"]["p_hazard"]:.0f}%', "games with a hazard, easiest route")]
    return "".join(f'<div class="stat"><b>{v}</b><span>{l}</span></div>' for v, l in cells)


def compare_rows(boards, S, S16):
    keys = [b.key for b in boards]

    def row(label, vals, best=None, num=True):
        tds = "".join(f'<td class="{("n " if num else "") + ("best" if i == best else "")}">{v}</td>'
                      for i, v in enumerate(vals))
        return f'<tr><th scope="row">{label}</th>{tds}</tr>'

    def arg(vals, fn):
        return fn(range(len(vals)), key=lambda i: vals[i])

    dec = [S[k]["random"]["decisions"] for k in keys]
    swing = [S[k]["hard"]["depth"] - S[k]["easy"]["depth"] for k in keys]
    mcq = [S[k]["random"]["fmt"].get("M", 0) for k in keys]
    fb = [S16[k]["hard"]["fallbacks"] for k in keys]
    spec = [S[k]["random"]["specials"].get("double", 0) + S[k]["random"]["specials"].get("steal", 0) for k in keys]
    tiles = [len(b.nodes) for b in boards]
    return "\n".join([
        row("Tiles", tiles, arg(tiles, min)),
        row("Fork decisions per 10 rounds", [f"{d:.1f}" for d in dec], arg(dec, max)),
        row("First decision (median round)", [S[k]["random"]["first_decision"] for k in keys]),
        row("Average depth, easiest → hardest route",
            [f'{S[k]["easy"]["depth"]:.1f} → {S[k]["hard"]["depth"]:.1f}' for k in keys], arg(swing, max)),
        row("Games with a hazard: easiest route / random",
            [f'{100 * S[k]["easy"]["p_hazard"]:.0f}% / {100 * S[k]["random"]["p_hazard"]:.0f}%' for k in keys]),
        row("Multiple-choice share (random routes)", [f"{100 * m:.0f}%" for m in mcq], arg(mcq, min)),
        row("Doubles + steals landed per game (random)", [f"{x:.1f}" for x in spec]),
        row("Off-band card draws, 16 rounds on the hardest route",
            [f"{x:.2f}" for x in fb], arg(fb, min)),
        row("Readability on a shared screen", ["Best", "Busy", "Good"], 0, num=False),
    ])


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--stats", action="store_true", help="print stats only, do not rebuild the page")
    args = ap.parse_args()
    supply = load_supply()
    boards = [f() for f in BOARDS]
    S, S16 = {}, {}
    for b in boards:
        S[b.key] = {p: simulate(b, k, supply) for p, k in POLICIES[b.key].items()}
        S16[b.key] = {p: simulate(b, k, supply, rounds=16) for p, k in POLICIES[b.key].items()}
        print(f"{b.key} {b.name}: {len(b.nodes)} tiles, min tile distance {min_tile_distance(b):.0f}")
        for p, s in S[b.key].items():
            print(f"   {p:6} decisions {s['decisions']:.1f}  depth {s['depth']:.2f}  hazard {100 * s['p_hazard']:.0f}%  "
                  f"fmt {dict((k, round(100 * v)) for k, v in sorted(s['fmt'].items()))}  "
                  f"off-band@16 {S16[b.key][p]['fallbacks']:.2f}")
    if args.stats:
        return
    html = open(os.path.join(HERE, "board-candidates.tmpl.html")).read()
    legend = "\n".join(f'<span class="lg">{legend_tile(*a)}{t}</span>' for a, t in LEGEND)
    html = html.replace("{{LEGEND}}", legend).replace("{{COMPARE}}", compare_rows(boards, S, S16))
    for b in boards:
        s = S[b.key]
        html = html.replace("{{SVG_%s}}" % b.key, svg(b)).replace("{{STATS_%s}}" % b.key, stats_cells(b, s))
        for p, st in s.items():  # numbers quoted in the prose
            html = html.replace("{{%s_%s_DEC}}" % (b.key, p), f'{st["decisions"]:.1f}')
            html = html.replace("{{%s_%s_DEPTH}}" % (b.key, p), f'{st["depth"]:.1f}')
            html = html.replace("{{%s_%s_HAZ}}" % (b.key, p), f'{100 * st["p_hazard"]:.0f}%')
            for f in "MECS":
                html = html.replace("{{%s_%s_%s}}" % (b.key, p, f), f'{100 * st["fmt"].get(f, 0):.0f}%')
    missing = sorted(set(part.split("}}")[0] for part in html.split("{{")[1:]))
    if missing:
        sys.exit(f"unfilled placeholders: {missing}")
    open(os.path.join(HERE, "board-candidates.html"), "w").write(html)
    print("wrote design/board-candidates.html")


if __name__ == "__main__":
    main()
