defmodule AletheaWeb.DashboardLive.SessionSummaryText do
  @moduledoc """
  Splits a journaling session summary into the blocks the Journaling aside
  shows (Estado emocional / Temas tratados / Evolución).

  The session summary is written as four numbered lines:
  `1. ESTADO EMOCIONAL: … 2. TEMAS TRATADOS: … 3. EVOLUCIÓN: … 4. NIVEL DE
  ATENCIÓN: …`. The first three are required; the fourth is optional. Any
  other text does not parse and the caller shows it as it is.
  """

  @lines ~r/\A\s*1\.\s*ESTADO\s+EMOCIONAL\s*:\s*(?<emotional_state>.+?)\s*2\.\s*TEMAS\s+TRATADOS\s*:\s*(?<topics>.+?)\s*3\.\s*EVOLUCI[OÓoó]N\s*:\s*(?<evolution>.+?)\s*(?:4\.\s*NIVEL\s+DE\s+ATENCI[OÓoó]N\s*:\s*(?<attention_level>.+?)\s*)?\z/isu

  @type blocks :: %{
          emotional_state: String.t(),
          topics: String.t(),
          evolution: String.t(),
          attention_level: String.t() | nil
        }

  @doc "Returns `{:ok, blocks}` when the summary has the numbered lines, `:error` otherwise."
  @spec parse(String.t() | nil) :: {:ok, blocks()} | :error
  def parse(text) when is_binary(text) do
    case Regex.named_captures(@lines, text) do
      %{} = captures ->
        {:ok,
         %{
           emotional_state: captures["emotional_state"],
           topics: captures["topics"],
           evolution: captures["evolution"],
           attention_level: blank_to_nil(captures["attention_level"])
         }}

      nil ->
        :error
    end
  end

  def parse(_text), do: :error

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
