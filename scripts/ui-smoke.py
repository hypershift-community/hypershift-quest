#!/usr/bin/env python3
"""Browser smoke test for the single-page UI.

Drives the real web/app.html in headless Chrome/Chromium through two flows:

  * create an empty room and render the host console, including its
    per-player remove button. This is the regression test for the server
    sending "players": null, which made the host view throw before its
    first render.
  * join a room, start the game, render the question intro, and fall back
    to the join screen when the host removes the player — even if a
    newcomer has taken the removed player's name (the credential check
    runs on reconnect).
  * open /board?code=... and render the board with its players.

The app is served from a local proxy that also forwards /api to the Go
server and answers /events with the current state snapshot. Chrome is
optional: if neither google-chrome nor chromium is available the test
prints a skip message and exits 0.
"""

import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
with open(os.path.join(REPO, "web", "app.html")) as fh:
    APP_HTML = fh.read()

DRIVER_HEAD = """<script>
(() => {
  let fatal = "";
  window.addEventListener("error", e => { fatal = e.message || String(e); });
  window.addEventListener("unhandledrejection",
    e => { fatal = String(e.reason); });
  const mark = (ok, msg) => {
    const p = document.createElement("pre");
    p.id = "ui-result";
    p.textContent = (ok ? "UI-OK " : "UI-ERR ") + msg +
      (fatal ? " [javascript error: " + fatal + "]" : "");
    document.body.appendChild(p);
  };
  (async () => {
    try {
"""

