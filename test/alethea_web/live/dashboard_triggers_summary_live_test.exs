defmodule AletheaWeb.DashboardTriggersSummaryLiveTest do
  use AletheaWeb.ConnCase, async: false
  use Oban.Testing, repo: Alethea.Repo

  import Phoenix.LiveViewTest

  alias Alethea.Accounts
  alias Alethea.Clinical
  alias Alethea.Encryption.PatientVault
  alias Alethea.Repo
  alias Alethea.Triggers
  alias Alethea.Triggers.Trigger

  setup [:register_and_log_in_professional]

  setup %{professional: professional} do
    Application.put_env(:alethea, :use_mock_data, false)
    on_exit(fn -> Application.put_env(:alethea, :use_mock_data, false) end)

    {:ok, kek} = Accounts.load_professional_kek(professional)
    patient_int = System.unique_integer([:positive])

    {:ok, patient} =
      Accounts.create_patient(
        %{
          "alias" => "Paciente Dashboard #{patient_int}",
          "professional_id" => professional.id,
          "timezone" => "America/Santiago"
        },
        kek
      )

    %{patient: patient, kek: kek}
  end

  defp register_and_log_in_professional(%{conn: conn}) do
    {:ok, professional} =
      Accounts.create_professional(%{
        email: "pro-dash-#{System.unique_integer([:positive])}@test.local",
        password: "supersecret123",
        full_name: "Dr. Dashboard"
      })

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:professional_id, professional.id)

    %{conn: conn, professional: professional}
  end

  defp create_patient_for_pro(professional, kek, name) do
    {:ok, patient} =
      Accounts.create_patient(
        %{
          "alias" => name,
          "professional_id" => professional.id,
          "timezone" => "America/Santiago"
        },
        kek
      )

    patient
  end

  defp create_trigger!(professional, patient, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    future = DateTime.add(now, 3600, :second)

    {:ok, dek} = Clinical.patient_dek(patient, "test")
    {:ok, enc_inst} = PatientVault.encrypt("Instrucción", dek)
    {:ok, enc_draft} = PatientVault.encrypt("Borrador", dek)

    enc_approved =
      if Map.get(attrs, :approved, true) do
        {:ok, enc} = PatientVault.encrypt("Aprobado", dek)
        enc
      else
        nil
      end

    params = %{
      patient_id: patient.id,
      professional_id: professional.id,
      instruction: enc_inst,
      draft_message: enc_draft,
      approved_text: enc_approved,
      scheduled_at: Map.get(attrs, :scheduled_at, future),
      timezone: patient.timezone || "America/Santiago",
      status: Map.get(attrs, :status, "active"),
      schedule_type: Map.get(attrs, :schedule_type, "once"),
      approval_revision: Map.get(attrs, :approval_revision, 1)
    }

    %Trigger{}
    |> Trigger.changeset(params)
    |> Repo.insert!()
  end

  defp triggers_tab(conn, patient) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/triggers")
    {view, find_live_child(view, "embedded-triggers-#{patient.id}")}
  end

  describe "Trigger counters inside the Triggers tab (redesign S10)" do
    test "renders zero counters and empty columns for a patient with no triggers", %{
      conn: conn,
      patient: patient
    } do
      {view, tab} = triggers_tab(conn, patient)

      refute has_element?(view, "#triggers-summary-card")
      assert has_element?(tab, "#triggers-counters")
      assert has_element?(tab, "#trigger-metric-active", "0")
      assert has_element?(tab, "#trigger-metric-inactive", "0")
      assert has_element?(tab, "#trigger-metric-fired", "0")
      assert has_element?(tab, "#active-triggers-empty")
      assert has_element?(tab, "#reactive-triggers-empty")
      refute has_element?(tab, "#trigger-metric-needs-approval")
      refute render(tab) =~ "Por aprobar"
    end

    test "the counters live in the Triggers tab, not in Resumen", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")
      refute has_element?(view, "#triggers-counters")
      refute has_element?(view, "#triggers-summary-card")

      render_patch(view, ~p"/dashboard/patients/#{patient.id}/triggers")

      tab = find_live_child(view, "embedded-triggers-#{patient.id}")
      assert has_element?(tab, "#triggers-counters")
      refute has_element?(view, "#triggers-card-manage-link")
    end

    test "entering the Triggers tab recounts", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      create_trigger!(professional, patient, %{status: "active", approved: true})
      render_patch(view, ~p"/dashboard/patients/#{patient.id}/triggers")

      tab = find_live_child(view, "embedded-triggers-#{patient.id}")
      assert has_element?(tab, "#trigger-metric-active", "1")
      assert has_element?(tab, "#active-triggers-total", "1 en total")
    end

    test "counts by status and kind, a message-less trigger counting as inactive", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      create_trigger!(professional, patient, %{status: "active", approved: true})
      create_trigger!(professional, patient, %{status: "active", approved: false})
      create_trigger!(professional, patient, %{status: "inactive", approved: true})
      create_trigger!(professional, patient, %{status: "fired", approved: true})

      {:ok, _reactive} =
        Triggers.create_and_approve_reactive_trigger(professional, patient.id, %{
          "condition" => "Habla de su padre",
          "instruction" => "Retomar",
          "approved_text" => "Texto reactivo"
        })

      {_view, tab} = triggers_tab(conn, patient)

      assert has_element?(tab, "#trigger-metric-active", "2")
      assert has_element?(tab, "#trigger-metric-inactive", "2")
      assert has_element?(tab, "#trigger-metric-fired", "1")
      assert has_element?(tab, "#active-triggers-total", "4 en total")
      assert has_element?(tab, "#reactive-triggers-total", "1 en total")
      refute render(tab) =~ "aprobación"
    end

    test "archived triggers are not counted", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      kept = create_trigger!(professional, patient, %{status: "active"})
      archived = create_trigger!(professional, patient, %{status: "inactive"})
      {:ok, _} = Triggers.archive_trigger(professional, patient.id, archived.id)

      {_view, tab} = triggers_tab(conn, patient)

      assert has_element?(tab, "#trigger-metric-active", "1")
      assert has_element?(tab, "#trigger-metric-inactive", "0")
      assert has_element?(tab, "#active-triggers-total", "1 en total")
      assert has_element?(tab, "#active-trigger-#{kept.id}")
    end

    test "counters follow actions taken in the tab", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      trigger = create_trigger!(professional, patient, %{status: "active"})
      {_view, tab} = triggers_tab(conn, patient)

      assert has_element?(tab, "#trigger-metric-active", "1")

      tab |> element("#deactivate-trigger-button-#{trigger.id}") |> render_click()

      assert has_element?(tab, "#trigger-metric-active", "0")
      assert has_element?(tab, "#trigger-metric-inactive", "1")

      tab |> element("#archive-trigger-button-#{trigger.id}") |> render_click()

      assert has_element?(tab, "#trigger-metric-inactive", "0")
      assert has_element?(tab, "#active-triggers-total", "0 en total")
    end

    test "refreshes counts and prevents leakage when selecting another patient", %{
      conn: conn,
      professional: professional,
      patient: patient1,
      kek: kek
    } do
      patient2 = create_patient_for_pro(professional, kek, "Paciente Segundo")

      create_trigger!(professional, patient1, %{status: "active"})
      create_trigger!(professional, patient1, %{status: "inactive"})

      {view, tab} = triggers_tab(conn, patient1)

      assert has_element?(tab, "#trigger-metric-active", "1")
      assert has_element?(tab, "#trigger-metric-inactive", "1")
      assert has_element?(tab, "#active-triggers-total", "2 en total")

      render_patch(view, ~p"/dashboard/patients/#{patient2.id}/triggers")

      tab2 = find_live_child(view, "embedded-triggers-#{patient2.id}")
      assert has_element?(tab2, "#active-triggers-empty")
      assert has_element?(tab2, "#trigger-metric-active", "0")
      assert has_element?(tab2, "#trigger-metric-inactive", "0")
      assert has_element?(tab2, "#active-triggers-total", "0 en total")
    end

    test "refreshes counts when returning to the tab after trigger changes", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      {_view, tab} = triggers_tab(conn, patient)
      assert has_element?(tab, "#trigger-metric-active", "0")

      trigger = create_trigger!(professional, patient, %{status: "active"})

      {_view, tab} = triggers_tab(conn, patient)
      assert has_element?(tab, "#trigger-metric-active", "1")
      refute has_element?(tab, "#active-triggers-empty")

      Triggers.deactivate_trigger(professional, patient.id, trigger.id)

      {_view, tab} = triggers_tab(conn, patient)
      assert has_element?(tab, "#trigger-metric-active", "0")
      assert has_element?(tab, "#trigger-metric-inactive", "1")
    end

    test "enforces ownership: foreign patient triggers are not accessible", %{
      conn: conn
    } do
      {:ok, other_pro} =
        Accounts.create_professional(%{
          email: "foreign-pro-#{System.unique_integer([:positive])}@test.local",
          password: "supersecret123",
          full_name: "Dr. Foreign"
        })

      {:ok, other_kek} = Accounts.load_professional_kek(other_pro)

      foreign_patient =
        create_patient_for_pro(other_pro, other_kek, "Paciente Foráneo")

      create_trigger!(other_pro, foreign_patient, %{status: "active"})

      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               live(conn, ~p"/dashboard/patients/#{foreign_patient.id}/triggers")
    end
  end
end
