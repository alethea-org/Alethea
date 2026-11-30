"""Evaluate a trigger matcher on the extended eval set (#524, S4).

Scores every (message, condition) pair of `data/trigger_eval_extended.json` with one call
per case, exactly as the adapter sends a burst, and reports:

- precision / recall / F1 per threshold over pairs, and the case-level selection accuracy
  (`ReactiveMatch`: highest probability reaching the threshold, or no trigger);
- latency per call (p50 / p95 / max, warm);
- calibration (ECE over 10 bins, Brier score);
- the same numbers restricted to the held-out topics (never seen in training).

The global threshold is chosen on the validation split written by `train_trigger.py`
(the eval set never chooses it): the lowest threshold whose validation precision is at
least `--target-precision`, falling back to the best validation F1.

Backends:
    --backend laya --checkpoint <dir or hub id>    local Laya checkpoint
    --backend jev                                   TypeSafe API, needs TYPESAFE_API_KEY
    --backend reranker --checkpoint <dir or hub id> cross-encoder from train_reranker.py

Usage:
    python -m services.laya_sidecar.training.eval_trigger --backend laya \
        --checkpoint /work/checkpoint --val /work/val.jsonl --out /work/laya-results.json
"""
import argparse
import json
import math
import os
import statistics
import sys
import time
from pathlib import Path

from services.laya_sidecar.tasks import trigger_question, trigger_state

DATA_DIR = Path(__file__).resolve().parent.parent / "data"
THRESHOLDS = [round(0.05 * i, 2) for i in range(1, 20)]
# Matches the Jev adapter's instruction so the Jev numbers measure the production prompt.
JEV_INSTRUCTIONS = (
    "Determina si el mensaje del paciente describe, menciona o cumple la siguiente condición: {c}"
)


class LayaBackend:
    def __init__(self, checkpoint, device, template=None):
        import laya
        from laya.train import resolve_checkpoint_dir

        # Accepts a local directory or a laya-train alias such as "multilingual" (zero-shot base).
        self.agent = laya.Agent(resolve_checkpoint_dir(checkpoint), device=device)
        self.template = template

    def score(self, message, conditions):
        questions = {"c%d" % i: trigger_question(c, self.template) for i, c in enumerate(conditions)}
        answers = self.agent.predict(trigger_state(message), questions)["answers"]
        return [float(answers["c%d" % i]["noul"]) for i in range(len(conditions))]


class RerankerBackend:
    """Cross-encoder from `train_reranker.py` (or a zero-shot Hub reranker): sigmoid of its logit."""

    def __init__(self, checkpoint, device, max_len=160):
        import torch
        from transformers import AutoModelForSequenceClassification, AutoTokenizer

        self.torch = torch
        self.device = device or "cpu"
        self.tokenizer = AutoTokenizer.from_pretrained(checkpoint)
        self.model = AutoModelForSequenceClassification.from_pretrained(checkpoint).to(self.device).eval()
        self.max_len = max_len

    def score(self, message, conditions):
        encoded = self.tokenizer(list(conditions), [message] * len(conditions), padding=True, truncation=True,
                                 max_length=self.max_len, return_tensors="pt").to(self.device)
        with self.torch.no_grad():
            logits = self.model(**encoded).logits.squeeze(-1)
        return [float(p) for p in self.torch.sigmoid(logits).cpu()]


class JevBackend:
    def __init__(self, base_url, model):
        import urllib.request  # noqa: F401  (stdlib only)

        self.api_key = os.environ["TYPESAFE_API_KEY"]
        self.url = base_url.rstrip("/") + "/v1/systemone"
        self.model = model

    def score(self, message, conditions):
        import urllib.request

        questions = {}
        for i, cond in enumerate(conditions):
            questions["c%d" % i] = {
                "type": "noul",
                "instructions": JEV_INSTRUCTIONS.format(c=cond),
                "criteria": {
                    "true": "El mensaje del paciente cumple la condición: %s" % cond,
                    "false": "El mensaje del paciente no cumple la condición: %s" % cond,
                },
            }
        body = json.dumps({"model": self.model, "state": message, "questions": questions}).encode()
        request = urllib.request.Request(
            self.url, data=body, method="POST",
            headers={"content-type": "application/json", "authorization": "Bearer " + self.api_key},
        )
        # A rare slow API response must not abort a 290-call run: retry timeouts and
        # count them, so the report can say how often the API stalled.
        for attempt in range(3):
            try:
                with urllib.request.urlopen(request, timeout=30) as response:
                    answers = json.loads(response.read())["answers"]
                break
            except TimeoutError:
                self.timeouts = getattr(self, "timeouts", 0) + 1
                if attempt == 2:
                    raise
        return [float(answers["c%d" % i]["noul"]) for i in range(len(conditions))]


