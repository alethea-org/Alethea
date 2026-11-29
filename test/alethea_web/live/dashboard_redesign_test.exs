defmodule AletheaWeb.DashboardRedesignTest do
  @moduledoc """
  The redesigned shell, "Mi semana" and patient screens
  (odd/tasks/app-redesign.md T1: S2 S3 S4 S5 S6 S7 S12).
  """
  use AletheaWeb.ConnCase, async: false

  import Alethea.FoundationTestHelper
  import Phoenix.LiveViewTest

  alias Alethea.Accounts
  alias Alethea.Accounts.AuditLog
  alias Alethea.Clinical
  alias Alethea.Clinical.Message
  alias Alethea.ClinicalRecord
  alias Alethea.Encryption.PatientVault
  alias Alethea.Foundation.Accounts, as: FoundationAccounts
  alias Alethea.Repo
  alias Alethea.Triggers.{Trigger, TriggerFiring}

  setup %{conn: conn} do
    Application.put_env(:alethea, :use_mock_data, false)
    on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

    professional = legacy_professional_fixture(%{full_name: "Laura Méndez"})

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:professional_id, professional.id)

    %{conn: conn, professional: professional}
  end

  describe "shell (S2)" do
    test "the sidebar lists Mi semana, Pacientes and Configuración; Mi semana is active on the dashboard",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, ~s(#nav-week[href="/dashboard"]), "Mi semana")
      assert has_element?(view, ~s(#nav-patients[href="/patients"]), "Pacientes")
      assert has_element?(view, ~s(#nav-settings[href="/settings"]), "Configuración")
      assert has_element?(view, "#nav-week.app-sidebar__link--active")
      refute has_element?(view, "#nav-patients.app-sidebar__link--active")
      assert has_element?(view, "#app-sidebar .app-sidebar__user-name", "Laura Méndez")
      refute has_element?(view, "#user-menu")
    end

    test "Pacientes is the active item on a patient's page", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional)

      for tab <- ~w(resumen journaling conductas configuracion) do
        {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/#{tab}")

        assert has_element?(view, "#nav-patients.app-sidebar__link--active")
        refute has_element?(view, "#nav-week.app-sidebar__link--active")
      end
    end
  end

  describe "Mi semana (S3)" do
    test "heading, Registrar paciente and the 7-day agenda with today highlighted", %{
      conn: conn,
      professional: professional
    } do
      today = Date.utc_today()
      patient = legacy_patient_fixture(professional, %{alias: "Martín R."})
      schedule!(patient, Date.day_of_week(today), ~T[17:00:00])

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, "h1", "Tu semana")

      assert has_element?(
               view,
               ~s(a#register-patient[href="/patients/new"]),
               "Registrar paciente"
             )

      assert has_element?(view, "#week-agenda .rs-agenda__day", "Lun")

      assert has_element?(
               view,
               ~s(#week-agenda .rs-agenda__day--today a[href="/dashboard/patients/#{patient.id}"]),
               "17:00 Martín R."
             )
    end

    test "one urgent card per urgent patient, linking to the patient", %{
      conn: conn,
      professional: professional
    } do
      urgent = legacy_patient_fixture(professional, %{alias: "Camila S."})
      {:ok, _} = Accounts.update_patient(urgent, %{urgent_intervention: true})
      calm = legacy_patient_fixture(professional)

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, "#urgent-#{urgent.id}", "Intervención urgente")
      assert has_element?(view, "#urgent-#{urgent.id}", "Camila S.")

      assert has_element?(
               view,
               ~s(#urgent-#{urgent.id} a[href="/dashboard/patients/#{urgent.id}"]),
               "Abrir paciente"
             )

      refute has_element?(view, "#urgent-#{calm.id}")
    end

    test "the next session is the large card with its summary and new messages; the next ones are small",
         %{conn: conn, professional: professional} do
      today = Date.utc_today()
      first = legacy_patient_fixture(professional, %{alias: "Martín R."})
      second = legacy_patient_fixture(professional, %{alias: "Julián P."})
      schedule!(first, Date.day_of_week(Date.add(today, 1)), ~T[10:00:00])
      schedule!(second, Date.day_of_week(Date.add(today, 2)), ~T[10:00:00])

      save_weekly_summary!(first, "Semana marcada por el conflicto con su padre.", "Estable")
      inbound!(first, DateTime.utc_now() |> DateTime.add(-1, :day))
      inbound!(first, DateTime.utc_now() |> DateTime.add(-2, :day))
      inbound!(second, DateTime.utc_now() |> DateTime.add(-1, :day))

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, "#next-session-#{first.id} h3", "Martín R.")
      assert has_element?(view, "#next-session-#{first.id}", "Mañana · 10:00")

      assert has_element?(
               view,
               "#next-session-#{first.id} .rs-next__summary",
               "Semana marcada por el conflicto con su padre."
             )

      assert has_element?(view, "#next-session-#{first.id}", "2 mensajes nuevos")

      assert has_element?(
               view,
               ~s(#next-session-#{first.id} a[href="/dashboard/patients/#{first.id}"]),
               "Abrir briefing"
             )

      assert has_element?(view, "#upcoming-#{second.id} h3", "Julián P.")
      assert has_element?(view, "#upcoming-#{second.id}", "1 mensaje nuevo")
      refute has_element?(view, "#upcoming-#{first.id}")
    end

    test "a patient who never wrote gets a dashed row with the invite date", %{
      conn: conn,
      professional: professional
    } do
      silent = legacy_patient_fixture(professional, %{alias: "Lucía V."})
      writer = legacy_patient_fixture(professional)
      inbound!(writer, DateTime.utc_now())

      foundation_pro = professional_fixture(%{email: professional.email})
      {:ok, _} = FoundationAccounts.invite_patient_to_telegram(silent.id, foundation_pro)

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, "#silent-#{silent.id}", "Lucía V. todavía no escribió")
      assert has_element?(view, "#silent-#{silent.id}", "Invitación enviada por Telegram")
      refute has_element?(view, "#silent-#{writer.id}")
    end
  end

  describe "patient header and tabs (S4)" do
    test "back link, avatar, name, subtitle and the seven tabs; no week strip", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional, %{alias: "Martín R."})
      inbound!(patient, DateTime.utc_now() |> DateTime.add(-2, :hour))

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, ~s(#patient-back[href="/dashboard"]), "Mi semana")
      assert has_element?(view, "#patient-header .rs-avatar", "MR")
      assert has_element?(view, "#patient-header h1", "Martín R.")
      assert has_element?(view, "#patient-subtitle", "Sin sesión agendada")
      assert has_element?(view, "#patient-subtitle", "Telegram no conectado")
      assert has_element?(view, "#patient-subtitle", "último mensaje hace 2 h")

      assert has_element?(
               view,
               ~s(#patient-settings-link[href="/dashboard/patients/#{patient.id}/configuracion"])
             )

      refute has_element?(view, "#my-week-agenda")
      refute has_element?(view, "#week-agenda")

      labels =
        view
        |> element("#patient-tabs")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert labels == [
               "Resumen",
               "Journaling",
               "Historia clínica",
               "Sesiones grabadas",
               "Triggers",
               "Conductas objetivo",
               "Chat clínico"
             ]

      refute has_element?(view, "#patient-tab-configuracion")
    end
  end

  describe "Resumen (S5)" do
    test "this week's trigger firings, in the landing style", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional)
      inbound!(patient, DateTime.utc_now())
      {:ok, dek} = Clinical.patient_dek(patient, "test_setup")

      trigger = insert_trigger!(professional, patient, dek, "Recordarle la tarea del martes.")
      recent = firing!(trigger, DateTime.utc_now() |> DateTime.add(-1, :day), "skipped")
      old = firing!(trigger, DateTime.utc_now() |> DateTime.add(-10, :day), "skipped")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#week-triggers #week-firing-#{recent.id}", "Activo")

      assert has_element?(
               view,
               "#week-triggers #week-firing-#{recent.id}",
               "Recordarle la tarea del martes."
             )

      assert has_element?(view, "#week-triggers #week-firing-#{recent.id}", "Omitido")
      refute has_element?(view, "#week-firing-#{old.id}")
      assert has_element?(view, "#week-triggers", "1 disparo registrado esta semana")

      assert has_element?(
               view,
               ~s(#week-triggers a[href="/dashboard/patients/#{patient.id}/journaling"]),
               "ver mensajes"
             )

      assert has_element?(view, "#next-session-card", "Próxima sesión")
    end

    test "a sent firing shows the message the patient received, not the trigger's current text",
         %{conn: conn, professional: professional} do
      patient = legacy_patient_fixture(professional)
      inbound!(patient, DateTime.utc_now())
      {:ok, dek} = Clinical.patient_dek(patient, "test_setup")

      trigger = insert_trigger!(professional, patient, dek, "Texto editado después del envío.")
      {:ok, sent} = PatientVault.encrypt("Texto que recibió el paciente.", dek)
      fired_at = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second)

      message =
        Repo.insert!(%Message{
          patient_id: patient.id,
          trigger_id: trigger.id,
          direction: "outbound",
          behavior_type: "elicited",
          encrypted_content: sent,
          timestamp: fired_at
        })

      firing =
        %TriggerFiring{}
        |> TriggerFiring.changeset(%{
          trigger_id: trigger.id,
          message_id: message.id,
          status: "fired",
          fired_at: fired_at,
          scheduled_at: fired_at
        })
        |> Repo.insert!()

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#week-firing-#{firing.id}", "Texto que recibió el paciente.")
      refute has_element?(view, "#week-firing-#{firing.id}", "Texto editado después del envío.")
    end

    test "a sent firing says whether and how fast the patient answered",
         %{conn: conn, professional: professional} do
      patient = legacy_patient_fixture(professional)
      {:ok, dek} = Clinical.patient_dek(patient, "test_setup")
      {:ok, sent} = PatientVault.encrypt("¿Pudiste hacer la tarea?", dek)

      answered_at = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
      unanswered_at = DateTime.add(answered_at, 12, :hour)

      [answered, unanswered] =
        for fired_at <- [answered_at, unanswered_at] do
          trigger = insert_trigger!(professional, patient, dek, "Recordarle la tarea.")

          message =
            Repo.insert!(%Message{
              patient_id: patient.id,
              trigger_id: trigger.id,
              direction: "outbound",
              behavior_type: "elicited",
              delivery_state: "sent",
              encrypted_content: sent,
              timestamp: fired_at
            })

          %TriggerFiring{}
          |> TriggerFiring.changeset(%{
            trigger_id: trigger.id,
            message_id: message.id,
            status: "fired",
            fired_at: fired_at,
            scheduled_at: fired_at
          })
          |> Repo.insert!()
        end

      inbound!(patient, DateTime.add(answered_at, 12, :minute))

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#week-firing-#{answered.id}", "Respondió a los 12 min")
      assert has_element?(view, "#week-firing-#{unanswered.id}", "Sin respuesta")
    end

    test "this week's firings appear when Resumen is reached from another tab",
         %{conn: conn, professional: professional} do
      patient = legacy_patient_fixture(professional)
      inbound!(patient, DateTime.utc_now())
      {:ok, dek} = Clinical.patient_dek(patient, "test_setup")

      trigger = insert_trigger!(professional, patient, dek, "Recordarle la tarea del martes.")
      recent = firing!(trigger, DateTime.utc_now() |> DateTime.add(-1, :day), "skipped")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conductas")

      view |> element("#patient-tab-resumen") |> render_click()

      assert has_element?(
               view,
               "#week-triggers #week-firing-#{recent.id}",
               "Recordarle la tarea del martes."
             )
    end

    test "the triggers tab no longer carries the summary card above it", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional)
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/triggers")

      refute has_element?(view, "#triggers-summary-card")
    end
  end

  describe "Paciente nuevo (S6)" do
    test "a patient with no inbound messages sees the onboarding steps instead of the summary", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional, %{alias: "Lucía V."})

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#patient-onboarding", "Bóveda creada")
      assert has_element?(view, "#patient-onboarding", "Invitación enviada por Telegram")
      assert has_element?(view, "#patient-onboarding", "Primer mensaje de Lucía V.")
      assert has_element?(view, "#patient-onboarding", "Primer resumen semanal")
      assert has_element?(view, "#patient-onboarding-aside", "Qué vas a ver acá")

      assert has_element?(
               view,
               ~s(#resend-invite[phx-click="invite_patient"][phx-value-id="#{patient.id}"]),
               "Enviar invitación"
             )

      assert has_element?(
               view,
               ~s(#schedule-first-session[href="/dashboard/patients/#{patient.id}/configuracion"]),
               "Agendar primera sesión"
             )

      refute has_element?(view, "#weekly-pre-session-report")
    end

    test "Reenviar invitación runs the existing invite and shows its code", %{
      conn: conn,
      professional: professional
    } do
      _foundation_pro = professional_fixture(%{email: professional.email})
      bot_config_fixture()
      patient = legacy_patient_fixture(professional)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")
      view |> element("#resend-invite") |> render_click()

      assert has_element?(view, "#patient-onboarding #telegram-invite-panel")
      assert has_element?(view, "#invite-six-digit")
      assert has_element?(view, "#resend-invite", "Reenviar invitación")
      assert has_element?(view, "#patient-onboarding #invite-sent-at", "Todavía no la abrió.")
    end

    test "once the patient writes, Resumen shows the weekly summary", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional)
      inbound!(patient, DateTime.utc_now())

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#patient-onboarding")
      assert has_element?(view, "#tab-resumen #weekly-pre-session-report")
    end
  end

  describe "Journaling (S7)" do
    test "trigger-sent messages carry their kind; summaries are split into blocks", %{
      conn: conn,
      professional: professional
    } do
      patient = legacy_patient_fixture(professional)
      {:ok, dek} = Clinical.patient_dek(patient, "test_setup")
      trigger = insert_trigger!(professional, patient, dek, "Preguntar por la tarea.")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, sent} =
        Clinical.save_message(patient, "¿Pudiste hacer la tarea?", dek, "outbound", "spontaneous")

      sent =
        sent
        |> Ecto.Changeset.change(trigger_id: trigger.id, timestamp: DateTime.add(now, -120))
        |> Repo.update!()

      {:ok, answer} = Clinical.save_message(patient, "A medias.", dek, "inbound", "spontaneous")

      {:ok, summary} =
        Clinical.save_summary(%{
          patient_id: patient.id,
          type: "session",
          status_level: "Alerta",
          summary_text:
            "1. ESTADO EMOCIONAL: Ansioso. 2. TEMAS TRATADOS: La tarea pendiente. " <>
              "3. EVOLUCIÓN: Cumplió a medias. 4. NIVEL DE ATENCIÓN: Medio.",
          period_start: DateTime.add(now, -3600),
          period_end: now
        })

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(view, "#session-summary-#{summary.id}", "Estado emocional")
      assert has_element?(view, "#session-summary-#{summary.id}", "Ansioso.")
      assert has_element?(view, "#session-summary-#{summary.id}", "Temas tratados")
      assert has_element?(view, "#session-summary-#{summary.id}", "Evolución")
      assert has_element?(view, "#session-summary-#{summary.id} button", "Ver en el chat")

      # Once highlighted, the same card offers a way back out.
      clear = element(view, "#clear-highlight-#{summary.id}", "Quitar resaltado")
      assert render(clear) =~ "chat-line--in-session"
      assert render(clear) =~ "session-summary--on"

      view |> element("#decrypt-chat-button") |> render_click()

      # The decrypted chat opens on its newest message (the hook pins the
      # scroll to the bottom when the log mounts).
      assert has_element?(view, ~s(#chat-history-panel[phx-hook="ChatPinnedToBottom"]))

      assert has_element?(view, "#journaling-message-#{sent.id}", "Trigger activo")
      refute has_element?(view, "#journaling-message-#{answer.id}", "Trigger")
      assert has_element?(view, "#conversation-head", "Descifrada")

      view |> element("#relock-chat-button") |> render_click()

      assert has_element?(view, "#conversation-locked #decrypt-chat-button")
      refute has_element?(view, "#journaling-message-#{sent.id}")
      assert Repo.get_by(AuditLog, action: "CHAT_DECRYPT", resource_id: patient.id)
    end
  end

  describe "Conductas objetivo (S12)" do
    test "each conduct is a single card link to its review; the only button is Nueva conducta objetivo",
         %{conn: conn, professional: professional} do
      patient = legacy_patient_fixture(professional)

      {:ok, behavior} =
        ClinicalRecord.create_target_behavior(
          professional,
          patient.id,
          "Evita expresar desacuerdo"
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conductas")

      assert has_element?(
               view,
               ~s(#target-behavior-#{behavior.id} > a#target-behavior-review-link-#{behavior.id}[href="/patients/#{patient.id}/target_behaviors/#{behavior.id}/review"]),
               "Evita expresar desacuerdo"
             )

      assert has_element?(
               view,
               "#target-behavior-#{behavior.id}",
               "Sin análisis funcional guardado"
             )

      # The card is the only control: no button inside it, and the section's
      # only button-like link is "Nueva conducta objetivo".
      refute has_element?(view, "#target-behavior-#{behavior.id} button")
      refute has_element?(view, "#target-behaviors-section", "Revisar análisis funcional")
      assert has_element?(view, "#new-target-behavior-link", "Nueva conducta objetivo")
    end

    test "the conducts appear when the tab is reached from another tab of the same patient",
         %{conn: conn, professional: professional} do
      patient = legacy_patient_fixture(professional)
      inbound!(patient, DateTime.utc_now())

      {:ok, behavior} =
        ClinicalRecord.create_target_behavior(professional, patient.id, "Corta las llamadas")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/resumen")

      view |> element("#patient-tab-conductas") |> render_click()

      assert has_element?(view, "#target-behavior-#{behavior.id}", "Corta las llamadas")

      view |> element("#patient-tab-resumen") |> render_click()
      view |> element("#patient-tab-conductas") |> render_click()

      assert has_element?(view, "#target-behavior-#{behavior.id}", "Corta las llamadas")
    end
  end

  # ── helpers ──────────────────────────────────────────────────────

  defp schedule!(patient, day, time) do
    {:ok, patient} = Accounts.update_patient_session_schedule(patient, day, time)
    patient
  end

  defp inbound!(patient, timestamp) do
    Repo.insert!(%Message{
      patient_id: patient.id,
      direction: "inbound",
      encrypted_content: "ciphertext",
      timestamp: DateTime.truncate(timestamp, :second)
    })
  end

  defp save_weekly_summary!(patient, text, status) do
    period_end = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, summary} =
      Clinical.save_summary(%{
        period_start: DateTime.add(period_end, -7, :day),
        period_end: period_end,
        summary_text: text,
        status_level: status,
        type: "weekly",
        patient_id: patient.id
      })

    summary
  end

  defp insert_trigger!(professional, patient, dek, text) do
    {:ok, enc} = PatientVault.encrypt(text, dek)

    %Trigger{}
    |> Trigger.changeset(%{
      patient_id: patient.id,
      professional_id: professional.id,
      instruction: enc,
      draft_message: enc,
      approved_text: enc,
      scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second),
      timezone: "Etc/UTC",
      schedule_type: "once",
      status: "fired"
    })
    |> Repo.insert!()
  end

  defp firing!(trigger, fired_at, status) do
    fired_at = DateTime.truncate(fired_at, :second)

    %TriggerFiring{}
    |> TriggerFiring.changeset(%{
      trigger_id: trigger.id,
      status: status,
      fired_at: fired_at,
      scheduled_at: fired_at
    })
    |> Repo.insert!()
  end
end
