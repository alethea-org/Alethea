defmodule Alethea.AI.TriggerMatcher.Laya do
  @moduledoc """
  Reactive-trigger matcher served by Alethea's own Laya sidecar (#524).

  `services/laya_sidecar` runs a Laya checkpoint fine-tuned for this task on
  Alethea's own infrastructure, so no patient text reaches a third party.
  One burst is one `POST /v1/tasks/trigger_match` request:

      {"message": "...", "context": [], "candidates": [{"id": "...", "condition": "..."}]}

  The sidecar answers `{"probabilities": %{id => p}}`. The message and every
  condition are sanitized before they leave the app, as for Jev.

  `context` is always empty today: it is where recent conversation context
  (#493) joins the request once a checkpoint is trained with it, without
  changing the shape of the call.

  Every failure (no configured sidecar, error status, timeout, malformed
  answer) is an `{:error, _}`; `Alethea.Triggers.ReactiveMatch` turns it into a
  reply without trigger.
  """

  @behaviour Alethea.AI.TriggerMatcherBehaviour

  alias Alethea.AI.Sanitizer

  @task_path "/v1/tasks/trigger_match"
  @default_timeout_ms 5_000

  @impl true
  def match(text, candidates), do: match(text, candidates, [])

  @doc """
  Matches `text` against `candidates` with `opts` merged over the
  `:laya_trigger_matcher` application configuration.
  """
  @spec match(String.t(), [Alethea.AI.TriggerMatcherBehaviour.candidate()], keyword()) ::
          {:ok, Alethea.AI.TriggerMatcherBehaviour.probabilities()} | {:error, term()}
  def match(text, [], _opts) when is_binary(text), do: {:ok, %{}}

  def match(text, candidates, opts)
      when is_binary(text) and is_list(candidates) and is_list(opts) do
    config = Keyword.merge(Application.get_env(:alethea, :laya_trigger_matcher, []), opts)

    with {:ok, base_url} <- base_url(config),
         {:ok, response} <- post(base_url, request_body(text, candidates), config) do
      parse_response(response, candidates)
    end
  rescue
    error -> {:error, error}
  end

  def match(_text, _candidates, _opts), do: {:error, :invalid_input}

  defp base_url(config) do
    case config[:base_url] do
      url when is_binary(url) and url != "" -> {:ok, String.trim_trailing(url, "/")}
      _missing -> {:error, :unavailable}
    end
  end

  defp request_body(text, candidates) do
    %{
      "message" => Sanitizer.sanitize(text),
      "context" => [],
      "candidates" =>
        Enum.map(candidates, fn %{id: id, condition: condition} ->
          %{"id" => to_string(id), "condition" => Sanitizer.sanitize(condition)}
        end)
    }
  end

  defp post(base_url, body, config) do
    timeout_ms =
      config[:timeout_ms] ||
        Application.get_env(:alethea, :trigger_match_timeout_ms, @default_timeout_ms)

    req_opts =
      [json: body, retry: false, redirect: false, receive_timeout: timeout_ms]
      |> maybe_put(:headers, auth_headers(config[:auth_token]))
      |> maybe_put(:plug, config[:plug])

    case Req.post(base_url <> @task_path, req_opts) do
      {:ok, %Req.Response{} = response} -> {:ok, response}
      {:error, %Req.TransportError{reason: reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp auth_headers(token) when is_binary(token) and token != "",
    do: [{"authorization", "Bearer " <> token}]

  defp auth_headers(_token), do: nil

  defp parse_response(%Req.Response{status: 200, body: %{"probabilities" => probs}}, candidates)
       when is_map(probs) do
    Enum.reduce_while(candidates, {:ok, %{}}, fn %{id: id}, {:ok, acc} ->
      case Map.get(probs, to_string(id)) do
        p when is_number(p) and p >= 0 and p <= 1 -> {:cont, {:ok, Map.put(acc, id, p * 1.0)}}
        _missing_or_invalid -> {:halt, {:error, {:invalid_answer, to_string(id)}}}
      end
    end)
  end

  defp parse_response(%Req.Response{status: 200}, _candidates), do: {:error, :malformed_response}

  defp parse_response(%Req.Response{status: status}, _candidates),
    do: {:error, {:http_error, status}}

  defp maybe_put(keyword, _key, nil), do: keyword
  defp maybe_put(keyword, key, value), do: Keyword.put(keyword, key, value)
end
