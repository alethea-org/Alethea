# 524 — Laya fine-tuned as local Trigger reactivo matcher

Objective: replace Jev (TypeSafe, external) with a fine-tuned Laya served as an own sidecar, if it matches Jev on the eval set.
Branch: `feat/524-laya-trigger-matcher` (base `origin/main` 5705e1b). Delivery: ask-on-risk. Runner: `mix test`; Python sidecar tests with pytest inside `services/`.

## Specs

- S1 (issue #524, verbatim): "Dataset de entrenamiento sintético con tripletas (mensaje del paciente, condición del trigger, sí/no) en español rioplatense: coincidencias claras, casi-coincidencias, mensajes con varios triggers y mensajes sin relación. **Nunca con mensajes de pacientes reales.** El set de evaluación existente (`test/support/trigger_matcher_eval_set.ex`, #449) queda como conjunto de prueba y no se usa para entrenar."
- S2: "Ampliar el set de evaluación a unos 200 casos etiquetados a mano, con condiciones escritas como las escribiría un profesional."
- S3: "Ajuste fino del checkpoint multilingüe de Laya (`laya-train`), con calibración del umbral global." First verify `laya-train` runs on this Mac (MPS/CPU); if it needs CUDA, stop and report the blocker with evidence.
- S4: "Comparación Laya ajustado vs Jev sobre el mismo set: precision/recall por umbral, latencia y calibración. Si Laya no alcanza a Jev, se cierra la issue con los números y se mantiene Jev."
- S5: "Adapter `Alethea.AI.TriggerMatcher.Laya` que implementa el mismo `@callback match/2` (`trigger_matcher_behaviour.ex:20`), servido como sidecar propio (mismo patrón que `services/emotion_sidecar`) y seleccionable desde `runtime.exs` sin API key externa."
- S6: "Tener en cuenta #493 (contexto conversacional reciente): el formato de entrada del adapter no debe impedir sumar ese contexto después."
- S7: Acceptance criteria (verbatim):
  - "El dataset sintético de entrenamiento, el set de evaluación ampliado y el script de entrenamiento y evaluación quedan en el repo."
  - "Ningún mensaje de paciente real se usa para entrenar ni evaluar."
  - "Hay un resultado escrito con precision/recall por umbral, latencia y calibración de Laya ajustado vs Jev, y la decisión queda registrada en esta issue."
  - "Si se elige Laya: `Alethea.AI.TriggerMatcher.Laya` implementa `match/2`, corre en infraestructura propia y ningún texto del paciente sale a terceros."
  - "`runtime.exs` permite elegir Laya sin `TYPESAFE_API_KEY`; Jev y Disabled siguen funcionando."
  - "Tests del adapter (respuesta válida, error y timeout del sidecar → la respuesta al paciente sale igual, sin trigger) y regresión del set de evaluación contra el umbral elegido."
- S8 (shared-service constraint, from #527): the sidecar must be generic enough to host a second decision task later (speaker roles, #527): task/checkpoint selected per request or per route, not hardcoded to triggers only.

## Tasks

| ID | Specs | Route | Status | Commit |
|----|-------|-------|--------|--------|
| T1 | S3 | delegated (parallel with #527) | done (MPS verified, L2) | no code |
| T2 | S1, S2 | delegated | done | 6cb43f1 |
| T3 | S3, S4, S7 | delegated | done (Jev unmeasured) | 6cb43f1 |
| T4 | S5, S6, S7, S8 | delegated | done | fadf39f, 3c55556 |
| T5 | S3, S4 | delegated | done (Laya below Jev; round 2 not shipped) | a2ab349, 522cd02 |
| T6 | S3, S4 | inline | done (distillation below C; not shipped) | d0cc763 |
| T7 | S3, S4 | inline | done (reranker ties Jev at validation thresholds) | 423aa92 |
| T8 | S5, S7 | inline | done (sidecar serves the reranker; app threshold per backend) | see L24 |

Route evidence: Writer trigger (a) — runs in parallel with `feat/527-laya-speaker-roles`, disjoint worktree.
Posting the result/decision on issue #524 is a publish action: draft it in `docs/`, parent asks the user before posting.

## Log

- L1 (2026-11-27, user): "podemos hacer las issues de laya y finetunearlas?" → "sí. Y en otro worktree hacé 527, así los hacemos en simultáneo"
- L2 (T1): Laya is `NandhaKishorM/laya` on GitHub (the issue's `convaiinnovations` is the Hugging Face org), PyPI `laya==0.5.6`. `laya-train` and `laya-serve` are real console scripts (`pyproject.toml` `[project.scripts]`). Installed in a Python 3.12 venv outside the repo; torch 2.15.0, `torch.backends.mps.is_available() == True` on the M3/16 GB. Tiny run (40 rows, 2 epochs, MPS) finished in 75 s. Verdict: fine-tuning runs here, T2-T4 proceed. `laya-train` CSV mode only builds one choice question, so per-row conditions go through its JSONL format (`{state, questions, expected}`), converted from the committed CSV by `train_trigger.py`.
- L3 (T2): training CSV = 2,412 synthetic pairs over 18 topics (`build_trigger_dataset.py`, deterministic, seed 0); related-topic pairs never used as negatives to keep labels clean. Extended eval set = 209 hand-labeled cases / 326 pairs (incl. the 9 #449 cases), 8 held-out topics. Overlap check enforced and tested.
- L4 (T3): full run 3 epochs, 345 updates, ~20 min on MPS. Threshold chosen on validation (precision ≥ 0.90) = 0.55. Eval at 0.55: pair P 0.785 / R 0.877, selection 0.857 (zero-shot 0.608), held-out topics selection 0.82, ECE 0.097 (zero-shot 0.223), latency p50 39 ms MPS / 63 ms CPU. Jev unmeasurable: no `TYPESAFE_API_KEY`, no Jev P/R recorded in repo docs. Written to `docs/laya/524-results.md` (not posted). T4 proceeds because Jev cannot be measured.
- L5 (T4): adapter RED observed (7/7 failing, module undefined) then GREEN; runtime RED (4 Laya tests failing, 3 previous-behavior tests passing) then GREEN. `TRIGGER_MATCHER_PROVIDER=laya|jev` (default jev) keeps `TRIGGER_MATCHER_ENABLED` semantics. Live eval regression against a local CPU sidecar passed. Existing sentiment regression (`telegram_message_worker_reactive_triggers_test.exs:104`) covers the matcher slot for any adapter. `.env.example` could not be edited (read/write denied by a permission rule) — LAYA_* vars documented in the sidecar README and trigger docs instead.
- L6 (verifier probes): regression tests pin existing behavior (no RED expected, none observed): auth token missing/blank/`SIDECAR_AUTH_DISABLED=1` raise SystemExit; predictor error with patient text -> 503 without the text; `TRIGGER_MATCHER_PROVIDER=bogus` with `TRIGGER_MATCHER_ENABLED=false` fails boot. Commit 0499408.
- L7 (2026-11-27, user): "sí sí, intentemos fine tunearlo al máximo"
- L8 (T5): hard validation set `services/laya_sidecar/data/trigger_val_hard.json` (121 cases / 183 pairs, 4 val-only topics), disjoint from eval and training (extended `check_no_overlap` + tests). Selection metric on hard val chooses configs and threshold (`eval_trigger.py --hard-val --hard-val-only`, never reads the eval set). Round-1 checkpoint on hard val: selection 0.719 at 0.65 (near-miss 0.62). Config A (round-2 data: +slang positives, hard near misses, 8 training-only topics, reported-speech/past negatives, 4,183 pairs; soft-ce, 3 epochs, default LR, no val split; 34 min): hard-val selection 0.818 at 0.95, P 0.80 / R 0.72, near-miss 0.89, ECE 0.196 — better but overconfident.
- L9 (T5): committed hard val + round-2 data/tooling as a2ab349. Config B (round-2 data + prompt "Condición indicada por el profesional: {condition}. ¿El paciente cuenta que esto le pasa a él mismo, ahora o recientemente?") was killed by Claude Code during epoch 1 because the system ran critically low on memory; not restarted (needs the coordinator/user to allow it). Eval runs used in round 2: 0 of 3. T5 paused.
- L10 (2026-11-29, user): "sí seguí el entrenamiento"
- L11 (T5): config B rerun (round-2 data + self/current prompt, 18 min): hard-val selection 0.826 at 0.35, P 0.71 / R 0.77, near-miss 0.85, multi 0.94, ECE 0.172 — small gain over A and a saner threshold; prompt B kept. Config C = B + label smoothing 0.1 running.
- L12 (T5): config C (B + label smoothing 0.1, 25 min): hard-val selection 0.835 at 0.90, P 0.84 / R 0.72, near-miss 0.94, clear 0.66, ECE 0.115 — best so far; smoothing kept. Config D = C + encoder LR 5e-5 (laya-train default 2.5e-5) running.
- L13 (T5): config D (C + encoder LR 5e-5, 22 min): hard-val selection 0.835 at 0.90 (tie, no gain), P 0.74 / R 0.79, ECE 0.159, val-only 0.67 — LR change rejected (1st non-improving config). Config E = C + 5 epochs running.
- L14 (2026-11-29, user): "dale" (answer to: stop E and measure the best of C/D against Jev). Config E (C + 5 epochs) stopped during epoch 1 (machine overheating), not restarted. C vs D tie on hard-val selection 0.835; tie-break = hard-val F1 (same order as `choose_threshold_on_hard_val`: selection, then F1): C 0.773 > D 0.762 → C. Eval-set run 1 of 3 on C at its hard-val threshold 0.90.
- L15 (T5): eval run 1 of 3 (only one used) on C at 0.90: selection 0.861, P 0.860, R 0.801, ECE 0.060, held-out selection 0.68, near miss 0.93, p50 27 ms MPS. Jev 0.971 / 0.942 / 0.993 at 0.55 — Laya does not reach Jev. Jev stays default; round-1 checkpoint and 0.55 stay for the opt-in Laya provider (round 2 loses recall and held-out transfer), so runtime.exs and fixtures unchanged. Results in docs/laya/524-results.md. Next lever (not done, needs the key): Jev-teacher distillation.
- L16 (2026-11-29, user): "lo intentamos" (answer to: try Jev-teacher distillation, sending the synthetic training text to TypeSafe, or close #524).
- L17 (T6): `laya-train` accepts soft targets through `gold.probabilities` (`laya/train.py:target_from_gold`), not through `expected`. Added `training/distill_trigger.py` (the 1,136 training messages, each with its labeled conditions plus 2 random unlabeled ones, scored by Jev) and `train_trigger.py --teacher/--teacher-weight` (target = weight·Jev + (1−weight)·hand label; Jev alone for unlabeled pairs). Tests `tests/test_distill.py`. Selection on hard val as in T5; eval runs left: 2 of 3.
- L18 (T6): prod key (Fly `alethea-prod`) got HTTP 402 Payment Required from TypeSafe; labeled with a second key the user supplied. 6,455 pairs (4,183 labeled + 2,272 unlabeled), 0 timeouts. Jev agrees with the hand label on 88.7 %; 325 hand negatives Jev scores ≥ 0.5 (its prompt also counts "menciona"), 149 hand positives it scores < 0.5. Config F = prompt B + teacher weight 0.5 running.
- L19 (T6): config F (prompt B + teacher weight 0.5, 33 min): hard-val selection 0.802 at 0.50, P 0.79 / R 0.76, near-miss 0.81, val-only 0.67, ECE 0.123 — below C (0.835). Pre-declared rule: not run on the eval set (1 of 3 used). #524 closes with Jev as default; decision draft in docs/laya/524-results.md, not posted.
- L20 (2026-11-30, user): "probemos reranker" (answer to: fine-tune a multilingual reranker such as `bge-reranker-v2-m3` as the matcher instead of Laya; it replaces Jev with a model other than the Laya the issue names).
- L21 (T7): `training/train_reranker.py` (HF sequence classifier, 1 logit, BCE on trigger_train.csv, embeddings frozen, 2 epochs, lr 2e-5, batch 16) and `eval_trigger.py --backend reranker`. Same selection rule as T5: hard-val selection vs C 0.835; eval set only if it beats C (runs left 2 of 3). Zero-shot baseline then fine-tune running.
- L22 (T7): zero-shot reranker hard-val 0.529; fine-tuned (13.5 min) hard-val selection 0.884 at 0.15 > C 0.835 → eval run 2 of 3: selection 0.943, P 0.906, R 0.925, ECE 0.081, held-out 0.85, near miss 0.95, p50 30 ms MPS. Jev 0.943 at its val threshold 0.15, 0.971 at 0.55. Not wired into the sidecar; decision pending user.
- L23 (2026-11-30, user): "sí. Intentemos que reemplace a JEV mientras no tengamos plata." (answer to: wire the reranker into the sidecar as a local alternative to Jev).
- L24 (T8): sidecar `LAYA_TRIGGER_MATCH_BACKEND=laya|reranker` (`reranker.py` shared with eval, `tasks.trigger_condition`); app reads the same variable for its threshold (0.55 / 0.15), unknown value fails boot. RED observed: sidecar tests import error, runtime config 2/10 failing; then GREEN (31 Python, 38 Elixir matcher tests). Recorded reranker scores `trigger_eval_reranker_scores.json` replayed with floors 0.94/0.90/0.92. Live: local CPU sidecar + `mix test --only laya_sidecar` with the reranker passed; p50 117 ms (4 candidates, M3 CPU). Production switch (env + hosting the 2.2 GB checkpoint) not done: deploy is the user's decision.
- L25 (2026-11-30): published as one PR with size:exception (user choice): #532, branch merged with origin/main (962f5dd), precommit 3297/0.
- L26 (2026-12-02, user): sidecar sizing "Achicar a 2 GB + suspend". bf16 copy (1.1 GB): hard-val selection 0.884 (= fp32), but M3 CPU latency p50 512 / p95 1155 ms vs fp32 117 ms. int8 dynamic quantization rejected: 17/326 eval pairs move > 0.1 (max 0.84), peak RSS ~2.5 GB. `vegaml==0.20.1` no longer has files on PyPI (Docker build would fail) → pinned 0.20.2. Venv and checkpoints moved out of tmp to ~/Desktop/Prog/alethea-models.
