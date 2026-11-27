# Patient tabs: one patient view with a tab bar

Objective: replace the per-patient action buttons with a tab bar inside one LiveView (`DashboardLive`), split "Mi semana" from the patient view, and fix the patient search.
Branch: `feat/patient-tabs` · Delivery: `ask-on-risk` · Runner: `mix test` / `mix precommit`.

## Specs

- **S1 — Tab bar.** "cambiar todos los botones de "notas clínicas", "sesiones grabadas", "triggers" y "nueva conducta objetivo", por un navbar de pestañas que vaya debajo del nombre del paciente". Tabs, in order: Resumen · Conversación · Chat clínico · Notas clínicas · Sesiones grabadas · Triggers · Conductas objetivo · Configuración (Q2, Q3).
- **S2 — One LiveView.** "q1: todo en una sola liveview." Tabs switch with `live_patch`; each tab has its own URL (`/dashboard/patients/:id/<tab>`); old URLs redirect to their tab (Q8).
- **S3 — Chat clínico.** "el botón de consulta clínica no esté en esta vista [Mis pacientes] sino que esté en la vista de dashboard ... una pestaña que sea "chat clínico"".
- **S4 — Conversación.** "otra pestaña que sea chat en el que se va a poder ver de forma más grande la conversación que tiene el paciente en telegram". States (Q11): not invited → invite panel; invited, no messages → "Todavía no hay mensajes"; with messages → explicit "Descifrar conversación" (audited, Q6), then the chat full size.
- **S5 — Remove "Sesión y chat".** "la sección en Sesión y chat desaparecerla". Its content moves: chat → Conversación; schedule, timezone → Configuración; Telegram invite → Conversación while not invited, re-invite → Configuración ("eso lo dejamos en la venta de conversación cuando el paciente todavía no fue invitado. Si hay que reinvitar al paciente, ahí sí desde ajustes.").
- **S6 — Configuración.** "configuración que ahí pondríamos la vista en la que se configuran las cosas del paciente, por ejemplo el horario de su consulta, su key de encriptación, y lo que sea que se te ocurra". Contents (Q10): session day/time, timezone, alias, Telegram status + re-invite, vault status (never key material, Q9), archive patient. No cryptographic deletion.
- **S7 — Conductas objetivo tab.** List of target behaviors (moved out of Resumen) with the "Nueva conducta objetivo" button inside (Q4).
- **S8 — Patient search works.** "no funciona el buscador del dashboard. Tiene que funcionar si buscás al paciente."
- **S9 — Directory, and the week above the patient (Q12; Q13 revised in L8).** "Mis pacientes" = directory: grid wrapping in rows, search + filters, urgent first; card fully clickable to Resumen, no "Consulta clínica" button (Q7). "Dashboard" = my week: needs-attention + week agenda, no 30-card grid. "prefiero que la parte de mi semana esté encima del dashboard del paciente, que sea la misma vista, entonces el profesional puede cambiar fácil de paciente": the week stays on top when a patient is open, the selected slot is highlighted, the patient view (name, switcher, tabs) sits below; bot settings only with no patient open.

## Tasks

| ID | Specs | Route | Status | Commit |
|---|---|---|---|---|
| T1 | S8, S9 (Mis pacientes card) | inline | done (GREEN: index_test 3 new) | 33b6ac9 |
| T2 | S9 (Mi semana vs patient view, header) | inline | done (GREEN: tabs_test S9, L8 revision) | 92b3240, next |
| T3 | S1, S2 (tab bar, `:tab` param, Resumen) | inline | done (GREEN: tabs_test S1/S2) | 92b3240 |
| T4 | S4, S5 (Conversación) | inline | done (GREEN: tabs_test S4) | 92b3240 |
| T5 | S5, S6 (Configuración) | inline | done (GREEN: tabs_test S6) | 92b3240 |
| T6 | S7 (Conductas objetivo) | inline | done (GREEN: tabs_test S7) | 92b3240 |
| T7 | S3, S1 (embed Chat clínico, Notas, Sesiones, Triggers via `live_render`) | inline | done (GREEN: tabs_test embedded) | 92b3240 |
| T8 | S2 (old routes redirect + tests moved) | inline | pending | |

Route evidence: no Writer trigger (units depend on the shared tab shell); parent works inline.

## Log

