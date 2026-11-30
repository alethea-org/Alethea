"""Label the synthetic training messages with Jev's probabilities (#524, round 3).

Jev is the teacher: every message of `data/trigger_train.csv` is sent to Jev with its
labeled conditions plus `--extra` conditions drawn from the rest of the training set,
and Jev's probability for each pair is recorded. `train_trigger.py --teacher` then
trains Laya on a blend of the hand label and Jev's probability (Jev alone for the extra
pairs, which have no hand label).

Only synthetic training text is sent to TypeSafe. The evaluation set and the hard
validation set are never read here.

Usage (from the repository root, `TYPESAFE_API_KEY` in the environment):
    python -m services.laya_sidecar.training.distill_trigger
"""
import argparse
import json
import random
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from services.laya_sidecar.training.eval_trigger import JevBackend
from services.laya_sidecar.training.train_trigger import DATA_DIR, rows_by_message


def teacher_pairs(grouped, extra, seed):
    """Per message: its labeled conditions, then `extra` unlabeled ones (label None)."""
    conditions = sorted({cond for labeled in grouped.values() for cond, _ in labeled})
    rng = random.Random(seed)
    pairs = []
    for message, labeled in grouped.items():
        own = {cond for cond, _ in labeled}
        others = [cond for cond in conditions if cond not in own]
        added = rng.sample(others, min(extra, len(others)))
        pairs.append((message, [(c, l) for c, l in labeled] + [(c, None) for c in added]))
    return pairs


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--data", default=str(DATA_DIR / "trigger_train.csv"))
    parser.add_argument("--out", default=str(DATA_DIR / "trigger_train_jev.json"))
    parser.add_argument("--extra", type=int, default=2, help="Unlabeled conditions added per message.")
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--jev-url", default="https://api.typesafe.ai")
    parser.add_argument("--jev-model", default="jev-latest")
    args = parser.parse_args(argv)

    pairs = teacher_pairs(rows_by_message(args.data), args.extra, args.seed)
    backend = JevBackend(args.jev_url, args.jev_model)

    def score(item):
        message, labeled = item
        probs = backend.score(message, [cond for cond, _ in labeled])
        return [
            {"message": message, "condition": cond, "label": label, "jev": round(p, 4)}
            for (cond, label), p in zip(labeled, probs)
        ]

    rows = []
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        for i, scored in enumerate(pool.map(score, pairs), 1):
            rows.extend(scored)
            if i % 100 == 0:
                print("%d/%d messages" % (i, len(pairs)), flush=True)
    Path(args.out).write_text(
        json.dumps({"teacher": args.jev_model, "pairs": rows}, ensure_ascii=False, indent=1) + "\n",
        encoding="utf-8",
    )
    print("%d pairs from %d messages, %d API timeouts retried -> %s"
          % (len(rows), len(pairs), getattr(backend, "timeouts", 0), args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
