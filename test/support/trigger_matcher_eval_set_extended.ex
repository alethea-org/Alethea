defmodule Alethea.TriggerMatcherEvalSetExtended do
  @moduledoc """
  Extended hand-labeled evaluation set for reactive-trigger matching (#524, S2).

  ~200 synthetic Rioplatense cases written the way a professional writes
  conditions; the #449 fixture cases are included as `s449_*`. The data lives
  in `services/laya_sidecar/data/trigger_eval_extended.json` so the Python
  evaluation (`services/laya_sidecar/training/eval_trigger.py`) and these
  tests read the same file. It is never used for training.

  Each case lists its candidate conditions and the subset whose condition the
  message meets (`matches`); a case with no match expects no trigger.
  """

  @path Path.expand("../../services/laya_sidecar/data/trigger_eval_extended.json", __DIR__)
  @external_resource @path
  @data @path |> File.read!() |> Jason.decode!()

  @type eval_case :: %{
          id: String.t(),
          category: String.t(),
          patient_message: String.t(),
          candidates: [%{id: String.t(), condition: String.t(), held_out: boolean()}],
          matches: [String.t()]
        }

  @doc "All cases, candidates resolved to `%{id, condition, held_out}`."
  @spec cases() :: [eval_case()]
  def cases do
    conditions = @data["conditions"]

    Enum.map(@data["cases"], fn c ->
      %{
        id: c["id"],
        category: c["category"],
        patient_message: c["message"],
        candidates:
          Enum.map(c["candidates"], fn key ->
            %{
              id: key,
              condition: conditions[key]["text"],
              held_out: conditions[key]["held_out"]
            }
          end),
        matches: c["matches"]
      }
    end)
  end
end