- **L1 (2026-11-27, user):** "listo, ya estoy adentro. Me gustaría que el botón de consulta clínica no esté en esta vista[Image #13] sino que esté en la vista de dashboard. O sea, cuando esté en el dashboard del paciente que haya una pestaña que sea "chat clínico". Para eso deberíamos cambiar todos los botones de "notas clínicas", "sesiones grabadas", "triggers" y "nueva conducta objetivo", por un navbar de pestañas que vaya debajo del nombre del paciente y en esas pestañas agregamos chat clínico y otra pestaña que sea chat en el que se va a poder ver de forma más grande la conversación que tiene el paciente en telegram. O sea la sección en Sesión y chat desaparecerla. Haceme un /grill-me de esto"
- **L2 (user):** "q1: todo en una sola liveview. q2: falta configuración ... q5:Yo diría que va todo en ajustes, excepto la invitación a telegram ... otra cosa que agregar es que no funciona el buscador del dashboard. Tiene que funcionar si buscás al paciente. La gran pregunta es qué pasa si tenemos 30 pacientes"
- **L3 (user):** "acepto todas" (Q8–Q12); "ok, probemos así y veo cómo queda" (Q13: separate screens).
- **L4 (mapping):** search bug = `phx-change` input outside a `<form>` (`patient_search.ex:92`). Mis pacientes "Dashboard" button goes to `/dashboard?patient_id=` which `:index` ignores (`patient_live/index.ex:267`). `archive_patient/1` exists, unused; no alias update fn. Triggers (2070 lines) and Review (3502) too big to convert → `live_render` children; Review and MessageView stay routes.
- **L5 (impl):** T1–T7 inline. `AletheaWeb.EmbeddedTab` runs the live_session on_mount chain for `live_render` children (children do not get router on_mount hooks); each child still authorizes the patient itself. Conversación: decrypt button always shown (mock/disconnected patients keep history access); invite block on top when not connected. Re-invite of an already connected patient: button stays disabled (existing behavior) — open question for the user. Old tests (30) moved to tab URLs by a delegated test-only writer (context backstop).
- **L6 (verify):** `mix precommit` green: 3165 tests, 5 skipped. Risk: item 2 (EmbeddedTab auth chain for live_render children). Native assess: risk high, review_due true (high_risk). Independent verifier launched on 33b6ac9..92b3240. Native review deferred until the user's UI feedback settles the candidate. T8 narrowed: in-app links now point to tabs (MessageView back link, triggers card, New cancel → conductas); old standalone routes still serve (≈300 tests reach them) — full redirect pending.
- **L7 (verifier):** security of embedded children confirmed (signed child session, hooks redirect before render, children re-authorize patient). Blocker 1 (decrypted chat blank after tab round trip) fixed in a4e90b3 with regression tests; settings events guarded. Blocker 2 = T8 (old URLs still standalone) — pending user decision on scope. Notes: extra KEK_ACCESS audit row per embedded tab open; re-invite of a connected patient still disabled (open question). `mix precommit`: 3171 passed, 5 skipped.
- **L8 (2026-11-27, user):** "prefiero que la parte de mi semana esté encima del dashboard del paciente, que sea la misma vista, entonces el profesional puede cambiar fácil de paciente" → S9 rewritten, T2 reopened; "← Mi semana" link removed.
- **L9 (2026-11-27, user):** after trying a card layout (branch `feat/patient-dashboard-layout`, kept), "hay alguna chance de volver a lo que habíamos hecho con las pestañas? era mucho más ordenado" → "Pestaña con la semana arriba" (6526b11).
- **L10 (2026-11-27, user):** "traé la emoción por cada mensaje de conversación. ... dividir el chat de telegram en dos columnas, una que sean los mensajes del chat con sus emociones y otra columna que sea el resumen de la sesión que si lo apretás te marca todos los mensajes que pertenecen a esa sesión. ... dejá sin conectar al lado de "Conversación" que lo vamos a transformar en journaling, y el invitar al lado derecho en la esquina al lado de telegram. Así queda limpio con un hoover que si le pasás el mouse por encima te tira la info de "Generá un enlace de Telegram para que el paciente se conecte a Alethea. El código de 6 dígitos vence a los 10 minutos. tu paciente todavía no se conectó a Telegram. Invitalo para empezar."" → tab renamed Journaling (`/journaling`); messages tagged with the session summary whose period contains them (client-side highlight + scroll via JS commands); summaries moved out of Resumen; status pill by the title, Invitar top-right with tooltip. Found and fixed: summaries stream was empty when entering Journaling from another tab (stream items already pruned) — reload first page on entry, regression test added. precommit: 3178 passed, 5 skipped.
- **L11 (2026-11-27, user):** "la lista desplegable "ir a otro paciente" sacala" → switcher and its `switch_patient` event removed; switching is via the week agenda (and Mis pacientes for patients without a schedule).
- **L12 (2026-11-27, user):** "En resumen volá "disparadores" y sus métricas ponelas en la pestaña de triggers" → trigger metrics card moved on top of the Triggers tab (no "Gestionar" link); entering the tab recounts.
