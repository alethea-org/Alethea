defmodule AletheaWeb.DashboardSessionSummaryTextTest do
  @moduledoc """
  The 4-line journaling session summary split into the blocks the
  Journaling aside shows (odd/tasks/app-redesign.md S7).
  """
  use ExUnit.Case, async: true

  alias AletheaWeb.DashboardLive.SessionSummaryText

  test "splits the four numbered lines into their blocks" do
    text = """
    1. ESTADO EMOCIONAL: Molesto e irritado.
    2. TEMAS TRATADOS: Disputas recurrentes con el padre, estrés e insomnio.
    3. EVOLUCIÓN: Persistencia del conflicto familiar, sin resolución aparente.
    4. NIVEL DE ATENCIÓN: Medio.
    """

    assert SessionSummaryText.parse(text) ==
             {:ok,
              %{
                emotional_state: "Molesto e irritado.",
                topics: "Disputas recurrentes con el padre, estrés e insomnio.",
                evolution: "Persistencia del conflicto familiar, sin resolución aparente.",
                attention_level: "Medio."
              }}
  end

  test "reads the lines when they come on one line, without accents or in mixed case" do
    text =
      "1. Estado emocional: Ansioso. 2. Temas tratados: La tarea pendiente. " <>
        "3. EVOLUCION: Cumplió a medias. 4. Nivel de atencion: Bajo."

    assert {:ok,
            %{
              emotional_state: "Ansioso.",
              topics: "La tarea pendiente.",
              evolution: "Cumplió a medias.",
              attention_level: "Bajo."
            }} = SessionSummaryText.parse(text)
  end

  test "the attention line is optional" do
    text = "1. ESTADO EMOCIONAL: Tranquilo. 2. TEMAS TRATADOS: Trabajo. 3. EVOLUCIÓN: Estable."

    assert {:ok, %{evolution: "Estable.", attention_level: nil}} = SessionSummaryText.parse(text)
  end

  test "plain text without the lines does not parse" do
    assert SessionSummaryText.parse("Charla sobre el insomnio.") == :error
    assert SessionSummaryText.parse("1. ESTADO EMOCIONAL: Solo una línea.") == :error
    assert SessionSummaryText.parse(nil) == :error
  end
end
