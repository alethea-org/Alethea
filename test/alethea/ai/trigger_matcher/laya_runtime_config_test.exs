defmodule Alethea.AI.TriggerMatcher.LayaRuntimeConfigTest do
  @moduledoc """
  `config/runtime.exs` (`:prod`) selects the reactive-trigger matcher (#524):
  `TRIGGER_MATCHER_PROVIDER=laya` wires the own sidecar without
  `TYPESAFE_API_KEY`, while Jev (the default provider) and Disabled keep
  their previous behavior. Every value is synthetic.
  """

  use ExUnit.Case, async: false

  alias Alethea.AI.TriggerMatcher

  @managed_env ~w(
    DATABASE_URL SECRET_KEY_BASE PHX_HOST CLOAK_AES_KEY TELEGRAM_CHAT_ID_PEPPER
    AI_PROVIDER LOCAL_LLM_BASE_URL EMOTION_ANALYZER_ENABLED EMBEDDINGS_ENABLED
    EMOTION_SIDECAR_AUTH_TOKEN EMBEDDINGS_AUTH_TOKEN
    TRIGGER_MATCHER_ENABLED TRIGGER_MATCHER_PROVIDER
    TYPESAFE_API_KEY TYPESAFE_BASE_URL TYPESAFE_MODEL JEV_API_KEY JEV_BASE_URL JEV_MODEL
    LAYA_SIDECAR_URL LAYA_SIDECAR_AUTH_TOKEN LAYA_TRIGGER_MATCH_BACKEND
    TRIGGER_MATCH_THRESHOLD TRIGGER_MATCH_TIMEOUT_MS
  )

  @base_env %{
    "DATABASE_URL" => "ecto://synthetic:synthetic@db.example.test/alethea_prod",
    "SECRET_KEY_BASE" => String.duplicate("s", 64),
    "PHX_HOST" => "app.example.test",
    "CLOAK_AES_KEY" => "c3ludGhldGljLXN5bnRoZXRpYy1zeW50aGV0aWMtMzI=",
    "TELEGRAM_CHAT_ID_PEPPER" => "synthetic-test-pepper",
    "AI_PROVIDER" => "local",
    "LOCAL_LLM_BASE_URL" => "http://llm.internal.test:11434",
    "EMOTION_ANALYZER_ENABLED" => "false",
    "EMBEDDINGS_ENABLED" => "false"
  }

  @laya %{
    "TRIGGER_MATCHER_ENABLED" => "true",
    "TRIGGER_MATCHER_PROVIDER" => "laya",
    "LAYA_SIDECAR_URL" => "http://laya-sidecar.internal:8090",
    "LAYA_SIDECAR_AUTH_TOKEN" => " synthetic-laya-token \n"
  }

  describe "Laya provider" do
    test "wires the sidecar without a TypeSafe key, with its calibrated threshold" do
      config = prod_config(@laya)

      assert alethea(config, :trigger_matcher) == TriggerMatcher.Laya

      assert alethea(config, :laya_trigger_matcher) == [
               base_url: "http://laya-sidecar.internal:8090",
               auth_token: "synthetic-laya-token"
             ]

      assert alethea(config, :trigger_match_threshold) == 0.55
      refute Keyword.has_key?(Keyword.fetch!(config, :alethea), :jev_trigger_matcher)
    end

    test "the reranker backend gets its own calibrated threshold" do
      config = prod_config(Map.put(@laya, "LAYA_TRIGGER_MATCH_BACKEND", "reranker"))
      assert alethea(config, :trigger_matcher) == TriggerMatcher.Laya
      assert alethea(config, :trigger_match_threshold) == 0.15

      assert prod_config(Map.put(@laya, "LAYA_TRIGGER_MATCH_BACKEND", "laya"))
             |> alethea(:trigger_match_threshold) == 0.55
    end

    test "an unknown sidecar backend fails boot" do
      assert_raise RuntimeError,
                   ~r/LAYA_TRIGGER_MATCH_BACKEND must be exactly laya or reranker/,
                   fn ->
                     prod_config(Map.put(@laya, "LAYA_TRIGGER_MATCH_BACKEND", "bert"))
                   end
    end

    test "an explicit TRIGGER_MATCH_THRESHOLD still wins" do
      config = prod_config(Map.put(@laya, "TRIGGER_MATCH_THRESHOLD", "0.8"))
      assert alethea(config, :trigger_match_threshold) == 0.8
    end

    test "requires the sidecar url and auth token" do
      for missing <- ["LAYA_SIDECAR_URL", "LAYA_SIDECAR_AUTH_TOKEN"] do
        assert_raise RuntimeError, ~r/#{missing}/, fn ->
          prod_config(Map.delete(@laya, missing))
        end
      end
    end

    test "an unknown provider fails boot even while the matcher is disabled" do
      assert_raise RuntimeError, ~r/TRIGGER_MATCHER_PROVIDER must be exactly jev or laya/, fn ->
        prod_config(%{
          "TRIGGER_MATCHER_ENABLED" => "false",
          "TRIGGER_MATCHER_PROVIDER" => "bogus"
        })
      end
    end

    test "an unknown provider is rejected" do
      assert_raise RuntimeError, ~r/TRIGGER_MATCHER_PROVIDER must be exactly jev or laya/, fn ->
        prod_config(Map.put(@laya, "TRIGGER_MATCHER_PROVIDER", "gpt"))
      end
    end
  end

  describe "previous behavior" do
    test "unset or false still wires Disabled, whatever the provider" do
      assert prod_config(%{}) |> alethea(:trigger_matcher) == TriggerMatcher.Disabled

      assert prod_config(%{
               "TRIGGER_MATCHER_ENABLED" => "false",
               "TRIGGER_MATCHER_PROVIDER" => "laya"
             })
             |> alethea(:trigger_matcher) == TriggerMatcher.Disabled
    end

    test "enabled without a provider still wires Jev and requires its API key" do
      assert_raise RuntimeError,
                   ~r/TYPESAFE_API_KEY \(or JEV_API_KEY\) is missing or empty/,
                   fn ->
                     prod_config(%{"TRIGGER_MATCHER_ENABLED" => "true"})
                   end

      config =
        prod_config(%{"TRIGGER_MATCHER_ENABLED" => "true", "TYPESAFE_API_KEY" => "synthetic-key"})

      assert alethea(config, :trigger_matcher) == TriggerMatcher.Jev

      assert alethea(config, :jev_trigger_matcher) == [
               api_key: "synthetic-key",
               base_url: "https://api.typesafe.ai",
               model: "jev-latest"
             ]

      refute Keyword.has_key?(Keyword.fetch!(config, :alethea), :trigger_match_threshold)
    end

    test "TRIGGER_MATCHER_PROVIDER=jev is the same Jev wiring" do
      config =
        prod_config(%{
          "TRIGGER_MATCHER_ENABLED" => "true",
          "TRIGGER_MATCHER_PROVIDER" => "jev",
          "TYPESAFE_API_KEY" => "synthetic-key"
        })

      assert alethea(config, :trigger_matcher) == TriggerMatcher.Jev
    end
  end

  defp prod_config(overrides) do
    runtime_path = Path.expand("config/runtime.exs")
    original = Map.new(@managed_env, &{&1, System.get_env(&1)})

    dir =
      Path.join(System.tmp_dir!(), "alethea-laya-config-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    Enum.each(@managed_env, &System.delete_env/1)
    @base_env |> Map.merge(overrides) |> Enum.each(fn {k, v} -> System.put_env(k, v) end)

    try do
      File.cd!(dir, fn -> Config.Reader.read!(runtime_path, env: :prod) end)
    after
      File.rm_rf!(dir)

      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp alethea(config, key), do: config |> Keyword.fetch!(:alethea) |> Keyword.fetch!(key)
end