HOST_DRIVER = DRIVER_HEAD + """
      const button = document.getElementById("create");
      if (!button) return mark(false, "no create button");
      button.click();
      await new Promise(r => setTimeout(r, 1500));
      const code = localStorage.getItem("quest.host.code") || "";
      const text = document.getElementById("app").innerText || "";
      if (!code) return mark(false, "room not created");
      if (!text.includes("game-master key") || !text.includes(code))
        return mark(false, "host console missing: " + text.slice(0, 120));
      if (!document.querySelector(".board") || !text.includes("Full credit"))
        return mark(false, "host console missing the board or movement hint");
      // Repo-relative file paths in card text become upstream links, but
      // partial paths and non-path text must stay plain.
      const path = "control-plane-operator/controllers/hostedcontrolplane/" +
                   "hostedcontrolplane_controller.go";
      if (!linkify("Open " + path + " and look").includes(
            'href="https://github.com/openshift/hypershift/blob/main/' + path + '"'))
        return mark(false, "full repo path not linked");
      if (linkify("nodepool/kubevirt/kubevirt.go").includes("<a "))
        return mark(false, "partial repo path was linked");
      if (!linkify("<b>x</b> docs/x.md").includes("&lt;b&gt;"))
        return mark(false, "linkify lost HTML escaping");

      // Multi-select mcq renders toggles plus a lock button; a
      // single-answer mcq keeps click-to-answer.
      const saved = state;
      state = { code, phase: "question", round: 0, totalRounds: 1,
        question: { format: "mcq", multi: true, topic: "architecture", depth: 1,
          seconds: 30, options: [{id: 0, text: "Alpha"}, {id: 1, text: "Beta"},
                                 {id: 2, text: "Gamma"}] } };
      const multiMain = document.createElement("div");
      multiMain.innerHTML = questionBody(state.question, true);
      wireAnswerControls(multiMain, code, "pid");
      const multiOpts = multiMain.querySelectorAll(".opt");
      const lock = multiMain.querySelector("#send-mcq");
      if (!lock || !lock.disabled) {
        state = saved;
        return mark(false, "multi-select lock button missing or enabled too early");
      }
      multiOpts[0].click(); multiOpts[1].click();
      if (!multiOpts[0].classList.contains("picked") ||
          !multiOpts[1].classList.contains("picked") || lock.disabled) {
        state = saved;
        return mark(false, "multi-select toggling did not update the set");
      }
      // The selection survives a re-render (another player answering).
      const multiRerender = document.createElement("div");
      multiRerender.innerHTML = questionBody(state.question, true);
      const rerenderedOpts = multiRerender.querySelectorAll(".opt");
      if (!rerenderedOpts[0].classList.contains("picked") ||
          !rerenderedOpts[1].classList.contains("picked")) {
        state = saved;
        return mark(false, "selected options lost on re-render");
      }
      multiRerender.remove();
      multiOpts[0].click();
      if (multiOpts[0].classList.contains("picked") || lock.disabled) {
        state = saved;
        return mark(false, "multi-select could not deselect");
      }
      // Once locked, the option toggles and the lock button render disabled.
      draft.locked = true;
      const lockedMulti = document.createElement("div");
      lockedMulti.innerHTML = questionBody(state.question, true);
      const lockedOpts = [...lockedMulti.querySelectorAll(".opt")];
      const lockedBtn = lockedMulti.querySelector("#send-mcq");
      if (!lockedBtn || !lockedBtn.disabled || lockedOpts.some(b => !b.disabled)) {
        state = saved;
        return mark(false, "locked multi-select controls are still active");
      }
      lockedMulti.remove();
      draft.locked = false;
      state.question.multi = false;
      if (questionBody(state.question, true).includes('id="send-mcq"')) {
        state = saved;
        return mark(false, "single-answer mcq rendered a lock button");
      }
      // A locked single-choice answer keeps the chosen option marked.
      draft = { key: `${code}:0`, ids: [1], locked: true, text: "" };
      const singleLocked = document.createElement("div");
      singleLocked.innerHTML = questionBody(state.question, true);
      const singleOpts = singleLocked.querySelectorAll(".opt");
      if (!singleOpts[1].classList.contains("picked") ||
          singleOpts[0].classList.contains("picked") ||
          !singleOpts[0].disabled || !singleOpts[1].disabled) {
        state = saved;
        return mark(false, "locked single-choice selection is not marked");
      }
      singleLocked.remove();
      // At reveal the player's pick stays marked while the correct
      // option is highlighted.
      state.phase = "reveal";
      state.reveal = { correctIds: [1] };
      draft = { key: `${code}:0`, ids: [0], locked: true, text: "" };
      const revealed = document.createElement("div");
      revealed.innerHTML = questionBody(state.question, false);
      const revealedOpts = revealed.querySelectorAll(".opt");
      if (!revealedOpts[0].classList.contains("picked") ||
          !revealedOpts[1].classList.contains("correct")) {
        state = saved;
        return mark(false, "reveal does not show the player's selection");
      }
      revealed.remove();
      state.phase = "question";
      state.reveal = null;
      draft = { key: "", ids: [], locked: false, text: "" };

      // An open-round reveal teaches the rubric: the must-cover points and
      // each common mistake with its correction come from the reveal object.
      state = { code, phase: "reveal", round: 0, totalRounds: 1,
        question: { format: "explain", multi: false, topic: "data-plane",
          depth: 2, seconds: 120, text: "Explain the flow.", options: [] },
        reveal: { format: "explain", correctIds: [], why: "why it matters",
          source: "control-plane-operator/controllers/x.go",
          mustCover: ["alpha rubric item", "bravo rubric item"],
          mistakes: [{ mistake: "delta mistake", correction: "charlie correction" }],
          results: [] } };
      const rubricReveal = el(questionBlock(false));
      const rubricText = rubricReveal.textContent;
      rubricReveal.remove();
      state = saved;
      if (!rubricText.includes("A full answer covers") ||
          !rubricText.includes("alpha rubric item") ||
          !rubricText.includes("bravo rubric item") ||
          !rubricText.includes("delta mistake") ||
          !rubricText.includes("charlie correction"))
        return mark(false, "open reveal does not render the rubric: " +
                          JSON.stringify(rubricText));

      // YAML literal blocks wrap prose at the authoring width. The
      // question must render as flowing text, not as hard line breaks.
      state = { code, phase: "question", round: 0, totalRounds: 1,
        question: { format: "mcq", multi: false, topic: "architecture",
          depth: 1, seconds: 30, text: "first line\nsecond line",
          options: [{id: 0, text: "Alpha"}, {id: 1, text: "Beta"}] } };
      const textBlock = el(questionBlock(true));
      document.body.appendChild(textBlock);
      const shownText = textBlock.querySelector(".qtext").innerText;
      textBlock.remove();
      state = saved;
      if (!shownText.includes("first line second line"))
        return mark(false, "question text kept YAML line breaks: " +
                          JSON.stringify(shownText));

      // An open-answer draft survives the full re-render triggered when
      // another player locks in.
      draft = { key: "", ids: [], locked: false, text: "" };
      state = { code, phase: "question", round: 0, totalRounds: 1,
        question: { format: "explain", multi: false, topic: "data-plane",
          depth: 1, seconds: 120, text: "Why?", options: [] } };
      const openOne = document.createElement("div");
      openOne.innerHTML = questionBody(state.question, true);
      document.body.appendChild(openOne);
      wireAnswerControls(openOne, code, "pid");
      const openArea = openOne.querySelector("#ans");
      openArea.value = "half-typed answer";
      openArea.dispatchEvent(new Event("input"));
      const openTwo = document.createElement("div");
      openTwo.innerHTML = questionBody(state.question, true);
      document.body.appendChild(openTwo);
      wireAnswerControls(openTwo, code, "pid");
      const restored = openTwo.querySelector("#ans").value;
      // Once locked, the textarea and button render disabled and the
      // submitted text stays visible but read-only.
      draft.locked = true;
      const openLocked = document.createElement("div");
      openLocked.innerHTML = questionBody(state.question, true);
      const lockedArea = openLocked.querySelector("#ans");
      const lockedSend = openLocked.querySelector("#send");
      const lockedOk = !!lockedArea && !!lockedSend &&
        lockedArea.disabled && lockedSend.disabled &&
        lockedArea.value === "half-typed answer";
      openLocked.remove();
      openOne.remove(); openTwo.remove();
      draft = { key: "", ids: [], locked: false, text: "" };
      state = saved;
      if (restored !== "half-typed answer")
        return mark(false, "open-answer draft lost on re-render: " +
                          JSON.stringify(restored));
      if (!lockedOk)
        return mark(false, "locked open answer is still editable or empty");

      // An answered-only snapshot is applied without a re-render so
      // other players' textareas keep their focus.
      const stBase = { code, phase: "question", round: 0, totalRounds: 1,
        deadlineMs: 123, question: { text: "q" },
        players: [{ name: "A", answered: false, score: 0, tile: 1 },
                  { name: "B", answered: false, score: 0, tile: 1 }] };
      const stAnswered = JSON.parse(JSON.stringify(stBase));
      stAnswered.players[0].answered = true;
      if (!onlyAnswersChanged(stBase, stAnswered))
        return mark(false, "answered-only snapshot was not recognized");
      const stScored = JSON.parse(JSON.stringify(stAnswered));
      stScored.players[1].score = 5;
      if (onlyAnswersChanged(stBase, stScored))
        return mark(false, "scored snapshot was treated as answered-only");
      const stRevealed = JSON.parse(JSON.stringify(stAnswered));
      stRevealed.phase = "reveal";
      if (onlyAnswersChanged(stBase, stRevealed))
        return mark(false, "phase change was treated as answered-only");

      // Every host leaderboard row carries a remove button, and clicking
      // it removes that player from the room.
      await api(`/api/rooms/${code}/join`, {name: "Remove Me"});
      state = await api(`/api/rooms/${code}/state`);
      render();
      const removeBtn = document.querySelector('button[data-remove="Remove Me"]');
      if (!removeBtn) return mark(false, "host row has no remove button");
      removeBtn.click();
      let gone = false;
      for (let i = 0; i < 10 && !gone; i++) {
        await new Promise(r => setTimeout(r, 200));
        const after = await api(`/api/rooms/${code}/state`);
        gone = !after.players.some(p => p.name === "Remove Me");
      }
      if (!gone) return mark(false, "remove button did not remove the player");
      state = await api(`/api/rooms/${code}/state`);
      render();
      if (document.querySelector('button[data-remove="Remove Me"]'))
        return mark(false, "removed player still in the host console");
      return mark(true, code);
    } catch (e) { return mark(false, String(e)); }
  })();
})();
</script>"""

