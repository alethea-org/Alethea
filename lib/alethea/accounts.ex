defmodule Alethea.Accounts do
  @moduledoc """
  The Accounts context.
  """

  import Ecto.Query, warn: false
  alias Alethea.Repo
  alias Alethea.Accounts.{Professional, Patient, EncryptionKey, PatientTimezone}
  alias Alethea.Encryption.{PatientVault, ProfessionalKek}

  @remember_token_bytes 32
  @remember_token_max_age 30 * 24 * 60 * 60
  @remember_token_salt "professional remember me"

  # Professionals

  def list_professionals do
    Repo.all(Professional)
  end

  def get_professional!(id), do: Repo.get!(Professional, id)

  @doc """
  Finds a professional by email, ignoring case and surrounding
  whitespace (see `Professional.normalize_email/1`).
  """
  def get_professional_by_email(email) when is_binary(email) do
    canonical = Professional.normalize_email(email)

    # Stored emails are already canonical; filtering on lower(email) lets the
    # unique `professionals_email_index` (an index on lower(email)) serve it.
    Professional
    |> where([p], fragment("lower(?)", p.email) == ^canonical)
    |> Repo.one()
  end

  def create_professional(attrs \\ %{}) do
    Repo.transaction(fn ->
      with {:ok, professional} <-
             %Professional{} |> Professional.changeset(attrs) |> Repo.insert(),
           kek_bytes = ProfessionalKek.generate_kek(),
           {:ok, _key} <- ProfessionalKek.store_kek(professional, kek_bytes) do
        professional
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc """
  Registra una acción en el log de auditoría.
  """
  def log_action(attrs) do
    %Alethea.Accounts.AuditLog{}
    |> Alethea.Accounts.AuditLog.changeset(attrs)
    |> Repo.insert()
  end

  def authenticate_professional(email, password)
      when is_binary(email) and is_binary(password) do
    case get_professional_by_email(email) do
      %Professional{password_hash: hash} = professional ->
        if Pbkdf2.verify_pass(password, hash) do
          {:ok, professional}
        else
          {:error, :invalid_credentials}
        end

      nil ->
        Pbkdf2.no_user_verify()
        {:error, :invalid_credentials}
    end
  end

  def remember_token_max_age, do: @remember_token_max_age

  def generate_remember_token(%Professional{} = professional) do
    {signed_token, token_hash, expires_at} = build_remember_token()

    professional
    |> Ecto.Changeset.change(%{
      remember_token_hash: token_hash,
      remember_token_expires_at: expires_at
    })
    |> Repo.update()
    |> case do
      {:ok, _professional} -> {:ok, signed_token}
      {:error, changeset} -> {:error, changeset}
    end
  end

  def verify_remember_token(token) when is_binary(token) do
    with {:ok, raw_token} <-
           Phoenix.Token.verify(AletheaWeb.Endpoint, @remember_token_salt, token,
             max_age: @remember_token_max_age
           ),
         {:ok, professional, rotated_token} <-
           rotate_remember_token(remember_token_hash(raw_token)) do
      {:ok, professional, rotated_token}
    end
  end

  def verify_remember_token(_token), do: {:error, :invalid}

  def invalidate_remember_token(%Professional{id: professional_id}) do
    invalidate_remember_token(professional_id)
  end

  def invalidate_remember_token(professional_id) when is_binary(professional_id) do
    now = utc_now()

    Professional
    |> where([p], p.id == ^professional_id)
    |> Repo.update_all(
      set: [
        remember_token_hash: nil,
        remember_token_expires_at: nil,
        updated_at: now
      ]
    )

    :ok
  end

  def invalidate_remember_token(_professional_id), do: :ok

  def load_professional_kek(professional) do
    ProfessionalKek.load_kek(professional)
  end

  def load_patient_dek(patient, professional_kek) when is_binary(professional_kek) do
    case Repo.get_by(EncryptionKey, patient_id: patient.id, type: "patient") do
      nil ->
        {:error, :not_found}

      key_record ->
        PatientVault.decrypt(key_record.encrypted_key, professional_kek)
    end
  end

  def update_professional(%Professional{} = professional, attrs) do
    professional
    |> Professional.changeset(attrs)
    |> Repo.update()
  end

  # Patients

  def list_patients(professional_id) do
    Patient
    |> where([p], p.professional_id == ^professional_id)
    |> where([p], p.status != "deleted")
    |> order_by([p], desc: p.urgent_intervention, asc: p.alias)
    |> Repo.all()
  end

  def get_patient_with_professional(patient_id) do
    Patient
    |> where([p], p.id == ^patient_id)
    |> preload([:professional])
    |> Repo.one()
  end

  def list_critical_patients(professional_id) do
    Patient
    |> where([p], p.professional_id == ^professional_id)
    |> where([p], p.status != "deleted")
    |> where([p], p.urgent_intervention == true)
    |> order_by([p], asc: p.alias)
    |> Repo.all()
  end

  def get_patient_for_professional(professional_id, patient_id) do
    Patient
    |> where([p], p.id == ^patient_id)
    |> where([p], p.professional_id == ^professional_id)
    |> where([p], p.status != "deleted")
    |> Repo.one()
  end

  def get_patient!(id), do: Repo.get!(Patient, id)

  def update_patient_terms(%Patient{} = patient, accepted?) do
    patient
    |> Patient.changeset(%{terms_accepted: accepted?})
    |> Repo.update()
  end

  def update_patient_session_schedule(%Patient{} = patient, day, time) do
    patient
    |> Patient.changeset(%{session_day_of_week: day, session_time: time})
    |> Repo.update()
  end

  @doc """
  Renames a patient. The alias is the only plaintext identifier, so it is
  trimmed and must not be blank.
  """
  def update_patient_alias(%Patient{} = patient, new_alias) when is_binary(new_alias) do
    patient
    |> Patient.changeset(%{alias: String.trim(new_alias)})
    |> Repo.update()
  end

  def update_patient_timezone(%Patient{} = patient, timezone) do
    update_patient(patient, %{timezone: timezone})
  end

  def update_patient(%Patient{} = patient, attrs) when is_map(attrs) do
    allowed_attrs =
      Map.take(attrs, [
        :urgent_intervention,
        :terms_accepted,
        :status,
        :session_day_of_week,
        :session_time,
        :timezone
      ])

    patient
    |> Patient.changeset(allowed_attrs)
    |> Repo.update()
  end

  @doc """
  Sets `urgent_intervention: true` with an unconditional UPDATE.

  Unlike `update_patient/2`, it does not diff against the given struct, so a
  stale struct already loaded as flagged still writes the flag after a
  professional cleared it from a clinical note in the meantime.
  """
  def flag_urgent_intervention(%Patient{id: id}) do
    {_count, _} =
      Patient
      |> where([p], p.id == ^id)
      |> Repo.update_all(set: [urgent_intervention: true, updated_at: DateTime.utc_now(:second)])

    case Repo.get(Patient, id) do
      nil -> {:error, :not_found}
      patient -> {:ok, patient}
    end
  end

  @doc """
  Converts a patient's local date and time to UTC using their timezone.
  """
  defdelegate convert_patient_local_to_utc(patient, date, time),
    to: PatientTimezone,
    as: :convert_to_utc

  @doc """
  Archives a patient (soft delete). Sets status to "archived".
  """
  def archive_patient(%Patient{} = patient) do
    patient
    |> Patient.changeset(%{status: "archived"})
    |> Repo.update()
  end

  def get_encryption_key_for_patient(patient_id) do
    EncryptionKey
    |> where([k], k.patient_id == ^patient_id and k.type == "patient")
    |> Repo.one()
  end

  @doc """
  Loads the `"patient_clinical_record"`-scoped DEK (D1,
  sdd/clinical-record-retention, GitHub #197) — the `Alethea.ClinicalRecord`
  equivalent of `load_patient_dek/2`, but a structurally distinct key row
  and type literal. Never creates the row — see `ensure_clinical_record_dek/2`
  for the lazy-create variant.
  """
  @spec load_clinical_record_dek(Patient.t(), binary()) ::
          {:ok, binary()} | {:error, :not_found | term()}
  def load_clinical_record_dek(patient, professional_kek) when is_binary(professional_kek) do
    case Repo.get_by(EncryptionKey, patient_id: patient.id, type: "patient_clinical_record") do
      nil ->
        {:error, :not_found}

      key_record ->
        PatientVault.decrypt(key_record.encrypted_key, professional_kek)
    end
  end

  @doc """
  Lazily provisions the `"patient_clinical_record"`-scoped DEK on first
  use — required by D1's "recreated lazily on the next clinical write"
  (spec's Terminal Cryptographic Erasure requirement) and by AD1 (no
  ciphertext backfill: the key only ever backs rows written after this
  change ships).

  Race-safe: two concurrent first-writes both attempt the insert, but only
  one wins under `unique_index(:encryption_keys, [:patient_id, :type],
  where: "patient_id IS NOT NULL")` (design section "Migrations (c)") via
  `on_conflict: :nothing`; the loser's insert is silently dropped and both
  callers re-read the row that actually persisted, so no ciphertext is ever
  orphaned.
  """
  @spec ensure_clinical_record_dek(Patient.t(), binary()) :: {:ok, binary()} | {:error, term()}
  def ensure_clinical_record_dek(patient, professional_kek) when is_binary(professional_kek) do
    case load_clinical_record_dek(patient, professional_kek) do
      {:ok, dek} ->
        {:ok, dek}

      {:error, :not_found} ->
        dek_bytes = :crypto.strong_rand_bytes(32)
        {:ok, wrapped_dek} = PatientVault.encrypt(dek_bytes, professional_kek)

        %EncryptionKey{}
        |> EncryptionKey.changeset(%{
          "encrypted_key" => wrapped_dek,
          "type" => "patient_clinical_record",
          "patient_id" => patient.id
        })
        |> Repo.insert(
          on_conflict: :nothing,
          conflict_target: {:unsafe_fragment, "(patient_id, type) WHERE (patient_id IS NOT NULL)"}
        )

        load_clinical_record_dek(patient, professional_kek)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Terminal cryptographic erasure of the `"patient_clinical_record"`-scoped
  key ONLY (D1/BR3, sdd/clinical-record-retention, GitHub #197). The
  `type == "patient_clinical_record"` literal is the single enforcement
  point proving the shared `"patient"` journaling key
  (`load_patient_dek/2`, `Alethea.Clinical.patient_dek/1`) is structurally
  unreachable from this delete — there is no code path here that can ever
  target a `"patient"` row.
  """
  @spec destroy_clinical_record_dek(Ecto.UUID.t()) :: {:ok, :destroyed | :absent}
  def destroy_clinical_record_dek(patient_id) do
    EncryptionKey
    |> where([k], k.patient_id == ^patient_id and k.type == "patient_clinical_record")
    |> Repo.delete_all()
    |> case do
      {0, _} -> {:ok, :absent}
      {_n, _} -> {:ok, :destroyed}
    end
  end

  @doc """
  Crea un paciente con cifrado de extremo a extremo.
  Genera una DEK única y la envuelve con la KEK del profesional. La identidad
  del paciente es únicamente el `alias`; los campos obligatorios los valida
  `Patient.changeset/2` (`validate_required([:alias, :professional_id])`).
  """
  def create_patient(attrs, kek_bytes) when is_binary(kek_bytes) do
    # Normalizar attrs a string keys para evitar mixed keys
    attrs = for {k, v} <- attrs, into: %{}, do: {to_string(k), v}
    attrs = maybe_inherit_professional_timezone(attrs)

    # 1. Generar DEK
    dek_bytes = :crypto.strong_rand_bytes(32)

    # 2. Cifrar DEK con KEK
    {:ok, wrapped_dek} = PatientVault.encrypt(dek_bytes, kek_bytes)

    # Insert encryption key with placeholder patient_id
    # After patient is created, we update with the real patient_id
    # This is ACID-safe within the transaction - the key cannot be accessed
    # externally until patient_id is set, and if anything fails, both roll back
    Ecto.Multi.new()
    |> Ecto.Multi.insert(
      :encryption_key,
      EncryptionKey.changeset(%EncryptionKey{}, %{
        "encrypted_key" => wrapped_dek,
        "type" => "patient"
      })
    )
    |> Ecto.Multi.insert(:patient, fn %{encryption_key: key} ->
      attrs_with_security = Map.put(attrs, "encryption_key_id", key.id)
      %Patient{} |> Patient.changeset(attrs_with_security)
    end)
    |> Ecto.Multi.update(:finalize_key, fn %{patient: patient, encryption_key: key} ->
      EncryptionKey.changeset(key, %{patient_id: patient.id})
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{patient: patient}} ->
        # Notificar a los LiveViews del profesional
        Phoenix.PubSub.broadcast(
          Alethea.PubSub,
          "patients:#{patient.professional_id}",
          {:patient_created, patient}
        )

        log_action(%{
          professional_id: patient.professional_id,
          action: "CREATE_PATIENT",
          resource_type: "Patient",
          resource_id: patient.id,
          details: %{alias: patient.alias}
        })

        {:ok, patient}

      {:error, _name, error, _changes} ->
        {:error, error}
    end
  end

  # Fallback para tests antiguos o creación sin KEK (deprecated)
  def create_patient(attrs) do
    attrs = maybe_inherit_professional_timezone(attrs)

    %Patient{}
    |> Patient.changeset(attrs)
    |> Repo.insert()
  end

  defp maybe_inherit_professional_timezone(attrs) when is_map(attrs) do
    has_timezone? =
      case Map.fetch(attrs, "timezone") do
        {:ok, val} when not is_nil(val) and val != "" ->
          true

        _ ->
          case Map.fetch(attrs, :timezone) do
            {:ok, val} when not is_nil(val) and val != "" -> true
            _ -> false
          end
      end

    if has_timezone? do
      attrs
    else
      pro_id = Map.get(attrs, "professional_id") || Map.get(attrs, :professional_id)

      timezone =
        case pro_id do
          id when is_binary(id) ->
            case Repo.get(Professional, id) do
              %Professional{timezone: tz} when is_binary(tz) and tz != "" -> tz
              _ -> "Etc/UTC"
            end

          _ ->
            "Etc/UTC"
        end

      cond do
        Map.has_key?(attrs, "professional_id") ->
          Map.put(attrs, "timezone", timezone)

        Map.has_key?(attrs, :professional_id) ->
          Map.put(attrs, :timezone, timezone)

        true ->
          Map.put(attrs, "timezone", timezone)
      end
    end
  end

  defp rotate_remember_token(old_token_hash) do
    now = utc_now()
    {signed_token, new_token_hash, expires_at} = build_remember_token(now)

    Repo.transaction(fn ->
      Professional
      |> where([p], p.remember_token_hash == ^old_token_hash)
      |> where([p], p.remember_token_expires_at > ^now)
      |> Repo.update_all(
        set: [
          remember_token_hash: new_token_hash,
          remember_token_expires_at: expires_at,
          updated_at: now
        ]
      )
      |> case do
        {1, _} ->
          professional = Repo.get_by!(Professional, remember_token_hash: new_token_hash)
          {professional, signed_token}

        _ ->
          Repo.rollback(:not_found)
      end
    end)
    |> case do
      {:ok, {professional, rotated_token}} -> {:ok, professional, rotated_token}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_remember_token(now \\ utc_now()) do
    raw_token = :crypto.strong_rand_bytes(@remember_token_bytes)
    signed_token = Phoenix.Token.sign(AletheaWeb.Endpoint, @remember_token_salt, raw_token)
    token_hash = remember_token_hash(raw_token)
    expires_at = DateTime.add(now, @remember_token_max_age, :second)

    {signed_token, token_hash, expires_at}
  end

  defp remember_token_hash(token) when is_binary(token) do
    :crypto.hash(:sha256, token)
  end

  defp utc_now do
    DateTime.utc_now() |> DateTime.truncate(:second)
  end
end
