defmodule AletheaWeb.TriggersLive.ModalTest do
  @moduledoc """
  Redesigned Triggers tab (odd/tasks/app-redesign.md S10, S11): a single
  "Nuevo trigger" button opens a two-step modal (fields, then the exact
  message) used for creating and for editing; no approval state is shown.
  """

  use AletheaWeb.ConnCase, async: false
  use Oban.Testing, repo: Alethea.Repo

  import Mox
  import Phoenix.LiveViewTest
  import Alethea.RagFixtures

  alias Alethea.Accounts
  alias Alethea.AI.TriggerPreviewChainMock
  alias Alethea.Repo
  alias Alethea.Triggers
  alias Alethea.Triggers.Trigger
  alias AletheaJobs.ActiveTriggerWorker

  @draft "Hola. ¿Pudiste repasar lo que querés decirle a tu papá?"

  setup :verify_on_exit!

  setup %{conn: conn} do
    Repo.delete_all(Oban.Job)

    original = Application.get_env(:alethea, :trigger_preview_chain)
    Application.put_env(:alethea, :trigger_preview_chain, TriggerPreviewChainMock)

    on_exit(fn ->
      if original,
        do: Application.put_env(:alethea, :trigger_preview_chain, original),
        else: Application.delete_env(:alethea, :trigger_preview_chain)
    end)

    professional = create_professional!()
    {:ok, kek} = Accounts.load_professional_kek(professional)

    {:ok, patient} =
      Accounts.create_patient(
        %{
          "alias" => "Martín #{System.unique_integer([:positive])}",
          "professional_id" => professional.id,
          "timezone" => "America/Santiago"
        },
        kek
      )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:professional_id, professional.id)

    %{conn: conn, professional: professional, patient: patient}
  end

  defp active_trigger!(professional, patient, opts \\ []) do
    {:ok, trigger} =
      Triggers.create_and_approve_trigger(professional, patient.id, %{
        instruction: Keyword.get(opts, :instruction, "Instrucción original"),
        approved_text: Keyword.get(opts, :approved_text, "Mensaje original"),
        date: Date.utc_today() |> Date.add(3),
        time: ~T[11:00:00]
      })

    trigger
  end

  describe "page layout (S10)" do
    test "shows the heading, one Nuevo trigger button, counters and two columns", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      active_trigger!(professional, patient)

      {:ok, view, html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      assert has_element?(view, "#triggers-page h2", "Triggers")

      assert html =~
               "Mensajes que Alethea envía por vos: programados en un horario o reactivos a lo que escribe tu paciente. Al crearlo ves el mensaje exacto que va a recibir."

      assert has_element?(view, "#new-trigger-button", "Nuevo trigger")
      refute has_element?(view, "#triggers-tabs")
      assert has_element?(view, "#trigger-metric-active", "1")
      assert has_element?(view, "#trigger-metric-inactive", "0")
      assert has_element?(view, "#trigger-metric-fired", "0")
      refute html =~ "Por aprobar"

      assert has_element?(view, "#active-triggers-column h3", "Triggers activos")
      assert has_element?(view, "#active-triggers-total", "1 en total")
      assert has_element?(view, "#reactive-triggers-column h3", "Triggers reactivos")
      assert has_element?(view, "#reactive-triggers-total", "0 en total")
      assert has_element?(view, "#trigger-firings-section h3", "Historial de envíos")
    end
  end

  describe "creation modal (S11)" do
    test "Nuevo trigger opens the modal on step 1 with the type switch", %{
      conn: conn,
      patient: patient
    } do
      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      refute has_element?(view, "#trigger-modal")

      view |> element("#new-trigger-button") |> render_click()

      assert has_element?(view, "#trigger-modal[role='dialog']")
      assert has_element?(view, "#trigger-modal-title", "Nuevo trigger")
      assert has_element?(view, "#trigger-modal", "Para #{patient.alias}.")
      assert has_element?(view, "#trigger-kind-active", "Activo · por horario")
      assert has_element?(view, "#trigger-kind-reactive", "Reactivo · por lo que escribe")
      assert has_element?(view, "#trigger-form")

      view |> element("#trigger-kind-reactive") |> render_click()
      assert has_element?(view, "#reactive-trigger-form")
      refute has_element?(view, "#trigger-form")

      view |> element("#cancel-trigger-modal-button") |> render_click()
      refute has_element?(view, "#trigger-modal")
    end

    test "Ver mensaje moves to step 2 with the draft; back keeps the fields", %{
      conn: conn,
      patient: patient
    } do
      expect(TriggerPreviewChainMock, :run, fn %{instruction: "Recordarle el almuerzo"} ->
        {:ok, %{draft: @draft}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      view |> element("#new-trigger-button") |> render_click()

      date = Date.utc_today() |> Date.add(2) |> Date.to_iso8601()

      view
      |> form("#trigger-form", %{
        "trigger" => %{
          "instruction" => "Recordarle el almuerzo",
          "date" => date,
          "time" => "11:00"
        }
      })
      |> render_submit()

      assert has_element?(view, "#trigger-modal-title", "Este es el mensaje")

      assert has_element?(
               view,
               "#trigger-modal",
               "Así lo va a recibir #{patient.alias} por Telegram."
             )

      assert has_element?(view, "#trigger-preview-draft", @draft)
      assert has_element?(view, "#trigger-preview-kind", "Activo · por horario")
      assert has_element?(view, "#trigger-preview-when", "Una sola vez")
      assert has_element?(view, "#trigger-preview-instruction", "Recordarle el almuerzo")
      assert has_element?(view, "#create-trigger-button", "Crear trigger")
      refute has_element?(view, "#trigger-form")

      view |> element("#trigger-preview-back", "Cambiar la instrucción") |> render_click()

      assert has_element?(view, "#trigger-form")
      assert has_element?(view, "#trigger-instruction-input", "Recordarle el almuerzo")
      assert has_element?(view, "#trigger-time-input[value='11:00']")
    end

    test "Crear trigger persists an active trigger with its approved message", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      expect(TriggerPreviewChainMock, :run, fn _ -> {:ok, %{draft: @draft}} end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      view |> element("#new-trigger-button") |> render_click()

      date = Date.utc_today() |> Date.add(2) |> Date.to_iso8601()

      view
      |> form("#trigger-form", %{
        "trigger" => %{
          "instruction" => "Recordarle el almuerzo",
          "date" => date,
          "time" => "11:00"
        }
      })
      |> render_submit()

      view |> element("#create-trigger-button") |> render_click()

      assert [%Trigger{kind: "active", status: "active"} = trigger] = Repo.all(Trigger)
      {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert loaded.decrypted_approved_text == @draft
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

      refute has_element?(view, "#trigger-modal")
      assert has_element?(view, "#active-trigger-#{trigger.id}", @draft)
      assert has_element?(view, "#trigger-metric-active", "1")
    end
  end

  describe "editing (S11)" do
    test "edit goes through the preview and saves instruction and message together", %{
      conn: conn,
      professional: professional,
      patient: patient
    } do
      trigger = active_trigger!(professional, patient)

      expect(TriggerPreviewChainMock, :run, fn %{instruction: "Instrucción nueva"} ->
        {:ok, %{draft: "Mensaje nuevo"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      view |> element("#edit-trigger-button-#{trigger.id}") |> render_click()

      assert has_element?(view, "#trigger-modal-title", "Editar trigger")
      refute has_element?(view, "#trigger-kind-reactive")
      assert has_element?(view, "#trigger-instruction-input", "Instrucción original")

      view
      |> form("#trigger-form", %{"trigger" => %{"instruction" => "Instrucción nueva"}})
      |> render_submit()

      # Nothing is persisted until the professional saves the shown message.
      {:ok, untouched} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert untouched.decrypted_instruction == "Instrucción original"
      assert untouched.decrypted_approved_text == "Mensaje original"

      assert has_element?(view, "#trigger-preview-draft", "Mensaje nuevo")
      view |> element("#create-trigger-button", "Guardar cambios") |> render_click()

      {:ok, saved} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert saved.decrypted_instruction == "Instrucción nueva"
      assert saved.decrypted_approved_text == "Mensaje nuevo"
      assert saved.status == "active"
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

      refute has_element?(view, "#trigger-modal")
      assert has_element?(view, "#active-trigger-#{trigger.id}", "Mensaje nuevo")
    end

    test "a legacy trigger without approved message renders as inactive with Editar, never as approval",
         %{conn: conn, professional: professional, patient: patient} do
      trigger = active_trigger!(professional, patient)

      {:ok, _} =
        Triggers.update_trigger_instruction(professional, patient.id, trigger.id, "Pendiente")

      {:ok, view, html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      refute html =~ "aprobación"
      refute html =~ "Por aprobar"
      assert has_element?(view, "#trigger-status-badge-#{trigger.id}", "Inactivo")
      assert has_element?(view, "#edit-trigger-button-#{trigger.id}")
      refute has_element?(view, "#activate-trigger-button-#{trigger.id}")
      refute has_element?(view, "#deactivate-trigger-button-#{trigger.id}")
      assert has_element?(view, "#trigger-metric-inactive", "1")
      assert has_element?(view, "#trigger-metric-active", "0")

      expect(TriggerPreviewChainMock, :run, fn %{instruction: "Pendiente"} ->
        {:ok, %{draft: "Mensaje recuperado"}}
      end)

      view |> element("#edit-trigger-button-#{trigger.id}") |> render_click()
      view |> form("#trigger-form") |> render_submit()
      view |> element("#create-trigger-button") |> render_click()

      {:ok, saved} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert saved.decrypted_approved_text == "Mensaje recuperado"
    end
  end
end
