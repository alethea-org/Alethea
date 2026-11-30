defmodule AletheaWeb.DashboardPatientTabsTest do
  @moduledoc """
  The patient view of `AletheaWeb.DashboardLive` (odd/tasks/patient-tabs.md):
  one LiveView, a tab bar under the patient's name, one URL per tab, and
  the per-patient pages rendered inside their tab.
  """
  use AletheaWeb.ConnCase, async: false

  import Alethea.RagFixtures
  import Phoenix.LiveViewTest

  alias Alethea.Accounts.AuditLog
  alias Alethea.Repo

  setup [:register_and_log_in_professional]

  setup %{professional: professional} do
    Application.put_env(:alethea, :use_mock_data, false)
    %{patient: create_patient!(professional)}
  end

  # app-redesign S4: Historia clínica and Sesiones grabadas are separate
  # tabs; Configuración leaves the bar for the header's gear button.
  @tabs [
    {"resumen", "Resumen"},
    {"journaling", "Journaling"},
    {"notas", "Historia clínica"},
    {"sesiones", "Sesiones grabadas"},
    {"triggers", "Triggers"},
    {"conductas", "Conductas objetivo"},
    {"chat-clinico", "Chat clínico"}
  ]

  describe "tab bar (S1, S2)" do
    test "shows every tab, in order, under the patient's name", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert view |> element("#patient-header h1") |> render() =~ patient.alias

      for {tab, label} <- @tabs do
        assert has_element?(
                 view,
                 ~s(#patient-tabs a#patient-tab-#{tab}[href="/dashboard/patients/#{patient.id}/#{tab}"]),
                 label
               )
      end

      labels =
        view
        |> element("#patient-tabs")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a")
        |> Enum.map(&LazyHTML.text/1)
        |> Enum.map(&String.trim/1)

      assert labels == Enum.map(@tabs, &elem(&1, 1))
    end

    test "the old action buttons and the 'Sesión y chat' card are gone", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#patient-record-actions")
      refute html =~ "Sesión y chat"
    end

    test "Resumen is the default tab and the active one", %{conn: conn, patient: patient} do
      seed_inbound!(patient)
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#tab-resumen #weekly-pre-session-report")
      assert has_element?(view, ~s(#patient-tab-resumen[aria-current="page"]))
    end

    test "clicking a tab patches the URL without leaving the LiveView", %{
      conn: conn,
      patient: patient
    } do
      seed_inbound!(patient)
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> element("#patient-tab-conductas") |> render_click()

      assert_patch(view, ~p"/dashboard/patients/#{patient.id}/conductas")
      assert has_element?(view, "#target-behaviors-section")
      refute has_element?(view, "#tab-resumen")
    end

    test "the header's gear button opens Configuración", %{conn: conn, patient: patient} do
      seed_inbound!(patient)
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> element("#patient-settings-link") |> render_click()

      assert_patch(view, ~p"/dashboard/patients/#{patient.id}/configuracion")
      assert has_element?(view, "#tab-configuracion")
    end

    test "an unknown tab falls back to Resumen", %{conn: conn, patient: patient} do
      path = ~p"/dashboard/patients/#{patient.id}"

      assert {:error, {:live_redirect, %{to: ^path}}} =
               live(conn, ~p"/dashboard/patients/#{patient.id}/nope")
    end
  end

  describe "embedded pages (S1, S3)" do
    test "Chat clínico renders the consultation inside the tab", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/chat-clinico")

      child = find_live_child(view, "embedded-chat-clinico-#{patient.id}")
      assert child
      assert render(child) =~ "Consulta clínica"
    end

    test "Notas clínicas renders the notes page without its back link", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/notas")

      child = find_live_child(view, "embedded-notas-#{patient.id}")
      assert has_element?(child, "#clinical-note-form")
      refute has_element?(child, "#back-to-dashboard-link")
    end

    test "a note that changes risk updates the patient header without a reload", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/notas")
      child = find_live_child(view, "embedded-notas-#{patient.id}")

      # The header is the risk signal here; the notes page drops its own pill.
      refute has_element?(child, "#patient-risk-status")
      refute has_element?(view, "#patient-header", "Intervención prioritaria")

      submit_risk_note(child, "Ideación activa en sesión", "activated")
      assert has_element?(view, "#patient-header", "Intervención prioritaria")

      submit_risk_note(child, "Riesgo contenido", "deactivated")
      refute has_element?(view, "#patient-header", "Intervención prioritaria")
    end

    test "Sesiones grabadas and Triggers render their pages", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/sesiones")
      assert find_live_child(view, "embedded-sesiones-#{patient.id}")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/triggers")
      child = find_live_child(view, "embedded-triggers-#{patient.id}")
      refute has_element?(child, "#back-to-dashboard-link")
    end
  end

  describe "Journaling (S4, S5)" do
    test "the conversation starts locked; the Telegram status lives in the header", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(view, "#conversation-head h2", "Conversación")
      assert has_element?(view, "#patient-subtitle", "Telegram no conectado")
      assert has_element?(view, "#conversation-locked #decrypt-chat-button")

      # The invite (with its hover explanation) moved to Configuración.
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")
      assert has_element?(view, "#tab-configuracion #tg-btn-#{patient.id}", "Invitar")

      assert has_element?(
               view,
               ~s(#tab-configuracion [data-tooltip*="El código de 6 dígitos vence a los 10 minutos"])
             )
    end

    test "decrypting with no messages says so and is audited", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      view |> element("#decrypt-chat-button") |> render_click()

      assert has_element?(view, "#conversation-empty", "Todavía no hay mensajes.")
      refute has_element?(view, "#chat-history-panel")
      refute has_element?(view, "#conversation-locked")
      assert Repo.get_by(AuditLog, action: "CHAT_DECRYPT", resource_id: patient.id)
    end
  end

  describe "Journaling messages and session summaries" do
    setup %{patient: patient} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, in_session} =
        Alethea.Clinical.save_message(patient, "No pude dormir.", nil, "inbound", "spontaneous")

      in_session =
        in_session
        |> Ecto.Changeset.change(timestamp: DateTime.add(now, -3600))
        |> Repo.update!()

      {:ok, outside} =
        Alethea.Clinical.save_message(patient, "Hoy estuvo lindo.", nil, "inbound", "spontaneous")

      Repo.insert!(%Alethea.Clinical.EmotionAnalysis{
        message_id: in_session.id,
        joy_score: 0.05,
        sadness_score: 0.1,
        anger_score: 0.05,
        fear_score: 0.7,
        neutral_score: 0.1,
        dominant_label: "fear",
        confidence: 0.7,
        processed_at: now
      })

      {:ok, summary} =
        Alethea.Clinical.save_summary(%{
          patient_id: patient.id,
          type: "session",
          status_level: "Estable",
          summary_text: "Charla sobre el insomnio.",
          period_start: DateTime.add(now, -7200),
          period_end: DateTime.add(now, -1800)
        })

      %{in_session: in_session, outside: outside, summary: summary}
    end

    test "each message shows its dominant emotion", %{
      conn: conn,
      patient: patient,
      in_session: in_session,
      outside: outside
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")
      view |> element("#decrypt-chat-button") |> render_click()

      assert has_element?(
               view,
               "#journaling-message-#{in_session.id} .emotion-chip--fear",
               "miedo"
             )

      refute has_element?(view, "#journaling-message-#{outside.id} .emotion-chip")
    end

    test "summaries sit in their own column, also before decrypting", %{
      conn: conn,
      patient: patient,
      summary: summary
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(
               view,
               "#journaling-summaries #session-summary-#{summary.id}",
               "Charla sobre el insomnio."
             )

      refute has_element?(view, "#tab-resumen")
    end

    test "messages are tagged with their session, so a summary can highlight them", %{
      conn: conn,
      patient: patient,
      summary: summary,
      in_session: in_session,
      outside: outside
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")
      view |> element("#decrypt-chat-button") |> render_click()

      assert has_element?(
               view,
               ~s(#journaling-message-#{in_session.id}[data-session="#{summary.id}"])
             )

      refute has_element?(view, ~s(#journaling-message-#{outside.id}[data-session]))

      assert view
             |> element("#session-summary-#{summary.id}")
             |> render() =~ "phx-click"
    end

    test "summaries still show after arriving from another tab", %{
      conn: conn,
      patient: patient,
      summary: summary
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      render_patch(view, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(view, "#journaling-summaries #session-summary-#{summary.id}")
    end

    test "Resumen no longer lists the session summaries", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#tab-resumen #session-summaries")
    end
  end

  describe "Configuración (S5, S6)" do
    test "holds schedule, timezone, alias, Telegram, vault and archive", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      for id <- ~w(schedule-form patient-timezone-form patient-alias-form patient-vault) do
        assert has_element?(view, "#tab-configuracion ##{id}")
      end

      assert has_element?(view, "#tab-configuracion #tg-btn-#{patient.id}")
      assert has_element?(view, "#archive-patient-button")
      assert html =~ "Versión de clave 1"
      refute html =~ "encrypted_key"
    end

    test "renaming the patient updates the header and is audited", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      view
      |> form("#patient-alias-form", patient: %{alias: "  Martín R.  "})
      |> render_submit()

      assert view |> element("#patient-header h1") |> render() =~ "Martín R."
      assert Repo.reload!(patient).alias == "Martín R."

      assert Repo.get_by(AuditLog, action: "UPDATE_PATIENT_ALIAS", resource_id: patient.id)
    end

    test "a blank alias is refused and nothing changes", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      view |> form("#patient-alias-form", patient: %{alias: "   "}) |> render_submit()

      assert Repo.reload!(patient).alias == patient.alias
    end

    test "archiving asks in the app's own dialog, not the browser's confirm", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      refute has_element?(view, "#archive-patient-button[data-confirm]")
      assert has_element?(view, "dialog#archive-patient-dialog #archive-patient-confirm")
      assert has_element?(view, "dialog#archive-patient-dialog #archive-patient-cancel")
      assert Repo.reload!(patient).status == "active"
    end

    test "archiving and reactivating flip the status and are audited", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      view |> element("#archive-patient-confirm") |> render_click()
      assert Repo.reload!(patient).status == "archived"
      assert has_element?(view, "#patient-header", "Archivado")

      view |> element("#unarchive-patient-button") |> render_click()
      assert Repo.reload!(patient).status == "active"

      assert Repo.get_by(AuditLog, action: "ARCHIVE_PATIENT", resource_id: patient.id)
      assert Repo.get_by(AuditLog, action: "UNARCHIVE_PATIENT", resource_id: patient.id)
    end
  end

  describe "Conductas objetivo (S7)" do
    test "lists the behaviors with the 'Nueva conducta objetivo' button", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conductas")

      assert has_element?(
               view,
               ~s(#target-behaviors-section a#new-target-behavior-link[href="/patients/#{patient.id}/target_behaviors/new"])
             )

      refute has_element?(view, "#tab-resumen")
    end
  end

  describe "my week vs patient view (S9)" do
    test "the professional's name is not repeated above the week", %{
      conn: conn,
      professional: professional
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      refute has_element?(view, "#page-head", professional.full_name)
      assert has_element?(view, "#page-head h1", "Tu semana")
      assert has_element?(view, "#page-head .notif .notif__bell")
    end

    test "the dashboard shows the week, not a patient grid", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, "#week-agenda")
      refute has_element?(view, "#patient-search")
      refute has_element?(view, "#patient-view")
      _ = patient
    end

    test "the patient view has no week strip above it (app-redesign S4)", %{
      conn: conn,
      patient: patient
    } do
      {:ok, _} =
        Alethea.Accounts.update_patient_session_schedule(patient, 2, ~T[10:00:00])

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#week-agenda")
      assert has_element?(view, "#patient-view")
      assert has_element?(view, ~s(#patient-back[href="/dashboard"]))
      refute has_element?(view, "#bot-settings")
    end

    test "a slot in the week opens that patient", %{
      conn: conn,
      professional: professional
    } do
      other = create_patient!(professional)
      {:ok, _} = Alethea.Accounts.update_patient_session_schedule(other, 3, ~T[15:00:00])
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      view
      |> element(~s(#week-agenda a[href="/dashboard/patients/#{other.id}"]))
      |> render_click()

      assert_patch(view, ~p"/dashboard/patients/#{other.id}")
      assert view |> element("#patient-header h1") |> render() =~ other.alias
    end

    test "there is no patient switcher in the patient header", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#patient-switcher")
    end

    test "another professional's patient URL cannot be opened", %{
      conn: conn,
      patient: patient
    } do
      stranger = create_patient!(create_professional!())
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      render_patch(view, ~p"/dashboard/patients/#{stranger.id}")

      assert_patch(view, ~p"/dashboard")
      refute render(view) =~ stranger.alias
    end
  end

  describe "verification regressions (patient-tabs L7)" do
    test "leaving Conversación locks the decrypted chat again", %{conn: conn, patient: patient} do
      {:ok, msg} =
        Alethea.Clinical.save_message(patient, "hola probe", nil, "inbound", "spontaneous")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")
      view |> element("#decrypt-chat-button") |> render_click()
      assert has_element?(view, "#journaling-message-#{msg.id}", "hola probe")

      render_patch(view, ~p"/dashboard/patients/#{patient.id}/resumen")
      render_patch(view, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(view, "#conversation-locked #decrypt-chat-button")
      refute has_element?(view, "#chat-history-panel")
    end

    test "embedded children refuse another professional's patient", %{
      conn: conn,
      professional: me
    } do
      stranger = create_patient!(create_professional!())

      for mod <- [
            AletheaWeb.ClinicalNoteLive.Index,
            AletheaWeb.SessionRecordingLive.Index,
            AletheaWeb.TriggersLive.Index
          ] do
        result =
          live_isolated(conn, mod,
            session: %{"patient_id" => stranger.id, "professional_id" => me.id}
          )

        assert match?({:error, {kind, _}} when kind in [:redirect, :live_redirect], result)
      end
    end

    test "embedded children without a professional redirect to /login", %{patient: patient} do
      for mod <- [
            AletheaWeb.ConsultationLive,
            AletheaWeb.ClinicalNoteLive.Index,
            AletheaWeb.SessionRecordingLive.Index,
            AletheaWeb.TriggersLive.Index
          ] do
        assert {:error, {:redirect, %{to: "/login"}}} =
                 live_isolated(build_conn(), mod, session: %{"patient_id" => patient.id})
      end
    end

    test "a stranger's tab URL renders no embedded child", %{conn: conn, patient: patient} do
      stranger = create_patient!(create_professional!())
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      render_patch(view, ~p"/dashboard/patients/#{stranger.id}/notas")

      refute render(view) =~ stranger.alias
      refute has_element?(view, "#embedded-notas-#{stranger.id}")
    end

    test "Configuración shows no key material", %{conn: conn, patient: patient} do
      key = Alethea.Accounts.get_encryption_key_for_patient(patient.id)
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")
      html = render(view)

      refute html =~ Base.encode64(key.encrypted_key)
      refute html =~ Base.encode16(key.encrypted_key, case: :lower)
      assert has_element?(view, "#patient-vault-version", "Versión de clave #{key.version}")
    end

    test "patient settings events do nothing without a selected patient", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      for event <- ~w(save_patient_alias archive_patient unarchive_patient) do
        render_hook(view, event, %{"patient" => %{"alias" => "x"}})
      end

      assert Process.alive?(view.pid)
    end
  end

  # A patient message, so the Resumen shows its content instead of the
  # new-patient onboarding (app-redesign S6). Metadata only.
  defp seed_inbound!(patient) do
    Repo.insert!(%Alethea.Clinical.Message{
      patient_id: patient.id,
      direction: "inbound",
      encrypted_content: "ciphertext",
      timestamp: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end

  defp register_and_log_in_professional(%{conn: conn}) do
    professional = create_professional!()

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:professional_id, professional.id)

    %{conn: conn, professional: professional}
  end

  defp submit_risk_note(view, body, risk_change) do
    view
    |> form("#clinical-note-form", %{
      "clinical_note" => %{"body" => body, "risk_change" => risk_change}
    })
    |> render_submit()
  end
end
