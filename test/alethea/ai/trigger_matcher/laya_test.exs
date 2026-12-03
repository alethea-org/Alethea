defmodule Alethea.AI.TriggerMatcher.LayaTest do
  @moduledoc """
  `Alethea.AI.TriggerMatcher.Laya` (#524, S5-S7): the reactive-trigger port
  served by the own Laya sidecar (`services/laya_sidecar`).
  """

  use ExUnit.Case, async: true

  alias Alethea.AI.TriggerMatcher.Laya

  @opts [base_url: "http://laya-sidecar.test:8090", auth_token: "synthetic-laya-token"]
  @candidates [
    %{id: "trig-1", condition: "Discusión con la madre"},
    %{id: "trig-2", condition: "Problemas para dormir"}
  ]

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  describe "request" do
    test "posts the sanitized burst and conditions to the trigger_match task" do
      test_pid = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        send(
          test_pid,
          {:request, conn.method, conn.request_path, conn.req_headers, Jason.decode!(body)}
        )

        json(conn, 200, %{"probabilities" => %{"trig-1" => 0.9}})
      end

      candidates = [%{id: "trig-1", condition: "Escribe a ana@example.com"}]
      Laya.match("Peleé con mi vieja, llamame al 11 5555 5555", candidates, [plug: plug] ++ @opts)

      assert_received {:request, "POST", "/v1/tasks/trigger_match", headers, body}
      assert {"authorization", "Bearer synthetic-laya-token"} in headers

      assert body["context"] == []
      assert [%{"id" => "trig-1", "condition" => condition}] = body["candidates"]
      assert condition =~ "[REDACTED_EMAIL]"
      refute condition =~ "ana@example.com"
      refute body["message"] =~ "5555 5555"
      assert Map.keys(body) |> Enum.sort() == ["candidates", "context", "message"]
    end

    test "an empty candidate list answers without calling the sidecar" do
      test_pid = self()

      plug = fn conn ->
        send(test_pid, :unexpected_call)
        json(conn, 200, %{})
      end

      assert Laya.match("texto", [], [plug: plug] ++ @opts) == {:ok, %{}}
      refute_received :unexpected_call
    end
  end

  describe "response" do
    test "a valid response maps each candidate id to its probability" do
      plug = fn conn ->
        json(conn, 200, %{"probabilities" => %{"trig-1" => 0.91, "trig-2" => 0}})
      end

      assert Laya.match("texto", @candidates, [plug: plug] ++ @opts) ==
               {:ok, %{"trig-1" => 0.91, "trig-2" => 0.0}}
    end

    test "a missing or out-of-range probability is an error" do
      for probabilities <- [
            %{"trig-1" => 0.5},
            %{"trig-1" => 0.5, "trig-2" => 1.2},
            %{"trig-1" => "alta", "trig-2" => 0.1}
          ] do
        plug = fn conn -> json(conn, 200, %{"probabilities" => probabilities}) end

        assert {:error, {:invalid_answer, _id}} =
                 Laya.match("texto", @candidates, [plug: plug] ++ @opts)
      end

      plug = fn conn -> json(conn, 200, %{"answers" => %{}}) end

      assert Laya.match("texto", @candidates, [plug: plug] ++ @opts) ==
               {:error, :malformed_response}
    end
  end

  describe "sidecar failures" do
    test "a sidecar error status is an error" do
      for status <- [401, 422, 503] do
        plug = fn conn -> json(conn, status, %{"error" => %{"code" => "busy"}}) end

        assert Laya.match("texto", @candidates, [plug: plug] ++ @opts) ==
                 {:error, {:http_error, status}}
      end
    end

    test "a sidecar timeout or refused connection is an error" do
      for reason <- [:timeout, :econnrefused] do
        plug = fn conn -> Req.Test.transport_error(conn, reason) end
        assert Laya.match("texto", @candidates, [plug: plug] ++ @opts) == {:error, reason}
      end
    end

    test "without a configured sidecar url it is unavailable" do
      assert Laya.match("texto", @candidates, base_url: nil) == {:error, :unavailable}
    end
  end
end
