"""Fine-tune a multilingual cross-encoder reranker as the trigger matcher (#524, round 4).

Same job as the Laya checkpoint: read (condition, patient message) together and return the
probability that the message meets the condition. The base is a Hugging Face sequence
classifier with one logit (default `BAAI/bge-reranker-v2-m3`); training uses binary
cross-entropy on `data/trigger_train.csv`. The word embeddings stay frozen to keep the
optimizer within 16 GB on an M3.

The evaluation set and the hard validation set are never read here; `eval_trigger.py
--backend reranker` scores the checkpoint.

Usage (from the repository root, venv with torch and transformers):
    python -m services.laya_sidecar.training.train_reranker --work-dir /path/outside/repo
"""
import argparse
import csv
import math
import random
import sys
import time
from pathlib import Path

from services.laya_sidecar.training.train_trigger import DATA_DIR

DEFAULT_BASE = "BAAI/bge-reranker-v2-m3"


def load_pairs(path):
    with open(path, encoding="utf-8") as handle:
        return [(row["condition"], row["message"], float(row["label"] == "1")) for row in csv.DictReader(handle)]


def batches(pairs, size, seed, epoch):
    order = list(pairs)
    random.Random(seed * 1000 + epoch).shuffle(order)
    for start in range(0, len(order), size):
        yield order[start:start + size]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--data", default=str(DATA_DIR / "trigger_train.csv"))
    parser.add_argument("--work-dir", required=True)
    parser.add_argument("--base", default=DEFAULT_BASE)
    parser.add_argument("--epochs", type=int, default=2)
    parser.add_argument("--batch", type=int, default=16)
    parser.add_argument("--lr", type=float, default=2e-5)
    parser.add_argument("--max-len", type=int, default=160)
    parser.add_argument("--device", default="mps")
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args(argv)

    import torch
    from transformers import AutoModelForSequenceClassification, AutoTokenizer, get_linear_schedule_with_warmup

    torch.manual_seed(args.seed)
    tokenizer = AutoTokenizer.from_pretrained(args.base)
    model = AutoModelForSequenceClassification.from_pretrained(args.base, num_labels=1).to(args.device)
    model.get_input_embeddings().weight.requires_grad_(False)
    params = [p for p in model.parameters() if p.requires_grad]
    optimizer = torch.optim.AdamW(params, lr=args.lr, weight_decay=0.01)

    pairs = load_pairs(args.data)
    steps = args.epochs * math.ceil(len(pairs) / args.batch)
    scheduler = get_linear_schedule_with_warmup(optimizer, int(0.1 * steps), steps)
    loss_fn = torch.nn.BCEWithLogitsLoss()
    print("pairs %d, steps %d, trainable params %.0fM" % (len(pairs), steps, sum(p.numel() for p in params) / 1e6), flush=True)

    model.train()
    step, started = 0, time.time()
    for epoch in range(args.epochs):
        for batch in batches(pairs, args.batch, args.seed, epoch):
            encoded = tokenizer([c for c, _, _ in batch], [m for _, m, _ in batch], padding=True,
                                truncation=True, max_length=args.max_len, return_tensors="pt").to(args.device)
            labels = torch.tensor([y for _, _, y in batch], device=args.device)
            loss = loss_fn(model(**encoded).logits.squeeze(-1), labels)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params, 1.0)
            optimizer.step()
            scheduler.step()
            optimizer.zero_grad()
            step += 1
            if step % 25 == 0:
                print("epoch %d step %d/%d loss %.4f %.0fs" % (epoch, step, steps, loss.item(), time.time() - started), flush=True)

    out = Path(args.work_dir) / "checkpoint"
    model.save_pretrained(out)
    tokenizer.save_pretrained(out)
    print("saved -> %s" % out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
