defmodule Alethea.AI.TriggerMatcher.LayaEvalSetTest do
  @moduledoc """
  Regression of the extended eval set (#524, S7) against the chosen threshold.

  By default no network is used, as in #449: the probabilities the fine-tuned
  checkpoint gave each pair (`trigger_eval_laya_scores.json`) are replayed
  through `Alethea.AI.TriggerMatcher.Laya` and `ReactiveMatch.select_match/2`.

  The `:laya_sidecar` test runs the same set against a live sidecar and is
  skipped unless `LAYA_SIDECAR_URL` is set:

      LAYA_SIDECAR_URL=http://127.0.0.1:8090 mix test --only laya_sidecar

  With `LAYA_TRIGGER_MATCH_BACKEND=reranker` it uses the reranker's threshold
  and floors instead.
  """

  use ExUnit.Case, async: true

  alias Alethea.AI.TriggerMatcher.Laya
  alias Alethea.TriggerMatcherEvalSetExtended, as: EvalSet
  alias Alethea.Triggers.{ReactiveMatch, Trigger}

  @scores_path Path.expand(
                 "../../../../services/laya_sidecar/data/trigger_eval_laya_scores.json",
                 __DIR__
               )
  @external_resource @scores_path
  @recorded @scores_path |> File.read!() |> Jason.decode!()
  @threshold @recorded["threshold"]

  # Measured in docs/laya/524-results.md at the threshold above.
  @floors %{selection: 0.85, precision: 0.78, recall: 0.87}

  # Round 4: the fine-tuned reranker the sidecar serves with
  # LAYA_TRIGGER_MATCH_BACKEND=reranker, at its own threshold.
  @reranker_path Path.expand(
                   "../../../../services/laya_sidecar/data/trigger_eval_reranker_scores.json",
                   __DIR__
                 )
  @external_resource @reranker_path
  @reranker @reranker_path |> File.read!() |> Jason.decode!()
  @reranker_floors %{selection: 0.94, precision: 0.90, recall: 0.92}

  test "the chosen threshold is the one recorded with the scores" do
    assert @threshold == 0.55
  end

  test "recorded Laya scores keep selection, precision and recall at the threshold" do
    assert_floors(replay(@recorded["scores"], @threshold), @floors)
  end

  test "recorded reranker scores keep selection, precision and recall at its threshold" do
    assert @reranker["threshold"] == 0.15
    assert_floors(replay(@reranker["scores"], @reranker["threshold"]), @reranker_floors)
  end

  defp replay(recorded_scores, threshold) do
    Enum.map(EvalSet.cases(), fn eval_case ->
      scores = Map.fetch!(recorded_scores, eval_case.id)

      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"probabilities" => scores}))
      end

      evaluate(eval_case, threshold, base_url: "http://laya-sidecar.test", plug: plug)
    end)
  end

  @tag :laya_sidecar
  @tag skip:
         if(System.get_env("LAYA_SIDECAR_URL"), do: false, else: "LAYA_SIDECAR_URL is not set")
  test "a live sidecar keeps selection, precision and recall at the threshold" do
    opts = [
      base_url: System.get_env("LAYA_SIDECAR_URL"),
      auth_token: System.get_env("LAYA_SIDECAR_AUTH_TOKEN"),
      timeout_ms: 30_000
    ]

    {threshold, floors} =
      if System.get_env("LAYA_TRIGGER_MATCH_BACKEND") == "reranker",
        do: {@reranker["threshold"], @reranker_floors},
        else: {@threshold, @floors}

    assert_floors(Enum.map(EvalSet.cases(), &evaluate(&1, threshold, opts)), floors)
  end

  defp evaluate(eval_case, threshold, opts) do
    candidates = Enum.map(eval_case.candidates, &%{id: &1.id, condition: &1.condition})
    assert {:ok, probabilities} = Laya.match(eval_case.patient_message, candidates, opts)

    scored =
      Enum.map(candidates, fn %{id: id} ->
        {%Trigger{id: id, kind: "reactive"}, Map.fetch!(probabilities, id)}
      end)

    selected =
      case ReactiveMatch.select_match(scored, threshold) do
        {:ok, {%Trigger{id: id}, _p}} -> id
        :none -> nil
      end

    correct? =
      if selected, do: selected in eval_case.matches, else: eval_case.matches == []

    pairs =
      Enum.map(scored, fn {%Trigger{id: id}, p} -> {p >= threshold, id in eval_case.matches} end)

    %{correct?: correct?, pairs: pairs}
  end

  defp assert_floors(results, floors) do
    pairs = Enum.flat_map(results, & &1.pairs)
    tp = Enum.count(pairs, &(&1 == {true, true}))
    fp = Enum.count(pairs, &(&1 == {true, false}))
    fn_ = Enum.count(pairs, &(&1 == {false, true}))

    accuracy = Enum.count(results, & &1.correct?) / length(results)
    precision = tp / (tp + fp)
    recall = tp / (tp + fn_)

    assert accuracy >= floors.selection, "selection accuracy #{accuracy}"
    assert precision >= floors.precision, "precision #{precision}"
    assert recall >= floors.recall, "recall #{recall}"
  end
end
