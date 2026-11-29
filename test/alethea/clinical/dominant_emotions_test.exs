defmodule Alethea.Clinical.DominantEmotionsTest do
  @moduledoc """
  `Clinical.dominant_emotions_for_messages/1`: the Journaling tab's emotion
  tag per message, read from `emotion_analyses` without decrypting anything.
  """
  use Alethea.DataCase, async: true

  import Alethea.FoundationTestHelper

  alias Alethea.Clinical
  alias Alethea.Clinical.{EmotionAnalysis, Message}

  setup do
    professional = legacy_professional_fixture()
    %{patient: legacy_patient_fixture(professional)}
  end

  test "maps each analysed message to its dominant label, skipping the rest", %{
    patient: patient
  } do
    analysed = insert_message!(patient)
    plain = insert_message!(patient)
    insert_analysis!(analysed, "fear")

    assert Clinical.dominant_emotions_for_messages([analysed.id, plain.id]) == %{
             analysed.id => "fear"
           }
  end

  test "an empty id list reads nothing" do
    assert Clinical.dominant_emotions_for_messages([]) == %{}
  end

  defp insert_message!(patient) do
    Repo.insert!(%Message{
      patient_id: patient.id,
      direction: "inbound",
      encrypted_content: "ciphertext",
      timestamp: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end

  defp insert_analysis!(message, label) do
    Repo.insert!(%EmotionAnalysis{
      message_id: message.id,
      joy_score: 0.05,
      sadness_score: 0.1,
      anger_score: 0.05,
      fear_score: 0.7,
      neutral_score: 0.1,
      dominant_label: label,
      confidence: 0.7,
      processed_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end
end
