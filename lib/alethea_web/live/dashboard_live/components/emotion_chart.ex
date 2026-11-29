defmodule AletheaWeb.DashboardLive.Components.EmotionChart do
  @moduledoc """
  The 7-day emotion chart of the redesign (Main.dc.html, Patient.dc.html):
  one stacked bar per day, from the oldest day to today, whose segments are
  the day's average emotion scores (joy at the bottom, neutral on top).
  Days without analysed messages render an empty track. Colors come from
  `redesign-shell.css` (`.rs-bars__seg--*`).
  """
  use Phoenix.Component

  alias AletheaWeb.DashboardLive.Format

  # Top to bottom, as the prototype stacks them.
  @stack [:neutral, :fear, :anger, :sadness, :joy]

  @legend [
    {:joy, "Alegría"},
    {:sadness, "Tristeza"},
    {:anger, "Enojo"},
    {:fear, "Miedo"},
    {:neutral, "Neutro"}
  ]

  @chip_labels %{joy: "alegría", sadness: "tristeza", anger: "enojo", fear: "miedo"}

  @letters %{1 => "L", 2 => "M", 3 => "M", 4 => "J", 5 => "V", 6 => "S", 7 => "D"}

  @doc "Stacked bars for the last 7 days. `compact` is the small chart of a session card."
  attr :id, :string, required: true
  attr :daily_data, :list, default: []
  attr :compact, :boolean, default: false

  def stacked_bars(assigns) do
    assigns = assign(assigns, :days, days(assigns.daily_data, assigns.compact))

    ~H"""
    <div
      id={@id}
      class={["rs-bars", @compact && "rs-bars--compact"]}
      role="img"
      aria-label="Proporción de emociones por día, últimos 7 días"
    >
      <div :for={day <- @days} class="rs-bars__day">
        <div class={["rs-bars__stack", day.segments == [] && "rs-bars__stack--empty"]}>
          <div
            :for={{key, weight} <- day.segments}
            class={"rs-bars__seg rs-bars__seg--#{key}"}
            style={"flex: #{weight} 0 0;"}
          >
          </div>
        </div>
        <span class="rs-bars__label">{day.label}</span>
      </div>
    </div>
    """
  end

  @doc "The color legend under the large chart."
  def legend(assigns) do
    assigns = assign(assigns, :legend, @legend)

    ~H"""
    <div class="rs-legend">
      <span :for={{key, label} <- @legend} class="rs-legend__item">
        <span class={"rs-legend__swatch rs-bars__seg--#{key}"} aria-hidden="true"></span>{label}
      </span>
    </div>
    """
  end

  @doc """
  The emotions that weighed most over the period, strongest first, as
  `{key, label}` (neutral left out): the chips of a session card.
  """
  def top_emotions(daily_data, limit \\ 3) do
    rows = Enum.reject(daily_data, &is_nil/1)

    [:anger, :fear, :sadness, :joy]
    |> Enum.map(fn key -> {key, Enum.sum(Enum.map(rows, &to_float(Map.get(&1, key))))} end)
    |> Enum.filter(fn {_key, total} -> total > 0 end)
    |> Enum.sort_by(fn {_key, total} -> total end, :desc)
    |> Enum.take(limit)
    |> Enum.map(fn {key, _total} -> {key, Map.fetch!(@chip_labels, key)} end)
  end

  defp days(daily_data, compact?) do
    today = Date.utc_today()
    by_date = Map.new(daily_data, fn row -> {row.date, row} end)

    for offset <- -6..0 do
      date = Date.add(today, offset)
      row = Map.get(by_date, date, %{})

      segments =
        @stack
        |> Enum.map(fn key -> {key, round(to_float(Map.get(row, key)) * 100)} end)
        |> Enum.filter(fn {_key, weight} -> weight > 0 end)

      %{segments: segments, label: day_label(date, compact?)}
    end
  end

  defp day_label(date, true), do: Map.fetch!(@letters, Date.day_of_week(date))
  defp day_label(date, false), do: Format.short_weekday(Date.day_of_week(date))

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(v) when is_float(v), do: v
  defp to_float(v) when is_integer(v), do: v * 1.0
  defp to_float(_), do: 0.0
end
