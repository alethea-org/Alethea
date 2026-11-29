defmodule Alethea.Clinical.DashboardReadsTest do
  @moduledoc """
  Read helpers behind the redesigned dashboard (odd/tasks/app-redesign.md,
  S3 S4 S6 S7): message counts per patient and the trigger kind of the
  messages a trigger sent. None of them decrypts anything.
  """
  use Alethea.DataCase, async: true

  import Alethea.FoundationTestHelper

  alias Alethea.Clinical
  alias Alethea.Clinical.Message
  alias Alethea.Triggers.{Trigger, TriggerFiring}

  setup do
    professional = legacy_professional_fixture()

    %{
      professional: professional,
      patient: legacy_patient_fixture(professional),
      other: legacy_patient_fixture(professional)
    }
  end

  describe "inbound_message_stats/2" do
    test "counts the inbound messages and voice notes since the date, with the last one", %{
      patient: patient,
      other: other
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      since = DateTime.add(now, -7, :day)

      insert_message!(patient, "inbound", DateTime.add(now, -10, :day))
      insert_message!(patient, "inbound", DateTime.add(now, -2, :day))
      insert_message!(patient, "inbound", DateTime.add(now, -1, :hour), media_type: "voice")
      insert_message!(patient, "outbound", DateTime.add(now, -30, :minute))
      insert_message!(other, "outbound", DateTime.add(now, -1, :day))

      stats = Clinical.inbound_message_stats([patient.id, other.id], since)

      assert stats[patient.id] == %{
               recent: 2,
               voice: 1,
               last_at: DateTime.add(now, -1, :hour)
             }

      refute Map.has_key?(stats, other.id)
    end

    test "keeps a patient whose only inbound messages are older than the date", %{
      patient: patient
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      insert_message!(patient, "inbound", DateTime.add(now, -20, :day))

      stats = Clinical.inbound_message_stats([patient.id], DateTime.add(now, -7, :day))

      assert stats[patient.id] == %{recent: 0, voice: 0, last_at: DateTime.add(now, -20, :day)}
    end

    test "an empty id list reads nothing" do
      assert Clinical.inbound_message_stats([], DateTime.utc_now()) == %{}
    end
  end

  describe "trigger_kinds_for_messages/1" do
    test "resolves the kind of the trigger that sent each message", %{
      professional: professional,
      patient: patient
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      active = insert_trigger!(professional, patient, "active")
      reactive = insert_trigger!(professional, patient, "reactive")

      scheduled = insert_message!(patient, "outbound", now, trigger_id: active.id)
      reply = insert_message!(patient, "outbound", now)
      plain = insert_message!(patient, "outbound", now)
      inbound = insert_message!(patient, "inbound", now)

      %TriggerFiring{}
      |> TriggerFiring.changeset(%{
        trigger_id: reactive.id,
        message_id: reply.id,
        status: "fired",
        kind: "reactive",
        fired_at: now
      })
      |> Repo.insert!()

      kinds = Clinical.trigger_kinds_for_messages([scheduled.id, reply.id, plain.id, inbound.id])

      assert kinds == %{scheduled.id => "active", reply.id => "reactive"}
    end

    test "an empty id list reads nothing" do
      assert Clinical.trigger_kinds_for_messages([]) == %{}
    end
  end

  describe "first_inbound_between/3" do
    test "the patient's first inbound message inside the window, ignoring others",
         %{patient: patient, other: other} do
      sent_at = ~U[2026-11-26 18:00:00Z]

      insert_message!(patient, "inbound", ~U[2026-11-26 17:59:00Z])
      insert_message!(patient, "outbound", ~U[2026-11-26 18:05:00Z])
      insert_message!(other, "inbound", ~U[2026-11-26 18:03:00Z])
      insert_message!(patient, "inbound", ~U[2026-11-26 18:12:00Z])
      insert_message!(patient, "inbound", ~U[2026-11-26 19:00:00Z])

      assert Clinical.first_inbound_between(patient.id, sent_at, DateTime.add(sent_at, 1, :day)) ==
               ~U[2026-11-26 18:12:00Z]
    end

    test "nothing when the patient did not write inside the window", %{patient: patient} do
      sent_at = ~U[2026-11-26 18:00:00Z]
      insert_message!(patient, "inbound", ~U[2026-11-28 10:00:00Z])

      assert Clinical.first_inbound_between(patient.id, sent_at, DateTime.add(sent_at, 1, :day)) ==
               nil
    end
  end

  defp insert_message!(patient, direction, timestamp, opts \\ []) do
    Repo.insert!(%Message{
      patient_id: patient.id,
      direction: direction,
      encrypted_content: "ciphertext",
      timestamp: timestamp,
      media_type: Keyword.get(opts, :media_type),
      trigger_id: Keyword.get(opts, :trigger_id)
    })
  end

  defp insert_trigger!(professional, patient, "active") do
    %Trigger{}
    |> Trigger.changeset(%{
      patient_id: patient.id,
      professional_id: professional.id,
      instruction: "ciphertext",
      scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second),
      timezone: "Etc/UTC",
      schedule_type: "once",
      status: "fired"
    })
    |> Repo.insert!()
  end

  defp insert_trigger!(professional, patient, "reactive") do
    %Trigger{}
    |> Trigger.reactive_changeset(%{
      patient_id: patient.id,
      professional_id: professional.id,
      instruction: "ciphertext",
      condition: "ciphertext",
      cooldown_hours: 24,
      status: "active"
    })
    |> Repo.insert!()
  end
end
