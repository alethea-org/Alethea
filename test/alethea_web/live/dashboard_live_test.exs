defmodule AletheaWeb.DashboardLiveTest do
  use AletheaWeb.ConnCase
  use Oban.Testing, repo: Alethea.Repo
  import Phoenix.LiveViewTest

  import Ecto.Query
  import Mox
  import Alethea.FoundationTestHelper

  alias Alethea.Accounts
  alias Alethea.Clinical.Trend
  alias Alethea.ClinicalRecord
  alias Alethea.ClinicalRecord.Retention
  alias Alethea.Foundation.Accounts.Patient, as: FoundationPatient
  alias Alethea.Foundation.Accounts.PatientAuthCode
  alias Alethea.Jobs.TelegramOutboundWorker
  alias Alethea.Repo
  alias AletheaJobs.SessionReminderWorker

  setup [:register_and_log_in_professional]

  describe "Dashboard Index" do
    test "renders dashboard with mock data in dev environment", %{
      conn: conn,
      professional: professional
    } do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      {:ok, _view, html} = live(conn, ~p"/dashboard")

      assert html =~ "Centro de Control"
      assert html =~ professional.full_name
      assert html =~ "Lucca"
    end

    test "receives real-time crisis alerts via PubSub", %{conn: conn} do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      # Simular alerta de crisis
      send(view.pid, {:crisis_detected, %{patient_id: "p2", level: :high}})

      assert render(view) =~ "Alerta Critica: El paciente Maria Garcia ha entrado en crisis"
      # The critical patient surfaces in the editorial triage strip
      # as a `pta-chip pta-chip--risk` link to the patient's detail.
      assert has_element?(view, "a.pta-chip--risk", "Maria Garcia")
    end
  end

  describe "real-time uncertainty alerts (real mode, issue #396)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional, %{alias: "Paciente reservado"})
      %{patient: patient}
    end

    test "shows one fixed notification linked to the authorized patient without marking it urgent",
         %{
           conn: conn,
           patient: patient
         } do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      payload = %{
        event_id: String.duplicate("a", 64),
        patient_id: Ecto.UUID.generate(),
        legacy_patient_id: patient.id,
        inbound_message_id: 123,
        category: :uncertain,
        detector_version: "v1",
        at: DateTime.utc_now()
      }

      send(view.pid, {:risk_uncertain, payload})
      send(view.pid, {:risk_uncertain, payload})

      view |> element("button[aria-label='Notificaciones']") |> render_click()

      assert has_element?(view, "#notif-#{payload.event_id}")
      assert has_element?(view, ".notif__count", "1")

      assert has_element?(
               view,
               "#notif-#{payload.event_id}",
               "Señal de riesgo no concluyente"
             )

      assert has_element?(
               view,
               "#notif-#{payload.event_id} a[href='/dashboard/patients/#{patient.id}']",
               "Ver paciente"
             )

      refute has_element?(view, "#notif-#{payload.event_id}", "v1")
      refute Accounts.get_patient!(patient.id).urgent_intervention
      refute has_element?(view, "a.pta-chip--risk", patient.alias)

      {:ok, other_professional} =
        Accounts.create_professional(%{
          email: "other-#{System.unique_integer()}@alethea.com",
          password: "password1234",
          full_name: "Otro profesional"
        })

      other_conn = log_in_professional(conn, other_professional)

      assert {:error, {:live_redirect, %{to: "/dashboard", flash: %{"error" => message}}}} =
               live(other_conn, ~p"/dashboard/patients/#{patient.id}")

      assert message =~ "no encontrado o no autorizado"

      assert {:ok, _patient_view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")
    end

    test "does not disclose alerts for another professional or a malformed/nonexistent patient",
         %{
           conn: conn
         } do
      {:ok, other_professional} =
        Accounts.create_professional(%{
          email: "foreign-#{System.unique_integer()}@alethea.com",
          password: "password1234",
          full_name: "Otro profesional"
        })

      foreign_patient = legacy_patient_fixture(other_professional)
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      send(
        view.pid,
        {:risk_uncertain,
         %{event_id: String.duplicate("b", 64), legacy_patient_id: foreign_patient.id}}
      )

      send(
        view.pid,
        {:risk_uncertain, %{event_id: String.duplicate("c", 64), legacy_patient_id: nil}}
      )

      send(
        view.pid,
        {:risk_uncertain,
         %{event_id: String.duplicate("d", 64), legacy_patient_id: Ecto.UUID.generate()}}
      )

      view |> element("button[aria-label='Notificaciones']") |> render_click()
      refute has_element?(view, "#notif-#{String.duplicate("b", 64)}")
      refute has_element?(view, "#notif-#{String.duplicate("c", 64)}")
      refute has_element?(view, "#notif-#{String.duplicate("d", 64)}")
    end
  end

  describe "real-time crisis alerts with legacy_patient_id (real mode, #286)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      legacy_patient = legacy_patient_fixture(professional)

      foundation_professional = professional_fixture()

      foundation_patient =
        patient_fixture(foundation_professional)
        |> Ecto.Changeset.change(%{legacy_patient_id: legacy_patient.id})
        |> Repo.update!()

      %{legacy_patient: legacy_patient, foundation_patient: foundation_patient}
    end

    test "renders the crisis banner without a page reload using legacy_patient_id", %{
      conn: conn,
      legacy_patient: legacy_patient,
      foundation_patient: foundation_patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      send(
        view.pid,
        {:crisis_detected,
         %{
           patient_id: foundation_patient.id,
           legacy_patient_id: legacy_patient.id,
           level: :high,
           triggers: ["autolesión"]
         }}
      )

      assert render(view) =~
               "Alerta Critica: El paciente #{legacy_patient.alias} ha entrado en crisis"

      assert has_element?(view, "a.pta-chip--risk", legacy_patient.alias)
    end

    test "drops the alert (does not crash) when only the foundation patient_id is a UUID with no legacy_patient_id and it does not match any patients table row",
         %{conn: conn, foundation_patient: foundation_patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      send(
        view.pid,
        {:crisis_detected, %{patient_id: foundation_patient.id, level: :high}}
      )

      refute render(view) =~ "Alerta Critica"
    end
  end

  describe "real-time trigger pause notifications (#446)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional, %{alias: "Paciente pausado"})
      %{patient: patient}
    end

    test "shows a notification when a patient pauses their scheduled messages with /pausa", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      send(view.pid, {:trigger_paused_by_patient, %{patient_id: patient.id, count: 2}})

      view |> element("button[aria-label='Notificaciones']") |> render_click()

      assert has_element?(
               view,
               ".notif__msg",
               "Paciente pausado pausó 2 mensaje(s) programado(s) con /pausa."
             )
    end

    test "ignores the broadcast when the patient does not belong to the logged-in professional",
         %{conn: conn} do
      {:ok, other_professional} =
        Accounts.create_professional(%{
          email: "foreign-pause-#{System.unique_integer()}@alethea.com",
          password: "password1234",
          full_name: "Otro profesional"
        })

      foreign_patient = legacy_patient_fixture(other_professional)
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      send(view.pid, {:trigger_paused_by_patient, %{patient_id: foreign_patient.id, count: 1}})

      view |> element("button[aria-label='Notificaciones']") |> render_click()

      refute has_element?(view, ".notif__msg", "pausó")
    end
  end

  describe "Patient Detail" do
    setup do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)
      :ok
    end

    test "loads patient details and logs profile view", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1")

      assert render(view) =~ "Lucca"
      # Editorial layout renames the weekly report section to
      # "Resumen semanal" (was "Weekly Pre-Session Report" before #116).
      assert render(view) =~ "Resumen semanal"
      assert render(view) =~ "Tendencias Emocionales"
    end

    @tag :skip
    test "decrypts chat history and logs audit action", %{conn: conn, professional: _professional} do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1")

      view
      |> element("#decrypt-chat-button")
      |> render_click()

      assert render(view) =~ "CONTENIDO DESCIFRADO (MOCK)"
    end

    test "saves session schedule correctly", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1/configuracion")

      view
      |> form("#schedule-form", %{day: "2", time: "18:00"})
      |> render_submit()

      assert render(view) =~ "Horario de sesión actualizado correctamente"
      assert render(view) =~ "Martes"
    end
  end

  describe "emotion trend updates (real mode)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional)
      other_patient = legacy_patient_fixture(professional)

      %{patient: patient, other_patient: other_patient}
    end

    test "renders a positive sub-percent trend as less than one percent", %{
      conn: conn,
      patient: patient
    } do
      save_trend(patient, "anger", 0.004)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#emotion-row-anger", "<1%")
    end

    test "reloads the selected patient's trends after its update notification", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      save_trend(patient, "anger", 0.004)

      Phoenix.PubSub.broadcast(
        Alethea.PubSub,
        "patients:#{professional.id}",
        {:emotion_trends_updated, patient.id}
      )

      assert has_element?(view, "#emotion-row-anger", "<1%")
    end

    test "does not reload trends when another patient is updated", %{
      conn: conn,
      professional: professional,
      patient: patient,
      other_patient: other_patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      save_trend(patient, "anger", 0.004)

      Phoenix.PubSub.broadcast(
        Alethea.PubSub,
        "patients:#{professional.id}",
        {:emotion_trends_updated, other_patient.id}
      )

      refute has_element?(view, "#emotion-row-anger")
    end

    defp save_trend(patient, label, score) do
      %Trend{}
      |> Trend.changeset(%{
        indicator_name: label,
        score: score,
        delta: 0.0,
        recorded_at: DateTime.utc_now() |> DateTime.truncate(:second),
        patient_id: patient.id
      })
      |> Repo.insert!()
    end
  end

  describe "Welcome message" do
    setup do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)
      :ok
    end

    test "saves a custom welcome message", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      view
      |> form("#welcome-message-form", %{welcome_message: "¡Hola! Bienvenido a tu espacio."})
      |> render_submit()

      assert render(view) =~ "Mensaje de bienvenida actualizado."
      assert render(view) =~ "¡Hola! Bienvenido a tu espacio."
    end
  end

  # Acceptance criteria for issue #160 — demo must look populated under
  # `use_mock_data: true` without external services.
  describe "Mock mode demo acceptance (#160)" do
    setup do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)
      :ok
    end

    test "triage strip is empty when no patients are critical", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard")

      refute html =~ "Alertas críticas"
      refute html =~ "pta-triage"
    end

    test "triage strip surfaces a chip once a crisis PubSub event arrives", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/dashboard")

      refute html =~ "Alertas críticas"

      send(view.pid, {:crisis_detected, %{patient_id: "p2", level: :high}})

      assert has_element?(view, "a.pta-chip--risk", "Maria Garcia")
    end

    test "primary mock patient renders populated briefing under mock mode", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/dashboard/patients/p1")

      # 1. Mock professional + linked patient — header reads "Lucca".
      assert html =~ "Lucca"
      assert has_element?(view, "#patient-header h1", "Lucca")

      # 2. Weekly summary with all four metric tiles filled (no dashes).
      assert has_element?(view, "#weekly-metric-anxiety", "62%")
      assert has_element?(view, "#weekly-metric-social", "41%")
      assert has_element?(view, "#weekly-metric-crisis", "1")
      assert has_element?(view, "#weekly-metric-sessions", "5")

      # 3. At least three journaling session summaries, in the Journaling tab.
      journaling_html = render_patch(view, ~p"/dashboard/patients/p1/journaling")

      summary_count =
        journaling_html |> String.split(~s|id="session-summary-|) |> length() |> Kernel.-(1)

      assert summary_count >= 3
      render_patch(view, ~p"/dashboard/patients/p1")

      # 4. At least three emotion-trend bars rendered (each gets a unique
      # id="emotion-row-<key>" so we count the opening `id="emotion-row-`).
      emotion_rows = html |> String.split(~s|id="emotion-row-|) |> length() |> Kernel.-(1)
      assert emotion_rows >= 3

      # 5. Daily emotion chart renders with the 7-day aria-labelled SVG.
      assert html =~ ~s|aria-label="Gráfico de emociones últimos 7 días"|

      # 6. Chat history panel populates after "Descifrar conversación"
      # in the Conversación tab.
      refute html =~ "CONTENIDO DESCIFRADO (MOCK)"

      render_patch(view, ~p"/dashboard/patients/p1/journaling")
      view |> element("#decrypt-chat-button") |> render_click()

      assert render(view) =~ "CONTENIDO DESCIFRADO (MOCK)"
    end
  end

  describe "chat history voice notes (real mode, telegram voice notes S2)" do
    test "labels a transcribed voice note with \"Nota de voz\" and leaves text unlabeled", %{
      conn: conn,
      professional: professional
    } do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional, %{alias: "Paciente voz"})

      {:ok, voice} =
        Alethea.Clinical.save_message(
          patient,
          "transcripción del audio",
          nil,
          "inbound",
          "spontaneous"
        )

      voice
      |> Alethea.Clinical.Message.media_type_changeset("voice")
      |> Repo.update!()

      {:ok, written} =
        Alethea.Clinical.save_message(patient, "mensaje escrito", nil, "inbound", "spontaneous")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")
      view |> element("#decrypt-chat-button") |> render_click()

      assert has_element?(view, "#journaling-message-#{voice.id}", "transcripción del audio")
      assert has_element?(view, "#journaling-message-#{voice.id}-voice", "Nota de voz")
      assert has_element?(view, "#journaling-message-#{written.id}", "mensaje escrito")
      refute has_element?(view, "#journaling-message-#{written.id}-voice")
      assert view |> render() |> String.split("Nota de voz") |> length() == 2
    end
  end

  describe "save_session_schedule (real mode, #102 reminder cancellation)" do
    test "cancels the pending reminder and shows the success flash", %{
      conn: conn,
      professional: professional
    } do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      {:ok, kek} = Accounts.load_professional_kek(professional)

      {:ok, patient} =
        Accounts.create_patient(
          %{
            "alias" => "alias-#{System.unique_integer([:positive])}",
            "professional_id" => professional.id
          },
          kek
        )

      {:ok, job} =
        %{
          "patient_id" => patient.id,
          "session_date" => "2099-01-10",
          "chat_id" => 555_666_777,
          "chat_id_hash" => String.duplicate("b", 64)
        }
        |> SessionReminderWorker.new(scheduled_at: DateTime.add(DateTime.utc_now(), 3, :day))
        |> Oban.insert()

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      view
      |> form("#schedule-form", %{day: "2", time: "18:00"})
      |> render_submit()

      assert render(view) =~ "Horario de sesión actualizado correctamente"
      assert Repo.get(Oban.Job, job.id).state == "cancelled"
    end
  end

  describe "Weekly Pre-Session Report (real mode)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      # Summaries are encrypted under the patient DEK, so the patient needs one.
      {:ok, kek} = Accounts.load_professional_kek(professional)

      {:ok, patient} =
        Accounts.create_patient(
          %{alias: "Paciente Real", professional_id: professional.id},
          kek
        )

      %{patient: patient}
    end

    test "renders the latest weekly summary", %{conn: conn, patient: patient} do
      period_start = DateTime.utc_now() |> DateTime.add(-9, :day) |> DateTime.truncate(:second)

      {:ok, _summary} =
        Alethea.Clinical.save_summary(%{
          period_start: period_start,
          period_end: DateTime.add(period_start, 7, :day),
          summary_text: "La semana estuvo marcada por una mejora del sueño.",
          status_level: "stable",
          type: "weekly",
          patient_id: patient.id
        })

      {:ok, _view, html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert html =~ "La semana estuvo marcada por una mejora del sueño."
      refute html =~ "Sin reportes semanales aún."
    end

    test "falls back to the empty state when there is no weekly summary", %{
      conn: conn,
      patient: patient
    } do
      {:ok, _view, html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert html =~ "Sin resumen semanal generado todavía."
    end

    test "renders the metric strip with the stored weekly scores", %{
      conn: conn,
      patient: patient
    } do
      save_weekly_summary(patient, %{
        status_level: "Alerta",
        anxiety_score: 0.62,
        social_score: 0.41,
        crisis_events: 1,
        session_count: 5
      })

      {:ok, view, html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert html =~ "Ansiedad"
      assert has_element?(view, "#weekly-metric-anxiety", "62%")
      assert has_element?(view, "#weekly-metric-social", "41%")
      assert has_element?(view, "#weekly-metric-crisis", "1")
      assert has_element?(view, "#weekly-metric-sessions", "5")
    end

    test "renders zero crisis events as a value, not as missing data", %{
      conn: conn,
      patient: patient
    } do
      save_weekly_summary(patient, %{crisis_events: 0, session_count: 3})

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#weekly-metric-crisis", "0")
    end

    test "renders a dash for the metrics the report did not fill", %{
      conn: conn,
      patient: patient
    } do
      save_weekly_summary(patient, %{session_count: 4})

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#weekly-metric-sessions", "4")
      assert has_element?(view, "#weekly-metric-anxiety", "—")
      assert has_element?(view, "#weekly-metric-social", "—")
      assert has_element?(view, "#weekly-metric-crisis", "—")
    end

    test "hides the whole strip when the report carries no metrics at all", %{
      conn: conn,
      patient: patient
    } do
      save_weekly_summary(patient, %{})

      {:ok, view, html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#weekly-metrics")
      assert html =~ "La semana estuvo marcada por una mejora del sueño."
    end

    test "does not surface the per-emotion range inside the weekly card", %{
      conn: conn,
      patient: patient
    } do
      save_weekly_summary(patient, %{
        session_count: 2,
        emotional_range: %{"joy" => 0.7, "sadness" => 0.1}
      })

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#weekly-pre-session-report", "Alegría")
    end

    test "tints the card by status level", %{conn: conn, patient: patient} do
      save_weekly_summary(patient, %{status_level: "Intervención Requerida", session_count: 6})

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#weekly-pre-session-report[data-status-tone=critical]")
      assert has_element?(view, "#weekly-status-badge", "Intervención Requerida")
    end

    test "falls back to a neutral tint for an unknown status level", %{
      conn: conn,
      patient: patient
    } do
      save_weekly_summary(patient, %{status_level: "whatever", session_count: 1})

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#weekly-pre-session-report[data-status-tone=neutral]")
    end

    defp save_weekly_summary(patient, attrs) do
      period_start = DateTime.utc_now() |> DateTime.add(-9, :day) |> DateTime.truncate(:second)

      defaults = %{
        period_start: period_start,
        period_end: DateTime.add(period_start, 7, :day),
        summary_text: "La semana estuvo marcada por una mejora del sueño.",
        status_level: "Estable",
        type: "weekly",
        patient_id: patient.id
      }

      {:ok, summary} = Alethea.Clinical.save_summary(Map.merge(defaults, attrs))
      summary
    end
  end

  describe "Generate weekly summary on demand (#288)" do
    setup [:set_mox_global, :verify_on_exit!]

    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      # Summaries are encrypted under the patient DEK, so the patient needs one.
      {:ok, kek} = Accounts.load_professional_kek(professional)

      {:ok, patient} =
        Accounts.create_patient(
          %{alias: "Paciente Real", professional_id: professional.id},
          kek
        )

      %{patient: patient}
    end

    test "renders a button to generate the weekly summary on demand", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#generate-weekly-summary-button", "Generar ahora")
    end

    test "clicking the button regenerates the summary asynchronously and shows a success flash",
         %{conn: conn, patient: patient} do
      test_pid = self()

      # The chain blocks until the test releases it. Without the gate, the
      # mocked chain returns instantly, so the async task can finish (and the
      # button return to idle) before the in-flight `disabled` assertion runs —
      # a race that made this test fail intermittently (GitHub #297).
      Alethea.AI.WeeklySummaryChainMock
      |> expect(:run, fn %{summaries: _summaries, trends: _trends} ->
        send(test_pid, {:chain_started, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end

        {:ok,
         %{
           summary_text: "Resumen recién generado bajo demanda.",
           status_level: "Estable",
           anxiety_score: 0.3,
           social_score: 0.5,
           emotional_range: %{},
           crisis_events: 0,
           session_count: 0
         }}
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      html = view |> element("#generate-weekly-summary-button") |> render_click()

      assert html =~ "Generando"
      assert_receive {:chain_started, chain_pid}
      assert has_element?(view, "#generate-weekly-summary-button[disabled]")

      send(chain_pid, :release)
      html = render_async(view)

      assert html =~ "Resumen semanal generado correctamente."
      assert html =~ "Resumen recién generado bajo demanda."
      refute has_element?(view, "#generate-weekly-summary-button[disabled]")
    end

    test "shows an error flash when the AI chain fails to produce a report", %{
      conn: conn,
      patient: patient
    } do
      Alethea.AI.WeeklySummaryChainMock
      |> expect(:run, fn %{summaries: _summaries, trends: _trends} -> {:error, :invalid_json} end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> element("#generate-weekly-summary-button") |> render_click()
      html = render_async(view)

      assert html =~ "No se pudo generar el resumen semanal."
    end

    test "keeps the last valid summary when the chain rejects a schema echo (#360)", %{
      conn: conn,
      patient: patient
    } do
      # Pre-existing valid weekly summary: the "last valid" state the UI must
      # preserve when the model echoes the embedded JSON schema.
      period_start = DateTime.utc_now() |> DateTime.add(-9, :day) |> DateTime.truncate(:second)

      {:ok, _summary} =
        Alethea.Clinical.save_summary(%{
          period_start: period_start,
          period_end: DateTime.add(period_start, 7, :day),
          summary_text: "Semana estable, sin episodios de crisis.",
          status_level: "Estable",
          type: "weekly",
          patient_id: patient.id
        })

      Alethea.AI.WeeklySummaryChainMock
      |> expect(:run, fn %{summaries: _summaries, trends: _trends} -> {:error, :schema_echo} end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> element("#generate-weekly-summary-button") |> render_click()
      html = render_async(view)

      # The failed generation is signaled...
      assert html =~ "No se pudo generar el resumen semanal."
      # ...the previous valid narrative survives...
      assert html =~ "Semana estable, sin episodios de crisis."
      # ...and no schema fragment or enum-derived critical status leaks into the DOM.
      refute html =~ "properties"
      refute html =~ "Intervención Requerida"
      refute has_element?(view, "#weekly-pre-session-report[data-status-tone=critical]")
    end

    test "shows a distinct error when the AI provider does not respond", %{
      conn: conn,
      patient: patient
    } do
      Alethea.AI.WeeklySummaryChainMock
      |> expect(:run, fn %{summaries: _summaries, trends: _trends} ->
        raise "timeout talking to Ollama"
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> element("#generate-weekly-summary-button") |> render_click()
      html = render_async(view)

      assert html =~ "El asistente de IA no respondió"
      refute html =~ "No se pudo generar el resumen semanal."
    end
  end

  describe "target behaviors (real mode)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional, %{alias: "Paciente con conductas"})
      other_patient = legacy_patient_fixture(professional, %{alias: "Paciente sin conductas"})

      %{patient: patient, other_patient: other_patient}
    end

    test "lists only the selected patient's behaviors with status summaries and exact review links",
         %{
           conn: conn,
           professional: professional,
           patient: patient,
           other_patient: other_patient
         } do
      {:ok, not_started} =
        ClinicalRecord.create_target_behavior(
          professional,
          patient.id,
          "Evita iniciar conversaciones en sesión"
        )

      {:ok, saved} =
        ClinicalRecord.create_target_behavior(
          professional,
          patient.id,
          "Interrumpe actividades ante consignas nuevas"
        )

      {:ok, deleted} =
        ClinicalRecord.create_target_behavior(
          professional,
          patient.id,
          "Se retira cuando aumenta la demanda"
        )

      {:ok, _other_behavior} =
        ClinicalRecord.create_target_behavior(
          professional,
          other_patient.id,
          "Conducta exclusiva de otro paciente"
        )

      {:ok, _saved_draft} =
        ClinicalRecord.upsert_functional_analysis_draft(
          professional,
          patient.id,
          saved.id,
          "Borrador guardado"
        )

      {:ok, deleted_draft} =
        ClinicalRecord.upsert_functional_analysis_draft(
          professional,
          patient.id,
          deleted.id,
          "Borrador que será eliminado"
        )

      {:ok, _tombstone} =
        Retention.legally_delete_record(
          {"functional_analysis_draft", deleted_draft.id},
          actor: professional,
          trigger: "manual"
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conductas")

      assert has_element?(view, "#target-behaviors-section", "Conductas objetivo")

      assert has_element?(
               view,
               "#target-behavior-#{not_started.id}",
               "Evita iniciar conversaciones en sesión"
             )

      assert has_element?(view, "#target-behavior-status-#{not_started.id}", "No iniciado")
      assert has_element?(view, "#target-behavior-status-#{saved.id}", "Guardado")
      assert has_element?(view, "#target-behavior-status-#{deleted.id}", "Eliminado legalmente")

      for behavior <- [not_started, saved, deleted] do
        assert has_element?(
                 view,
                 "#target-behavior-review-link-#{behavior.id}[href='/patients/#{patient.id}/target_behaviors/#{behavior.id}/review']",
                 "Revisar análisis funcional"
               )
      end

      refute has_element?(view, "#target-behaviors", "Conducta exclusiva de otro paciente")
    end

    test "offers target behavior creation inside the Conductas objetivo tab", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conductas")

      assert has_element?(
               view,
               "#target-behaviors-section #new-target-behavior-link[href='/patients/#{patient.id}/target_behaviors/new']",
               "Nueva conducta objetivo"
             )

      assert has_element?(
               view,
               "#patient-tabs #patient-tab-notas[href='/dashboard/patients/#{patient.id}/notas']"
             )

      assert has_element?(
               view,
               "#patient-tabs #patient-tab-triggers[href='/dashboard/patients/#{patient.id}/triggers']"
             )
    end

    test "resets the behavior stream when patient selection changes", %{
      conn: conn,
      professional: professional,
      patient: patient,
      other_patient: other_patient
    } do
      {:ok, behavior} =
        ClinicalRecord.create_target_behavior(
          professional,
          patient.id,
          "Conducta visible solo en el primer paciente"
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conductas")
      assert has_element?(view, "#target-behavior-#{behavior.id}")

      render_patch(view, ~p"/dashboard/patients/#{other_patient.id}/conductas")

      refute has_element?(view, "#target-behavior-#{behavior.id}")

      assert has_element?(
               view,
               "#target-behaviors-empty",
               "Las conductas objetivo aparecen cuando se crean desde el registro clínico"
             )
    end
  end

  describe "target behaviors (mock mode)" do
    setup do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)
      :ok
    end

    test "renders the explicit empty collection state", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1/conductas")

      assert has_element?(view, "#target-behaviors-section", "Conductas objetivo")
      assert has_element?(view, "#target-behaviors-empty")
      refute has_element?(view, "#target-behaviors > [id^='target-behavior-']")
    end
  end

  describe "Authorization" do
    test "restricts access to non-existent patients in real mode", %{conn: conn} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      assert {:error, {:live_redirect, %{to: "/dashboard", flash: %{"error" => msg}}}} =
               live(conn, ~p"/dashboard/patients/#{Ecto.UUID.generate()}")

      assert msg =~ "Paciente no encontrado"
    end
  end

  defp register_and_log_in_professional(%{conn: conn}) do
    {:ok, professional} =
      Accounts.create_professional(%{
        email: "test-#{System.unique_integer()}@alethea.com",
        password: "password1234",
        full_name: "Dr. Gregory House"
      })

    %{conn: log_in_professional(conn, professional), professional: professional}
  end

  defp log_in_professional(conn, professional) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:professional_id, professional.id)
  end

  describe "Telegram invite (real mode)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      # Foundation tenant bridged to the session professional via the
      # shared email (D1); a "test"-env BotConfig row so the web layer
      # can compose the deep link (D6); a legacy patient to invite.
      foundation_pro = professional_fixture(%{email: professional.email})
      patient = legacy_patient_fixture(professional)
      bot_config_fixture()

      %{foundation_pro: foundation_pro, patient: patient, bot_username: "fixture_bot"}
    end

    test "shows a not-connected indicator and an Invite button on the briefing body", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(view, "#tg-status-#{patient.id}", "Sin conectar")
      assert has_element?(view, "#tg-btn-#{patient.id}", "Invitar")
    end

    test "shows a disabled Connected button once the patient is bound", %{
      conn: conn,
      patient: patient,
      foundation_pro: foundation_pro
    } do
      {:ok, _fp} =
        FoundationPatient.create_patient(foundation_pro, %{
          alias: patient.alias,
          legacy_patient_id: patient.id,
          telegram_chat_id_hash: String.duplicate("a", 64)
        })

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      assert has_element?(view, "#tg-status-#{patient.id}", "Conectado")
      assert has_element?(view, "#tg-btn-#{patient.id}[disabled]", "Conectado")
      refute has_element?(view, "#tg-btn-#{patient.id}", "Regenerar")
    end

    test "Journaling shows 'Conectado' by the title and no Invitar button once bound", %{
      conn: conn,
      patient: patient,
      foundation_pro: foundation_pro
    } do
      {:ok, _fp} =
        FoundationPatient.create_patient(foundation_pro, %{
          alias: patient.alias,
          legacy_patient_id: patient.id,
          telegram_chat_id_hash: String.duplicate("a", 64)
        })

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      assert has_element?(view, "#journaling-head #tg-status-#{patient.id}", "Conectado")
      refute has_element?(view, "#journaling-head-actions #tg-btn-#{patient.id}")
    end

    test "R6 renders an inline invite panel with deep link, code and expiry", %{
      conn: conn,
      patient: patient,
      foundation_pro: foundation_pro
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      view |> element("#tg-btn-#{patient.id}") |> render_click()

      assert has_element?(view, "#telegram-invite-panel")
      refute has_element?(view, "dialog#telegram-invite-panel")

      # Deep link composed in the WEB layer from the test-env BotConfig
      # bot_username + the domain-minted token (D6)
      assert has_element?(
               view,
               ~s|#invite-deep-link[href^="https://t.me/fixture_bot?start="]|
             )

      # One bridged foundation row, alias mirrored (R1)
      fp =
        Repo.get_by(FoundationPatient,
          legacy_patient_id: patient.id,
          professional_id: foundation_pro.id
        )

      assert fp != nil
      assert fp.alias == patient.alias
      assert Repo.aggregate(FoundationPatient, :count, :id) == 1

      # The panel shows the very codes the domain minted, with a 10-min TTL
      six_digit = latest_code(fp.id, "six_digit")
      deep_link = latest_code(fp.id, "deep_link")

      assert has_element?(view, "#invite-six-digit", six_digit.code)

      assert has_element?(
               view,
               "#invite-deep-link",
               "https://t.me/fixture_bot?start=#{deep_link.code}"
             )

      ttl_seconds = DateTime.diff(six_digit.expires_at, DateTime.utc_now(), :second)
      assert ttl_seconds in 590..610

      assert has_element?(
               view,
               "#invite-expires-at",
               Calendar.strftime(six_digit.expires_at, "%H:%M")
             )

      # The app never delivers the invite (R6: no outbound send)
      refute_enqueued(worker: TelegramOutboundWorker)

      # The button adapts to Regenerate for the just-invited patient
      assert has_element?(view, "#tg-btn-#{patient.id}", "Regenerar")

      view |> element("#invite-regenerate") |> render_click()

      assert has_element?(view, "#telegram-invite-panel")
      assert has_element?(view, "#invite-deep-link")
      assert has_element?(view, "#invite-six-digit")
      assert Repo.aggregate(PatientAuthCode, :count, :id) == 4
    end

    test "R6 dismisses the panel without revoking the invite", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      view |> element("#tg-btn-#{patient.id}") |> render_click()
      assert has_element?(view, "#telegram-invite-panel")
      assert Repo.aggregate(PatientAuthCode, :count, :id) == 2

      view |> element("#invite-dismiss") |> render_click()

      refute has_element?(view, "#telegram-invite-panel")
      assert has_element?(view, "#tg-btn-#{patient.id}", "Regenerar")
      assert Repo.aggregate(PatientAuthCode, :count, :id) == 2
    end

    defp latest_code(patient_id, kind) do
      Repo.one(
        from(c in PatientAuthCode,
          where: c.patient_id == ^patient_id and c.kind == ^kind,
          order_by: [desc: c.inserted_at],
          limit: 1
        )
      )
    end
  end

  describe "Telegram invite lazy-provisions a foundation professional (real mode)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional)
      %{patient: patient}
    end

    test "provisions the bridge at invite time and renders the panel", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      bot_config_fixture()
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/journaling")

      view |> element("#tg-btn-#{patient.id}") |> render_click()

      assert has_element?(view, "#telegram-invite-panel")

      assert {:ok, foundation_pro} =
               Alethea.Foundation.Accounts.professional_by_email(professional.email)

      assert foundation_pro.legacy_professional_id == professional.id
      assert Repo.aggregate(FoundationPatient, :count, :id) == 1
      assert Repo.aggregate(PatientAuthCode, :count, :id) == 2
    end
  end

  describe "Telegram invite (mock mode)" do
    setup do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)
      :ok
    end

    test "shows not-connected status and renders the mock invite panel without DB writes", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1/journaling")

      # Mock statuses are always not-connected (non-UUID ids, no bridge)
      assert has_element?(view, "#tg-status-p1", "Sin conectar")
      assert has_element?(view, "#tg-btn-p1", "Invitar")

      view |> element("#tg-btn-p1") |> render_click()

      assert has_element?(view, "#telegram-invite-panel")
      assert has_element?(view, "#invite-patient-alias", "Lucca")
      assert has_element?(view, "#invite-six-digit", "123456")
      assert has_element?(view, "#invite-expires-at")

      refute_enqueued(worker: TelegramOutboundWorker)

      # Mock mode never touches the real invite path (D5): zero foundation rows
      assert Repo.aggregate(FoundationPatient, :count, :id) == 0
      assert Repo.aggregate(PatientAuthCode, :count, :id) == 0
    end

    test "renders the invite as an accessible inline disclosure and dismisses it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1/journaling")

      view |> element("#tg-btn-p1") |> render_click()

      assert has_element?(
               view,
               "section#telegram-invite-panel[role='region'][aria-live='polite']"
             )

      refute has_element?(view, "#telegram-invite-panel dialog")
      refute has_element?(view, "#telegram-invite-panel .modal-backdrop")
      assert has_element?(view, "#invite-dismiss")

      view |> element("#invite-dismiss") |> render_click()

      refute has_element?(view, "#telegram-invite-panel")
    end
  end

  # Issue #287 — Dashboard failures when saving the session schedule
  # (crash on empty/invalid input, stale week agenda) and bot message
  # updates (settings disclosure collapsing, no value re-render).
  describe "Issue #287 — session schedule and bot settings" do
    setup do
      Application.put_env(:alethea, :use_mock_data, true)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)
      :ok
    end

    test "flashes an error instead of crashing when the time is empty", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1/configuracion")

      view
      |> form("#schedule-form", %{day: "2", time: ""})
      |> render_submit()

      # The view survives the submit: render still answers with the flash.
      assert render(view) =~ "Horario inválido"
    end

    test "flashes an error for an out-of-range time", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/p1/configuracion")

      view
      |> form("#schedule-form", %{day: "2", time: "25:99"})
      |> render_submit()

      assert render(view) =~ "Horario inválido"
    end

    test "relocates the patient in the week agenda after saving", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      # Mock p1 (Lucca) starts on Monday (day 1).
      assert has_element?(view, ".ptc-week div.ptc-day:nth-of-type(1) a.ptc-slot", "Lucca")

      render_patch(view, ~p"/dashboard/patients/p1/configuracion")

      view
      |> form("#schedule-form", %{day: "3", time: "10:30"})
      |> render_submit()

      # Mock data lives in the LiveView process, so go back to "Mi semana"
      # within the same view to see the relocated slot.
      render_patch(view, ~p"/dashboard")

      assert has_element?(view, ".ptc-week div.ptc-day:nth-of-type(3) a.ptc-slot", "Lucca")
      refute has_element?(view, ".ptc-week div.ptc-day:nth-of-type(1) a.ptc-slot", "Lucca")
    end

    test "keeps bot settings open with feedback after saving messages", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      view |> element("#bot-settings-summary") |> render_click()

      assert has_element?(view, "#bot-settings[open]")

      view
      |> form("#welcome-message-form", %{welcome_message: "¡Hola %{name}! Este es tu espacio."})
      |> render_submit()

      assert render(view) =~ "Mensaje de bienvenida actualizado."
      assert has_element?(view, "#bot-settings[open]")

      view
      |> form("#crisis-message-form", %{crisis_message: "Estoy acá, no estás solo."})
      |> render_submit()

      assert render(view) =~ "Mensaje de contención actualizado."
      assert has_element?(view, "#bot-settings[open]")

      # The persisted message re-renders in the textarea.
      assert has_element?(view, "#crisis-message-form textarea", "Estoy acá, no estás solo.")
    end
  end

  describe "timezone management (Issue #439, S1, S3, S5)" do
    setup %{professional: professional} do
      Application.put_env(:alethea, :use_mock_data, false)
      on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

      patient = legacy_patient_fixture(professional, %{alias: "Paciente Zona Horaria"})
      %{patient: patient}
    end

    test "professional timezone form persists valid IANA timezone", %{
      conn: conn,
      professional: professional
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      view
      |> form("#professional-timezone-form", %{timezone: "America/Argentina/Buenos_Aires"})
      |> render_submit()

      assert render(view) =~ "Zona horaria del profesional actualizada."

      assert Accounts.get_professional!(professional.id).timezone ==
               "America/Argentina/Buenos_Aires"
    end

    test "professional timezone form rejects invalid timezone and preserves persisted value", %{
      conn: conn,
      professional: professional
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      view
      |> form("#professional-timezone-form", %{timezone: "Invalid/Zone"})
      |> render_submit()

      assert render(view) =~ "Zona horaria inválida."
      assert Accounts.get_professional!(professional.id).timezone == "Etc/UTC"
    end

    test "patient timezone form persists valid IANA timezone in real mode", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      assert has_element?(view, "#patient-timezone-form")

      view
      |> form("#patient-timezone-form", %{timezone: "Europe/Madrid"})
      |> render_submit()

      assert render(view) =~ "Zona horaria del paciente actualizada."
      assert Accounts.get_patient!(patient.id).timezone == "Europe/Madrid"
    end

    test "patient timezone form rejects invalid timezone and leaves state unchanged", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      view
      |> form("#patient-timezone-form", %{timezone: "Invalid/Zone"})
      |> render_submit()

      assert render(view) =~ "Zona horaria inválida."
      assert Accounts.get_patient!(patient.id).timezone == "Etc/UTC"
    end

    test "patient timezone update ignores client patient_id param and binds to socket owner", %{
      conn: conn,
      patient: patient,
      professional: _professional
    } do
      # Create another professional and patient
      {:ok, other_pro} =
        Accounts.create_professional(%{
          email: "other-pro-#{System.unique_integer([:positive])}@alethea.com",
          password: "supersecret12",
          full_name: "Dr. Other"
        })

      other_patient = legacy_patient_fixture(other_pro, %{alias: "Foreign Patient"})

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      # Maliciously attempt to pass other_patient.id in params
      view
      |> element("#patient-timezone-form")
      |> render_submit(%{
        "timezone" => "America/Sao_Paulo",
        "id" => other_patient.id,
        "patient_id" => other_patient.id
      })

      # Only selected_patient owned by socket professional is updated
      assert Accounts.get_patient!(patient.id).timezone == "America/Sao_Paulo"
      assert Accounts.get_patient!(other_patient.id).timezone == "Etc/UTC"
    end

    test "mock mode updates patient and professional timezone in memory without DB write", %{
      conn: conn
    } do
      Application.put_env(:alethea, :use_mock_data, true)

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      view
      |> form("#professional-timezone-form", %{timezone: "America/Bogota"})
      |> render_submit()

      assert render(view) =~ "Zona horaria del profesional actualizada."

      render_patch(view, ~p"/dashboard/patients/p1/configuracion")

      view
      |> form("#patient-timezone-form", %{timezone: "America/Lima"})
      |> render_submit()

      assert render(view) =~ "Zona horaria del paciente actualizada."
    end
  end
end
