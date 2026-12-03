"""Fine-tune Laya for reactive-trigger matching with `laya-train` (#524, S3).

Steps:
1. Read `data/trigger_train.csv` (built by `build_trigger_dataset.py`).
2. Split it by message into train (85 %) and validation (15 %). Validation chooses the
   global threshold in `eval_trigger.py`; the evaluation set is never read here.
3. Write both splits as `laya-train` JSONL rows, one row per message with one Noul
   question per condition, built with the same `tasks.trigger_question` the sidecar serves.
4. Run `laya-train` on the train split. Its own 10 % calibration slice fits the Noul
   temperature.

The checkpoint (~1.3 GB) is written to `--work-dir`, outside the repository.

Usage (from the repository root, inside a venv with `laya[serve]==0.5.6`):
    python -m services.laya_sidecar.training.train_trigger --work-dir /path/outside/repo
"""
import argparse
import csv
import json
import random
import subprocess
import sys
from collections import OrderedDict
from pathlib import Path

from services.laya_sidecar.tasks import trigger_question, trigger_state

DATA_DIR = Path(__file__).resolve().parent.parent / "data"


def rows_by_message(csv_path):
    grouped = OrderedDict()
    with open(csv_path, encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            grouped.setdefault(row["message"], []).append((row["condition"], row["label"] == "1"))
    return grouped


def to_jsonl_rows(grouped, template=None):
    rows = []
    for message, labeled in grouped.items():
        questions = {"c%d" % i: trigger_question(cond, template) for i, (cond, _) in enumerate(labeled)}
        expected = {"c%d" % i: label for i, (_, label) in enumerate(labeled)}
        rows.append({"state": trigger_state(message), "questions": questions, "expected": expected})
    return rows


def teacher_by_message(path):
    """Pairs of `distill_trigger.py` grouped by message: (condition, label or None, jev)."""
    grouped = OrderedDict()
    for pair in json.loads(Path(path).read_text(encoding="utf-8"))["pairs"]:
        grouped.setdefault(pair["message"], []).append((pair["condition"], pair["label"], pair["jev"]))
    return grouped


def blended_true(label, jev, weight):
    """Target P(true): `weight` of Jev plus the rest of the hand label; Jev alone when unlabeled."""
    if label is None:
        return jev
    return weight * jev + (1 - weight) * (1.0 if label else 0.0)


def to_teacher_rows(grouped, weight, template=None):
    rows = []
    for message, scored in grouped.items():
        questions = {"c%d" % i: trigger_question(cond, template) for i, (cond, _, _) in enumerate(scored)}
        gold = {}
        for i, (_, label, jev) in enumerate(scored):
            p = blended_true(label, jev, weight)
            gold["c%d" % i] = {"probabilities": {"true": p, "false": 1 - p}}
        rows.append({"state": trigger_state(message), "questions": questions, "gold": gold})
    return rows


def split(grouped, val_fraction, seed):
    messages = list(grouped)
    random.Random(seed).shuffle(messages)
    n_val = int(len(messages) * val_fraction)
    val = set(messages[:n_val])
    train = OrderedDict((m, grouped[m]) for m in grouped if m not in val)
    held = OrderedDict((m, grouped[m]) for m in grouped if m in val)
    return train, held


def write_jsonl(rows, path):
    with open(path, "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--data", default=str(DATA_DIR / "trigger_train.csv"))
    parser.add_argument("--work-dir", required=True, help="Directory outside the repo for JSONL and checkpoint.")
    parser.add_argument("--base", default="multilingual")
    parser.add_argument("--epochs", type=int, default=3)
    parser.add_argument("--micro-batch", type=int, default=8)
    parser.add_argument("--grad-accum", type=int, default=2)
    parser.add_argument("--loss", default="soft-ce", choices=["soft-ce", "rlcd"])
    parser.add_argument("--device", default="auto")
    parser.add_argument("--val-fraction", type=float, default=0.15)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--laya-train", default="laya-train", help="Path to the laya-train executable.")
    parser.add_argument("--encoder-lr", type=float, help="laya-train --encoder-lr (its default when omitted).")
    parser.add_argument("--head-lr", type=float, help="laya-train --head-lr (its default when omitted).")
    parser.add_argument("--label-smoothing", type=float, help="laya-train --label-smoothing.")
    parser.add_argument("--prompt", help="Instruction template with {condition}; default tasks.TRIGGER_INSTRUCTIONS.")
    parser.add_argument("--teacher", help="distill_trigger.py output; trains on soft Jev targets instead of --data.")
    parser.add_argument("--teacher-weight", type=float, default=0.5,
                        help="Share of Jev's probability in the target of hand-labeled pairs (0-1).")
    parser.add_argument("--prepare-only", action="store_true", help="Write the JSONL splits and stop.")
    args = parser.parse_args(argv)

    work = Path(args.work_dir)
    work.mkdir(parents=True, exist_ok=True)
    if args.teacher:
        grouped = teacher_by_message(args.teacher)
        to_rows = lambda part: to_teacher_rows(part, args.teacher_weight, args.prompt)  # noqa: E731
    else:
        grouped = rows_by_message(args.data)
        to_rows = lambda part: to_jsonl_rows(part, args.prompt)  # noqa: E731
    train, val = split(grouped, args.val_fraction, args.seed)
    train_path, val_path = work / "train.jsonl", work / "val.jsonl"
    write_jsonl(to_rows(train), train_path)
    write_jsonl(to_rows(val), val_path)
    print("train messages %d, validation messages %d -> %s" % (len(train), len(val), work))
    if args.prepare_only:
        return 0

    command = [
        args.laya_train, "--data", str(train_path), "--base", args.base,
        "--out", str(work / "checkpoint"), "--epochs", str(args.epochs),
        "--micro-batch", str(args.micro_batch), "--grad-accum", str(args.grad_accum),
        "--loss", args.loss, "--device", args.device, "--seed", str(args.seed),
    ]
    for flag, value in (("--encoder-lr", args.encoder_lr), ("--head-lr", args.head_lr),
                        ("--label-smoothing", args.label_smoothing)):
        if value is not None:
            command += [flag, str(value)]
    print(" ".join(command), flush=True)
    return subprocess.call(command)


if __name__ == "__main__":
    sys.exit(main())
