defmodule AletheaWeb.TriggersManagementLiveTest do
  use AletheaWeb.ConnCase, async: false
  use Oban.Testing, repo: Alethea.Repo

  import Mox
  import Phoenix.LiveViewTest
  import Ecto.Query, only: [from: 2]
  import Alethea.RagFixtures

  alias Alethea.Accounts
  alias Alethea.Repo
  alias Alethea.Triggers
  alias Alethea.Triggers.Trigger
  alias AletheaJobs.ActiveTriggerWorker

  setup :verify_on_exit!
  setup [:register_and_log_in_professional]

  setup %{professional: professional} do
    Repo.delete_all(Oban.Job)

    {:ok, kek} = Accounts.load_professional_kek(professional)
    patient_int = System.unique_integer([:positive])

    {:ok, patient} =
      Accounts.create_patient(
        %{
          "alias" => "Paciente Mgmt #{patient_int}",
          "professional_id" => professional.id,
          "timezone" => "America/Santiago"
        },
        kek
      )

    %{patient: patient, kek: kek}
  end

  defp register_and_log_in_professional(%{conn: conn}) do
    professional = create_professional!()
    %{conn: log_in_professional(conn, professional), professional: professional}
  end

  defp log_in_professional(conn, professional) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:professional_id, professional.id)
  end

  defp create_foreign_patient do
    {:ok, other_pro} =
      Accounts.create_professional(%{
        email: "foreign-pro-#{System.unique_integer([:positive])}@test.local",
        password: "supersecret123",
        full_name: "Dra. Otra"
      })

    {:ok, kek} = Accounts.load_professional_kek(other_pro)

    {:ok, patient} =
      Accounts.create_patient(
        %{
          "alias" => "Paciente Foráneo",
          "professional_id" => other_pro.id,
          "timezone" => "America/Santiago"
        },
        kek
      )

    %{patient: patient, professional: other_pro}
  end

  defp create_test_trigger(professional, patient, opts \\ []) do
    future_date = Keyword.get(opts, :date, Date.utc_today() |> Date.add(3))
    time = Keyword.get(opts, :time, ~T[14:00:00])
    inst = Keyword.get(opts, :instruction, "Instrucción base de prueba")
    app_text = Keyword.get(opts, :approved_text, "Texto base aprobado")

    {:ok, trigger} =
      Triggers.create_and_approve_trigger(professional, patient.id, %{
        instruction: inst,
        approved_text: app_text,
        date: future_date,
        time: time
      })

    trigger
  end

  describe "trigger activation and deactivation (S1, S5, S6)" do
    test "professional can deactivate an active trigger (S1)", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)
      assert trigger.status == "active"
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      assert has_element?(view, "#trigger-status-badge-#{trigger.id}", "Activo")
      assert has_element?(view, "#deactivate-trigger-button-#{trigger.id}")
      refute has_element?(view, "#activate-trigger-button-#{trigger.id}")

      # Deactivate trigger
      view
      |> element("#deactivate-trigger-button-#{trigger.id}")
      |> render_click()

      # Assert DB status is inactive and Oban job was pruned
      updated = Repo.get!(Trigger, trigger.id)
      assert updated.status == "inactive"
      refute_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

      # Assert UI updated
      assert has_element?(view, "#trigger-status-badge-#{trigger.id}", "Inactivo")
      assert has_element?(view, "#activate-trigger-button-#{trigger.id}")
      refute has_element?(view, "#deactivate-trigger-button-#{trigger.id}")
    end

    test "professional can reactivate an inactive trigger (S1, S6)", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)
      {:ok, inactive_trigger} = Triggers.deactivate_trigger(professional, patient.id, trigger.id)
      assert inactive_trigger.status == "inactive"
      Repo.delete_all(Oban.Job)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      assert has_element?(view, "#trigger-status-badge-#{trigger.id}", "Inactivo")
      assert has_element?(view, "#activate-trigger-button-#{trigger.id}")

      # Reactivate trigger
      view
      |> element("#activate-trigger-button-#{trigger.id}")
      |> render_click()

      # Assert DB status is active and Oban job is enqueued
      reactivated = Repo.get!(Trigger, trigger.id)
      assert reactivated.status == "active"
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

      # Assert UI reflects active state
      assert has_element?(view, "#trigger-status-badge-#{trigger.id}", "Activo")
      assert has_element?(view, "#deactivate-trigger-button-#{trigger.id}")
    end

    test "reactivating an expired one-shot trigger returns actionable error and stays inactive (S6)",
         %{
           conn: conn,
           patient: patient,
           professional: professional
         } do
      trigger = create_test_trigger(professional, patient)

      # Deactivate and artificially move scheduled_at into the past
      {:ok, _} = Triggers.deactivate_trigger(professional, patient.id, trigger.id)

      past_dt =
        DateTime.utc_now()
        |> DateTime.add(-2, :day)
        |> DateTime.truncate(:second)

      trigger
      |> Ecto.Changeset.change(%{scheduled_at: past_dt})
      |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      # Attempt activation
      html =
        view
        |> element("#activate-trigger-button-#{trigger.id}")
        |> render_click()

      # Shows actionable error
      assert html =~ "El horario programado ya venció"

      # Status in DB remains inactive
      assert Repo.get!(Trigger, trigger.id).status == "inactive"
    end

    test "a trigger without approved message cannot be reactivated (S2)", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      # Update instruction so approved_text is cleared to nil
      {:ok, updated} =
        Triggers.update_trigger_instruction(
          professional,
          patient.id,
          trigger.id,
          "Nueva instruccion no aprobada"
        )

      assert is_nil(updated.approved_text)
      {:ok, _} = Triggers.deactivate_trigger(professional, patient.id, trigger.id)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      # A trigger without message offers Editar instead of Activar
      refute has_element?(view, "#activate-trigger-button-#{trigger.id}")
      assert has_element?(view, "#edit-trigger-button-#{trigger.id}")

      # A crafted activation is still refused by the context
      html = render_click(view, "activate_trigger", %{"id" => trigger.id})

      assert html =~ "No se puede activar un trigger sin mensaje aprobado"
      assert Repo.get!(Trigger, trigger.id).status == "inactive"
    end
  end

  describe "instruction edit through the two-step modal (S2, S3, S5; redesign S11)" do
    defp open_edit_and_preview(view, trigger, instruction) do
      view |> element("#edit-trigger-button-#{trigger.id}") |> render_click()

      view
      |> form("#trigger-form", %{"trigger" => %{"instruction" => instruction}})
      |> render_submit()
    end

    test "a failed preview while editing leaves the trigger and its schedule untouched (S2)",
         %{conn: conn, patient: patient, professional: professional} do
      trigger = create_test_trigger(professional, patient)

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)
      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn _ -> {:error, :llm_unavailable} end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      html = open_edit_and_preview(view, trigger, "Nueva instrucción clínica modificada")

      assert html =~ "No se pudo generar la vista previa"
      refute html =~ "aprobación"
      assert has_element?(view, "#trigger-form")

      reloaded = Repo.get!(Trigger, trigger.id)
      refute is_nil(reloaded.approved_text)
      assert reloaded.approval_revision == 1
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})
    end

    test "full regeneration of the message and save flow (S2, S3)", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)

      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn %{instruction: inst} ->
        assert inst == "Instrucción terapéutica actualizada"
        {:ok, %{draft: "Hola! Este es el nuevo mensaje regenerado."}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      open_edit_and_preview(view, trigger, "Instrucción terapéutica actualizada")

      assert has_element?(
               view,
               "#trigger-preview-draft",
               "Hola! Este es el nuevo mensaje regenerado."
             )

      # Nothing is persisted while the professional reads the message
      in_flight = Repo.get!(Trigger, trigger.id)
      refute is_nil(in_flight.approved_text)
      assert in_flight.approval_revision == 1

      view |> element("#create-trigger-button", "Guardar cambios") |> render_click()

      assert render(view) =~ "Trigger actualizado exitosamente."
      refute has_element?(view, "#trigger-modal")

      {:ok, final_trigger} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert final_trigger.approval_revision == 2
      assert final_trigger.status == "active"
      assert final_trigger.decrypted_instruction == "Instrucción terapéutica actualizada"
      assert final_trigger.decrypted_approved_text == "Hola! Este es el nuevo mensaje regenerado."
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})
    end

    test "an unchanged instruction saves the shown message and still advances the revision (S2)",
         %{
           conn: conn,
           patient: patient,
           professional: professional
         } do
      trigger =
        create_test_trigger(professional, patient,
          instruction: "Instruccion original idéntica",
          approved_text: "Mensaje original intacto"
        )

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)

      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn _ ->
        {:ok, %{draft: "Mensaje nuevo generado"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      open_edit_and_preview(view, trigger, "Instruccion original idéntica")

      persisted = Repo.get!(Trigger, trigger.id)
      assert persisted.approval_revision == 1
      refute is_nil(persisted.approved_text)

      view |> element("#create-trigger-button") |> render_click()

      # A new message is a new revision even with the same instruction, so a
      # second editor holding revision 1 is rejected as stale and queued
      # deliveries of the previous message are no longer sent.
      {:ok, saved} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert saved.approval_revision == 2
      assert saved.decrypted_approved_text == "Mensaje nuevo generado"
    end

    test "concurrent edit triggers stale revision error and requires new preview (S2, S5)", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)

      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn _ ->
        {:ok, %{draft: "Draft antes de concurrencia"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      open_edit_and_preview(view, trigger, "Instrucción que va a ser adelantada")

      assert has_element?(view, "#trigger-preview-draft")

      # Simulate concurrent edit bumping approval_revision in DB
      trigger
      |> Ecto.Changeset.change(%{approval_revision: 99})
      |> Repo.update!()

      html = view |> element("#create-trigger-button") |> render_click()

      assert html =~ "modificado concurrentemente"
      refute has_element?(view, "#trigger-preview-draft")
      assert has_element?(view, "#trigger-form")

      {:ok, unchanged} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert unchanged.decrypted_instruction == "Instrucción base de prueba"
    end

    test "forged client params during the save event are ignored in favor of server snapshot", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      view |> element("#edit-trigger-button-#{trigger.id}") |> render_click()

      html =
        render_click(view, "save_trigger_edit", %{
          "id" => trigger.id,
          "approved_text" => "FORGED INJECTED CONTENT",
          "expected_revision" => 1
        })

      assert html =~ "Debes generar una vista previa antes de aprobar"

      persisted = Repo.get!(Trigger, trigger.id)
      assert persisted.approval_revision == 1
      {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert loaded.decrypted_approved_text == "Texto base aprobado"
    end

    test "editing an inactive trigger keeps it inactive until therapist activates (S1)",
         %{
           conn: conn,
           patient: patient,
           professional: professional
         } do
      trigger = create_test_trigger(professional, patient)
      {:ok, _} = Triggers.deactivate_trigger(professional, patient.id, trigger.id)
      assert Repo.get!(Trigger, trigger.id).status == "inactive"

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)

      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn _ ->
        {:ok, %{draft: "Nuevo mensaje para trigger inactivo"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      open_edit_and_preview(view, trigger, "Nueva instrucción para inactivo")
      view |> element("#create-trigger-button") |> render_click()

      saved = Repo.get!(Trigger, trigger.id)
      assert saved.status == "inactive"
      refute is_nil(saved.approved_text)
      refute_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

      assert has_element?(view, "#trigger-status-badge-#{trigger.id}", "Inactivo")
      assert has_element?(view, "#activate-trigger-button-#{trigger.id}")

      view |> element("#activate-trigger-button-#{trigger.id}") |> render_click()
      assert Repo.get!(Trigger, trigger.id).status == "active"
      assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})
    end

    test "changing the instruction after the preview discards it", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)

      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn _ ->
        {:ok, %{draft: "Draft inicial"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      open_edit_and_preview(view, trigger, "Instruccion inicial")
      assert has_element?(view, "#trigger-preview-draft")

      view |> element("#trigger-preview-back") |> render_click()
      assert has_element?(view, "#trigger-instruction-input", "Instruccion inicial")

      view
      |> form("#trigger-form", %{
        "trigger" => %{"instruction" => "Instruccion cambiada tras preview"}
      })
      |> render_change()

      html = render_click(view, "save_trigger_edit", %{})
      assert html =~ "Debes generar una vista previa antes de aprobar"
      assert Repo.get!(Trigger, trigger.id).approval_revision == 1
    end

    test "canceling edit closes the modal without changes", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      view |> element("#edit-trigger-button-#{trigger.id}") |> render_click()
      assert has_element?(view, "#trigger-modal-title", "Editar trigger")

      view |> element("#cancel-trigger-modal-button") |> render_click()
      refute has_element?(view, "#trigger-modal")
      assert has_element?(view, "#edit-trigger-button-#{trigger.id}")
      assert Repo.get!(Trigger, trigger.id).approval_revision == 1
    end

    test "editing B after closing A's preview shows only B's instruction", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      future_date = Date.utc_today() |> Date.add(4)

      t_a =
        create_test_trigger(professional, patient,
          date: future_date,
          time: ~T[10:00:00],
          instruction: "Instruccion A original",
          approved_text: "Texto A aprobado"
        )

      t_b =
        create_test_trigger(professional, patient,
          date: future_date,
          time: ~T[11:00:00],
          instruction: "Instruccion B original",
          approved_text: "Texto B aprobado"
        )

      Application.put_env(:alethea, :trigger_preview_chain, Alethea.AI.TriggerPreviewChainMock)

      expect(Alethea.AI.TriggerPreviewChainMock, :run, fn %{
                                                            instruction:
                                                              "Instruccion A modificada"
                                                          } ->
        {:ok, %{draft: "Vista previa para A"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")
      open_edit_and_preview(view, t_a, "Instruccion A modificada")
      assert has_element?(view, "#trigger-preview-draft", "Vista previa para A")

      view |> element("#trigger-modal-close") |> render_click()
      view |> element("#edit-trigger-button-#{t_b.id}") |> render_click()

      refute has_element?(view, "#trigger-preview-draft")
      assert has_element?(view, "#trigger-instruction-input", "Instruccion B original")

      reloaded_a = Repo.get!(Trigger, t_a.id)
      reloaded_b = Repo.get!(Trigger, t_b.id)
      assert reloaded_a.approval_revision == 1
      assert reloaded_b.approval_revision == 1
      refute is_nil(reloaded_b.approved_text)
    end
  end

  describe "authorization and non-owner protections (S5)" do
    test "unauthorized foreign professional cannot deactivate or activate triggers via event injection",
         %{conn: conn, patient: patient, professional: professional} do
      # Create patient and trigger owned by professional A
      trigger = create_test_trigger(professional, patient)

      # Log in as foreign professional B
      foreign = create_foreign_patient()
      foreign_conn = log_in_professional(conn, foreign.professional)

      # Accessing foreign patient triggers page is blocked
      assert {:error, {:live_redirect, %{to: "/patients"}}} =
               live(foreign_conn, ~p"/patients/#{patient.id}/triggers")

      # Attempting event on foreign trigger from own triggers page fails cleanly
      {:ok, foreign_view, _html} =
        live(foreign_conn, ~p"/patients/#{foreign.patient.id}/triggers")

      # Foreign professional tries to deactivate professional A's trigger
      html = render_click(foreign_view, "deactivate_trigger", %{"id" => trigger.id})
      assert html =~ "No estás autorizado" or html =~ "no encontrado"

      # Professional A's trigger remains active
      assert Repo.get!(Trigger, trigger.id).status == "active"
    end
  end

  describe "listing of inactive, message-less, and fired triggers" do
    test "mount displays active, inactive, unapproved, and fired triggers appropriately", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      future_date = Date.utc_today() |> Date.add(5)

      # 1. Active trigger
      t1 = create_test_trigger(professional, patient, date: future_date, time: ~T[10:00:00])

      # 2. Inactive trigger
      t2 = create_test_trigger(professional, patient, date: future_date, time: ~T[11:00:00])
      {:ok, _} = Triggers.deactivate_trigger(professional, patient.id, t2.id)

      # 3. Unapproved trigger
      t3 = create_test_trigger(professional, patient, date: future_date, time: ~T[12:00:00])

      {:ok, _} =
        Triggers.update_trigger_instruction(
          professional,
          patient.id,
          t3.id,
          "Instruccion modificada pendiente"
        )

      # 4. Fired trigger
      t4 = create_test_trigger(professional, patient, date: future_date, time: ~T[13:00:00])

      t4
      |> Ecto.Changeset.change(%{status: "fired"})
      |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      # Assert all 4 triggers are present in active triggers stream
      assert has_element?(view, "#trigger-status-badge-#{t1.id}", "Activo")
      assert has_element?(view, "#deactivate-trigger-button-#{t1.id}")

      assert has_element?(view, "#trigger-status-badge-#{t2.id}", "Inactivo")
      assert has_element?(view, "#activate-trigger-button-#{t2.id}")

      # A trigger without message reads as inactive, never as pending approval
      assert has_element?(view, "#trigger-status-badge-#{t3.id}", "Inactivo")
      assert has_element?(view, "#edit-trigger-button-#{t3.id}")
      refute render(view) =~ "aprobación"

      # Fired trigger is read-only
      assert has_element?(view, "#trigger-status-badge-#{t4.id}", "Finalizado")
      refute has_element?(view, "#edit-trigger-button-#{t4.id}")
      refute has_element?(view, "#activate-trigger-button-#{t4.id}")
      refute has_element?(view, "#deactivate-trigger-button-#{t4.id}")
    end
  end

  describe "archiving (Eliminar)" do
    test "professional can delete an active trigger from the list", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)
      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      assert has_element?(view, "#active-trigger-#{trigger.id}")

      view |> element("#archive-trigger-button-#{trigger.id}") |> render_click()

      refute has_element?(view, "#active-trigger-#{trigger.id}")
      assert render(view) =~ "Trigger eliminado."
      assert %DateTime{} = Repo.get!(Trigger, trigger.id).archived_at
      refute_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})
    end

    test "a fired trigger can still be deleted", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      trigger = create_test_trigger(professional, patient)

      Repo.update_all(
        from(t in Trigger, where: t.id == ^trigger.id),
        set: [status: "fired"]
      )

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      refute has_element?(view, "#edit-trigger-button-#{trigger.id}")
      view |> element("#archive-trigger-button-#{trigger.id}") |> render_click()

      refute has_element?(view, "#active-trigger-#{trigger.id}")
      assert Repo.get!(Trigger, trigger.id).status == "fired"
    end

    test "professional can delete a reactive trigger", %{
      conn: conn,
      patient: patient,
      professional: professional
    } do
      {:ok, trigger} =
        Triggers.create_and_approve_reactive_trigger(professional, patient.id, %{
          "condition" => "Habla de su padre",
          "instruction" => "Retomar la historia",
          "draft_message" => "Texto reactivo",
          "approved_text" => "Texto reactivo"
        })

      {:ok, view, _html} = live(conn, ~p"/patients/#{patient.id}/triggers")

      assert has_element?(view, "#reactive-trigger-#{trigger.id}")
      view |> element("#archive-reactive-trigger-button-#{trigger.id}") |> render_click()

      refute has_element?(view, "#reactive-trigger-#{trigger.id}")
      assert %DateTime{} = Repo.get!(Trigger, trigger.id).archived_at
    end
  end
end
