defmodule Alethea.Clinical do
  @moduledoc """
  Contexto clínico para guardar mensajes, leer el historial reciente y persistir resultados de IA.
  Gestiona también el ciclo de vida de sesiones y tendencias emocionales.

  **Boundary note**: journaling del paciente (mensajes, resúmenes,
  tendencias) vive acá — es distinto de `Alethea.ClinicalRecord`, que
  guarda las conductas objetivo y notas clínicas que autora el
  profesional. Son tablas separadas, sin writer compartido, sin path
  de escritura de IA hacia `target_behaviors` o `clinical_notes`.
  Cualquier archivo que importe ambos DEBE aliasear uno explícitamente,
  ej. `alias Alethea.Clinical, as: Journaling`, para evitar colisión visual.
  """

  import Ecto.Query, warn: false

  alias Alethea.Repo
  alias Alethea.Clinical.{CrisisExchange, Message, Outbox, Summary, Trend}
  alias Alethea.AI.Diagnosis
  alias Alethea.Triggers
  alias Alethea.Clinical.EmotionAnalysis
  alias Alethea.Accounts.EncryptionKey
  alias Alethea.Encryption.PatientVault
  alias Alethea.Encryption.ProfessionalKek

  @spec save_message(
          Alethea.Accounts.Patient.t(),
          String.t(),
          binary() | nil,
          String.t(),
          String.t(),
          String.t() | nil,
          String.t() | nil
        ) ::
          {:ok, Message.t()} | {:error, term()}
  def save_message(
        patient,
        text,
        dek,
        direction,
        behavior_type,
        session_id \\ nil,
        telegram_message_id \\ nil
      ) do
    with {:ok, changeset} <-
           encrypted_message_changeset(
             patient,
             text,
             dek,
             direction,
             behavior_type,
             session_id,
             telegram_message_id
           ) do
      persist(changeset, direction, patient)
    end
  end

  defp encrypted_message_changeset(
         patient,
         text,
         dek,
         direction,
         behavior_type,
         session_id,
         telegram_message_id
       ) do
    with {:ok, dek} <- get_dek(patient, dek),
         {:ok, encrypted_content} <- PatientVault.encrypt(text, dek) do
      attrs = %{
        patient_id: patient.id,
        direction: direction,
        behavior_type: behavior_type,
        encrypted_content: encrypted_content,
        timestamp: DateTime.utc_now() |> DateTime.truncate(:second),
        session_id: session_id
      }

      attrs =
        if telegram_message_id,
          do: Map.put(attrs, :telegram_message_id, telegram_message_id),
          else: attrs

      {:ok, Message.changeset(%Message{}, attrs)}
    end
  end

  # Inbound messages are the "voz del paciente" producer
  # (sdd/telegram-rag-ingestion-262, AD2): the Message row and the
  # `Clinical.Outbox` job commit atomically via `Ecto.Multi` so the
  # RAG indexer can never observe a persisted message with no
  # corresponding outbox event (or vice versa).
  #
  # Gated to `direction == "inbound"` ONLY (AD2 — key discovery): both
  # outbound call sites (`telegram_message_worker.ex`'s
  # `persist_and_enqueue_outbound/7` and `handle_crisis_path/9`)
  # already run INSIDE an enclosing `Repo.transaction`. Ecto nested
  # transactions take no savepoint — a failing inner
  # `Repo.transaction(multi)` would roll back the OUTER transaction,
  # after which the callers' own `Repo.rollback(reason)` in their
  # `else` branch could no longer run correctly. The outbound clause
  # below stays a byte-for-byte bare `Repo.insert/1` to keep that
  # path provably untouched.
  defp persist(changeset, "inbound", patient) do
    Ecto.Multi.new()
    |> Ecto.Multi.insert(:message, changeset)
    |> Oban.insert(:outbox_event, fn %{message: message} ->
      Outbox.event("patient_message_received", message, patient.professional_id)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{message: message}} ->
        {:ok, message}

      {:error, :message, changeset, _changes} ->
        # AD3: remap onto the exact `{:error, %Ecto.Changeset{}}` shape
        # the public contract (and the worker's telegram_message_id
        # duplicate-detection branch, plus
        # `AletheaJobs.SafeReason.for_log/1`'s changeset pattern match)
        # already expects from the pre-Multi bare `Repo.insert/1` path.
        {:error, changeset}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  defp persist(changeset, _direction, _patient) do
    Repo.insert(changeset)
  end

  @doc """
  Persists a `Message` for the Telegram channel (REQ-C3-worker-persists-message
  + REQ-C5-persist-inbound-message + REQ-C5-persist-outbound-reply).

  Unlike `save_message/7`, this variant takes the **foundation**
  `Alethea.Foundation.Accounts.Patient` (the row returned by
  `lookup_patient_by_chat_hash/1`) and the Telegram `message_id`. It
  resolves the legacy `Alethea.Accounts.Patient` via
  `Alethea.Foundation.Accounts.legacy_patient/1`, then delegates to
  `save_message/7` (passing `telegram_message_id` as the 7th arg) for
  the encryption + insert.

  The split between foundation and legacy Patient schemas is
  deliberate: the foundation row is the public identity surface
  (carries `telegram_chat_id_hash`, the tenant boundary); the legacy
  row backs the clinical pipeline (carries the DEK, the messages FK).
  This function is the single bridge.

  Returns `{:ok, %Message{}}` on success,
  `{:error, :not_linked}` if the foundation row has no
  `legacy_patient_id` set (the patient has not been onboarded to the
  clinical pipeline — should not happen in production for bound
  patients; surfaces the data integrity gap loudly),
  `{:error, :legacy_not_found}` if the referenced legacy row is gone,
  or `{:error, reason}` for downstream failures.

  ## Duplicate handling

  The partial unique index on `(patient_id, telegram_message_id)`
  rejects a second row for the same Telegram message in the same
  patient's conversation; this function surfaces the changeset error to
  the caller. Inbound callers that must survive a re-execution use
  `find_or_save_telegram_inbound/4` instead, which resumes the persisted
  row.
  """
  @spec save_telegram_message(
          Alethea.Foundation.Accounts.Patient.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          binary() | nil
        ) :: {:ok, Message.t()} | {:error, term()}
  def save_telegram_message(
        foundation_patient,
        text,
        direction,
        behavior_type,
        telegram_message_id,
        session_id \\ nil
      ) do
    case Alethea.Foundation.Accounts.legacy_patient(foundation_patient) do
      {:ok, legacy_patient} ->
        save_message(
          legacy_patient,
          text,
          nil,
          direction,
          behavior_type,
          session_id,
          telegram_message_id
        )

      :not_linked ->
        {:error, :not_linked}

      {:error, :legacy_not_found} ->
        {:error, :legacy_not_found}
    end
  end

  @doc """
  Persists the inbound `Message` for a Telegram update, or returns the one
  already persisted for it (issue #390).

  The identity of an inbound is the Telegram `message_id` within the
  patient's conversation. A re-execution of the same job (Oban retry,
  concurrent execution, replay outside the Oban unique window) finds the
  existing row and resumes from it instead of failing on the unique
  index. The row is created together with its patient-voice outbox event
  exactly once (see `persist/3`).

  If two executions race on the insert, the loser's insert is rejected by
  the unique index and it returns the winner's row.

  Returns `{:ok, %Message{}}`, or the same errors as
  `save_telegram_message/6`.
  """
  @spec find_or_save_telegram_inbound(
          Alethea.Foundation.Accounts.Patient.t(),
          String.t(),
          String.t(),
          binary() | nil
        ) :: {:ok, Message.t()} | {:error, term()}
  def find_or_save_telegram_inbound(foundation_patient, text, telegram_message_id, session_id) do
    case Alethea.Foundation.Accounts.legacy_patient(foundation_patient) do
      {:ok, legacy_patient} ->
        case get_telegram_inbound(legacy_patient.id, telegram_message_id) do
          %Message{} = existing ->
            {:ok, existing}

          nil ->
            legacy_patient
            |> save_message(
              text,
              nil,
              "inbound",
              # Issue #447: a fresh inbound within 2h of a delivered
              # Trigger activo message is prompted behavior. Resumed rows
              # (the case above) keep their persisted tag — the gate runs
              # only on first insert, so a replay never rewrites history.
              if(Triggers.elicited_window_open?(legacy_patient.id, DateTime.utc_now()),
                do: "elicited",
                else: "spontaneous"
              ),
              session_id,
              telegram_message_id
            )
            |> resume_on_duplicate_inbound(legacy_patient.id, telegram_message_id)
        end

      :not_linked ->
        {:error, :not_linked}

      {:error, :legacy_not_found} ->
        {:error, :legacy_not_found}
    end
  end

  @doc """
  Atomically initializes the bounded risk audit on an inbound Telegram row.
  The row lock makes the first classification authoritative across retries and
  concurrent worker executions; later calls return that persisted value.
  """
  @spec initialize_telegram_risk_signal(Message.t(), map()) ::
          {:ok, Message.t()} | {:error, term()}
  def initialize_telegram_risk_signal(%Message{direction: "inbound", id: id}, signal)
      when is_map(signal) do
    Repo.transaction(fn ->
      inbound =
        Repo.one!(
          from(m in Message, where: m.id == ^id and m.direction == "inbound", lock: "FOR UPDATE")
        )

      case inbound.risk_signal do
        nil -> Repo.update!(Ecto.Changeset.change(inbound, risk_signal: signal))
        _persisted -> inbound
      end
    end)
    |> case do
      {:ok, inbound} -> {:ok, inbound}
      {:error, reason} -> {:error, reason}
    end
  end

  def initialize_telegram_risk_signal(_inbound, _signal),
    do: {:error, :invalid_inbound_or_signal}

  defp get_telegram_inbound(patient_id, telegram_message_id) do
    Repo.one(
      from(m in Message,
        where:
          m.patient_id == ^patient_id and m.direction == "inbound" and
            m.telegram_message_id == ^telegram_message_id
      )
    )
  end

  defp resume_on_duplicate_inbound(
         {:error, %Ecto.Changeset{} = changeset} = error,
         patient_id,
         telegram_message_id
       ) do
    with true <- unique_violation?(changeset, :telegram_message_id),
         %Message{} = winner <- get_telegram_inbound(patient_id, telegram_message_id) do
      {:ok, winner}
    else
      _ -> error
    end
  end

  defp resume_on_duplicate_inbound(result, _patient_id, _telegram_message_id), do: result

  defp unique_violation?(%Ecto.Changeset{errors: errors}, field) do
    Enum.any?(errors, fn
      {^field, {_message, opts}} -> Keyword.get(opts, :constraint) == :unique
      _other -> false
    end)
  end

  @doc """
  Persists the outbound reply to one inbound Telegram message (issue #390).

  The row records its provenance in `reply_to_message_id`, under a unique
  index: an inbound has at most one reply. The content is encrypted with
  the patient's DEK exactly like any other message. Its delivery starts
  as `"pending"` (see `claim_telegram_delivery/1`).

  Returns `{:error, :reply_already_exists}` when another execution already
  persisted the reply for this inbound; the caller reuses that reply
  (`get_telegram_reply/1`) instead of persisting or delivering a second
  one. Like every outbound save it is a bare insert, safe to call inside
  the caller's `Repo.transaction` (see `persist/3`).
  """
  @spec save_telegram_reply(
          Alethea.Foundation.Accounts.Patient.t(),
          String.t(),
          String.t(),
          binary(),
          binary() | nil,
          %{exploration_questions: 0..3, closing_invitation_sent: boolean()} | nil
        ) :: {:ok, Message.t()} | {:error, :reply_already_exists} | {:error, term()}
  def save_telegram_reply(
        foundation_patient,
        text,
        behavior_type,
        inbound_message_id,
        session_id,
        exploration \\ nil
      ) do
    with {:ok, legacy_patient} <- linked_legacy_patient(foundation_patient),
         {:ok, changeset} <-
           encrypted_message_changeset(
             legacy_patient,
             text,
             nil,
             "outbound",
             behavior_type,
             session_id,
             nil
           ) do
      changeset
      |> Ecto.Changeset.put_change(:reply_to_message_id, inbound_message_id)
      |> Ecto.Changeset.put_change(:delivery_state, "pending")
      |> put_exploration(exploration)
      |> Repo.insert()
      |> case do
        {:ok, reply} ->
          {:ok, reply}

        {:error, %Ecto.Changeset{} = failed} = error ->
          if unique_violation?(failed, :reply_to_message_id),
            do: {:error, :reply_already_exists},
            else: error
      end
    end
  end

  # #393 S1: `exploration` is `nil` for every caller today (the crisis
  # path at `telegram_message_worker.ex:704-710` passes nothing and
  # keeps writing NULL into both columns). S3 wires the real value from
  # `TopicExploration.enforce/4`'s `:exploration` map, which also
  # carries `:new_situation` — pattern-matching only the two stored
  # keys below lets that extra key pass through untouched.
  defp put_exploration(changeset, nil), do: changeset

  defp put_exploration(changeset, %{
         exploration_questions: exploration_questions,
         closing_invitation_sent: closing_invitation_sent
       }) do
    changeset
    |> Ecto.Changeset.put_change(:exploration_questions, exploration_questions)
    |> Ecto.Changeset.put_change(:closing_invitation_sent, closing_invitation_sent)
  end

  @doc """
  Returns the reply persisted for an inbound Telegram message, or `nil`.
  """
  @spec get_telegram_reply(binary()) :: Message.t() | nil
  def get_telegram_reply(inbound_message_id) do
    Repo.get_by(Message, reply_to_message_id: inbound_message_id)
  end

  @doc """
  Returns every uncovered inbound Telegram message for
  `foundation_patient`, decrypted, ordered by `telegram_message_id` as
  an integer — not text, not `inserted_at` (#391, R2).

  A member is a row where `replied_by_message_id` IS NULL, or where it
  points at a reply that is still `"pending"`: a new burst also
  absorbs the patient's still-undelivered ordinary reply, so that
  reply's members join the new burst instead of being dispatched stale
  (design AD5, R11).

  Rows backfilled with the self-reference marker
  (`replied_by_message_id == id`, design AD2, the migration that added
  this column) are legacy, outside the burst model: a self-reference
  can never satisfy the `IS NULL` check or appear in the pending-reply
  subquery, so they are excluded the same way a genuinely covered row
  is (R10).
  """
  @spec list_burst_members(Alethea.Foundation.Accounts.Patient.t()) ::
          {:ok, [{Message.t(), String.t()}]} | {:error, term()}
  def list_burst_members(foundation_patient) do
    with {:ok, legacy_patient} <- linked_legacy_patient(foundation_patient),
         {:ok, dek} <- patient_dek(legacy_patient) do
      legacy_patient.id
      |> burst_members_query()
      |> Repo.all()
      |> Enum.reduce_while({:ok, []}, fn message, {:ok, acc} ->
        case decrypt_message_content(message, dek) do
          {:ok, content} -> {:cont, {:ok, [{message, content} | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, acc} -> {:ok, Enum.reverse(acc)}
        error -> error
      end
    end
  end

  defp latest_uncertain_telegram_id(patient_id) do
    from(u in Message,
      where:
        u.patient_id == ^patient_id and u.direction == "inbound" and
          fragment("?->>'response_intent' = 'fixed_uncertainty'", u.risk_signal),
      select: fragment("?::bigint", u.telegram_message_id),
      order_by: [desc: fragment("?::bigint", u.telegram_message_id)],
      limit: 1
    )
  end

  defp burst_members_query(patient_id) do
    latest_uncertain_id = latest_uncertain_telegram_id(patient_id)

    pending_reply_ids =
      from(r in Message,
        where:
          r.patient_id == ^patient_id and r.direction == "outbound" and
            r.behavior_type == "elicited" and r.delivery_state == "pending",
        select: r.id
      )

    from(m in Message,
      where:
        m.patient_id == ^patient_id and m.direction == "inbound" and
          not is_nil(m.telegram_message_id) and
          fragment(
            "?::bigint > COALESCE((?), 0)",
            m.telegram_message_id,
            subquery(latest_uncertain_id)
          ) and
          (is_nil(m.replied_by_message_id) or
             m.replied_by_message_id in subquery(pending_reply_ids)),
      # `(patient_id, telegram_message_id)` is unique, so this order is
      # already total; `id` is a tiebreaker for string ids that cast to the
      # same bigint ("07" / "7"). The anchor (newest member, where a
      # reactive firing is linked, #448) must be stable across retries.
      order_by: [asc: fragment("?::bigint", m.telegram_message_id), asc: m.id]
    )
  end

  @doc """
  Locks the patient's conversation for the rest of the caller's
  transaction (design AD6): `SELECT … FROM patients WHERE id = $1 FOR
  UPDATE`. Serializes the burst save transaction and the crisis
  transaction against each other, so a coverage write can never
  observe a stale view of the other's progress (#391).

  Lock order across the feature is always the patient, then outbound
  rows (the dispatch claim), then inbound rows (burst coverage) — the
  same order the dispatch transaction takes — so this call can never
  deadlock against it.

  Must be called inside a `Repo.transaction/1`; the lock releases at
  commit or rollback. Raises `Ecto.NoResultsError` if the patient does
  not exist (a caller-side bug, not a runtime race).
  """
  @spec lock_patient_conversation!(binary()) :: :ok
  def lock_patient_conversation!(patient_id) do
    Repo.one!(
      from(p in Alethea.Accounts.Patient,
        where: p.id == ^patient_id,
        select: p.id,
        lock: "FOR UPDATE"
      )
    )

    :ok
  end

  @doc """
  Marks `reply_ids` superseded, from `"pending"` only (design AD5): a
  burst also absorbs the patient's still-undelivered ordinary reply.
  Returns the number of rows actually moved — the caller compares it
  against `length(reply_ids)` to detect a lost race (the dispatch
  claim moved one to `"sending"` first) and roll back (#391, R11).
  """
  @spec supersede_absorbed([binary()]) :: non_neg_integer()
  def supersede_absorbed([]), do: 0

  def supersede_absorbed(reply_ids) when is_list(reply_ids) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(m in Message, where: m.id in ^reply_ids and m.delivery_state == "pending")
      |> Repo.update_all(set: [delivery_state: "superseded", updated_at: now])

    count
  end

  @doc """
  Claims coverage of `member_ids` for `reply_id` (design core SQL):
  only rows that are still uncovered (`replied_by_message_id IS NULL`)
  or covered by one of `absorbed_reply_ids` (a reply this same save is
  superseding via `supersede_absorbed/1`, design AD5) are moved. A row
  already covered by a different, still-live reply is left untouched —
  as is a self-covered legacy row (design AD2), which can never match
  either predicate (its `replied_by_message_id` equals its own `id`,
  never `NULL` and never a reply id). Returns the number of rows
  moved; the caller compares it against `length(member_ids)` to detect
  a lost race (#391, R2, R6, R11).
  """
  @spec cover_members([binary()], binary(), [binary()]) :: non_neg_integer()
  def cover_members(member_ids, reply_id, absorbed_reply_ids \\ [])

  def cover_members([], _reply_id, _absorbed_reply_ids), do: 0

  def cover_members(member_ids, reply_id, absorbed_reply_ids) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(m in Message,
        where:
          m.id in ^member_ids and
            (is_nil(m.replied_by_message_id) or
               m.replied_by_message_id in ^absorbed_reply_ids)
      )
      |> Repo.update_all(set: [replied_by_message_id: reply_id, updated_at: now])

    count
  end

  @doc """
  True if `patient_id` has any Telegram inbound row with no coverage
  (`replied_by_message_id IS NULL`) — design's invariant I check.
  Used at save time to detect a newer inbound that arrived during
  generation (R3), and after a crisis release to decide whether to
  re-arm (AD4, crisis step 6). A self-covered legacy row (design AD2)
  is never uncovered, so pre-#391 backlog never reports `true` (#391).
  """
  @spec uncovered_inbound?(binary()) :: boolean()
  def uncovered_inbound?(patient_id) do
    latest_uncertain = latest_uncertain_telegram_id(patient_id)

    Repo.exists?(
      from(m in Message,
        where:
          m.patient_id == ^patient_id and m.direction == "inbound" and
            not is_nil(m.telegram_message_id) and is_nil(m.replied_by_message_id) and
            fragment(
              "?::bigint > COALESCE((?), 0)",
              m.telegram_message_id,
              subquery(latest_uncertain)
            )
      )
    )
  end

  @doc """
  Ids of the patient's still-`"pending"` ordinary (`"elicited"`)
  replies (design's crisis step 2; the same subquery
  `list_burst_members/1` uses for absorption, design AD5, #391).
  """
  @spec pending_reply_ids(binary()) :: [binary()]
  def pending_reply_ids(patient_id) do
    Repo.all(
      from(m in Message,
        where:
          m.patient_id == ^patient_id and m.direction == "outbound" and
            m.behavior_type == "elicited" and m.delivery_state == "pending",
        select: m.id
      )
    )
  end

  @doc """
  Ids of the inbound Telegram messages a crisis reply must cover
  (design's crisis step 4): every row up to and including `crisis_tg`
  (compared as an integer, not text) that is uncovered, or covered by
  one of `pending_ids` — a reply this same crisis is about to
  supersede via `supersede_absorbed/1` (design AD5 applied to the
  crisis path, #391, R5).
  """
  @spec crisis_cover_candidates(binary(), String.t(), [binary()]) :: [binary()]
  def crisis_cover_candidates(patient_id, crisis_tg, pending_ids) do
    crisis_tg_int = String.to_integer(crisis_tg)

    Repo.all(
      from(m in Message,
        where:
          m.patient_id == ^patient_id and m.direction == "inbound" and
            not is_nil(m.telegram_message_id) and
            fragment("?::bigint", m.telegram_message_id) <= ^crisis_tg_int and
            (is_nil(m.replied_by_message_id) or m.replied_by_message_id in ^pending_ids),
        select: m.id
      )
    )
  end

  @doc """
  Releases coverage from `reply_ids` (design's crisis step 5): a row
  still pointing at one of these is a member of the just-superseded
  reply that `crisis_cover_candidates/3` did NOT also hand to the
  crisis reply, because it postdates `crisis_tg` (processed out of
  order — #391, R5 "after crisis"). Setting it back to `NULL` lets the
  next burst arm pick it up. Returns the number of rows released; the
  caller re-arms only when this is greater than zero (design's crisis
  step 6, AD4).
  """
  @spec release_coverage([binary()]) :: non_neg_integer()
  def release_coverage([]), do: 0

  def release_coverage(reply_ids) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(m in Message, where: m.replied_by_message_id in ^reply_ids)
      |> Repo.update_all(set: [replied_by_message_id: nil, updated_at: now])

    count
  end

  @doc """
  Decrypts a persisted reply so a resumed execution can deliver the
  content the clinical record already holds instead of generating a new
  one. The plaintext is returned to the caller only; it is never logged.
  """
  @spec telegram_reply_text(Alethea.Foundation.Accounts.Patient.t(), Message.t()) ::
          {:ok, String.t()} | {:error, term()}
  def telegram_reply_text(foundation_patient, %Message{} = reply) do
    with {:ok, legacy_patient} <- linked_legacy_patient(foundation_patient),
         {:ok, dek} <- patient_dek(legacy_patient) do
      decrypt_message_content(reply, dek)
    end
  end

  @typedoc """
  Delivery outcome of an outbound Telegram reply:

    * `"pending"` — persisted, no send in progress.
    * `"sending"` — one execution of the delivery job holds the claim.
    * `"sent"` — Telegram acknowledged the message.
    * `"ambiguous"` — the request may have reached Telegram and nobody
      knows whether it was delivered. Never resent.
    * `"failed"` — the retry budget ran out before any send.
    * `"superseded"` — the reply's coverage was reclaimed by a later
      burst or crisis reply before it was dispatched (#391). Never
      sent; excluded from `list_conversation_turns/3`.

  `nil` means the row is not a tracked reply.
  """
  @type telegram_delivery_state :: String.t() | nil

  @doc """
  Claims the delivery of a persisted reply for one execution of the
  delivery job, atomically deciding claim-or-supersede in one UPDATE
  (design AD7, #391 R4): `"pending"` moves to `"sending"` unless the
  reply's patient has a newer uncovered Telegram inbound, in which
  case it moves to `"superseded"` instead — a newer burst or crisis
  reply already answers the patient more recently, so this reply must
  never be sent.

  A `:superseded` outcome also releases this reply's coverage (`SET
  replied_by_message_id = NULL WHERE replied_by_message_id = reply_id`)
  in the SAME transaction as the claim UPDATE (design AD7's race
  analysis: the two must commit together, or a concurrent burst save
  could observe a stale, uncovered-and-unarmed, or double-covered
  view). The caller re-arms the burst job after this returns.

  Returns `:claimed` to exactly one caller, `:superseded` when this
  reply lost to a newer inbound, or `{:not_claimed, state}` with the
  state it lost to (already sent, in flight, or in an outcome that
  forbids a resend) when the row was not `"pending"` at all.
  """
  @spec claim_telegram_delivery(binary()) ::
          :claimed | :superseded | {:not_claimed, telegram_delivery_state()}
  def claim_telegram_delivery(message_id) do
    {:ok, result} =
      Repo.transaction(fn ->
        patient_id =
          Repo.one!(from(m in Message, where: m.id == ^message_id, select: m.patient_id))

        :ok = lock_patient_conversation!(patient_id)

        case claim_or_supersede(message_id) do
          :claimed ->
            :claimed

          :superseded ->
            release_coverage([message_id])
            :superseded

          {:not_claimed, state} ->
            {:not_claimed, state}
        end
      end)

    result
  end

  # Design core SQL (verbatim, `clinical.ex:382` replaced): one UPDATE,
  # `RETURNING delivery_state` so the caller can tell which branch of
  # the `CASE` fired without a second query.
  defp claim_or_supersede(message_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    from(m in Message,
      where: m.id == ^message_id and m.delivery_state == "pending",
      select: m.delivery_state,
      update: [
        set: [
          updated_at: ^now,
          delivery_state:
            fragment(
              """
              CASE WHEN EXISTS (
                SELECT 1 FROM messages i
                WHERE i.patient_id = ? AND i.direction = 'inbound'
                  AND i.replied_by_message_id IS NULL
                  AND i.risk_signal->>'response_intent' IS DISTINCT FROM 'fixed_uncertainty'
                  AND i.telegram_message_id::bigint > COALESCE((SELECT MAX(u.telegram_message_id::bigint)
                    FROM messages u WHERE u.patient_id = i.patient_id AND u.direction = 'inbound'
                      AND u.risk_signal->>'response_intent' = 'fixed_uncertainty'), 0)
              ) THEN 'superseded' ELSE 'sending' END
              """,
              m.patient_id
            )
        ]
      ]
    )
    |> Repo.update_all([])
    |> case do
      {1, ["sending"]} -> :claimed
      {1, ["superseded"]} -> :superseded
      {0, []} -> {:not_claimed, telegram_delivery_state(message_id)}
    end
  end

  @doc """
  Claims the delivery of a persisted trigger message for one execution of the
  delivery job (Issue #440). Unlike conversational replies, a trigger is proactive
  and must never be superseded by newer uncovered inbounds.

  Atomically moves delivery_state from "pending" to "sending".
  Returns `:claimed` to exactly one caller, or `{:not_claimed, state}`.
  """
  @spec claim_trigger_delivery(binary()) ::
          :claimed | {:not_claimed, telegram_delivery_state()}
  def claim_trigger_delivery(message_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    from(m in Message,
      where: m.id == ^message_id and m.delivery_state == "pending",
      select: m.delivery_state,
      update: [
        set: [
          updated_at: ^now,
          delivery_state: "sending"
        ]
      ]
    )
    |> Repo.update_all([])
    |> case do
      {1, ["sending"]} -> :claimed
      {0, []} -> {:not_claimed, telegram_delivery_state(message_id)}
    end
  end

  @doc """
  Returns the delivery state of a message, `nil` when it is untracked or
  does not exist.
  """
  @spec telegram_delivery_state(binary()) :: telegram_delivery_state()
  def telegram_delivery_state(message_id) do
    Repo.one(from(m in Message, where: m.id == ^message_id, select: m.delivery_state))
  end

  @doc """
  Records the outcome of a delivery attempt. Each outcome only applies
  from the states it may legitimately follow, so a late or duplicate
  report can never undo a stronger one:

    * `{:sent, telegram_message_id}` — acknowledged. Wins over
      `"ambiguous"`: the execution holding the claim learned the truth.
    * `:not_sent` — the holder knows its request never reached Telegram;
      the reply returns to `"pending"` for a later attempt.
    * `:ambiguous` — only from `"sending"`; never downgrades `"sent"`.
    * `:failed` — retry budget exhausted without a send.

  Returns `:ok` when the row moved and `:unchanged` otherwise (including
  untracked rows, which stay untouched).
  """
  @spec record_telegram_delivery(
          binary(),
          {:sent, integer() | String.t() | nil} | :not_sent | :ambiguous | :failed
        ) :: :ok | :unchanged
  def record_telegram_delivery(message_id, {:sent, telegram_message_id}) do
    move_telegram_delivery(message_id, ["pending", "sending", "ambiguous"],
      delivery_state: "sent",
      delivered_telegram_message_id: telegram_message_id && to_string(telegram_message_id)
    )
  end

  def record_telegram_delivery(message_id, :not_sent) do
    move_telegram_delivery(message_id, ["sending", "ambiguous"], delivery_state: "pending")
  end

  def record_telegram_delivery(message_id, :ambiguous) do
    move_telegram_delivery(message_id, ["sending"], delivery_state: "ambiguous")
  end

  def record_telegram_delivery(message_id, :failed) do
    move_telegram_delivery(message_id, ["pending", "sending", "ambiguous"],
      delivery_state: "failed"
    )
  end

  @doc """
  Replies whose delivery claim has been held since before `cutoff`
  without a recorded outcome. The execution that claimed them is either
  dead or has overrun every plausible request time.
  """
  @spec stale_telegram_delivery_claims(DateTime.t()) :: [Message.t()]
  def stale_telegram_delivery_claims(%DateTime{} = cutoff) do
    Repo.all(
      from(m in Message,
        where: m.delivery_state == "sending" and m.updated_at < ^cutoff,
        order_by: m.updated_at
      )
    )
  end

  @doc """
  Resolves one expired delivery claim to `"ambiguous"`: the request may
  have reached Telegram, so the reply is never resent.

  The age and state checks are part of the UPDATE itself, so it cannot
  overwrite `"sent"`, cannot touch a claim that was renewed since it was
  listed, and returns `:ok` to exactly one caller — a second run gets
  `:unchanged`.
  """
  @spec expire_telegram_delivery_claim(binary(), DateTime.t()) :: :ok | :unchanged
  def expire_telegram_delivery_claim(message_id, %DateTime{} = cutoff) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(m in Message,
        where: m.id == ^message_id and m.delivery_state == "sending" and m.updated_at < ^cutoff
      )
      |> Repo.update_all(set: [delivery_state: "ambiguous", updated_at: now])

    if count == 1, do: :ok, else: :unchanged
  end

  # Single conditional UPDATE: the state check and the write are one
  # statement, so concurrent executions cannot both observe the same
  # source state.
  defp move_telegram_delivery(message_id, from_states, changes) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(m in Message, where: m.id == ^message_id and m.delivery_state in ^from_states)
      |> Repo.update_all(set: Keyword.put(changes, :updated_at, now))

    if count == 1, do: :ok, else: :unchanged
  end

  defp linked_legacy_patient(foundation_patient) do
    case Alethea.Foundation.Accounts.legacy_patient(foundation_patient) do
      {:ok, legacy_patient} -> {:ok, legacy_patient}
      :not_linked -> {:error, :not_linked}
      {:error, :legacy_not_found} -> {:error, :legacy_not_found}
    end
  end

  @spec list_recent_messages(binary(), non_neg_integer()) :: [Message.t()]
  def list_recent_messages(patient_id, limit) when is_integer(limit) and limit > 0 do
    Message
    |> where(patient_id: ^patient_id)
    |> order_by(desc: :timestamp)
    |> limit(^limit)
    |> Repo.all()
  end

  @spec get_message(binary()) :: {:ok, Message.t()} | {:error, :not_found}
  def get_message(message_id) do
    case Repo.get(Message, message_id) do
      nil -> {:error, :not_found}
      message -> {:ok, message}
    end
  end

  @spec get_message_emotions(binary()) :: {:ok, EmotionAnalysis.t()} | {:error, :not_found}
  def get_message_emotions(message_id) do
    case Repo.get_by(EmotionAnalysis, message_id: message_id) do
      nil -> {:error, :not_found}
      emotion -> {:ok, emotion}
    end
  end

  @doc """
  The dominant emotion label of each given message that has an analysis,
  as `%{message_id => label}`. Reads metadata only; nothing is decrypted.
  """
  @spec dominant_emotions_for_messages([binary()]) :: %{binary() => String.t()}
  def dominant_emotions_for_messages([]), do: %{}

  def dominant_emotions_for_messages(message_ids) do
    from(e in EmotionAnalysis,
      where: e.message_id in ^message_ids,
      select: {e.message_id, e.dominant_label}
    )
    |> Repo.all()
    |> Map.new()
  end

  def list_session_messages(session_id) do
    Repo.all(
      from(m in Message,
        where: m.session_id == ^session_id and m.direction == "inbound"
      )
    )
  end

  @spec build_patient_context(Alethea.Accounts.Patient.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, term()}
  def build_patient_context(patient, limit) do
    with {:ok, dek} <- patient_dek(patient) do
      patient.id
      |> list_recent_messages(limit)
      |> Enum.reverse()
      |> Enum.map(&decrypt_message_content(&1, dek))
      |> Enum.reduce_while({:ok, []}, fn
        {:ok, decrypted}, {:ok, acc} -> {:cont, {:ok, [decrypted | acc]}}
        {:error, reason}, _ -> {:halt, {:error, reason}}
      end)
      |> case do
        {:ok, decrypted_messages} ->
          {:ok, decrypted_messages |> Enum.reverse() |> Enum.join("\n")}

        error ->
          error
      end
    end
  end

  @typedoc """
  One prior journaling message with the speaker made explicit:
  `:patient` for inbound messages, `:alethea` for outbound ones.
  """
  @type conversation_turn :: %{role: :patient | :alethea, content: String.t()}

  @doc """
  Returns up to `limit` journaling turns that precede `current` (the
  message being answered), oldest first, each tagged with its speaker.

  `current` itself is never part of the result — the caller supplies it
  once, as the current turn — and neither is anything that sorts after
  it, so regenerating a reply for the same message reads the same
  snapshot.

  ## Ordering

  `messages.timestamp` is second-truncated, so it cannot order two rows
  written within the same second. Ties are broken by `direction` (the
  patient's message before Alethea's reply, the only order a turn-based
  exchange produces inside one second) and then by `id`, which makes the
  result deterministic without a schema change. Two messages of the same
  direction inside one second keep a stable but arbitrary relative order.

  Content is returned decrypted and unsanitized; callers that hand it to
  a model must pass it through `Alethea.AI.Sanitizer` first.

  ## Crisis exchanges (#399)

  A crisis exchange — the triggering inbound and its `crisis_bypass`
  reply — never reaches the model verbatim: it is collapsed into one
  neutral placeholder turn by `Alethea.Clinical.CrisisExchange.turns/2`
  (which documents the identification rule). The placeholder counts as
  one of the `limit` turns; the rows it replaces are not decrypted.
  """
  @spec list_conversation_turns(Alethea.Accounts.Patient.t(), Message.t(), pos_integer()) ::
          {:ok, [conversation_turn()]} | {:error, term()}
  def list_conversation_turns(patient, %Message{} = current, limit)
      when is_integer(limit) and limit > 0 do
    with {:ok, dek} <- patient_dek(patient) do
      patient.id
      |> turns_before(current, limit)
      |> CrisisExchange.turns(dek)
    end
  end

  # Newest first, so `limit` keeps the most recent turns;
  # `CrisisExchange.turns/2` restores chronological order while
  # collapsing each crisis exchange into one placeholder turn (#399).
  defp turns_before(patient_id, %Message{} = current, limit) do
    Message
    |> before_snapshot(patient_id, current)
    |> order_by([m], desc: m.timestamp, desc: m.direction, desc: m.id)
    |> limit(^limit)
    |> Repo.all()
  end

  # #393 S1: the where-clauses shared by `turns_before/3` and
  # `exploration_state/3` — bounded strictly before `current` (by
  # timestamp, then direction, then id) and excluding `superseded`
  # rows. Pure refactor, no behavior change (design §2).
  #
  # #399: deliberately NOT filtered for crisis exchanges here —
  # `exploration_state/3` must keep seeing `crisis_bypass` rows so its
  # stretch resets after a crisis. The history population filter lives
  # downstream, in `CrisisExchange.turns/2`.
  defp before_snapshot(query, patient_id, %Message{} = current) do
    query
    |> where([m], m.patient_id == ^patient_id)
    |> where([m], is_nil(m.delivery_state) or m.delivery_state != "superseded")
    |> where(
      [m],
      m.timestamp < ^current.timestamp or
        (m.timestamp == ^current.timestamp and m.direction < ^current.direction) or
        (m.timestamp == ^current.timestamp and m.direction == ^current.direction and
           m.id < ^current.id)
    )
  end

  @doc """
  Reads the exploration stretch state for the reply about to be
  generated (#393 S1, design §2). `current` is the earliest member of
  the burst being answered — the same bound `before_snapshot/3` already
  gives `turns_before/3` — and `current_session_id` is the session the
  reply is being generated in (`anchor.session_id`).

  Resets to a fresh `%{questions: 0, closing_invitation_sent: false}`
  when: there is no prior ordinary outbound reply in the snapshot; the
  newest one is a `crisis_bypass` reply; its `session_id` differs from
  `current_session_id` (or `current_session_id` is `nil`); or it
  predates this migration (`exploration_questions` is `nil`). Otherwise
  returns that reply's stored counters.

  Reads no encrypted content and needs no DEK — only non-PHI metadata
  columns.
  """
  @spec exploration_state(Alethea.Accounts.Patient.t(), Message.t(), binary() | nil) ::
          %{questions: 0..3, closing_invitation_sent: boolean()}
  def exploration_state(
        %Alethea.Accounts.Patient{} = patient,
        %Message{} = current,
        current_session_id
      ) do
    patient.id
    |> newest_outbound_before(current)
    |> exploration_state_from_row(current_session_id)
  end

  defp newest_outbound_before(patient_id, %Message{} = current) do
    Message
    |> before_snapshot(patient_id, current)
    |> where([m], m.direction == "outbound")
    |> order_by([m], desc: m.timestamp, desc: m.direction, desc: m.id)
    |> limit(1)
    |> Repo.one()
  end

  defp exploration_state_from_row(nil, _current_session_id), do: fresh_exploration_state()

  defp exploration_state_from_row(%Message{behavior_type: "crisis_bypass"}, _current_session_id),
    do: fresh_exploration_state()

  defp exploration_state_from_row(%Message{exploration_questions: nil}, _current_session_id),
    do: fresh_exploration_state()

  defp exploration_state_from_row(%Message{session_id: row_session_id}, current_session_id)
       when is_nil(current_session_id) or row_session_id != current_session_id do
    fresh_exploration_state()
  end

  defp exploration_state_from_row(%Message{} = row, _current_session_id) do
    %{
      questions: row.exploration_questions,
      closing_invitation_sent: row.closing_invitation_sent || false
    }
  end

  defp fresh_exploration_state, do: %{questions: 0, closing_invitation_sent: false}

  @spec save_ai_diagnosis(binary(), map()) :: {:ok, Diagnosis.t()} | {:error, term()}
  def save_ai_diagnosis(message_id, chain_result) do
    attrs = %{
      message_id: message_id,
      model_version:
        Map.get(chain_result, :model_version) || Map.get(chain_result, "model_version"),
      extracted_emotions:
        Map.get(chain_result, :extracted_emotions) || Map.get(chain_result, "extracted_emotions") ||
          %{},
      ai_response: Map.get(chain_result, :response) || Map.get(chain_result, "response")
    }

    %Diagnosis{}
    |> Diagnosis.changeset(attrs)
    |> Repo.insert()
  end

  def save_trends(patient, emotion_scores, _session) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Enum.each(emotion_scores, fn %{label: label, score: score} ->
      last_trend =
        Repo.one(
          from(t in Trend,
            where: t.patient_id == ^patient.id and t.indicator_name == ^label,
            order_by: [desc: t.recorded_at],
            limit: 1
          )
        )

      delta = if last_trend, do: score - last_trend.score, else: 0.0

      %Trend{}
      |> Trend.changeset(%{
        indicator_name: label,
        score: score,
        delta: delta,
        recorded_at: now,
        patient_id: patient.id
      })
      |> Repo.insert!()
    end)

    :ok
  end

  @spec save_trends_from_analysis(EmotionAnalysis.t(), binary()) :: :ok
  def save_trends_from_analysis(%EmotionAnalysis{} = analysis, patient_id) do
    emotion_scores = [
      %{label: "joy", score: analysis.joy_score || 0.0},
      %{label: "sadness", score: analysis.sadness_score || 0.0},
      %{label: "anger", score: analysis.anger_score || 0.0},
      %{label: "fear", score: analysis.fear_score || 0.0},
      %{label: "neutral", score: analysis.neutral_score || 0.0}
    ]

    # save_trends espera un patient struct,，所以我们用虚拟结构
    fake_patient = %Alethea.Accounts.Patient{id: patient_id}
    save_trends(fake_patient, emotion_scores, nil)
  end

  @doc """
  Persists an AI summary with its narrative encrypted under the patient DEK
  (`encrypted_summary`); the plaintext `summary_text` is never stored.

  Returns `{:error, changeset}` (error on `:summary_text`) when the patient
  has no usable key, so nothing is written in clear.
  """
  def save_summary(attrs) do
    %Summary{}
    |> Summary.changeset(attrs)
    |> encrypt_summary_text()
    |> Repo.insert()
  end

  defp encrypt_summary_text(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp encrypt_summary_text(changeset) do
    text = Ecto.Changeset.get_field(changeset, :summary_text)
    patient_id = Ecto.Changeset.get_field(changeset, :patient_id)

    with {:ok, dek} <- summary_dek(patient_id, "summary_writing"),
         {:ok, ciphertext} <- PatientVault.encrypt(text, dek) do
      Ecto.Changeset.put_change(changeset, :encrypted_summary, ciphertext)
    else
      _no_key -> Ecto.Changeset.add_error(changeset, :summary_text, "could not be encrypted")
    end
  end

  # The DEK of the patient that owns the summaries. A patient without a
  # key (never created or destroyed) is an error, never a raise.
  defp summary_dek(patient_id, reason) do
    case Repo.get(Alethea.Accounts.Patient, patient_id) do
      %{encryption_key_id: key_id} = patient when not is_nil(key_id) ->
        patient_dek(patient, reason)

      _no_key ->
        {:error, :missing_encryption_key}
    end
  end

  @doc """
  Resolves the patient DEK used to read summaries: one KEK unwrap and one
  `PII_DECRYPT` audit row. Pass the result as the `:dek` option of the
  summary readers so a single user-facing load pays for it once.
  """
  @spec summary_reading_dek(binary()) :: {:ok, binary()} | {:error, term()}
  def summary_reading_dek(patient_id), do: summary_dek(patient_id, "summary_loading")

  # Fills the virtual `summary_text` of each row from `encrypted_summary`,
  # using the `:dek` option when given (the caller already resolved it) and
  # otherwise unwrapping the DEK once per call, only when there is something
  # to decrypt. Without a key (or for an unreadable row) the text is `nil`,
  # so readers degrade instead of crashing.
  defp decrypt_summaries(summaries, patient_id, opts \\ [])
  defp decrypt_summaries([], _patient_id, _opts), do: []

  defp decrypt_summaries(summaries, patient_id, opts) do
    dek_result =
      case Keyword.fetch(opts, :dek) do
        {:ok, result} -> result
        :error -> summary_reading_dek(patient_id)
      end

    dek =
      case dek_result do
        {:ok, dek} -> dek
        {:error, _reason} -> nil
      end

    Enum.map(summaries, &decrypt_summary(&1, dek))
  end

  defp decrypt_summary(%Summary{encrypted_summary: ciphertext} = summary, dek)
       when is_binary(ciphertext) and is_binary(dek) do
    case PatientVault.decrypt(ciphertext, dek) do
      {:ok, text} -> %{summary | summary_text: text}
      {:error, _reason} -> %{summary | summary_text: nil}
    end
  end

  defp decrypt_summary(%Summary{} = summary, _dek), do: %{summary | summary_text: nil}

  def list_session_summaries(patient_id, since) do
    Repo.all(
      from(s in Summary,
        where:
          s.patient_id == ^patient_id and
            s.type == "session" and
            s.period_start >= ^since
      )
    )
    |> decrypt_summaries(patient_id)
  end

  @session_summaries_page_size 20

  @doc """
  Returns one keyset page of the patient's session summaries since `since`,
  newest first (`period_end` desc, `id` desc), plus whether more exist.

  Options:
    * `:limit` — page size (default #{@session_summaries_page_size}).
    * `:before` — `{period_end, id}` of the last item of the previous page;
      only items strictly after it in the ordering are returned.
    * `:dek` — a result of `summary_reading_dek/1` already resolved by the
      caller; when absent the DEK is resolved here.
  """
  @spec list_session_summaries_page(binary(), DateTime.t(), keyword()) ::
          {[Summary.t()], boolean()}
  def list_session_summaries_page(patient_id, since, opts \\ []) do
    limit = Keyword.get(opts, :limit, @session_summaries_page_size)

    query =
      from(s in Summary,
        where:
          s.patient_id == ^patient_id and
            s.type == "session" and
            s.period_start >= ^since,
        order_by: [desc: s.period_end, desc: s.id],
        limit: ^(limit + 1)
      )

    query =
      case Keyword.get(opts, :before) do
        {period_end, id} ->
          from(s in query,
            where: s.period_end < ^period_end or (s.period_end == ^period_end and s.id < ^id)
          )

        nil ->
          query
      end

    rows = Repo.all(query)
    {rows |> Enum.take(limit) |> decrypt_summaries(patient_id, opts), length(rows) > limit}
  end

  @doc """
  Devuelve el reporte semanal más reciente del paciente, o `nil` si no hay ninguno.

  No filtra por fecha: un reporte semanal cubre la semana *anterior*, así que su
  `period_start` casi siempre queda fuera de una ventana de 7 días.

  Acepta `dek:` (resultado de `summary_reading_dek/1`) para no volver a
  resolver la llave del paciente.
  """
  @spec latest_weekly_summary(binary(), keyword()) :: Summary.t() | nil
  def latest_weekly_summary(patient_id, opts \\ []) do
    Repo.one(
      from(s in Summary,
        where: s.patient_id == ^patient_id and s.type == "weekly",
        order_by: [desc: s.period_end, desc: s.inserted_at],
        limit: 1
      )
    )
    |> List.wrap()
    |> decrypt_summaries(patient_id, opts)
    |> List.first()
  end

  @spec list_daily_emotion_scores(binary(), DateTime.t()) :: [map()]
  def list_daily_emotion_scores(patient_id, since) do
    Repo.all(
      from ea in EmotionAnalysis,
        join: m in Message,
        on: ea.message_id == m.id,
        where:
          m.patient_id == ^patient_id and
            m.timestamp >= ^since and
            m.direction == "inbound",
        group_by: fragment("?::date", m.timestamp),
        order_by: [asc: fragment("?::date", m.timestamp)],
        select: %{
          date: fragment("?::date", m.timestamp),
          joy: avg(ea.joy_score),
          sadness: avg(ea.sadness_score),
          anger: avg(ea.anger_score),
          fear: avg(ea.fear_score),
          neutral: avg(ea.neutral_score)
        }
    )
  end

  def aggregate_trends(patient_id, since) do
    Repo.all(
      from(t in Trend,
        where: t.patient_id == ^patient_id and t.recorded_at >= ^since,
        group_by: t.indicator_name,
        select: {t.indicator_name, avg(t.score)}
      )
    )
    |> Enum.map(fn {name, avg_score} -> %{label: name, score: avg_score} end)
  end

  @doc """
  The patient's own (inbound) message texts since `since`, oldest first,
  decrypted with the patient DEK. At most `limit` of the most recent ones;
  a message that cannot be decrypted is skipped. Callers sanitize before any
  LLM call.
  """
  @spec list_inbound_texts_since(Alethea.Accounts.Patient.t(), DateTime.t(), pos_integer()) ::
          {:ok, [String.t()]} | {:error, term()}
  def list_inbound_texts_since(patient, %DateTime{} = since, limit \\ 80) do
    # A patient without a key has no decryptable messages (`patient_dek/2`
    # cannot look the key up), so it degrades to an error, never a raise.
    with key_id when not is_nil(key_id) <- patient.encryption_key_id,
         {:ok, dek} <- patient_dek(patient, "weekly_report") do
      texts =
        Repo.all(
          from m in Message,
            where:
              m.patient_id == ^patient.id and m.direction == "inbound" and
                m.timestamp >= ^since,
            order_by: [desc: m.timestamp],
            limit: ^limit
        )
        |> Enum.reverse()
        |> Enum.flat_map(fn message ->
          case decrypt_message_content(message, dek) do
            {:ok, text} when is_binary(text) and text != "" -> [text]
            _undecryptable -> []
          end
        end)

      {:ok, texts}
    else
      nil -> {:error, :no_patient_key}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Per-patient counts of the patient's own (inbound) messages, in one query:
  `%{patient_id => %{recent: n, voice: n, last_at: datetime}}`, where
  `recent` and `voice` count the messages (and voice notes) at or after
  `since` and `last_at` is the newest inbound message ever. A patient that
  never wrote is absent from the map. Reads metadata only, never content.
  """
  @spec inbound_message_stats([binary()], DateTime.t()) :: %{
          binary() => %{
            recent: non_neg_integer(),
            voice: non_neg_integer(),
            last_at: DateTime.t()
          }
        }
  def inbound_message_stats([], _since), do: %{}

  def inbound_message_stats(patient_ids, %DateTime{} = since) when is_list(patient_ids) do
    Repo.all(
      from(m in Message,
        where: m.patient_id in ^patient_ids and m.direction == "inbound",
        group_by: m.patient_id,
        select:
          {m.patient_id,
           %{
             recent: filter(count(m.id), m.timestamp >= ^since),
             voice: filter(count(m.id), m.timestamp >= ^since and m.media_type == "voice"),
             last_at: max(m.timestamp)
           }}
      )
    )
    |> Map.new()
  end

  @doc """
  When the patient first wrote after `from` and before `until`, or `nil`.
  Used to show whether and how fast a patient answered a trigger. Reads
  only message metadata (direction and timestamp), never content.
  """
  @spec first_inbound_between(binary(), DateTime.t(), DateTime.t()) :: DateTime.t() | nil
  def first_inbound_between(patient_id, %DateTime{} = from, %DateTime{} = until)
      when is_binary(patient_id) do
    Repo.one(
      from(m in Message,
        where:
          m.patient_id == ^patient_id and m.direction == "inbound" and m.timestamp > ^from and
            m.timestamp < ^until,
        select: min(m.timestamp)
      )
    )
  end

  @doc """
  The kind (`"active"` or `"reactive"`) of the trigger that sent each of
  the given messages: a scheduled message carries its `trigger_id`; a
  reactive reply is the message of a reactive firing. Messages no trigger
  sent are absent from the map.
  """
  @spec trigger_kinds_for_messages([binary()]) :: %{binary() => String.t()}
  def trigger_kinds_for_messages([]), do: %{}

  def trigger_kinds_for_messages(message_ids) when is_list(message_ids) do
    scheduled =
      Repo.all(
        from(m in Message,
          join: t in Triggers.Trigger,
          on: t.id == m.trigger_id,
          where: m.id in ^message_ids and m.direction == "outbound",
          select: {m.id, t.kind}
        )
      )

    fired =
      Repo.all(
        from(f in Triggers.TriggerFiring,
          join: m in Message,
          on: m.id == f.message_id,
          where: m.id in ^message_ids and m.direction == "outbound",
          select: {m.id, f.kind}
        )
      )

    Map.new(fired ++ scheduled)
  end

  def decrypt_message_content(%Message{} = message, dek) do
    PatientVault.decrypt(message.encrypted_content, dek)
  end

  def get_dek(patient, dek \\ nil)
  def get_dek(_patient, dek) when is_binary(dek) and byte_size(dek) == 32, do: {:ok, dek}
  def get_dek(patient, _), do: patient_dek(patient)

  def patient_dek(patient, reason \\ "clinical_context_loading") when is_binary(reason) do
    patient = Repo.preload(patient, :professional)

    with %Alethea.Accounts.Professional{} = professional <- patient.professional,
         {:ok, kek} <- ProfessionalKek.load_kek(professional),
         %EncryptionKey{} = key <- Repo.get(EncryptionKey, patient.encryption_key_id),
         {:ok, dek} <- PatientVault.decrypt(key.encrypted_key, kek) do
      # Registrar acceso a datos sensibles (Auditoría)
      Alethea.Accounts.log_action(%{
        professional_id: professional.id,
        action: "PII_DECRYPT",
        resource_type: "Patient",
        resource_id: patient.id,
        details: %{reason: reason}
      })

      {:ok, dek}
    else
      nil -> {:error, :missing_encryption_key}
      {:error, reason} -> {:error, reason}
    end
  end
end
