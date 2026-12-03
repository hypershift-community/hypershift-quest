#!/usr/bin/env python3
"""Validate the HyperShift Quest question bank.

Checks: YAML parses; ids unique; topics, formats and depths valid; mcq
questions have 2-4 options with at least one correct; non-mcq questions
have a rubric with must_cover; every question has a why and a source.

Warnings (printed, not failures): a single-answer mcq whose correct option
is more than 20% longer than every distractor, and a bank where the correct
option is the longest in more than 40% of single-answer mcq cards. Answer
length is the classic multiple-choice giveaway ("pick the longest").

Source paths are relative to the openshift/hypershift repository, so
existence is only checked when a checkout is provided:

    scripts/lint-bank.py [--hs-root /path/to/hs-main] [bank-dir]
"""
import sys
import os
import glob
import argparse
import yaml

LENGTH_TELL_RATIO = 1.2   # correct vs. longest distractor, per card
LONGEST_SHARE_MAX = 0.4   # share of cards where the correct option is longest

TOPICS = {"architecture", "networking", "data-plane", "control-plane", "lifecycle", "kubevirt"}
FORMATS = {"mcq", "explain", "code", "scenario"}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bank_dir", nargs="?", default="bank")
    ap.add_argument("--hs-root", default=os.environ.get("HS_ROOT", ""))
    args = ap.parse_args()

    errors, warnings = [], []
    single_mcq, longest_correct = 0, 0
    questions, ids = [], set()
    files = sorted(glob.glob(os.path.join(args.bank_dir, "*.yaml")))
    if not files:
        sys.exit(f"no yaml files in {args.bank_dir}")

    for f in files:
        if os.path.basename(f) == "board.yaml":
            board = yaml.safe_load(open(f))
            nums = [t["n"] for t in (board or {}).get("tiles", [])]
            if nums != list(range(1, 25)):
                errors.append(f"{f}: board tiles are not 1..24 sequential")
            continue
        try:
            qs = yaml.safe_load(open(f))
        except yaml.YAMLError as e:
            errors.append(f"{f}: YAML parse error: {e}")
            continue
        if not isinstance(qs, list):
            errors.append(f"{f}: expected a list of questions")
            continue
        for q in qs:
            questions.append((f, q))

    for f, q in questions:
        qid = q.get("id", "<no id>")
        if qid in ids:
            errors.append(f"{f}: duplicate id {qid}")
        ids.add(qid)
        if q.get("topic") not in TOPICS:
            errors.append(f"{qid}: bad topic {q.get('topic')!r}")
        if q.get("format") not in FORMATS:
            errors.append(f"{qid}: bad format {q.get('format')!r}")
        if not isinstance(q.get("depth"), int) or not 1 <= q.get("depth", 0) <= 4:
            errors.append(f"{qid}: depth must be 1..4")
        if not q.get("question", "").strip():
            errors.append(f"{qid}: empty question")
        if not q.get("why", "").strip():
            errors.append(f"{qid}: missing why (the lesson after the reveal)")
        src = q.get("source", "").strip()
        if not src:
            errors.append(f"{qid}: missing source")
        elif args.hs_root and not os.path.exists(
            os.path.join(args.hs_root, src.split("#")[0].strip())
        ):
            errors.append(f"{qid}: source not found in {args.hs_root}: {src}")
        if q.get("format") == "mcq":
            opts = q.get("options", [])
            if not 2 <= len(opts) <= 4:
                errors.append(f"{qid}: mcq needs 2-4 options, has {len(opts)}")
            ncorrect = sum(1 for o in opts if o.get("correct"))
            if ncorrect < 1:
                errors.append(f"{qid}: mcq has no correct option")
            if ncorrect == 1 and len(opts) >= 2:
                right = max(len(str(o.get("text", ""))) for o in opts if o.get("correct"))
                wrong = max(len(str(o.get("text", ""))) for o in opts if not o.get("correct"))
                single_mcq += 1
                longest_correct += right > wrong
                if wrong and right > LENGTH_TELL_RATIO * wrong:
                    warnings.append(
                        f"{qid}: correct option is {right / wrong:.1f}x the longest"
                        " distractor — length gives the answer away")
            if ncorrect > 1 and "select all" not in q.get("question", "").lower():
                # The UI renders a multi-select lock-in for these rounds;
                # the prompt must say so, so the wire `multi` flag reveals
                # nothing the player cannot already read.
                errors.append(
                    f"{qid}: multi-correct mcq must say 'Select all that apply.'")
        else:
            rubric = q.get("rubric") or {}
            if not rubric.get("must_cover"):
                errors.append(f"{qid}: non-mcq needs rubric.must_cover")
            for item in rubric.get("must_cover") or []:
                if not isinstance(item, str) or not item.strip():
                    errors.append(
                        f"{qid}: must_cover entries must be non-empty strings"
                        " (quote values containing ': ')")
            for m in rubric.get("common_mistakes") or []:
                if (not isinstance(m, dict)
                        or not isinstance(m.get("mistake"), str)
                        or not isinstance(m.get("correction"), str)):
                    errors.append(
                        f"{qid}: common_mistakes entries need string mistake"
                        " and correction")
            if q.get("options"):
                errors.append(f"{qid}: non-mcq must not have options")

    hs_note = f" (sources checked against {args.hs_root})" if args.hs_root \
        else " (source existence NOT checked — pass --hs-root or set HS_ROOT)"
    print(f"{len(questions)} questions across {len(files)} files{hs_note}")
    if single_mcq and longest_correct / single_mcq > LONGEST_SHARE_MAX:
        warnings.append(
            f"bank: the correct option is the longest in {longest_correct}/{single_mcq}"
            f" single-answer mcq cards (target: at most {LONGEST_SHARE_MAX:.0%})")
    if warnings:
        print(f"\nWARN ({len(warnings)}):")
        for w in warnings:
            print(f"  - {w}")
    if errors:
        print(f"\nFAIL ({len(errors)}):")
        for e in errors:
            print(f"  - {e}")
        sys.exit(1)
    print("ALL CHECKS PASS")


if __name__ == "__main__":
    main()
