defmodule AletheaWeb.DashboardLive do
  use AletheaWeb, :live_view

  @patient_tab_ids ~w(resumen journaling chat-clinico notas sesiones triggers conductas configuracion)
  import Ecto.Query
  require Logger
  alias Alethea.Accounts
  alias Alethea.Clinical.{MockData, Message}
  alias Alethea.ClinicalRecord
  alias AletheaWeb.DashboardLive.Components.EmotionChart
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
      |> assign(:emotion_rows, [])
      |> assign(:emotion_chart_data, [])
      |> assign(:mood_signal, default_mood_signal())
      |> assign(:target_behaviors_empty?, true)
      |> assign(
        :today_day_of_week,
        DateTime.utc_now() |> DateTime.to_date() |> Date.day_of_week()
      )
      |> assign(:chat_decrypted, false)
      |> assign(:tab, "resumen")
      |> assign(:chat_message_count, 0)
      |> assign(:alias_form, nil)
      |> assign(:vault_info, nil)
      |> assign(:bot_settings_open, false)
      |> assign(:crisis_form, to_form(%{"crisis_message" => professional.crisis_message}))
      |> assign(:welcome_form, to_form(%{"welcome_message" => professional.welcome_message}))
      |> assign(
        :professional_timezone_form,
        to_form(%{"timezone" => professional.timezone || "Etc/UTC"})
      )
      |> assign(:patient_timezone_form, nil)
      |> assign(:trigger_summary, nil)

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

    {:ok, socket}
  end

  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:by_day, by_day(socket.assigns.patients))
    |> assign(:selected_patient, nil)
    |> assign(:patient_timezone_form, nil)
    |> assign(:chat_decrypted, false)
    |> assign(:target_behaviors_empty?, true)
    |> assign(:trigger_summary, nil)
    |> stream(:decrypted_messages, [], reset: true)
    |> stream(:target_behaviors, [], reset: true)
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
        |> refresh_trigger_summary_if(tab == "triggers", patient)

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

  # The trigger metrics sit on top of the Triggers tab, whose own page
  # can change them, so entering the tab recounts.
  defp refresh_trigger_summary_if(socket, false, _patient), do: socket

  defp refresh_trigger_summary_if(socket, true, patient),
    do: assign(socket, :trigger_summary, trigger_summary_for(socket, patient))

  defp lock_chat_unless(socket, true), do: socket

  defp lock_chat_unless(socket, false) do
    socket
    |> assign(:chat_decrypted, false)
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
    |> assign(:by_day, by_day(socket.assigns.patients))
    |> assign(:chat_decrypted, false)
    |> assign(:chat_message_count, 0)
    |> assign(:alias_form, alias_form(patient))
    |> assign(:vault_info, vault_info(socket, patient))
    |> stream(:decrypted_messages, [], reset: true)
    |> load_patient_details(patient)
    |> load_target_behaviors(patient)
  end

  # Tabs of the patient view, in display order: `{url segment, label}`.
  @patient_tabs [
    {"resumen", "Resumen"},
    {"journaling", "Journaling"},
    {"chat-clinico", "Chat clínico"},
    {"notas", "Notas clínicas"},
    {"sesiones", "Sesiones grabadas"},
    {"triggers", "Triggers"},
    {"conductas", "Conductas objetivo"},
    {"configuracion", "Configuración"}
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
      |> assign(:chat_message_count, message_count)
      |> stream(:decrypted_messages, journaling_messages(decrypted_messages, socket), reset: true)

    {:noreply, socket}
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
          |> assign(:by_day, by_day(patients))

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
              |> assign(:by_day, by_day(patients))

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

  # Socket-bound open state for the bot settings disclosure (#287): a
  # native <details> collapses on every LiveView re-render, losing the
  # open state right after saving a message.
  def handle_event("toggle-bot-settings", _params, socket) do
    {:noreply, assign(socket, :bot_settings_open, not socket.assigns.bot_settings_open)}
  end

  def handle_event("save_crisis_message", %{"crisis_message" => message}, socket) do
    professional = socket.assigns.current_professional

    case Accounts.update_professional(professional, %{crisis_message: message}) do
      {:ok, updated_professional} ->
        socket =
          socket
          |> put_flash(:info, "Mensaje de contención actualizado.")
          |> assign(:current_professional, updated_professional)
          # Rebuild the form from the persisted value (#287): the saved
          # message must re-render in the textarea.
          |> assign(
            :crisis_form,
            to_form(%{"crisis_message" => updated_professional.crisis_message})
          )

        {:noreply, socket}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Error al guardar el mensaje.")}
    end
  end

  def handle_event("save_welcome_message", %{"welcome_message" => message}, socket) do
    professional = socket.assigns.current_professional

    case Accounts.update_professional(professional, %{welcome_message: message}) do
      {:ok, updated_professional} ->
        socket =
          socket
          |> put_flash(:info, "Mensaje de bienvenida actualizado.")
          |> assign(:current_professional, updated_professional)
          # Rebuild the form from the persisted value (#287): the saved
          # message must re-render in the textarea.
          |> assign(
            :welcome_form,
            to_form(%{"welcome_message" => updated_professional.welcome_message})
          )

        {:noreply, socket}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Error al guardar el mensaje.")}
    end
  end

  def handle_event("save_professional_timezone", params, socket) do
    timezone = params["timezone"] || get_in(params, ["professional", "timezone"]) || ""
    professional = socket.assigns.current_professional

    if socket.assigns.use_mock_data do
      if Alethea.Accounts.Timezone.valid?(timezone) do
        updated_professional = %{professional | timezone: timezone}

        socket =
          socket
          |> put_flash(:info, "Zona horaria del profesional actualizada.")
          |> assign(:current_professional, updated_professional)
          |> assign(
            :professional_timezone_form,
            to_form(%{"timezone" => updated_professional.timezone})
          )

        {:noreply, socket}
      else
        socket =
          socket
          |> put_flash(:error, "Zona horaria inválida.")
          |> assign(
            :professional_timezone_form,
            to_form(%{"timezone" => professional.timezone || "Etc/UTC"})
          )

        {:noreply, socket}
      end
    else
      case Accounts.update_professional(professional, %{timezone: timezone}) do
        {:ok, updated_professional} ->
          socket =
            socket
            |> put_flash(:info, "Zona horaria del profesional actualizada.")
            |> assign(:current_professional, updated_professional)
            |> assign(
              :professional_timezone_form,
              to_form(%{"timezone" => updated_professional.timezone})
            )

          {:noreply, socket}

        {:error, _changeset} ->
          socket =
            socket
            |> put_flash(:error, "Zona horaria inválida.")
            |> assign(
              :professional_timezone_form,
              to_form(%{"timezone" => professional.timezone || "Etc/UTC"})
            )

          {:noreply, socket}
      end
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
  end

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

  # Status, button and panel together (Configuración).
  attr :patient, :map, required: true
  attr :telegram_statuses, :map, required: true
  attr :invited_ids, :any, required: true
  attr :invite_panel, :map, default: nil

  defp telegram_invite(assigns) do
    ~H"""
    <div>
      <div style="display:flex; align-items:center; gap:10px; flex-wrap:wrap; margin-bottom:10px;">
        <.tg_status_pill patient={@patient} telegram_statuses={@telegram_statuses} />
        <.tg_invite_button
          patient={@patient}
          telegram_statuses={@telegram_statuses}
          invited_ids={@invited_ids}
        />
      </div>
      <.invite_panel patient={@patient} invite_panel={@invite_panel} />
      <p class="pta-hint pta-hint--xs" style="margin:0;">
        Generá un enlace de Telegram para que el paciente se conecte a Alethea. El código de 6 dígitos vence a los 10 minutos.
      </p>
    </div>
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

    emotion_rows = format_emotion_trends(trends)

    emotion_chart_data =
      if use_mock? do
        MockData.list_mock_daily_emotions(patient.id)
      else
        seven_days_ago = DateTime.utc_now() |> DateTime.add(-7, :day)
        Alethea.Clinical.list_daily_emotion_scores(patient.id, seven_days_ago)
      end

    trigger_summary = trigger_summary_for(socket, patient)

    socket
    |> assign(:selected_patient, patient)
    |> assign(
      :patient_timezone_form,
      to_form(%{"timezone" => patient.timezone || "Etc/UTC"})
    )
    |> assign(:weekly_summary, weekly_summary)
    |> load_first_session_summaries_page(patient, use_mock?, summary_dek)
    |> assign(:emotion_rows, emotion_rows)
    |> assign(:emotion_chart_data, emotion_chart_data)
    |> assign(:mood_signal, calculate_mood_signal(trends, patient))
    |> assign(:trigger_summary, trigger_summary)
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

  defp trigger_summary_for(socket, patient) do
    if socket.assigns.use_mock_data or not valid_uuid?(patient.id) do
      default_trigger_summary()
    else
      case Triggers.get_trigger_summary(socket.assigns.current_professional, patient.id) do
        {:ok, summary} -> summary
        _ -> default_trigger_summary()
      end
    end
  end

  defp default_trigger_summary do
    active_kind = %{
      total: 0,
      active: 0,
      inactive: 0,
      fired: 0,
      paused_by_crisis: 0,
      paused_by_delivery_failures: 0,
      needs_approval: 0
    }

    reactive_kind = %{
      total: 0,
      active: 0,
      inactive: 0,
      fired: 0,
      paused_by_crisis: 0,
      paused_by_delivery_failures: 0,
      needs_approval: 0
    }

    %{
      total: 0,
      by_kind: %{
        active: active_kind,
        reactive: reactive_kind
      },
      by_status: %{
        active: 0,
        inactive: 0,
        fired: 0,
        paused_by_crisis: 0,
        paused_by_delivery_failures: 0
      },
      active_kind: active_kind,
      reactive_kind: reactive_kind,
      needs_approval: 0
    }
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
       |> put_flash(:info, "Nuevo paciente registrado: #{patient.alias}")}
    else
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

  defp format_emotion_trends(trends) do
    trends
    |> Enum.map(fn trend ->
      # Handle both mock format (indicator_name/score) and aggregate format (label/score)
      key = Map.get(trend, :indicator_name) || Map.get(trend, :label)

      %{
        key: key,
        label: format_emotion_label(key),
        percent: round((Map.get(trend, :score) || 0) * 100),
        percent_label: format_trend_percentage(Map.get(trend, :score)),
        meter_class: emotion_meter_class(key)
      }
    end)
    |> Enum.sort_by(& &1.percent, :desc)
  end

  defp format_emotion_label("joy"), do: "Alegría"
  defp format_emotion_label("sadness"), do: "Tristeza"
  defp format_emotion_label("anger"), do: "Ira"
  defp format_emotion_label("fear"), do: "Miedo"
  defp format_emotion_label("neutral"), do: "Neutro"
  defp format_emotion_label(other), do: String.capitalize(other)

  defp format_trend_percentage(score) when is_number(score) do
    percent = round(score * 100)

    if score > 0 and percent == 0 do
      "<1%"
    else
      "#{percent}%"
    end
  end

  defp format_trend_percentage(_), do: "0%"

  # The meter fill speaks with the signature palette, not with a CDN
  # progress-bar variant: forest for joy, info for sadness, coral for
  # anger, mustard for fear, and the muted border tone for neutral.
  defp emotion_meter_class("joy"), do: "meter__fill--joy"
  defp emotion_meter_class("sadness"), do: "meter__fill--sadness"
  defp emotion_meter_class("anger"), do: "meter__fill--anger"
  defp emotion_meter_class("fear"), do: "meter__fill--fear"
  defp emotion_meter_class("neutral"), do: "meter__fill--neutral"
  defp emotion_meter_class(_), do: ""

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

  defp functional_analysis_status_label(:saved), do: "Guardado"
  defp functional_analysis_status_label(:legally_deleted), do: "Eliminado legalmente"
  defp functional_analysis_status_label(:not_started), do: "No iniciado"

  defp format_session_time(%Time{} = time) do
    Calendar.strftime(time, "%H:%M")
  end

  defp format_session_time(_), do: "-"

  defp format_summary_date(%DateTime{} = date_time) do
    Calendar.strftime(date_time, "%d/%m/%Y")
  end

  defp format_summary_date(_), do: "-"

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
    <div id={@id} class="pta-metric">
      <div class="pta-metric__label">{@label}</div>

      <div class="pta-metric__value">{@value}</div>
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

  defp by_day(patients) do
    Enum.group_by(patients, & &1.session_day_of_week)
  end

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

  @day_short_names %{
    1 => "Lun",
    2 => "Mar",
    3 => "Mié",
    4 => "Jue",
    5 => "Vie",
    6 => "Sáb",
    7 => "Dom"
  }
  defp day_name(day), do: Map.get(@day_short_names, day, "—")

  defp format_time(%Time{} = time), do: Calendar.strftime(time, "%H:%M")
  defp format_time(_), do: "—"

  # Mood / status pill classes — the editorial CSS expects
  # `pt-pill pt-pill--ok|warn|danger|neutral`. Map the existing
  # domain signals onto them.

  defp mood_pill(%{label: "Estable"}), do: "pt-pill--ok"
  defp mood_pill(%{label: "Alerta"}), do: "pt-pill--warn"
  defp mood_pill(%{label: "Crítico"}), do: "pt-pill--danger"
  defp mood_pill(_), do: "pt-pill--neutral"

  defp status_pill("Estable"), do: "pt-pill--ok"
  defp status_pill("Alerta"), do: "pt-pill--warn"
  defp status_pill("Crítico"), do: "pt-pill--danger"
  defp status_pill(_), do: "pt-pill--neutral"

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
    |> assign(:by_day, by_day(patients))
  end

  # Journaling column: oldest message first. Each message carries its
  # dominant emotion (`emotion_analyses`) and the id of the journaling
  # session summary whose period contains it, so clicking a summary can
  # highlight its messages in the browser without another decrypt.
  defp journaling_messages(messages, socket) do
    messages = Enum.sort_by(messages, & &1.timestamp, DateTime)

    {emotions, summaries} =
      if socket.assigns.use_mock_data or messages == [] do
        {%{}, []}
      else
        patient_id = socket.assigns.selected_patient.id
        ids = Enum.map(messages, & &1.id)

        emotions =
          Alethea.Repo.all(
            from(e in Alethea.Clinical.EmotionAnalysis,
              where: e.message_id in ^ids,
              select: {e.message_id, e.dominant_label}
            )
          )
          |> Map.new()

        oldest = List.first(messages).timestamp

        summaries =
          Alethea.Clinical.list_session_summaries(patient_id, DateTime.add(oldest, -1, :day))

        {emotions, summaries}
      end

    {tagged, _seen} =
      Enum.map_reduce(messages, MapSet.new(), fn msg, seen ->
        session_id = session_for(msg.timestamp, summaries)
        first? = session_id != nil and not MapSet.member?(seen, session_id)

        msg =
          msg
          |> Map.put(:emotion, Map.get(emotions, msg.id))
          |> Map.put(:session_id, session_id)
          |> Map.put(:session_first?, first?)

        {msg, if(session_id, do: MapSet.put(seen, session_id), else: seen)}
      end)

    tagged
  end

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

  defp emotion_label("joy"), do: "alegría"
  defp emotion_label("sadness"), do: "tristeza"
  defp emotion_label("anger"), do: "enojo"
  defp emotion_label("fear"), do: "miedo"
  defp emotion_label("neutral"), do: "neutral"
  defp emotion_label(_other), do: nil
end