BOARD_DRIVER = DRIVER_HEAD + """
      await new Promise(r => setTimeout(r, 1500));
      const code = new URLSearchParams(location.search).get("code") || "";
      const text = document.getElementById("app").innerText || "";
      if (!code || !text.includes(code))
        return mark(false, "board missing room: " + text.slice(0, 120));
      if (!text.includes("Board Tester"))
        return mark(false, "board missing player: " + text.slice(0, 120));
      return mark(true, code);
    } catch (e) { return mark(false, String(e)); }
  })();
})();
</script>"""

PLAYER_DRIVER = DRIVER_HEAD + """
      const code = new URLSearchParams(location.search).get("code") || "";
      const host = new URLSearchParams(location.search).get("host") || "";
      const codeInput = document.getElementById("code");
      const nameInput = document.getElementById("name");
      if (!codeInput || !nameInput) return mark(false, "join inputs missing");
      codeInput.value = code;
      nameInput.value = "Player One";
      document.getElementById("go").click();
      await new Promise(r => setTimeout(r, 1500));
      let text = document.getElementById("app").innerText || "";
      if (!text.includes("Waiting in the lobby"))
        return mark(false, "lobby missing: " + text.slice(0, 120));
      if (!text.includes("1 player(s)"))
        return mark(false, "joined player missing: " + text.slice(0, 120));
      if (!document.querySelector(".board"))
        return mark(false, "player view has no board");
      if (!document.querySelector(".token.you"))
        return mark(false, "player token not highlighted on the board");
      if (!text.includes("Full credit"))
        return mark(false, "movement hint missing from player view");

      await api(`/api/rooms/${code}/host/start`, { hostId: host });
      state = await api(`/api/rooms/${code}/state`);
      render();
      text = document.getElementById("app").innerText || "";
      const labels = ["MULTIPLE CHOICE", "EXPLAIN WHY", "CODE READING",
                      "SCENARIO"];
      if (!text.includes("Get ready") || !labels.some(l => text.includes(l)))
        return mark(false, "format intro missing: " + text.slice(0, 140));
      if (document.querySelector(".opt") || document.getElementById("ans"))
        return mark(false, "answer controls visible during intro");

      // Removing the player mid-game returns this page to the join
      // screen. A name match alone is not enough: a newcomer can take the
      // freed name, so the credential check on reconnect must still drop
      // the old identity.
      const mine = store.get(LS.player);
      await api(`/api/rooms/${code}/host/remove`, {hostId: host, name: "Player One"});
      const newcomer = await api(`/api/rooms/${code}/join`, {name: "Player One"});
      if (newcomer.playerId === mine)
        return mark(false, "the server reused the removed player id");
      store.set(LS.player, mine); // the old browser still holds this id
      await verifyIdentity(code);
      text = document.getElementById("app").innerText || "";
      if (!document.getElementById("go") || !text.includes("Join"))
        return mark(false, "stale identity survived a same-name newcomer");
      return mark(true, code);
    } catch (e) { return mark(false, String(e)); }
  })();
})();
</script>"""