def load_eval(path):
    """Eval-format file (eval set or hard validation set); `val_only` counts as held out."""
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    conditions = {
        key: dict(value, held_out=value.get("held_out", value.get("val_only", False)))
        for key, value in data["conditions"].items()
    }
    return conditions, data["cases"]


def choose_threshold_on_hard_val(scored):
    """Threshold with the best hard-validation selection accuracy (ties: best F1, then higher)."""
    pairs = [p for case in scored for p in case["pairs"]]
    best = max(
        THRESHOLDS,
        key=lambda t: (selection_accuracy(scored, t), pair_metrics(pairs, t)["f1"], t),
    )
    return best, "best selection accuracy on the hard validation set"


def run_cases(backend, conditions, cases, warmup=3):
    for case in cases[:warmup]:
        backend.score(case["message"], [conditions[k]["text"] for k in case["candidates"]])
    scored, latencies = [], []
    for case in cases:
        texts = [conditions[k]["text"] for k in case["candidates"]]
        started = time.perf_counter()
        probs = backend.score(case["message"], texts)
        latencies.append((time.perf_counter() - started) * 1000.0)
        scored.append({
            "id": case["id"],
            "category": case["category"],
            "pairs": [
                {"key": k, "p": p, "label": k in case["matches"], "held_out": conditions[k]["held_out"]}
                for k, p in zip(case["candidates"], probs)
            ],
        })
    return scored, latencies


def pair_metrics(pairs, threshold):
    tp = sum(1 for p in pairs if p["p"] >= threshold and p["label"])
    fp = sum(1 for p in pairs if p["p"] >= threshold and not p["label"])
    fn = sum(1 for p in pairs if p["p"] < threshold and p["label"])
    precision = tp / (tp + fp) if tp + fp else 1.0
    recall = tp / (tp + fn) if tp + fn else 1.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
    return {"threshold": threshold, "precision": round(precision, 4), "recall": round(recall, 4),
            "f1": round(f1, 4), "tp": tp, "fp": fp, "fn": fn}


def selection_accuracy(scored, threshold):
    """ReactiveMatch semantics: the top pair at or above threshold must be a match; none if no match."""
    correct = 0
    for case in scored:
        top = max(case["pairs"], key=lambda p: p["p"])
        expected_any = any(p["label"] for p in case["pairs"])
        if top["p"] >= threshold:
            correct += 1 if top["label"] else 0
        else:
            correct += 0 if expected_any else 1
    return round(correct / len(scored), 4) if scored else None


def calibration(pairs, bins=10):
    total = len(pairs)
    ece = 0.0
    for b in range(bins):
        lo, hi = b / bins, (b + 1) / bins
        bucket = [p for p in pairs if lo <= p["p"] < hi or (b == bins - 1 and p["p"] == 1.0)]
        if bucket:
            confidence = sum(p["p"] for p in bucket) / len(bucket)
            accuracy = sum(1 for p in bucket if p["label"]) / len(bucket)
            ece += len(bucket) / total * abs(confidence - accuracy)
    brier = sum((p["p"] - (1.0 if p["label"] else 0.0)) ** 2 for p in pairs) / total
    return {"ece": round(ece, 4), "brier": round(brier, 4)}


def choose_threshold(val_pairs, target_precision):
    rows = [pair_metrics(val_pairs, t) for t in THRESHOLDS]
    meeting = [r for r in rows if r["precision"] >= target_precision and r["tp"] > 0]
    if meeting:
        return min(meeting, key=lambda r: r["threshold"])["threshold"], "precision>=%.2f on validation" % target_precision
    best = max(rows, key=lambda r: (r["f1"], r["threshold"]))
    return best["threshold"], "best validation F1 (no threshold reached the target precision)"


def val_pairs_from_jsonl(backend, path):
    pairs = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            row = json.loads(line)
            keys = sorted(row["questions"], key=lambda k: int(k[1:]))
            conditions = [row["questions"][k]["instructions"].split("? ", 1)[1] for k in keys]
            probs = backend.score(row["state"], conditions)
            pairs += [{"p": p, "label": bool(row["expected"][k])} for k, p in zip(keys, probs)]
    return pairs


def percentile(values, q):
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, math.ceil(q * len(ordered)) - 1))
    return round(ordered[index], 1)


