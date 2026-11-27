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

  @tabs [
    {"resumen", "Resumen"},
    {"conversacion", "Conversación"},
    {"chat-clinico", "Chat clínico"},
    {"notas", "Notas clínicas"},
    {"sesiones", "Sesiones grabadas"},
    {"triggers", "Triggers"},
    {"conductas", "Conductas objetivo"},
    {"configuracion", "Configuración"}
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
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      assert has_element?(view, "#tab-resumen #weekly-pre-session-report")
      assert has_element?(view, ~s(#patient-tab-resumen[aria-current="page"]))
    end

    test "clicking a tab patches the URL without leaving the LiveView", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> element("#patient-tab-configuracion") |> render_click()

      assert_patch(view, ~p"/dashboard/patients/#{patient.id}/configuracion")
      assert has_element?(view, "#tab-configuracion")
      refute has_element?(view, "#tab-resumen")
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

    test "Sesiones grabadas and Triggers render their pages", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/sesiones")
      assert find_live_child(view, "embedded-sesiones-#{patient.id}")

      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/triggers")
      child = find_live_child(view, "embedded-triggers-#{patient.id}")
      refute has_element?(child, "#back-to-dashboard-link")
    end
  end

  describe "Conversación (S4, S5)" do
    test "a patient not connected to Telegram sees the invite above the chat", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conversacion")

      assert has_element?(view, "#conversation-invite #tg-btn-#{patient.id}", "Invitar")
      assert has_element?(view, "#conversation-locked #decrypt-chat-button")
    end

    test "decrypting with no messages says so and is audited", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/conversacion")

      view |> element("#decrypt-chat-button") |> render_click()

      assert has_element?(view, "#conversation-empty", "Todavía no hay mensajes.")
      refute has_element?(view, "#chat-history-panel")
      refute has_element?(view, "#conversation-locked")
      assert Repo.get_by(AuditLog, action: "CHAT_DECRYPT", resource_id: patient.id)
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

    test "archiving and reactivating flip the status and are audited", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}/configuracion")

      view |> element("#archive-patient-button") |> render_click()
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
    test "the dashboard shows the week, not a patient grid", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, "#my-week-agenda")
      refute has_element?(view, "#patient-search")
      refute has_element?(view, "#patient-view")
      _ = patient
    end

    test "the patient view hides the week and links back to it", %{conn: conn, patient: patient} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      refute has_element?(view, "#my-week-agenda")
      assert has_element?(view, ~s(a#back-to-week[href="/dashboard"]))
    end

    test "the switcher jumps to another patient", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      other = create_patient!(professional)
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      view |> form("#patient-switcher", %{"patient_id" => other.id}) |> render_change()

      assert_patch(view, ~p"/dashboard/patients/#{other.id}")
      assert view |> element("#patient-header h1") |> render() =~ other.alias
    end

    test "the switcher cannot open another professional's patient", %{
      conn: conn,
      patient: patient
    } do
      stranger = create_patient!(create_professional!())
      {:ok, view, _html} = live(conn, ~p"/dashboard/patients/#{patient.id}")

      render_hook(view, "switch_patient", %{"patient_id" => stranger.id})

      assert_patch(view, ~p"/dashboard")
      refute render(view) =~ stranger.alias
    end
  end

  defp register_and_log_in_professional(%{conn: conn}) do
    professional = create_professional!()

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:professional_id, professional.id)

    %{conn: conn, professional: professional}
  end
end
