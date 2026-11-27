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

## Decision for #524 (draft, not posted)

Laya fine-tuned on synthetic data does **not** reach Jev: Jev leads on
selection (0.97 vs 0.86 at 0.55), recall (0.99 vs 0.88), near misses and
calibration at every threshold. Per the issue ("Si Laya no alcanza a Jev, se
cierra la issue con los números y se mantiene Jev"), Jev stays the default.
The Laya adapter and sidecar stay in the tree, opt-in
(`TRIGGER_MATCHER_PROVIDER=laya`), for a second training round with more
near-miss pairs and for the speaker-role task of #527.

## Reproduce

See `services/laya_sidecar/README.md`, "Reproducing the checkpoint". The
checkpoint (~1.3 GB) is not committed. Recorded per-pair probabilities:
`services/laya_sidecar/data/trigger_eval_laya_scores.json` (replayed by
`test/alethea/ai/trigger_matcher/laya_eval_set_test.exs`).
