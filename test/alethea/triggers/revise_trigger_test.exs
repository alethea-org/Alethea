defmodule Alethea.Triggers.ReviseTriggerTest do
  @moduledoc """
  `Triggers.revise_trigger/4` (odd/tasks/app-redesign.md S11): an edit saves
  the new instruction and the message the professional saw in one step, so
  the UI can never leave a trigger without an approved message.
  """

  use Alethea.DataCase, async: false
  use Oban.Testing, repo: Alethea.Repo

  import Alethea.TriggersFixtures

  alias Alethea.Accounts.AuditLog
  alias Alethea.Repo
  alias Alethea.Triggers
  alias Alethea.Triggers.Trigger
  alias AletheaJobs.ActiveTriggerWorker

  setup do
    Repo.delete_all(Oban.Job)
    fixture_professional_and_patient()
  end

  defp active!(professional, patient) do
    {:ok, trigger} =
      Triggers.create_and_approve_trigger(professional, patient.id, %{
        instruction: "Instrucción original",
        approved_text: "Mensaje original",
        date: Date.utc_today() |> Date.add(3),
        time: ~T[10:00:00]
      })

    trigger
  end

  defp reactive!(professional, patient) do
    {:ok, trigger} =
      Triggers.create_and_approve_reactive_trigger(professional, patient.id, %{
        "condition" => "Habla de su padre",
        "instruction" => "Instrucción original",
        "approved_text" => "Mensaje original"
      })

    trigger
  end

  test "saves the new instruction and its message together and reschedules",
       %{professional: professional, patient: patient} do
    trigger = active!(professional, patient)

    assert {:ok, revised} =
             Triggers.revise_trigger(professional, patient.id, trigger.id, %{
               "expected_revision" => trigger.approval_revision,
               "instruction" => "Instrucción nueva",
               "approved_text" => "Mensaje nuevo"
             })

    assert revised.decrypted_instruction == "Instrucción nueva"
    assert revised.decrypted_approved_text == "Mensaje nuevo"

    {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
    assert loaded.decrypted_instruction == "Instrucción nueva"
    assert loaded.decrypted_approved_text == "Mensaje nuevo"
    assert loaded.status == "active"
    assert_enqueued(worker: ActiveTriggerWorker, args: %{"trigger_id" => trigger.id})

    assert Repo.exists?(
             from(a in AuditLog,
               where: a.resource_id == ^trigger.id and a.action == "trigger_updated"
             )
           )
  end

  test "a stale revision changes nothing", %{professional: professional, patient: patient} do
    trigger = active!(professional, patient)
    Repo.update!(Ecto.Changeset.change(trigger, approval_revision: 7))

    assert {:error, :stale_revision} =
             Triggers.revise_trigger(professional, patient.id, trigger.id, %{
               "expected_revision" => 1,
               "instruction" => "Instrucción nueva",
               "approved_text" => "Mensaje nuevo"
             })

    {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
    assert loaded.decrypted_instruction == "Instrucción original"
    assert loaded.decrypted_approved_text == "Mensaje original"
  end

  test "two editors of the same revision: the second is rejected even when the instruction is kept",
       %{professional: professional, patient: patient} do
    for trigger <- [active!(professional, patient), reactive!(professional, patient)] do
      rev = trigger.approval_revision

      assert {:ok, first} =
               Triggers.revise_trigger(professional, patient.id, trigger.id, %{
                 "expected_revision" => rev,
                 "instruction" => "Instrucción original",
                 "approved_text" => "Edición A"
               })

      assert first.approval_revision == rev + 1

      assert {:error, :stale_revision} =
               Triggers.revise_trigger(professional, patient.id, trigger.id, %{
                 "expected_revision" => rev,
                 "instruction" => "Instrucción original",
                 "approved_text" => "Edición B"
               })

      {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
      assert loaded.decrypted_approved_text == "Edición A"
      assert loaded.approval_revision == rev + 1
    end
  end

  test "a revised reactive trigger comes back with its condition readable",
       %{professional: professional, patient: patient} do
    trigger = reactive!(professional, patient)

    assert {:ok, revised} =
             Triggers.revise_trigger(professional, patient.id, trigger.id, %{
               "expected_revision" => trigger.approval_revision,
               "condition" => "Habla de su jefe",
               "instruction" => "Instrucción original",
               "approved_text" => "Mensaje nuevo"
             })

    assert revised.decrypted_condition == "Habla de su jefe"
  end

  test "an empty message is rejected and the instruction is kept",
       %{professional: professional, patient: patient} do
    trigger = active!(professional, patient)

    assert {:error, :empty_approved_text} =
             Triggers.revise_trigger(professional, patient.id, trigger.id, %{
               "expected_revision" => 1,
               "instruction" => "Instrucción nueva",
               "approved_text" => "  "
             })

    {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
    assert loaded.decrypted_instruction == "Instrucción original"
    assert loaded.decrypted_approved_text == "Mensaje original"
  end

  test "revises a reactive trigger's condition, options, instruction and message",
       %{professional: professional, patient: patient} do
    trigger = reactive!(professional, patient)

    assert {:ok, _} =
             Triggers.revise_trigger(professional, patient.id, trigger.id, %{
               "expected_revision" => trigger.approval_revision,
               "condition" => "Habla de su trabajo",
               "cooldown_hours" => "3",
               "fire_once" => "true",
               "instruction" => "Instrucción nueva",
               "approved_text" => "Mensaje nuevo"
             })

    {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
    assert loaded.decrypted_condition == "Habla de su trabajo"
    assert loaded.cooldown_hours == 3
    assert loaded.fire_once
    assert loaded.decrypted_instruction == "Instrucción nueva"
    assert loaded.decrypted_approved_text == "Mensaje nuevo"
    assert loaded.status == "active"
  end

  test "an invalid reactive cooldown rolls back the whole edit",
       %{professional: professional, patient: patient} do
    trigger = reactive!(professional, patient)

    assert {:error, %Ecto.Changeset{}} =
             Triggers.revise_trigger(professional, patient.id, trigger.id, %{
               "expected_revision" => trigger.approval_revision,
               "condition" => "Habla de su trabajo",
               "cooldown_hours" => "0",
               "instruction" => "Instrucción nueva",
               "approved_text" => "Mensaje nuevo"
             })

    {:ok, loaded} = Triggers.get_trigger(professional, patient.id, trigger.id)
    assert loaded.decrypted_condition == "Habla de su padre"
    assert loaded.decrypted_instruction == "Instrucción original"
    assert loaded.decrypted_approved_text == "Mensaje original"
    assert Repo.get!(Trigger, trigger.id).cooldown_hours == 24
  end

  test "a foreign professional is unauthorized", %{patient: patient, professional: professional} do
    trigger = active!(professional, patient)
    %{professional: other} = fixture_professional_and_patient()

    assert {:error, :unauthorized} =
             Triggers.revise_trigger(other, patient.id, trigger.id, %{
               "expected_revision" => 1,
               "instruction" => "x",
               "approved_text" => "y"
             })
  end
end