SOLO_DRIVER = DRIVER_HEAD + """
      const code = new URLSearchParams(location.search).get("code") || "";
      const nameInput = document.getElementById("solo-name");
      if (!nameInput) return mark(false, "solo start screen missing");
      nameInput.value = "Solo Tester";
      document.getElementById("solo-start").click();
      await new Promise(r => setTimeout(r, 2000));
      const text = document.getElementById("app").innerText || "";
      if (!text.includes("Get ready"))
        return mark(false, "solo run did not start: " + text.slice(0, 160));
      if (!text.includes(code))
        return mark(false, "solo room code missing: " + text.slice(0, 160));
      if (!text.includes("Your run"))
        return mark(false, "solo stats missing: " + text.slice(0, 160));
      const token = document.querySelector(".token");
      const tile = token && token.closest(".tile");
      if (!token || !tile || !tile.textContent.includes("1 GO"))
        return mark(false, "solo token not visible on the start tile");
      if (!document.querySelector(".token.you"))
        return mark(false, "solo token not highlighted on the board");
      if (!text.includes("Full credit"))
        return mark(false, "movement hint missing from solo view");
      return mark(true, code);
    } catch (e) { return mark(false, String(e)); }
  })();
})();
</script>"""

WORK = None
GO_PORT = None
UI_PORT = None
GO_PROC = None
GO_LOG = None


def free_port():
    import socket
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def api(path, body=None):
    data = None if body is None else json.dumps(body).encode()
    headers = {"Content-Type": "application/json"} if body is not None else {}
    req = urllib.request.Request(
        "http://127.0.0.1:%d%s" % (GO_PORT, path), data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read())


