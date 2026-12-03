.PHONY: build vet fmt lint smoke gm-e2e ui-smoke run sync-bank boards

build:
	go build .

vet:
	go vet ./...

fmt:
	gofmt -l -w .

# Validate the question bank. Source citations are checked against a
# HyperShift checkout when HS_ROOT is set (or passed as --hs-root).
lint:
	python3 scripts/lint-bank.py

# End-to-end game round over HTTP, including the no-answer-leak assertion.
smoke:
	bash scripts/smoke.sh

# Orchestrator e2e with a deterministic fake grader: isolation, permissions,
# proportional awards, adversarial prompts, unanswered players, stale
# evidence, timeouts and failure/resume.
# RUN_REAL_CLAUDE=1 python3 scripts/gm-e2e.py runs the real-model scenarios.
gm-e2e:
	python3 scripts/gm-e2e.py

# Browser smoke in headless Chrome: empty-room host console, player join
# and /board?code. Skips automatically when Chrome/Chromium is not installed.
ui-smoke:
	python3 scripts/ui-smoke.py

run:
	go run .

# Refresh the embedded bank from a HyperShift checkout:
#   make sync-bank HS_ROOT=/path/to/hs-main
sync-bank:
	@test -n "$(HS_ROOT)" || (echo "usage: make sync-bank HS_ROOT=/path/to/hs-main" >&2; exit 1)
	scripts/sync-bank.sh "$(HS_ROOT)"

# Simulate the party-board candidates against the bank and rebuild
# design/board-candidates.html (see DESIGN-REVIEW.md, section 2a).
boards:
	python3 design/boards.py
