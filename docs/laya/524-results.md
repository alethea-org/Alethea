# #524 — Fine-tuned Laya vs Jev for reactive-trigger matching

**Result:** fine-tuning works on this hardware and lifts Laya from near-useless
zero-shot to 0.86 case-level selection accuracy on the extended eval set.
**Jev was measured on the same set (2026-11-27) and is clearly ahead** at every
threshold: selection 0.97 vs 0.86 at 0.55, recall 0.99 vs 0.88, ECE 0.044 vs
0.097. Laya only wins on latency (~40-60 ms local vs ~270 ms API) and on keeping
text in-house. Per the issue's rule, Jev stays. Draft decision below; it is not
posted on the issue.

## Setup

| | |
|---|---|
| Hardware | Apple M3, 16 GB, PyTorch MPS |
| Laya | `laya==0.5.6` (Apache 2.0), base `convaiinnovations/laya` multilingual checkpoint |
| Training | `laya-train --base multilingual --epochs 3 --micro-batch 8 --grad-accum 2 --loss soft-ce --device mps --seed 0`; 345 optimizer updates, ~20 min |
| Training data | `services/laya_sidecar/data/trigger_train.csv`: 2,412 synthetic pairs (1,176 positive), 18 topics. 85 % of messages train (1,832 items + 203 for the Noul temperature), 15 % (80 messages) validation |
| Eval set | `services/laya_sidecar/data/trigger_eval_extended.json`: 209 hand-labeled cases, 326 (message, condition) pairs, 146 positive. Includes the 9 #449 fixture cases. 8 topics (34 cases, 76 pairs) never appear in training |
| Prompt | one Noul question per condition: `¿El mensaje del paciente cumple esta condición? <condition>` (`services/laya_sidecar/tasks.py`) |
| Threshold | chosen on the validation split, never on the eval set: lowest threshold with validation precision ≥ 0.90 → **0.55** |

Training and eval share no message, and the held-out topics' conditions never
appear in training (`build_trigger_dataset.check_no_overlap`, pinned by
`services/laya_sidecar/tests/test_datasets.py`). All text is synthetic.

## Precision / recall per threshold (pairs) and selection accuracy (cases)

Selection accuracy follows `ReactiveMatch`: the highest probability at or
above the threshold must be one of the case's matching conditions, and a case
with no match must select nothing.

| threshold | fine-tuned P | fine-tuned R | fine-tuned F1 | fine-tuned selection | zero-shot P | zero-shot R | zero-shot selection |
|---|---|---|---|---|---|---|---|
| 0.30 | 0.777 | 0.904 | 0.835 | 0.866 | 0.750 | 0.473 | 0.675 |
| 0.40 | 0.775 | 0.897 | 0.832 | 0.861 | 0.757 | 0.384 | 0.636 |
| 0.50 | 0.781 | 0.877 | 0.826 | 0.857 | 0.800 | 0.356 | 0.627 |
| **0.55** | **0.785** | **0.877** | **0.829** | **0.857** | 0.800 | 0.329 | 0.608 |
| 0.60 | 0.810 | 0.877 | 0.842 | 0.871 | 0.863 | 0.301 | 0.598 |
| 0.70 | 0.825 | 0.870 | 0.847 | 0.871 | 0.864 | 0.260 | 0.579 |
| 0.80 | 0.851 | 0.863 | 0.857 | 0.880 | 0.886 | 0.212 | 0.560 |
| 0.90 | 0.902 | 0.822 | 0.860 | 0.890 | 0.900 | 0.123 | 0.517 |

At 0.55, by category (selection): clear match 0.84, near miss 0.76,
multi-trigger 0.92, no match 0.97. Held-out topics: P 0.82, R 0.79,
selection 0.82 (34 cases).

Read it honestly:

- The validation split is in-distribution and too easy, so the threshold it
  picks (0.55) is lower than the best one on the eval set. On the eval set,
  0.80-0.90 trades a little recall for clearly fewer false triggers. That is
  observed after the fact, not tuned; choosing it would mean using the eval
  set for calibration. A product decision on the precision/recall trade-off
  is needed, or a harder validation set.
- Most errors are confident false positives on near misses that share the
  topic (a nap vs. insomnia 0.88/0.90, a mother-in-law vs. the mother 0.91,
  a normal door check vs. compulsive checking 0.94), and misses on paraphrases
  the training data does not cover (`celos`, `ejercicio`, `ira` by hitting a
  wall). More near-miss training pairs are the obvious next iteration.

## Calibration

| | ECE (10 bins) | Brier |
|---|---|---|
| fine-tuned | 0.097 | 0.119 |
| zero-shot | 0.223 | 0.260 |

On its own calibration slice `laya-train` reported accuracy 0.59 → 0.92 and
ECE 0.305 → 0.046 (in-distribution, not held out).

## Latency (one request per burst, warm, 209 calls)

| | p50 | p95 | max |
|---|---|---|---|
| fine-tuned, M3 MPS | 39 ms | 61 ms | 359 ms (first call) |
| fine-tuned, M3 CPU (Docker default) | 63 ms | 104 ms | 140 ms |
| zero-shot, M3 MPS | 32 ms | 50 ms | 74 ms |