def summarize(scored, latencies, threshold, reason):
    pairs = [p for case in scored for p in case["pairs"]]
    held = [p for p in pairs if p["held_out"]]
    held_cases = [c for c in scored if all(p["held_out"] for p in c["pairs"])]
    return {
        "threshold": threshold,
        "threshold_reason": reason,
        "cases": len(scored),
        "pairs": len(pairs),
        "at_threshold": pair_metrics(pairs, threshold),
        "selection_accuracy": selection_accuracy(scored, threshold),
        "per_threshold": [dict(pair_metrics(pairs, t), selection_accuracy=selection_accuracy(scored, t))
                          for t in THRESHOLDS],
        "per_category_selection": {
            cat: selection_accuracy([c for c in scored if c["category"] == cat], threshold)
            for cat in sorted({c["category"] for c in scored})
        },
        "held_out": {"pairs": len(held), "at_threshold": pair_metrics(held, threshold),
                     "cases": len(held_cases), "selection_accuracy": selection_accuracy(held_cases, threshold)},
        "calibration": calibration(pairs),
        "latency_ms": {"p50": round(statistics.median(latencies), 1), "p95": percentile(latencies, 0.95),
                       "max": round(max(latencies), 1), "n": len(latencies)},
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--backend", choices=["laya", "jev", "reranker"], required=True)
    parser.add_argument("--checkpoint", help="Laya checkpoint directory or Hub alias.")
    parser.add_argument("--device", default="auto")
    parser.add_argument("--eval", default=str(DATA_DIR / "trigger_eval_extended.json"))
    parser.add_argument("--val", help="val.jsonl from train_trigger.py; chooses the threshold.")
    parser.add_argument("--threshold", type=float, help="Fixed threshold instead of choosing on --val.")
    parser.add_argument("--target-precision", type=float, default=0.9)
    parser.add_argument("--jev-base-url", default="https://api.typesafe.ai")
    parser.add_argument("--jev-model", default="jev-latest")
    parser.add_argument("--hard-val", help="Hard validation set (eval format); chooses the threshold.")
    parser.add_argument("--hard-val-only", action="store_true",
                        help="Score only --hard-val and never read the eval set (config selection).")
    parser.add_argument("--prompt", help="Instruction template with {condition}; default tasks.TRIGGER_INSTRUCTIONS.")
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)

    if args.backend == "jev":
        if not os.environ.get("TYPESAFE_API_KEY"):
            print("TYPESAFE_API_KEY is not set: Jev cannot be measured.", file=sys.stderr)
            return 2
        backend = JevBackend(args.jev_base_url, args.jev_model)
    elif args.backend == "reranker":
        backend = RerankerBackend(args.checkpoint, None if args.device == "auto" else args.device)
    else:
        device = None if args.device == "auto" else args.device
        backend = LayaBackend(args.checkpoint, device, args.prompt)

    hard_summary = None
    if args.hard_val:
        hv_conditions, hv_cases = load_eval(args.hard_val)
        hv_scored, hv_latencies = run_cases(backend, hv_conditions, hv_cases)
        hv_threshold, hv_reason = choose_threshold_on_hard_val(hv_scored)
        hard_summary = summarize(hv_scored, hv_latencies, hv_threshold, hv_reason)
        if args.hard_val_only:
            hard_summary["checkpoint"] = args.checkpoint
            Path(args.out).write_text(json.dumps({"hard_val": hard_summary, "scored": hv_scored},
                                                 ensure_ascii=False, indent=2))
            print(json.dumps({k: v for k, v in hard_summary.items() if k != "per_threshold"}, indent=2))
            return 0

    if args.threshold is not None:
        threshold, reason = args.threshold, "fixed by --threshold"
    elif hard_summary is not None:
        threshold, reason = hard_summary["threshold"], hard_summary["threshold_reason"]
    elif args.val:
        threshold, reason = choose_threshold(val_pairs_from_jsonl(backend, args.val), args.target_precision)
    else:
        threshold, reason = 0.7, "production default (no validation split given)"

    conditions, cases = load_eval(args.eval)
    scored, latencies = run_cases(backend, conditions, cases)
    summary = summarize(scored, latencies, threshold, reason)
    summary["backend"] = args.backend
    summary["checkpoint"] = args.checkpoint
    summary["api_timeouts_retried"] = getattr(backend, "timeouts", 0)
    if hard_summary is not None:
        summary["hard_val"] = {k: v for k, v in hard_summary.items() if k != "per_threshold"}
    Path(args.out).write_text(json.dumps({"summary": summary, "scored": scored}, ensure_ascii=False, indent=2))
    print(json.dumps({k: v for k, v in summary.items() if k != "per_threshold"}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
