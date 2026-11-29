defmodule AletheaWeb.DashboardLive do
  use AletheaWeb, :live_view

  @patient_tab_ids ~w(resumen journaling chat-clinico notas sesiones triggers conductas configuracion)
  import Ecto.Query
  require Logger
  alias Alethea.Accounts
  alias Alethea.Clinical.{MockData, Message}
  alias Alethea.ClinicalRecord
  alias AletheaWeb.DashboardLive.Components.EmotionChart
  alias AletheaWeb.DashboardLive.{Format, SessionSummaryText}
  alias Alethea.Encryption.PatientVault
  alias AletheaWeb.DashboardLive.Components.NotificationCenter
  alias Alethea.Foundation.Accounts, as: FoundationAccounts
  alias Alethea.Foundation.Accounts.BotConfig
  alias Alethea.Triggers

  def mount(_params, %{"professional_id" => id}, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Alethea.PubSub, "crisis:alerts")
      Phoenix.PubSub.subscribe(Alethea.PubSub, "psychologist:alerts")
      Phoenix.PubSub.subscribe(Alethea.PubSub, "patients:#{id}")
    end

    professional = Accounts.get_professional!(id)
    use_mock? = Application.get_env(:alethea, :use_mock_data, false)

    patients =
      if use_mock?,
        do: MockData.list_mock_patients(professional.id),
        else: Accounts.list_patients(professional.id)

    critical_patients =
      if use_mock?,
        do: Enum.filter(patients, & &1.urgent_intervention),
        else: Accounts.list_critical_patients(professional.id)

    socket =
      socket
      |> assign(:current_professional, professional)
      |> assign(:page_title, "Centro de Control")
      |> assign(:use_mock_data, use_mock?)
      |> assign(:patients, patients)
      |> assign(:critical_patients, critical_patients)
      |> assign(:selected_patient, nil)
      |> assign(:weekly_summary, nil)
      |> assign(:weekly_summary_status, :idle)
      |> stream(:session_summaries, [])
      |> assign(:session_summaries_since, nil)
      |> assign(:session_summaries_cursor, nil)
      |> assign(:session_summaries_end?, true)
      |> assign(:session_summaries_empty?, true)
      |> assign(:emotion_chart_data, [])
      |> assign(:mood_signal, default_mood_signal())
      |> assign(:target_behaviors_empty?, true)
      |> assign(:chat_decrypted, false)
      |> assign(:chat_decrypted_at, nil)
      |> assign(:tab, "resumen")
      |> assign(:chat_message_count, 0)
      |> assign(:alias_form, nil)
      |> assign(:vault_info, nil)
      |> assign(:patient_timezone_form, nil)
      # "Mi semana" (dashboard index)
      |> assign(:week_days, [])
      |> assign(:next_session, nil)
      |> assign(:upcoming_empty?, true)
      |> assign(:with_news_count, 0)
      |> assign(:silent_empty?, true)
      # Selected patient
      |> assign(:patient_stats, nil)
      |> assign(:invite_sent_at, nil)
      |> assign(:week_firings_count, 0)

    # Telegram invite wiring (feature: patient telegram invites).
    # Real mode resolves the foundation professional once per session
    # (email bridge, D1) and derives the per-patient connection statuses
    # in a single batch query (no N+1). Mock mode short-circuits both
    # and never touches the foundation tenant (D5).
    foundation_pro =
      if use_mock? do
        nil
      else
        case FoundationAccounts.foundation_professional_for_legacy(professional) do
          {:ok, fp} -> fp
          :not_found -> nil
        end
      end

    telegram_statuses =
      if use_mock? or is_nil(foundation_pro) do
        %{}
      else
        FoundationAccounts.telegram_connection_statuses(
          Enum.map(patients, & &1.id),
          foundation_pro
        )
      end

    socket =
      socket
      |> assign(:foundation_professional, foundation_pro)
      |> assign(:telegram_statuses, telegram_statuses)
      |> assign(:invited_ids, MapSet.new())
      |> assign(:invite_panel, nil)
      |> stream(:decrypted_messages, [], dom_id: &"journaling-message-#{&1.id}")
      |> stream(:target_behaviors, [], dom_id: &"target-behavior-#{&1.id}")
      |> stream(:upcoming_sessions, [], dom_id: &"upcoming-#{&1.id}")
      |> stream(:silent_patients, [], dom_id: &"silent-#{&1.id}")
      |> stream(:week_firings, [], dom_id: &"week-firing-#{&1.id}")

    {:ok, socket}
  end

  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:selected_patient, nil)
    |> assign(:patient_timezone_form, nil)
    |> assign(:chat_decrypted, false)
    |> assign(:chat_decrypted_at, nil)
    |> assign(:target_behaviors_empty?, true)
    |> stream(:decrypted_messages, [], reset: true)
    |> stream(:target_behaviors, [], reset: true)
    |> assign_my_week()
  end

  defp apply_action(socket, :show, %{"id" => id} = params) do
    patient = find_patient(socket, id)
    tab = Map.get(params, "tab", "resumen")

    cond do
      is_nil(patient) ->
        socket
        |> put_flash(:error, "Paciente no encontrado o no autorizado.")
        |> push_patch(to: ~p"/dashboard")

      tab not in @patient_tab_ids ->
        push_patch(socket, to: ~p"/dashboard/patients/#{patient.id}")

      # Switching tabs on the same patient keeps everything already loaded.
      # The decrypted chat is the exception: its stream items are dropped
      # from server memory once sent, so leaving Journaling locks it
      # again and coming back asks for a new (audited) decrypt.
      same_patient?(socket, patient) ->
        socket
        |> assign(:tab, tab)
        |> lock_chat_unless(tab == "journaling")
        |> reload_summaries_if(tab == "journaling", patient)
        |> reload_target_behaviors_if(tab == "conductas", patient)
        |> reload_week_firings_if(tab == "resumen", patient)

      true ->
        open_patient(socket, patient, id, tab)
    end
  end

  # Stream items are sent once and then dropped from server memory. The
  # summaries only render in the Journaling tab, so entering it from
  # another tab has to send the first page again.
  defp reload_summaries_if(socket, false, _patient), do: socket

  defp reload_summaries_if(socket, true, patient) do
    use_mock? = socket.assigns.use_mock_data
    summary_dek = if use_mock?, do: nil, else: Alethea.Clinical.summary_reading_dek(patient.id)
    load_first_session_summaries_page(socket, patient, use_mock?, summary_dek)
  end

  # Same reason for the conducts list: it only renders in its own tab, so
  # stream items sent while another tab was open never reached the page.
  defp reload_target_behaviors_if(socket, false, _patient), do: socket

  defp reload_target_behaviors_if(socket, true, patient),
    do: load_target_behaviors(socket, patient)

  # And for "Triggers · esta semana", which only renders in Resumen.
  defp reload_week_firings_if(socket, false, _patient), do: socket

  defp reload_week_firings_if(socket, true, patient) do
    summary_dek =
      if socket.assigns.use_mock_data,
        do: nil,
        else: Alethea.Clinical.summary_reading_dek(patient.id)

    week_firings = week_firings(socket, patient, summary_dek)

    socket
    |> assign(:week_firings_count, length(week_firings))
    |> stream(:week_firings, week_firings, reset: true)
  end

  defp lock_chat_unless(socket, true), do: socket

  defp lock_chat_unless(socket, false) do
    socket
    |> assign(:chat_decrypted, false)
    |> assign(:chat_decrypted_at, nil)
    |> assign(:chat_message_count, 0)
    |> stream(:decrypted_messages, [], reset: true)
  end

  defp same_patient?(socket, patient) do
    case socket.assigns.selected_patient do
      %{id: id} -> id == patient.id
      _ -> false
    end
  end

  defp open_patient(socket, patient, id, tab) do
    # Auditoría de visualización de perfil (solo en modo real, IDs de mock no son UUIDs válidos)
    if valid_uuid?(id) do
      Accounts.log_action(%{
        action: "VIEW_PATIENT_PROFILE",
        resource_type: "Patient",
        resource_id: patient.id,
        professional_id: socket.assigns.current_professional.id
      })
    end

    socket
    |> assign(:tab, tab)
    |> assign(:chat_decrypted, false)
    |> assign(:chat_decrypted_at, nil)
    |> assign(:chat_message_count, 0)
    |> assign(:alias_form, alias_form(patient))
    |> assign(:vault_info, vault_info(socket, patient))
    |> stream(:decrypted_messages, [], reset: true)
    |> load_patient_details(patient)
    |> load_target_behaviors(patient)
  end

  # Tabs of the patient view, in display order: `{url segment, label}`.
  # "configuracion" stays a valid tab URL, reached from the gear button in
  # the patient header rather than from the tab bar (Patient.dc.html).
  @patient_tabs [
    {"resumen", "Resumen"},
    {"journaling", "Journaling"},
    {"notas", "Historia clínica"},
    {"sesiones", "Sesiones grabadas"},
    {"triggers", "Triggers"},
    {"conductas", "Conductas objetivo"},
    {"chat-clinico", "Chat clínico"}
  ]

  defp patient_tabs, do: @patient_tabs

  # Tabs whose content is an existing LiveView, rendered as a child.
  defp embedded_view("chat-clinico"), do: AletheaWeb.ConsultationLive
  defp embedded_view("notas"), do: AletheaWeb.ClinicalNoteLive.Index
  defp embedded_view("sesiones"), do: AletheaWeb.SessionRecordingLive.Index
  defp embedded_view("triggers"), do: AletheaWeb.TriggersLive.Index

  defp alias_form(patient), do: to_form(%{"alias" => patient.alias}, as: :patient)

  # Display-only facts about the patient's key — never key material.
  defp vault_info(socket, patient) do
    if socket.assigns.use_mock_data or not valid_uuid?(patient.id) do
      nil
    else
      case Accounts.get_encryption_key_for_patient(patient.id) do
        %{version: version, inserted_at: inserted_at} ->
          %{version: version, inserted_at: inserted_at}

        _ ->
          nil
      end
    end
  end

  def handle_event("decrypt_chat", _params, socket) do
    patient = socket.assigns.selected_patient

    {decrypted_messages, audit_result, message_count} =
      if socket.assigns.use_mock_data do
        # Mock mode - no real decryption; the :professional_kek assign is
        # only set by the real-mode mount path, so we short-circuit before
        # touching it.
        messages =
          MockData.list_mock_messages(patient.id)
          |> Enum.map(fn msg ->
            %{msg | encrypted_content: "CONTENIDO DESCIFRADO (MOCK): " <> msg.encrypted_content}
          end)

        {messages, :mock_success, length(messages)}
      else
        # Real decryption attempt
        case decrypt_real_messages(patient, socket.assigns.professional_kek) do
          {:ok, messages} ->
            {messages, :success, length(messages)}

          {:error, reason} ->
            {[], {:error, reason}, 0}
        end
      end

    # Log audit (for both mock and real mode)
    log_decrypt_audit(socket, patient, audit_result, message_count)

    socket =
      socket
      |> assign(:chat_decrypted, true)
      |> assign(:chat_decrypted_at, DateTime.utc_now())
      |> assign(:chat_message_count, message_count)
      |> stream(:decrypted_messages, journaling_messages(decrypted_messages, socket), reset: true)

    {:noreply, socket}
  end

  # "Volver a cifrar": drops the decrypted messages, as leaving the tab does.
  def handle_event("relock_chat", _params, socket) do
    {:noreply, lock_chat_unless(socket, false)}
  end

  # Patient settings act only on the already-authorized selected patient,
  # and only on a real record (mock-mode patients are plain maps).
  def handle_event(event, _params, %{assigns: %{selected_patient: patient}} = socket)
      when event in ~w(save_patient_alias archive_patient unarchive_patient) and
             not is_struct(patient, Accounts.Patient) do
    {:noreply, socket}
  end

  def handle_event("save_patient_alias", %{"patient" => %{"alias" => new_alias}}, socket) do
    patient = socket.assigns.selected_patient

    case Accounts.update_patient_alias(patient, new_alias) do
      {:ok, updated} ->
        Accounts.log_action(%{
          action: "UPDATE_PATIENT_ALIAS",
          resource_type: "Patient",
          resource_id: updated.id,
          professional_id: socket.assigns.current_professional.id
        })

        {:noreply,
         socket
         |> replace_patient(updated)
         |> assign(:alias_form, alias_form(updated))
         |> put_flash(:info, "Alias actualizado.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :alias_form, to_form(changeset, as: :patient))}
    end
  end

  def handle_event("archive_patient", _params, socket),
    do: set_patient_status(socket, "archived", "ARCHIVE_PATIENT", "Paciente archivado.")

  def handle_event("unarchive_patient", _params, socket),
    do: set_patient_status(socket, "active", "UNARCHIVE_PATIENT", "Paciente reactivado.")

  def handle_event("load_more_session_summaries", _params, socket) do
    {:noreply, load_more_session_summaries(socket)}
  end

  def handle_event("save_session_schedule", %{"day" => day, "time" => time}, socket) do
    patient = socket.assigns.selected_patient

    # Issue #287: empty or malformed day/time used to raise (String.to_integer /
    # Time.from_iso8601!) and kill the LiveView. Validate first; the mock and
    # real branches below keep their original behavior.
    with {:ok, day} <- parse_session_day(day),
         {:ok, time} <- parse_session_time(time) do
      if socket.assigns.use_mock_data do
        # En modo mock actualizamos solo en memoria (el id no es un UUID válido)
        updated_patient = %{patient | session_day_of_week: day, session_time: time}

        patients =
          socket.assigns.patients
          |> Enum.map(fn p -> if p.id == patient.id, do: updated_patient, else: p end)

        socket =
          socket
          |> put_flash(:info, "Horario de sesión actualizado correctamente.")
          |> assign(:selected_patient, updated_patient)
          |> assign(:patients, patients)

        {:noreply, socket}
      else
        case Accounts.update_patient_session_schedule(patient, day, time) do
          {:ok, updated_patient} ->
            try do
              AletheaJobs.SessionReminderWorker.cancel_pending(updated_patient.id)
            rescue
              error ->
                Logger.warning(
                  "save_session_schedule: reminder cancel failed " <>
                    "(patient_id=#{updated_patient.id}, reason=#{inspect(error)})"
                )
            end

            patients = Accounts.list_patients(socket.assigns.current_professional.id)

            socket =
              socket
              |> put_flash(:info, "Horario de sesión actualizado correctamente.")
              |> assign(:selected_patient, updated_patient)
              |> assign(:patients, patients)

            {:noreply, socket}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "No se pudo actualizar el horario.")}
        end
      end
    else
      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Horario inválido: elegí un día y una hora.")}
    end
  end

  def handle_event("save_patient_timezone", params, socket) do
    timezone = params["timezone"] || get_in(params, ["patient", "timezone"]) || ""
    patient = socket.assigns.selected_patient

    cond do
      is_nil(patient) ->
        {:noreply, put_flash(socket, :error, "No hay ningún paciente seleccionado.")}

      socket.assigns.use_mock_data ->
        if Alethea.Accounts.Timezone.valid?(timezone) do
          updated_patient = %{patient | timezone: timezone}

          patients =
            Enum.map(socket.assigns.patients, fn p ->
              if p.id == patient.id, do: updated_patient, else: p
            end)

          socket =
            socket
            |> put_flash(:info, "Zona horaria del paciente actualizada.")
            |> assign(:selected_patient, updated_patient)
            |> assign(:patients, patients)
            |> assign(
              :patient_timezone_form,
              to_form(%{"timezone" => updated_patient.timezone})
            )

          {:noreply, socket}
        else
          socket =
            socket
            |> put_flash(:error, "Zona horaria inválida.")
            |> assign(
              :patient_timezone_form,
              to_form(%{"timezone" => patient.timezone || "Etc/UTC"})
            )

          {:noreply, socket}
        end

      true ->
        case Accounts.get_patient_for_professional(
               socket.assigns.current_professional.id,
               patient.id
             ) do
          nil ->
            {:noreply, put_flash(socket, :error, "Paciente no autorizado.")}

          authorized_patient ->
            case Accounts.update_patient(authorized_patient, %{timezone: timezone}) do
              {:ok, updated_patient} ->
                patients = Accounts.list_patients(socket.assigns.current_professional.id)

                socket =
                  socket
                  |> put_flash(:info, "Zona horaria del paciente actualizada.")
                  |> assign(:selected_patient, updated_patient)
                  |> assign(:patients, patients)
                  |> assign(
                    :patient_timezone_form,
                    to_form(%{"timezone" => updated_patient.timezone})
                  )

                {:noreply, socket}

              {:error, _changeset} ->
                socket =
                  socket
                  |> put_flash(:error, "Zona horaria inválida.")
                  |> assign(
                    :patient_timezone_form,
                    to_form(%{"timezone" => authorized_patient.timezone || "Etc/UTC"})
                  )

                {:noreply, socket}
            end
        end
    end
  end

  # Telegram invite flow (feature: patient telegram invites). Both the
  # header button and the sidebar row buttons (which bubble up from the
  # PatientSearch LiveComponent, since it does not handle this event)
  # land here. Regenerate refreshes the panel with a fresh pair of
  # codes in real mode; mock mode reuses the static payload (D5).
  def handle_event("invite_patient", %{"id" => patient_id}, socket) do
    invite_patient_to_telegram(socket, patient_id)
  end

  def handle_event("regenerate_invite", %{"id" => patient_id}, socket) do
    invite_patient_to_telegram(socket, patient_id)
  end

  def handle_event("dismiss_invite", _params, socket) do
    {:noreply, assign(socket, :invite_panel, nil)}
  end

  # On-demand weekly summary generation (#288). `selected_patient` was
  # already authorized via `find_patient/2` when the briefing loaded, so
  # it is reused as-is here — no client-supplied patient id is trusted.
  # `AletheaJobs.WeeklyReportWorker.perform/1` is a plain reusable function
  # (see `Alethea.Operator.DemoProcessor`), so it can run outside Oban.
  def handle_event("generate_weekly_summary", _params, socket) do
    patient = socket.assigns.selected_patient

    socket =
      socket
      |> assign(:weekly_summary_status, :generating)
      |> start_async(:generate_weekly_summary, fn ->
        AletheaJobs.WeeklyReportWorker.perform(%Oban.Job{args: %{"patient_id" => patient.id}})
      end)

    {:noreply, socket}
  end

  # Issue #287: safe day/time parsing for save_session_schedule —
  # `<input type="time">` submits "HH:MM"; full times also parse as-is.
  defp parse_session_day(day) when is_binary(day) do
    case Integer.parse(day) do
      {d, ""} when d in 1..7 -> {:ok, d}
      _ -> {:error, :invalid_day}
    end
  end

  defp parse_session_day(_), do: {:error, :invalid_day}

  defp parse_session_time(""), do: {:error, :invalid_time}

  defp parse_session_time(time) when is_binary(time) do
    case Time.from_iso8601(time) do
      {:ok, %Time{} = parsed} -> {:ok, parsed}
      {:error, _} -> Time.from_iso8601(time <> ":00")
    end
  end

  defp parse_session_time(_), do: {:error, :invalid_time}

  defp decrypt_real_messages(patient, professional_kek) do
    key_record = Accounts.get_encryption_key_for_patient(patient.id)

    with {:ok, dek_bytes} <- PatientVault.decrypt(key_record.encrypted_key, professional_kek) do
      # Cargar últimos 50 mensajes
      messages =
        Alethea.Repo.all(
          from(m in Message,
            where: m.patient_id == ^patient.id,
            order_by: [desc: m.timestamp],
            limit: 50
          )
        )

      # Descifrar contenido
      decrypted =
        Enum.map(messages, fn msg ->
          case PatientVault.decrypt(msg.encrypted_content, dek_bytes) do
            {:ok, plain_text} -> %{msg | encrypted_content: plain_text}
            _ -> %{msg | encrypted_content: "[Error al descifrar]"}
          end
        end)

      {:ok, decrypted}
    end
  end

  # --- Telegram invite flow (feature: patient telegram invites) ---
  #
  # Real mode delegates to the domain `invite_patient_to_telegram/2`,
  # which mints both the deep-link token and the 6-digit code (D4/D6).
  # Mock mode short-circuits to a static payload and never touches the
  # DB (D5). The web layer composes the deep link URL from the BotConfig
  # bot_username; the domain returns only the token (D6).
  defp invite_patient_to_telegram(socket, patient_id) do
    patient = find_patient(socket, patient_id)

    if is_nil(patient) do
      {:noreply, put_flash(socket, :error, "Paciente no encontrado o no autorizado.")}
    else
      socket =
        if socket.assigns.use_mock_data do
          show_invite_panel(socket, patient, MockData.mock_invite_payload(patient))
        else
          case foundation_professional_for_invite(socket) do
            {:ok, foundation_pro} ->
              case FoundationAccounts.invite_patient_to_telegram(patient.id, foundation_pro) do
                {:ok, %{deep_link_token: token, six_digit_code: code, expires_at: expires_at}} ->
                  socket
                  |> assign(:foundation_professional, foundation_pro)
                  |> show_invite_panel(patient, %{
                    deep_link_token: token,
                    six_digit_code: code,
                    expires_at: expires_at
                  })

                {:error, :legacy_not_found} ->
                  put_flash(socket, :error, "No se pudo generar la invitación.")

                {:error, _changeset} ->
                  put_flash(socket, :error, "No se pudo generar la invitación.")
              end

            {:error, _changeset} ->
              put_flash(socket, :error, "No se pudo generar la invitación.")
          end
        end

      {:noreply, socket}
    end
  end

  defp foundation_professional_for_invite(socket) do
    case socket.assigns.foundation_professional do
      nil ->
        FoundationAccounts.find_or_provision_foundation_professional(
          socket.assigns.current_professional
        )

      foundation_pro ->
        {:ok, foundation_pro}
    end
  end

  # Both the mock and real branches converge here: the panel state is a
  # plain map and the template renders whatever the caller supplied.
  defp show_invite_panel(socket, patient, %{
         deep_link_token: token,
         six_digit_code: code,
         expires_at: expires_at
       }) do
    socket
    |> assign(
      :invite_panel,
      %{
        patient_id: patient.id,
        patient_alias: patient.alias,
        deep_link: telegram_deep_link(token),
        six_digit_code: code,
        expires_at: expires_at
      }
    )
    |> assign(:invited_ids, MapSet.put(socket.assigns.invited_ids, patient.id))
    |> mark_invite_sent(patient)
  end

  # The onboarding step "Invitación enviada" reflects an invite sent now.
  defp mark_invite_sent(%{assigns: %{selected_patient: %{id: id}}} = socket, %{id: id}),
    do: assign(socket, :invite_sent_at, DateTime.utc_now() |> DateTime.truncate(:second))

  defp mark_invite_sent(socket, _patient), do: socket

  # D6: the web layer composes the deep link from the BotConfig
  # bot_username (test/dev/prod env row). Missing config -> nil, and
  # the panel then shows the 6-digit code only.
  defp telegram_deep_link(token) when is_binary(token) do
    case BotConfig.for_env(to_string(Application.fetch_env!(:alethea, :env))) do
      {:ok, %BotConfig{bot_username: username}} when is_binary(username) and username != "" ->
        "https://t.me/#{username}?start=#{token}"

      _ ->
        nil
    end
  end

  @invite_hint "Tu paciente todavía no se conectó a Telegram. Invitalo para empezar. " <>
                 "Generá un enlace de Telegram para que el paciente se conecte a Alethea. " <>
                 "El código de 6 dígitos vence a los 10 minutos."

  # Telegram connection status as a pill ("Conectado" / "Sin conectar").
  attr :patient, :map, required: true
  attr :telegram_statuses, :map, required: true

  defp tg_status_pill(assigns) do
    ~H"""
    <span id={"tg-status-" <> @patient.id} class={tg_status_class(@telegram_statuses, @patient.id)}>
      {tg_status_label(@telegram_statuses, @patient.id)}
    </span>
    """
  end

  # Invitar / Regenerar. `tooltip` wraps it with the hover explanation.
  attr :patient, :map, required: true
  attr :telegram_statuses, :map, required: true
  attr :invited_ids, :any, required: true
  attr :tooltip, :boolean, default: false

  defp tg_invite_button(assigns) do
    assigns = assign(assigns, :hint, @invite_hint)

    ~H"""
    <span class={@tooltip && "has-tooltip"} data-tooltip={@tooltip && @hint}>
      <button
        id={"tg-btn-" <> @patient.id}
        type="button"
        phx-click={tg_button_event(@telegram_statuses, @patient.id, @invited_ids)}
        phx-value-id={@patient.id}
        disabled={tg_status(@telegram_statuses, @patient.id) == :connected}
        aria-description={@tooltip && @hint}
        class="button-secondary button-secondary--sm"
      >
        {tg_button_label(@telegram_statuses, @patient.id, @invited_ids)}
      </button>
    </span>
    """
  end

  # The generated link and 6-digit code.
  attr :patient, :map, required: true
  attr :invite_panel, :map, default: nil

  defp invite_panel(assigns) do
    ~H"""
    <%!-- Invite disclosure — an inline region, never a modal: the
         professional reads the code off the screen while talking to
         the patient, so it must not trap focus or hide the column
         behind it. --%>
    <section
      :if={@invite_panel && @invite_panel.patient_id == @patient.id}
      id="telegram-invite-panel"
      role="region"
      aria-live="polite"
      aria-labelledby="invite-panel-title"
      class="invite-panel"
    >
      <div class="invite-panel__head">
        <div>
          <h3 id="invite-panel-title" class="invite-panel__title">
            Invitación para <span id="invite-patient-alias">{@invite_panel.patient_alias}</span>
          </h3>

          <p class="pta-hint">Compartí una de estas opciones con el paciente.</p>
        </div>

        <button
          id="invite-dismiss"
          type="button"
          phx-click="dismiss_invite"
          aria-label="Ocultar invitación"
          class="button-secondary button-secondary--sm"
        >
          Ocultar
        </button>
      </div>

      <p :if={@invite_panel.deep_link} class="pta-hint" style="margin:0 0 6px;">
        Enlace de Telegram
      </p>

      <.link
        :if={@invite_panel.deep_link}
        id="invite-deep-link"
        href={@invite_panel.deep_link}
        target="_blank"
        rel="noopener noreferrer"
        class="pta-code-link"
        style="margin-bottom:14px;"
      >
        {@invite_panel.deep_link}
      </.link>
      <p class="pta-hint" style="margin:0 0 6px;">Código de 6 dígitos</p>

      <div id="invite-six-digit" class="pta-code" style="margin-bottom:14px;">
        {@invite_panel.six_digit_code}
      </div>

      <div class="invite-panel__foot">
        <p class="pta-hint" style="margin:0;">
          Vence a las
          <span id="invite-expires-at" class="pta-hint__strong">
            {Calendar.strftime(@invite_panel.expires_at, "%H:%M")}
          </span>
          — el paciente tiene 10 minutos para usarlo.
        </p>

        <button
          id="invite-regenerate"
          type="button"
          phx-click="regenerate_invite"
          phx-value-id={@invite_panel.patient_id}
          class="button-secondary button-secondary--sm"
        >
          Regenerar
        </button>
      </div>
    </section>
    """
  end

  # --- Template helpers for the Telegram invite UI ---

  defp tg_status(statuses, patient_id), do: Map.get(statuses, patient_id, :not_connected)

  defp tg_status_label(statuses, patient_id) do
    case tg_status(statuses, patient_id) do
      :connected -> "Conectado"
      _ -> "Sin conectar"
    end
  end

  defp tg_status_class(statuses, patient_id) do
    case tg_status(statuses, patient_id) do
      :connected -> "pt-pill pt-pill--ok"
      _ -> "pt-pill pt-pill--neutral"
    end
  end

  defp tg_button_label(statuses, patient_id, invited_ids) do
    case tg_status(statuses, patient_id) do
      :connected -> "Conectado"
      _ -> if MapSet.member?(invited_ids, patient_id), do: "Regenerar", else: "Invitar"
    end
  end

  defp tg_button_event(statuses, patient_id, invited_ids) do
    case tg_status(statuses, patient_id) do
      :connected ->
        nil

      _ ->
        if MapSet.member?(invited_ids, patient_id),
          do: "regenerate_invite",
          else: "invite_patient"
    end
  end

  # Session summaries (last 30 days), paginated newest first so the
  # "Sesiones anteriores" panel never loads the whole history at once.
  defp load_first_session_summaries_page(socket, patient, true = _use_mock?, _summary_dek) do
    summaries = MockData.list_mock_summaries(patient.id, "session")

    socket
    |> stream(:session_summaries, summaries, reset: true)
    |> assign(:session_summaries_since, nil)
    |> assign(:session_summaries_cursor, nil)
    |> assign(:session_summaries_end?, true)
    |> assign(:session_summaries_empty?, Enum.empty?(summaries))
  end

  defp load_first_session_summaries_page(socket, patient, false = _use_mock?, summary_dek) do
    since = DateTime.utc_now() |> DateTime.add(-30, :day)

    {summaries, more?} =
      Alethea.Clinical.list_session_summaries_page(patient.id, since, dek: summary_dek)

    socket
    |> stream(:session_summaries, summaries, reset: true)
    |> assign(:session_summaries_since, since)
    |> assign(:session_summaries_cursor, session_summary_cursor(summaries))
    |> assign(:session_summaries_end?, not more?)
    |> assign(:session_summaries_empty?, summaries == [])
  end

  defp load_more_session_summaries(%{assigns: %{session_summaries_end?: true}} = socket),
    do: socket

  defp load_more_session_summaries(socket) do
    %{selected_patient: patient, session_summaries_since: since} = socket.assigns

    {summaries, more?} =
      Alethea.Clinical.list_session_summaries_page(patient.id, since,
        before: socket.assigns.session_summaries_cursor
      )

    socket
    |> stream(:session_summaries, summaries, at: -1)
    |> assign(
      :session_summaries_cursor,
      session_summary_cursor(summaries) || socket.assigns.session_summaries_cursor
    )
    |> assign(:session_summaries_end?, not more?)
  end

  defp session_summary_cursor([]), do: nil

  defp session_summary_cursor(summaries) do
    last = List.last(summaries)
    {last.period_end, last.id}
  end

  defp find_patient(socket, id) do
    if socket.assigns.use_mock_data do
      Enum.find(socket.assigns.patients, &(&1.id == id))
    else
      Accounts.get_patient_for_professional(socket.assigns.current_professional.id, id)
    end
  end

  defp load_patient_details(socket, patient) do
    use_mock? = socket.assigns.use_mock_data

    # One DEK unwrap (and one PII_DECRYPT audit) per load for every summary
    # reader below. Kept local: the key never goes into assigns.
    summary_dek = if use_mock?, do: nil, else: Alethea.Clinical.summary_reading_dek(patient.id)

    # Weekly summary
    weekly_summary =
      if use_mock? do
        List.first(MockData.list_mock_summaries(patient.id, "weekly"))
      else
        Alethea.Clinical.latest_weekly_summary(patient.id, dek: summary_dek)
      end

    # Trends (last 7 days)
    trends =
      if use_mock? do
        MockData.list_mock_trends(patient.id)
      else
        now = DateTime.utc_now()
        seven_days_ago = DateTime.add(now, -7, :day)

        Alethea.Clinical.aggregate_trends(patient.id, seven_days_ago)
      end

    emotion_chart_data = daily_emotions(socket, patient)
    week_firings = week_firings(socket, patient, summary_dek)

    socket
    |> assign(:selected_patient, patient)
    |> assign(
      :patient_timezone_form,
      to_form(%{"timezone" => patient.timezone || "Etc/UTC"})
    )
    |> assign(:weekly_summary, weekly_summary)
    |> load_first_session_summaries_page(patient, use_mock?, summary_dek)
    |> assign(:emotion_chart_data, emotion_chart_data)
    |> assign(:mood_signal, calculate_mood_signal(trends, patient))
    |> assign(:patient_stats, Map.get(message_stats(socket, [patient]), patient.id))
    |> assign(:invite_sent_at, Map.get(invites_sent_at(socket, [patient]), patient.id))
    |> assign(:week_firings_count, length(week_firings))
    |> stream(:week_firings, week_firings, reset: true)
  end

  defp daily_emotions(%{assigns: %{use_mock_data: true}}, patient),
    do: MockData.list_mock_daily_emotions(patient.id)

  defp daily_emotions(_socket, patient) do
    seven_days_ago = DateTime.utc_now() |> DateTime.add(-7, :day)
    Alethea.Clinical.list_daily_emotion_scores(patient.id, seven_days_ago)
  end

  # Inbound-message counts per patient (`Clinical.inbound_message_stats/2`).
  # A patient missing from the map never wrote.
  defp message_stats(%{assigns: %{use_mock_data: true}}, patients) do
    since = DateTime.utc_now() |> DateTime.add(-7, :day)

    Map.new(patients, fn patient ->
      inbound =
        patient.id
        |> MockData.list_mock_messages()
        |> Enum.filter(&(&1.direction == "inbound"))

      {patient.id,
       %{
         recent: Enum.count(inbound, &(DateTime.compare(&1.timestamp, since) != :lt)),
         voice: 0,
         last_at: inbound |> Enum.map(& &1.timestamp) |> Enum.max(DateTime, fn -> nil end)
       }}
    end)
  end

  defp message_stats(_socket, patients) do
    since = DateTime.utc_now() |> DateTime.add(-7, :day)

    patients
    |> Enum.map(& &1.id)
    |> Enum.filter(&valid_uuid?/1)
    |> Alethea.Clinical.inbound_message_stats(since)
  end

  # When each patient was last invited to Telegram, when known.
  defp invites_sent_at(%{assigns: %{foundation_professional: %{} = foundation_pro}}, patients) do
    FoundationAccounts.latest_invites_sent_at(Enum.map(patients, & &1.id), foundation_pro)
  end

  defp invites_sent_at(_socket, _patients), do: %{}

  # "Triggers · esta semana": the patient's firings of the last 7 days,
  # newest first, with the text each firing sent. `list_firings/2` is
  # the authorized read; the text decrypts with the summary DEK this load
  # already resolved, so no extra key unwrap or audit row is added.
  defp week_firings(%{assigns: %{use_mock_data: true}}, _patient, _dek), do: []

  defp week_firings(socket, patient, dek_result) do
    since = DateTime.utc_now() |> DateTime.add(-7, :day)

    dek =
      case dek_result do
        {:ok, dek} -> dek
        _ -> nil
      end

    case Triggers.list_firings(socket.assigns.current_professional, patient.id) do
      {:ok, firings} ->
        firings
        |> Enum.filter(&(DateTime.compare(&1.fired_at, since) != :lt))
        |> Enum.map(&week_firing(&1, dek))

      {:error, _reason} ->
        []
    end
  end

  defp week_firing(firing, dek) do
    trigger = firing.trigger

    %{
      id: firing.id,
      kind: trigger.kind,
      fired_at: firing.fired_at,
      text:
        sent_text(firing.message, dek) || decrypt_field(trigger.approved_text, dek) ||
          decrypt_field(trigger.instruction, dek),
      condition: trigger.kind == "reactive" && decrypt_field(trigger.condition, dek),
      state: firing_state(firing),
      response: firing_response(firing, trigger)
    }
  end

  # How long a scheduled message took to get an answer: the patient's first
  # message within a day of it. After that day with no message, "Sin
  # respuesta"; while the day is still open, nothing. Reactive firings answer
  # the patient themselves, and skipped or failed ones reached nobody.
  @response_window_hours 24

  defp firing_response(%{status: "fired", message: %{direction: "outbound"}} = firing, %{
         kind: "active",
         patient_id: patient_id
       }) do
    window_end = DateTime.add(firing.fired_at, @response_window_hours, :hour)

    case Alethea.Clinical.first_inbound_between(patient_id, firing.fired_at, window_end) do
      %DateTime{} = answered_at ->
        response_label(DateTime.diff(answered_at, firing.fired_at, :minute))

      nil ->
        if DateTime.compare(DateTime.utc_now(), window_end) == :gt, do: "Sin respuesta"
    end
  end

  defp firing_response(_firing, _trigger), do: nil

  defp response_label(minutes) when minutes < 60, do: "Respondió a los #{max(minutes, 1)} min"
  defp response_label(minutes), do: "Respondió a las #{div(minutes, 60)} h"

  defp decrypt_field(ciphertext, dek) when is_binary(ciphertext) and is_binary(dek) do
    case PatientVault.decrypt(ciphertext, dek) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  defp decrypt_field(_ciphertext, _dek), do: nil

  # What a firing actually sent, when it sent something. A reactive firing
  # points at the patient's inbound message instead, and a skipped one has
  # none; both fall back to the trigger's text.
  defp sent_text(%{direction: "outbound", encrypted_content: content}, dek),
    do: decrypt_field(content, dek)

  defp sent_text(_message, _dek), do: nil

  defp firing_state(%{status: "skipped"}), do: :skipped
  defp firing_state(%{status: "not_delivered"}), do: :failed
  defp firing_state(%{message: %{delivery_state: "failed"}}), do: :failed
  defp firing_state(%{kind: "reactive"}), do: :sent
  defp firing_state(%{message: %{delivery_state: "sent"}}), do: :sent
  defp firing_state(_firing), do: :queued

  defp firing_state_label(:sent), do: "Enviado"
  defp firing_state_label(:skipped), do: "Omitido"
  defp firing_state_label(:failed), do: "No entregado"
  defp firing_state_label(:queued), do: "En cola"

  defp firing_kind_label("reactive"), do: "Reactivo"
  defp firing_kind_label(_active), do: "Activo"

  defp firing_moment(%DateTime{} = at) do
    String.capitalize(Format.weekday(Date.day_of_week(DateTime.to_date(at)))) <>
      " · " <> Format.time(at)
  end

  # ── Mi semana (dashboard index) ──────────────────────────────────────

  # The professional's week: the 7-day agenda, the next session (large
  # card) and the following ones, and the patients who never wrote.
  # Archived patients are left out.
  defp assign_my_week(socket) do
    now = DateTime.utc_now()
    patients = Enum.reject(socket.assigns.patients, &(&1.status == "archived"))
    stats = message_stats(socket, patients)
    invites = invites_sent_at(socket, patients)

    sessions =
      patients
      |> Enum.map(&{&1, next_session_at(&1, now)})
      |> Enum.reject(fn {_patient, at} -> is_nil(at) end)
      |> Enum.sort_by(fn {_patient, at} -> at end, DateTime)

    {next, following} =
      case sessions do
        [first | rest] -> {first, rest}
        [] -> {nil, []}
      end

    silent =
      patients
      |> Enum.reject(&Map.has_key?(stats, &1.id))
      |> Enum.map(&%{id: &1.id, patient: &1, invited_at: Map.get(invites, &1.id)})

    socket
    |> assign(:week_days, week_days(patients, now))
    |> assign(:next_session, next && session_card(socket, next, stats, now, true))
    |> assign(:upcoming_empty?, following == [])
    |> stream(
      :upcoming_sessions,
      Enum.map(following, &session_card(socket, &1, stats, now, false)),
      reset: true
    )
    |> assign(
      :with_news_count,
      Enum.count(sessions, fn {patient, _at} -> recent_count(stats, patient.id) > 0 end)
    )
    |> assign(:silent_empty?, silent == [])
    |> stream(:silent_patients, silent, reset: true)
  end

  # Recomputes "Mi semana" when it is the screen on display.
  defp refresh_my_week(%{assigns: %{live_action: :index}} = socket), do: assign_my_week(socket)
  defp refresh_my_week(socket), do: socket

  # Monday to Sunday of the current week, each with its scheduled sessions.
  defp week_days(patients, now) do
    today = DateTime.to_date(now)
    monday = Date.add(today, 1 - Date.day_of_week(today))

    for offset <- 0..6 do
      date = Date.add(monday, offset)
      day = Date.day_of_week(date)

      sessions =
        patients
        |> Enum.filter(&(&1.session_day_of_week == day and match?(%Time{}, &1.session_time)))
        |> Enum.sort_by(& &1.session_time, Time)

      %{
        date: date,
        today?: date == today,
        label: "#{Format.short_weekday(day)} #{date.day}",
        sessions: sessions
      }
    end
  end

  # The next time the patient's weekly session happens, from `now` on.
  defp next_session_at(%{session_day_of_week: day, session_time: %Time{} = time}, now)
       when day in 1..7 do
    today = DateTime.to_date(now)
    date = Date.add(today, rem(day - Date.day_of_week(today) + 7, 7))
    {:ok, at} = DateTime.new(date, time, "Etc/UTC")

    if DateTime.compare(at, now) == :lt, do: DateTime.add(at, 7, :day), else: at
  end

  defp next_session_at(_patient, _now), do: nil

  defp session_card(socket, {patient, at}, stats, now, large?) do
    summary = weekly_summary_for(socket, patient)
    daily = if large?, do: daily_emotions(socket, patient), else: []

    %{
      id: patient.id,
      patient: patient,
      label: Format.session_label(at, now),
      summary: summary && summary_extract(summary.summary_text),
      status: summary && summary.status_level,
      new_count: recent_count(stats, patient.id),
      voice_count: get_in(stats, [patient.id, :voice]) || 0,
      daily: daily,
      emotions: EmotionChart.top_emotions(daily)
    }
  end

  defp weekly_summary_for(%{assigns: %{use_mock_data: true}}, patient),
    do: List.first(MockData.list_mock_summaries(patient.id, "weekly"))

  defp weekly_summary_for(_socket, patient),
    do: Alethea.Clinical.latest_weekly_summary(patient.id)

  defp recent_count(stats, patient_id), do: get_in(stats, [patient_id, :recent]) || 0

  # The first two sentences of the weekly narrative, as the card's extract.
  defp summary_extract(text) when is_binary(text) do
    text
    |> String.split(~r/(?<=[.!?])\s+/u, trim: true)
    |> Enum.take(2)
    |> Enum.join(" ")
  end

  defp summary_extract(_text), do: nil

  defp messages_line(new_count, voice_count) do
    base = Format.count(new_count, "mensaje nuevo", "mensajes nuevos")

    if voice_count > 0,
      do: base <> " · " <> Format.count(voice_count, "nota de voz", "notas de voz"),
      else: base
  end

  # ── Patient header ───────────────────────────────────────────────────

  defp new_patient?(nil), do: true
  defp new_patient?(_stats), do: false

  defp patient_subtitle(patient, telegram_statuses, stats) do
    now = DateTime.utc_now()

    session =
      case next_session_at(patient, now) do
        nil ->
          "Sin sesión agendada"

        at ->
          {day, time} = Format.session_parts(at, now)
          "Sesión #{String.downcase(day)} #{time}"
      end

    telegram =
      if tg_status(telegram_statuses, patient.id) == :connected,
        do: "Telegram conectado",
        else: "Telegram no conectado"

    last =
      case stats do
        %{last_at: %DateTime{} = at} -> ["último mensaje " <> Format.ago(at, now)]
        _ -> []
      end

    Enum.join([session, telegram | last], " · ")
  end

  # "Hoy, 17:00" for the forest card, or nil without a schedule.
  defp next_session_title(patient) do
    now = DateTime.utc_now()

    case next_session_at(patient, now) do
      nil ->
        nil

      at ->
        {day, time} = Format.session_parts(at, now)
        %{title: "#{day}, #{time}", date: Format.long_date(at)}
    end
  end

  defp load_target_behaviors(socket, patient) do
    target_behaviors = target_behaviors_for(socket, patient)

    socket
    |> assign(:target_behaviors_empty?, target_behaviors == [])
    |> stream(:target_behaviors, target_behaviors, reset: true)
  end

  defp target_behaviors_for(%{assigns: %{use_mock_data: true}}, _patient), do: []

  defp target_behaviors_for(socket, patient) do
    case ClinicalRecord.list_target_behaviors(socket.assigns.current_professional, patient.id) do
      {:ok, target_behaviors} -> target_behaviors
      {:error, _reason} -> []
    end
  end

  def handle_info(
        {:crisis_detected, %{patient_id: patient_id, level: level} = payload},
        socket
      ) do
    professional = socket.assigns.current_professional

    # #286: the broadcast's `patient_id` is the foundation UUID (needed
    # downstream for the dead-letter FK, see WARNING-5 in
    # TelegramMessageWorker.handle_crisis_path/9); this dashboard's
    # `patients` assign and `Accounts.get_patient_for_professional/2`
    # both key off the legacy `patients` table, so `legacy_patient_id`
    # (when present) is the lookup key. `valid_uuid?` still branches
    # to the mock-mode fallback (patients with non-UUID ids like "p2"),
    # which never sends `legacy_patient_id` — unrelated to this fix.
    lookup_id = Map.get(payload, :legacy_patient_id, patient_id)

    patient =
      if valid_uuid?(lookup_id) do
        Accounts.get_patient_for_professional(professional.id, lookup_id)
      else
        Enum.find(socket.assigns.patients, &(&1.id == patient_id))
      end

    case patient do
      nil ->
        {:noreply, socket}

      patient ->
        patient = %{patient | urgent_intervention: true}

        notif =
          NotificationCenter.build_notification(:crisis_detected, %{
            patient_id: patient.id,
            patient_alias: patient.alias,
            level: level
          })

        Phoenix.LiveView.send_update(NotificationCenter,
          id: "notification-center",
          new_notification: notif
        )

        socket =
          socket
          |> put_flash(
            :error,
            "Alerta Critica: El paciente #{patient.alias} ha entrado en crisis (Nivel: #{level})"
          )
          |> assign(
            :critical_patients,
            upsert_critical_patient(socket.assigns.critical_patients, patient)
          )
          |> assign(:patients, upsert_dashboard_patient(socket.assigns.patients, patient))

        {:noreply, socket}
    end
  end

  def handle_info({:trigger_paused_by_patient, %{patient_id: patient_id, count: count}}, socket) do
    professional = socket.assigns.current_professional

    case Accounts.get_patient_for_professional(professional.id, patient_id) do
      nil ->
        {:noreply, socket}

      patient ->
        notif =
          NotificationCenter.build_notification(:trigger_paused_by_patient, %{
            patient_alias: patient.alias,
            count: count
          })

        Phoenix.LiveView.send_update(NotificationCenter,
          id: "notification-center",
          new_notification: notif
        )

        {:noreply, socket}
    end
  end

  def handle_info(
        {:risk_uncertain, %{event_id: event_id, legacy_patient_id: patient_id}},
        %{assigns: %{use_mock_data: false}} = socket
      )
      when is_binary(event_id) and is_binary(patient_id) do
    professional = socket.assigns.current_professional

    if valid_uuid?(patient_id) and Regex.match?(~r/\A[0-9a-f]{64}\z/, event_id) do
      case Accounts.get_patient_for_professional(professional.id, patient_id) do
        nil ->
          {:noreply, socket}

        patient ->
          notif =
            NotificationCenter.build_notification(:risk_uncertain, %{
              event_key: event_id,
              patient_id: patient.id,
              patient_path: ~p"/dashboard/patients/#{patient.id}"
            })

          Phoenix.LiveView.send_update(NotificationCenter,
            id: "notification-center",
            new_notification: notif
          )

          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:patient_created, patient}, socket) do
    if patient.professional_id == socket.assigns.current_professional.id do
      patients = Accounts.list_patients(socket.assigns.current_professional.id)
      critical_patients = Accounts.list_critical_patients(socket.assigns.current_professional.id)

      notif =
        NotificationCenter.build_notification(:patient_created, %{
          patient_id: patient.id,
          patient_alias: patient.alias
        })

      Phoenix.LiveView.send_update(NotificationCenter,
        id: "notification-center",
        new_notification: notif
      )

      {:noreply,
       socket
       |> assign(:patients, patients)
       |> assign(:critical_patients, critical_patients)
       |> refresh_my_week()
       |> put_flash(:info, "Nuevo paciente registrado: #{patient.alias}")}
    else
      {:noreply, socket}
    end
  end

  # Sent by the embedded Historia clínica tab after a note changes the
  # patient's risk, so the header and Mi semana's urgent list follow it.
  def handle_info({:patient_risk_changed, patient_id, flag}, socket) do
    case socket.assigns.selected_patient do
      %{id: ^patient_id} = patient ->
        patient = %{patient | urgent_intervention: flag}

        critical =
          if flag,
            do: upsert_critical_patient(socket.assigns.critical_patients, patient),
            else: reject_patient(socket.assigns.critical_patients, patient_id)

        {:noreply,
         socket
         |> assign(:critical_patients, critical)
         |> assign(:patients, upsert_dashboard_patient(socket.assigns.patients, patient))
         |> load_patient_details(patient)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:emotion_trends_updated, patient_id}, socket) do
    case socket.assigns.selected_patient do
      %{id: ^patient_id} = patient ->
        {:noreply, load_patient_details(socket, patient)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  def handle_async(:generate_weekly_summary, {:ok, :ok}, socket) do
    patient = socket.assigns.selected_patient
    weekly_summary = Alethea.Clinical.latest_weekly_summary(patient.id)

    socket =
      socket
      |> assign(:weekly_summary_status, :idle)
      |> assign(:weekly_summary, weekly_summary)
      |> put_flash(:info, "Resumen semanal generado correctamente.")

    {:noreply, socket}
  end

  def handle_async(:generate_weekly_summary, {:ok, {:error, _reason}}, socket) do
    socket =
      socket
      |> assign(:weekly_summary_status, :idle)
      |> put_flash(:error, "No se pudo generar el resumen semanal.")

    {:noreply, socket}
  end

  def handle_async(:generate_weekly_summary, {:exit, _reason}, socket) do
    socket =
      socket
      |> assign(:weekly_summary_status, :idle)
      |> put_flash(:error, "El asistente de IA no respondió. Intentá nuevamente en unos minutos.")

    {:noreply, socket}
  end

  defp upsert_critical_patient(patients, patient) do
    patients
    |> reject_patient(patient.id)
    |> then(&[patient | &1])
  end

  defp upsert_dashboard_patient(patients, patient) do
    patients
    |> reject_patient(patient.id)
    |> then(&[patient | &1])
    |> Enum.sort_by(&{not &1.urgent_intervention, String.downcase(&1.alias || "")})
  end

  defp reject_patient(patients, patient_id) do
    Enum.reject(patients, &(&1.id == patient_id))
  end

  defp format_emotion_label("joy"), do: "Alegría"
  defp format_emotion_label("sadness"), do: "Tristeza"
  defp format_emotion_label("anger"), do: "Ira"
  defp format_emotion_label("fear"), do: "Miedo"
  defp format_emotion_label("neutral"), do: "Neutro"
  defp format_emotion_label(other), do: String.capitalize(other)

  defp calculate_mood_signal(trends, patient) do
    predominant =
      trends
      |> Enum.max_by(&(&1.score || 0), fn -> nil end)
      |> case do
        nil -> nil
        trend -> Map.get(trend, :indicator_name) || Map.get(trend, :label)
      end

    cond do
      patient.urgent_intervention or predominant == "anger" ->
        %{
          label:
            if(patient.urgent_intervention,
              do: "Intervención prioritaria",
              else: "Riesgo: Ira alta"
            )
        }

      predominant in ["sadness", "fear"] ->
        %{label: "Atención: #{format_emotion_label(predominant)}"}

      true ->
        %{label: "Estable"}
    end
  end

  defp default_mood_signal do
    %{label: "Sin datos"}
  end

  # Pill tone of the header's mood signal.
  defp mood_tone(%{label: "Estable"}), do: "ok"
  defp mood_tone(%{label: "Intervención prioritaria"}), do: "danger"
  defp mood_tone(%{label: "Riesgo: " <> _}), do: "danger"
  defp mood_tone(%{label: "Atención: " <> _}), do: "warn"
  defp mood_tone(_signal), do: "neutral"

  # Pill tone of a stored status level ("Estable", "Alerta", …).
  defp level_tone(level) do
    case status_tone(level) do
      "critical" -> "danger"
      "warning" -> "warn"
      "stable" -> "ok"
      _ -> "neutral"
    end
  end

  defp functional_analysis_status_label(:saved), do: "Guardado"
  defp functional_analysis_status_label(:legally_deleted), do: "Eliminado legalmente"
  defp functional_analysis_status_label(:not_started), do: "No iniciado"

  defp functional_analysis_line(:saved), do: "Análisis funcional guardado"
  defp functional_analysis_line(:legally_deleted), do: "Análisis funcional eliminado legalmente"
  defp functional_analysis_line(:not_started), do: "Sin análisis funcional guardado"

  defp functional_analysis_tone(:saved), do: "ok"
  defp functional_analysis_tone(_status), do: "neutral"

  defp format_session_time(%Time{} = time) do
    Calendar.strftime(time, "%H:%M")
  end

  defp format_session_time(_), do: "-"

  # El reporte semanal guarda scores 0.0-1.0 y contadores enteros, todos
  # nullable: el chain los deja en nil cuando el LLM no devuelve JSON válido.
  # Un dato ausente se muestra como guión para no romper la grilla de métricas.
  defp format_score(value) when is_number(value), do: "#{round(value * 100)}%"
  defp format_score(_), do: "—"

  defp format_count(value) when is_integer(value) and value >= 0, do: Integer.to_string(value)
  defp format_count(_), do: "—"

  defp weekly_metrics?(%{
         anxiety_score: anxiety,
         social_score: social,
         crisis_events: crisis,
         session_count: sessions
       }) do
    Enum.any?([anxiety, social, crisis, sessions], &is_number/1)
  end

  defp weekly_metrics?(_), do: false

  # El nivel de estado no está validado en el schema y llega desde varias
  # fuentes (chain semanal, worker de sesión, seeds), así que se normaliza sin
  # acentos ni mayúsculas antes de mapearlo a un tono.
  defp status_tone(%{status_level: level}), do: status_tone(level)

  defp status_tone(level) when is_binary(level) do
    normalized =
      level
      |> String.downcase()
      |> :unicode.characters_to_nfd_binary()
      |> String.replace(~r/[^a-z ]/u, "")

    cond do
      String.contains?(normalized, "intervencion") -> "critical"
      String.contains?(normalized, "critico") -> "critical"
      String.contains?(normalized, "alerta") -> "warning"
      String.contains?(normalized, "stable") -> "stable"
      true -> "neutral"
    end
  end

  defp status_tone(_), do: "neutral"

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true

  defp metric_tile(assigns) do
    ~H"""
    <div id={@id} class="rs-metric">
      <span class="rs-metric__label">{@label}</span>
      <span class="rs-metric__value">{@value}</span>
    </div>
    """
  end

  # Registra auditoría cuando el profesional descifra el historial de chat.
  defp log_decrypt_audit(socket, patient, result, message_count) do
    try do
      Accounts.log_action(%{
        action: "CHAT_DECRYPT",
        professional_id: socket.assigns.current_professional.id,
        resource_type: "Patient",
        resource_id: patient.id,
        details: %{
          result: result,
          message_count: message_count
        }
      })
    rescue
      _ -> :ok
    end
  end

  defp valid_uuid?(id) do
    match?({:ok, _}, Ecto.UUID.cast(id))
  end

  # ── My-week helpers — view-layer only, no domain logic ──────────────

  defp initials(alias_name) when is_binary(alias_name) do
    alias_name
    |> String.split()
    |> Enum.map(&String.first/1)
    |> Enum.take(2)
    |> Enum.join()
    |> String.upcase()
  end

  defp initials(_), do: "—"

  @day_options [
    {1, "Lunes"},
    {2, "Martes"},
    {3, "Miércoles"},
    {4, "Jueves"},
    {5, "Viernes"},
    {6, "Sábado"},
    {7, "Domingo"}
  ]
  defp day_options, do: @day_options

  defp set_patient_status(socket, status, audit_action, message) do
    patient = socket.assigns.selected_patient

    case Accounts.update_patient(patient, %{status: status}) do
      {:ok, updated} ->
        Accounts.log_action(%{
          action: audit_action,
          resource_type: "Patient",
          resource_id: updated.id,
          professional_id: socket.assigns.current_professional.id
        })

        {:noreply, socket |> replace_patient(updated) |> put_flash(:info, message)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "No se pudo actualizar el paciente.")}
    end
  end

  # Keeps the selected patient and the caseload list in sync after an update.
  defp replace_patient(socket, updated) do
    patients =
      Enum.map(socket.assigns.patients, fn patient ->
        if patient.id == updated.id, do: updated, else: patient
      end)

    socket
    |> assign(:selected_patient, updated)
    |> assign(:patients, patients)
  end

  # Journaling column: oldest message first. Each message carries its
  # dominant emotion (`emotion_analyses`) and the id of the journaling
  # session summary whose period contains it, so clicking a summary can
  # highlight its messages in the browser without another decrypt.
  defp journaling_messages(messages, socket) do
    messages = Enum.sort_by(messages, & &1.timestamp, DateTime)

    {emotions, summaries, trigger_kinds} =
      if socket.assigns.use_mock_data or messages == [] do
        {%{}, [], %{}}
      else
        patient_id = socket.assigns.selected_patient.id
        ids = Enum.map(messages, & &1.id)
        emotions = Alethea.Clinical.dominant_emotions_for_messages(ids)

        oldest = List.first(messages).timestamp

        summaries =
          Alethea.Clinical.list_session_summaries(patient_id, DateTime.add(oldest, -1, :day))

        {emotions, summaries, Alethea.Clinical.trigger_kinds_for_messages(ids)}
      end

    today = Date.utc_today()

    {tagged, _seen} =
      Enum.map_reduce(messages, {MapSet.new(), nil}, fn msg, {seen, last_date} ->
        session_id = session_for(msg.timestamp, summaries)
        first? = session_id != nil and not MapSet.member?(seen, session_id)
        date = DateTime.to_date(msg.timestamp)

        msg =
          msg
          |> Map.put(:emotion, Map.get(emotions, msg.id))
          |> Map.put(:trigger_kind, Map.get(trigger_kinds, msg.id))
          |> Map.put(:session_id, session_id)
          |> Map.put(:session_first?, first?)
          |> Map.put(:day_label, date != last_date && day_separator(date, today))

        {msg, {if(session_id, do: MapSet.put(seen, session_id), else: seen), date}}
      end)

    tagged
  end

  # The pill between days of the conversation: "Hoy" or "Martes 24 de noviembre".
  defp day_separator(today, today), do: "Hoy"
  defp day_separator(date, _today), do: Format.long_date(date)

  defp trigger_tag("reactive"), do: "Trigger reactivo"
  defp trigger_tag("active"), do: "Trigger activo"
  defp trigger_tag(_kind), do: nil

  defp session_for(timestamp, summaries) do
    Enum.find_value(summaries, fn summary ->
      if DateTime.compare(timestamp, summary.period_start) != :lt and
           DateTime.compare(timestamp, summary.period_end) != :gt,
         do: summary.id
    end)
  end

  # Highlights a session's messages and scrolls to the first one.
  defp highlight_session(summary_id) do
    JS.remove_class("chat-line--in-session", to: "#chat-history-panel .chat-line")
    |> JS.add_class("chat-line--in-session",
      to: ~s(#chat-history-panel [data-session="#{summary_id}"])
    )
    |> JS.remove_class("session-summary--on", to: "#journaling-summaries .session-summary")
    |> JS.add_class("session-summary--on", to: "#session-summary-#{summary_id}")
    |> JS.dispatch("alethea:scroll-into-view",
      to: ~s(#chat-history-panel [data-session-first="#{summary_id}"])
    )
  end

  # Undoes `highlight_session/1`: no message or summary stays marked.
  defp clear_session_highlight do
    JS.remove_class("chat-line--in-session", to: "#chat-history-panel .chat-line")
    |> JS.remove_class("session-summary--on", to: "#journaling-summaries .session-summary")
  end

  defp emotion_label("joy"), do: "alegría"
  defp emotion_label("sadness"), do: "tristeza"
  defp emotion_label("anger"), do: "enojo"
  defp emotion_label("fear"), do: "miedo"
  defp emotion_label("neutral"), do: "neutral"
  defp emotion_label(_other), do: nil
end