CPU and MPS probabilities agree to 1e-4. Measured in-process; through the
sidecar HTTP the live regression (`mix test --only laya_sidecar`) passed on
CPU with the same floors.

## Jev

Measured 2026-11-27 with `eval_trigger.py --backend jev` (model `jev-latest`,
served as `jev-1.14.0`), same eval set, same production prompt as
`Alethea.AI.TriggerMatcher.Jev`, 209 calls, 1 API timeout retried.

| threshold | Jev P | Jev R | Jev F1 | Jev selection | Laya fine-tuned selection |
|---|---|---|---|---|---|
| 0.15 (Jev's validation pick) | 0.829 | 0.993 | 0.903 | 0.943 | — |
| 0.30 | 0.901 | 0.993 | 0.945 | 0.962 | 0.866 |
| 0.50 | 0.942 | 0.993 | 0.967 | 0.971 | 0.857 |
| **0.55** | **0.942** | **0.993** | **0.967** | **0.971** | **0.857** |
| 0.70 | 0.960 | 0.980 | 0.970 | 0.971 | 0.871 |
| 0.80 | 0.979 | 0.952 | 0.965 | 0.971 | 0.880 |
| 0.90 | 0.985 | 0.918 | 0.950 | 0.957 | 0.890 |

At its validation threshold (0.15), by category: clear match 1.00, near miss
0.84, multi-trigger 0.95, no match 0.97; held-out topics selection 0.88 (Laya
0.82). Calibration: ECE 0.044, Brier 0.028 (Laya 0.097 / 0.119). Latency over
the API: p50 268 ms, p95 369 ms, max 782 ms (Laya local p50 39-63 ms).

## Round 2 (T5): pushing fine-tuned Laya toward Jev

Every config and the threshold were chosen on a new hard synthetic validation
set (`services/laya_sidecar/data/trigger_val_hard.json`: 121 cases / 183
pairs, near misses on the same topic, slang, negation, past vs present, third
person, multi-trigger, 4 validation-only topics), disjoint from the eval set
and the training data. The eval set was read once, for the final candidate.

Round-2 data (`trigger_train.csv`, `build_trigger_dataset.py --version 2`):
4,183 pairs (44 % positive), adding slang positives, hard near misses per
topic, 8 training-only topics and reported-speech / past-tense negatives.

| config | change | hard-val selection | thr | P / R | near miss | val-only | ECE |
|---|---|---|---|---|---|---|---|
| round-1 checkpoint | — | 0.719 | 0.65 | 0.63 / 0.86 | 0.62 | 0.75 | 0.21 |
| A | round-2 data, soft-ce, 3 epochs | 0.818 | 0.95 | 0.80 / 0.72 | 0.89 | 0.75 | 0.20 |
| B | A + prompt "Condición indicada por el profesional: {condition}. ¿El paciente cuenta que esto le pasa a él mismo, ahora o recientemente?" | 0.826 | 0.35 | 0.71 / 0.77 | 0.85 | 0.75 | 0.17 |
| **C** | B + label smoothing 0.1 | **0.835** | 0.90 | 0.84 / 0.72 | 0.94 | 0.75 | 0.11 |
| D | C + encoder LR 5e-5 | 0.835 | 0.90 | 0.74 / 0.79 | 0.83 | 0.67 | 0.16 |
| E | C + 5 epochs | stopped by the user in epoch 1 (machine overheating) | | | | | |

C and D tie on selection; the pre-declared tie-break (hard-val F1, the same
order the threshold search uses) picks C (0.773 vs 0.762).

### Final candidate (C) on the eval set — eval run 1 of 3

| | selection | P | R | ECE | held-out selection | near miss | p50 latency |
|---|---|---|---|---|---|---|---|
| Laya round 2 (C) at 0.90 (hard-val pick) | 0.861 | 0.860 | 0.801 | 0.060 | 0.68 | 0.93 | 27 ms (MPS) |
| Laya round 1 at 0.55 | 0.857 | 0.785 | 0.877 | 0.097 | 0.82 | 0.76 | 39 ms (MPS) |
| Jev at 0.55 | 0.971 | 0.942 | 0.993 | 0.044 | — | — | 268 ms (API) |
| Jev at 0.15 (its validation pick) | 0.943 | 0.829 | 0.993 | 0.044 | 0.88 | 0.84 | 268 ms (API) |

Round 2 cuts false triggers (precision 0.79 → 0.86, near misses 0.76 → 0.93)
and halves calibration error, but loses recall (0.88 → 0.80) and generalizes
worse to unseen topics (held-out selection 0.82 → 0.68). The hard-val
threshold (0.90) is also on the conservative side for the eval set: at 0.50
the same checkpoint scores selection 0.885 / P 0.86 / R 0.88 (read after the
run, not used to choose anything). In every row Laya stays well below Jev on
selection and recall.

## Round 3 (T6): Jev as teacher (distillation)

`training/distill_trigger.py` sent the 1,136 synthetic training messages to Jev
(`jev-latest`), each with its labeled conditions plus 2 random unlabeled ones:
6,455 pairs, Jev probability per pair, recorded in
`services/laya_sidecar/data/trigger_train_jev.json`. Only training text was sent;
the eval set and the hard validation set were not. Jev agrees with the hand label
on 88.7 % of the labeled pairs; most disagreements are hand negatives Jev scores
≥ 0.5 (325), because its prompt also counts a mention of the condition.

Config F = C's prompt, trained with `train_trigger.py --teacher --teacher-weight 0.5`
(target = half Jev, half hand label; Jev alone for unlabeled pairs), 3 epochs, 33 min.

| config | hard-val selection | thr | P / R | near miss | val-only | ECE |
|---|---|---|---|---|---|---|
| C (round 2) | **0.835** | 0.90 | 0.84 / 0.72 | 0.94 | 0.75 | 0.11 |
| F (distilled) | 0.802 | 0.50 | 0.79 / 0.76 | 0.81 | 0.67 | 0.12 |

F is below C on the hard validation set, so it was not run on the eval set
(eval runs used: 1 of 3).

## Round 4 (T7): multilingual cross-encoder reranker instead of Laya

`training/train_reranker.py` fine-tunes `BAAI/bge-reranker-v2-m3` (XLM-R large,
568M parameters, Apache 2.0) as a one-logit classifier on the round-2
`trigger_train.csv`: binary cross-entropy, 2 epochs, lr 2e-5, batch 16, word
embeddings frozen (312M trainable), 524 steps, 13.5 min on M3 MPS. Input is
(condition, message); the probability is the sigmoid of the logit
(`eval_trigger.py --backend reranker`). Same selection rule as round 2.

| | hard-val selection | thr | P / R | near miss | val-only | ECE |
|---|---|---|---|---|---|---|
| reranker zero-shot | 0.529 | 0.05 | 0.58 / 0.10 | 0.91 | 0.58 | 0.38 |
| Laya C (round 2) | 0.835 | 0.90 | 0.84 / 0.72 | 0.94 | 0.75 | 0.11 |
| **reranker fine-tuned** | **0.884** | 0.15 | 0.81 / 0.92 | 0.81 | 0.75 | 0.12 |

It beats C, so it got eval run 2 of 3, at its hard-val threshold 0.15:

| | selection | P | R | ECE | held-out selection | near miss | p50 latency |
|---|---|---|---|---|---|---|---|
| **reranker fine-tuned at 0.15** | **0.943** | **0.906** | 0.925 | 0.081 | 0.85 | **0.95** | 30 ms (MPS) |
| Laya round 2 (C) at 0.90 | 0.861 | 0.860 | 0.801 | 0.060 | 0.68 | 0.93 | 27 ms (MPS) |
| Jev at 0.15 (its validation pick) | 0.943 | 0.829 | 0.993 | 0.044 | 0.88 | 0.84 | 268 ms (API) |
| Jev at 0.55 | 0.971 | 0.942 | 0.993 | 0.044 | — | — | 268 ms (API) |

The reranker ties Jev's selection at the threshold each chose on its own
validation data, with fewer false triggers (P 0.91 vs 0.83, near misses 0.95
vs 0.84) but more missed ones (R 0.92 vs 0.99) and slightly worse transfer to
unseen topics (0.85 vs 0.88) and calibration. Jev's best threshold on the eval
set (0.55, read after the fact) is still ahead at 0.971. The checkpoint (~2.2 GB)
is not committed. The sidecar serves it with `LAYA_TRIGGER_MATCH_BACKEND=reranker`
(the app reads the same variable and uses threshold 0.15); through the sidecar
on an M3 CPU, the live Elixir regression (`mix test --only laya_sidecar`)
passes with the reranker floors and a 4-candidate request takes p50 117 ms /
p95 126 ms.

## Decision for #524 (draft, not posted)

Fine-tuned Laya does **not** reach Jev after two rounds: best eval selection
0.861 and recall 0.801 at its chosen threshold against Jev's 0.971 / 0.993.
Per the issue ("Si Laya no alcanza a Jev, se cierra la issue con los números y
se mantiene Jev"), Jev stays the default. The Laya adapter and sidecar stay
opt-in (`TRIGGER_MATCHER_PROVIDER=laya`) with the round-1 checkpoint and its
0.55 threshold: round 2 trades recall and unseen-topic transfer for precision,
so it is not shipped. Distilling Jev's probabilities into Laya (round 3) did
not help either: hard-val selection 0.802 against round 2's 0.835. A fine-tuned
multilingual reranker (round 4) closes most of the gap (0.943 vs Jev 0.943 at
their own validation thresholds, 0.971 at Jev's best). Decision (user,
2026-11-30): the reranker replaces Jev in production while the TypeSafe account
has no funds (it answers 402 Payment Required); Jev stays the code default.

## Reproduce

See `services/laya_sidecar/README.md`, "Reproducing the checkpoint". The
checkpoint (~1.3 GB) is not committed. Recorded per-pair probabilities:
`services/laya_sidecar/data/trigger_eval_laya_scores.json` (replayed by
`test/alethea/ai/trigger_matcher/laya_eval_set_test.exs`).