def start_server():
    global GO_PROC, GO_LOG
    config = os.path.join(WORK, "quest.toml")
    with open(config, "w") as fh:
        fh.write('addr = "127.0.0.1:%d"\n[game]\nintro_seconds = 30\n'
                 % GO_PORT)
    binary = os.path.join(WORK, "quest-ui-smoke")
    subprocess.run(["go", "build", "-o", binary, "."], cwd=REPO, check=True)
    GO_LOG = open(os.path.join(WORK, "server.log"), "w")
    GO_PROC = subprocess.Popen(
        [binary, "-config", config], cwd=REPO,
        stdout=GO_LOG, stderr=subprocess.STDOUT)
    deadline = time.time() + 15
    while time.time() < deadline:
        if GO_PROC.poll() is not None:
            raise RuntimeError("server exited during startup")
        try:
            with urllib.request.urlopen(
                    "http://127.0.0.1:%d/" % GO_PORT, timeout=1) as resp:
                resp.read()
            return
        except Exception:
            time.sleep(0.1)
    raise RuntimeError("server did not start")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.route()

    def do_POST(self):
        self.route()

    def route(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path.startswith("/api/"):
            if parsed.path.endswith("/events"):
                self.serve_snapshot(parsed.path.split("/")[-2])
            else:
                self.proxy()
            return
        if parsed.path in ("/host", "/board", "/", "/solo"):
            driver = HOST_DRIVER if parsed.path == "/host" else (
                BOARD_DRIVER if parsed.path == "/board" else (
                    SOLO_DRIVER if parsed.path == "/solo" else PLAYER_DRIVER))
            body = APP_HTML.replace("</body>", driver + "</body>", 1).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def serve_snapshot(self, code):
        """One SSE message with the current state; EventSource reconnects."""
        try:
            with urllib.request.urlopen(
                    "http://127.0.0.1:%d/api/rooms/%s/state" % (
                        GO_PORT, urllib.parse.quote(code)), timeout=5) as resp:
                data = resp.read()
        except Exception:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(b"data: " + data + b"\n\n")
        self.wfile.flush()
        self.close_connection = True

    def proxy(self):
        data = None
        if self.command == "POST":
            data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        headers = {}
        if self.headers.get("Content-Type"):
            headers["Content-Type"] = self.headers["Content-Type"]
        req = urllib.request.Request(
            "http://127.0.0.1:%d%s" % (GO_PORT, self.path),
            data=data, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                body = resp.read()
                status = resp.status
        except urllib.error.HTTPError as exc:
            body = exc.read()
            status = exc.code
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def find_chrome():
    for name in ("google-chrome", "google-chrome-stable",
                 "chromium", "chromium-browser"):
        path = shutil.which(name)
        if path:
            return path
    return None


def dump_dom(chrome, url):
    profile = tempfile.mkdtemp(dir=WORK)
    try:
        proc = subprocess.run(
            [chrome, "--headless=new", "--disable-gpu", "--no-sandbox",
             "--user-data-dir=" + profile, "--virtual-time-budget=6000",
             "--dump-dom", url],
            capture_output=True, text=True, timeout=60)
        return proc
    finally:
        shutil.rmtree(profile, ignore_errors=True)


def expect_ui_ok(proc, scenario):
    # Chrome can crash on teardown in some headless environments after it
    # has already printed the DOM, so the DOM is authoritative.
    if "UI-OK" in proc.stdout:
        return
    detail = proc.stdout[-3000:] + proc.stderr[-1000:]
    raise AssertionError(
        "%s: UI did not report success (rc %s)\n%s" % (
            scenario, proc.returncode, detail))


def main():
    global WORK, GO_PORT, UI_PORT
    chrome = find_chrome()
    if not chrome:
        print("UI smoke skipped: no google-chrome or chromium in PATH")
        return 0
    WORK = tempfile.mkdtemp(prefix="quest-ui-smoke-")
    GO_PORT, UI_PORT = free_port(), free_port()
    ui = None
    try:
        start_server()
        ui = http.server.ThreadingHTTPServer(("127.0.0.1", UI_PORT), Handler)
        threading.Thread(target=ui.serve_forever, daemon=True).start()
        base = "http://127.0.0.1:%d" % UI_PORT

        print("  - create empty room, render host console ...", flush=True)
        expect_ui_ok(dump_dom(chrome, base + "/host"), "host create")

        player_room = api("/api/rooms", {})
        print("  - player join and question intro ...", flush=True)
        expect_ui_ok(
            dump_dom(chrome, base + "/?code=" + player_room["code"] +
                     "&host=" + player_room["hostId"]), "player join")

        board_room = api("/api/rooms", {})
        api("/api/rooms/%s/join" % board_room["code"], {"name": "Board Tester"})
        print("  - board with ?code renders players ...", flush=True)
        expect_ui_ok(
            dump_dom(chrome, base + "/board?code=" + board_room["code"]),
            "board")

        solo_room = api("/api/solo", {})
        print("  - solo start screen and run ...", flush=True)
        expect_ui_ok(
            dump_dom(chrome, base + "/solo?code=" + solo_room["code"]),
            "solo")

        print("UI SMOKE OK: 4 scenarios (headless Chrome)")
        return 0
    except Exception:
        import traceback
        traceback.print_exc()
        if GO_LOG is not None:
            log = os.path.join(WORK, "server.log")
            if os.path.exists(log):
                print("\n--- server log (tail) ---", file=sys.stderr)
                print(open(log).read()[-3000:], file=sys.stderr)
        return 1
    finally:
        if ui is not None:
            ui.shutdown()
        if GO_PROC is not None and GO_PROC.poll() is None:
            GO_PROC.terminate()
            try:
                GO_PROC.wait(timeout=5)
            except subprocess.TimeoutExpired:
                GO_PROC.kill()
        if GO_LOG is not None:
            GO_LOG.close()
        shutil.rmtree(WORK, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
