defmodule Alethea.AI.TriggerMatcher.LayaReactiveMatchTest do
  @moduledoc """
  With `Alethea.AI.TriggerMatcher.Laya` wired into the `:trigger_matcher`
  slot (#524, S7): a valid sidecar answer selects the trigger, and a sidecar
  error or timeout degrades to `:none`, so the patient reply is generated
  without a trigger instead of failing.
  """

  use Alethea.DataCase, async: false

  import Alethea.TriggersFixtures

  alias Alethea.AI.TriggerMatcher.Laya
  alias Alethea.Triggers
  alias Alethea.Triggers.{ReactiveMatch, Trigger}

  setup do
    ctx = fixture_professional_and_patient()

    {:ok, trigger} =
      Triggers.create_and_approve_reactive_trigger(ctx.professional, ctx.patient.id, %{
        "condition" => "Discusión con la madre",
        "instruction" => "Instrucción",
        "approved_text" => "Texto aprobado"
      })

    put_app_env(:trigger_matcher, Laya)
    Map.put(ctx, :trigger, trigger)
  end

  test "a valid sidecar answer above the threshold selects the trigger", ctx do
    trigger_id = ctx.trigger.id

    use_sidecar(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{"probabilities" => %{trigger_id => 0.95}}))
    end)

    assert {:ok, {%Trigger{id: ^trigger_id}, 0.95}} =
             ReactiveMatch.find(ctx.patient, "Me peleé con mi vieja")
  end

  test "a sidecar error degrades to no trigger", ctx do
    use_sidecar(fn conn -> Plug.Conn.send_resp(conn, 503, ~s({"error":{"code":"busy"}})) end)

    assert ReactiveMatch.find(ctx.patient, "Me peleé con mi vieja") == :none
  end

  test "a sidecar timeout degrades to no trigger", ctx do
    use_sidecar(fn conn -> Req.Test.transport_error(conn, :timeout) end)

    assert ReactiveMatch.find(ctx.patient, "Me peleé con mi vieja") == :none
  end

  test "an unconfigured sidecar degrades to no trigger", ctx do
    put_app_env(:laya_trigger_matcher, base_url: nil)

    assert ReactiveMatch.find(ctx.patient, "Me peleé con mi vieja") == :none
  end

  defp use_sidecar(plug) do
    put_app_env(:laya_trigger_matcher, base_url: "http://laya-sidecar.test:8090", plug: plug)
  end

  defp put_app_env(key, value) do
    original = Application.fetch_env(:alethea, key)
    Application.put_env(:alethea, key, value)

    on_exit(fn ->
      case original do
        {:ok, previous} -> Application.put_env(:alethea, key, previous)
        :error -> Application.delete_env(:alethea, key)
      end
    end)
  end
end
