defmodule AletheaWeb.DashboardLive.Format do
  @moduledoc """
  Spanish date, time and count wording for the dashboard screens
  (odd/tasks/app-redesign.md): "Viernes 27 de noviembre", "Hoy · 17:00",
  "hace 2 h", "3 mensajes nuevos". View-layer only.
  """

  @weekdays %{
    1 => "lunes",
    2 => "martes",
    3 => "miércoles",
    4 => "jueves",
    5 => "viernes",
    6 => "sábado",
    7 => "domingo"
  }

  @short_weekdays %{
    1 => "Lun",
    2 => "Mar",
    3 => "Mié",
    4 => "Jue",
    5 => "Vie",
    6 => "Sáb",
    7 => "Dom"
  }

  @months %{
    1 => "enero",
    2 => "febrero",
    3 => "marzo",
    4 => "abril",
    5 => "mayo",
    6 => "junio",
    7 => "julio",
    8 => "agosto",
    9 => "septiembre",
    10 => "octubre",
    11 => "noviembre",
    12 => "diciembre"
  }

  @doc "\"lunes\" … \"domingo\" for an ISO day of week (1..7)."
  def weekday(day) when day in 1..7, do: Map.fetch!(@weekdays, day)

  @doc "\"Lun\" … \"Dom\" for an ISO day of week (1..7)."
  def short_weekday(day) when day in 1..7, do: Map.fetch!(@short_weekdays, day)
  def short_weekday(_day), do: "—"

  @doc "\"Viernes 27 de noviembre\"."
  def long_date(%DateTime{} = at), do: at |> DateTime.to_date() |> long_date()

  def long_date(%Date{} = date) do
    String.capitalize(weekday(Date.day_of_week(date))) <>
      " #{date.day} de #{Map.fetch!(@months, date.month)}"
  end

  @doc "\"miércoles 25\"."
  def weekday_day(%DateTime{} = at), do: at |> DateTime.to_date() |> weekday_day()
  def weekday_day(%Date{} = date), do: "#{weekday(Date.day_of_week(date))} #{date.day}"

  @doc "\"21 al 27 de noviembre\", or \"28 de octubre al 3 de noviembre\" across months."
  def period(%DateTime{} = from, %DateTime{} = to) do
    from = DateTime.to_date(from)
    to = DateTime.to_date(to)

    if from.month == to.month and from.year == to.year do
      "#{from.day} al #{to.day} de #{Map.fetch!(@months, to.month)}"
    else
      "#{from.day} de #{Map.fetch!(@months, from.month)} al #{to.day} de #{Map.fetch!(@months, to.month)}"
    end
  end

  def period(_from, _to), do: nil

  @doc "\"17:00\"."
  def time(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")
  def time(%Time{} = time), do: Calendar.strftime(time, "%H:%M")
  def time(_), do: "—"

  @doc """
  A session's moment relative to `now`: `{"Hoy", "17:00"}`,
  `{"Mañana", "10:00"}` or `{"Lun 30", "15:30"}`.
  """
  def session_parts(%DateTime{} = at, %DateTime{} = now) do
    date = DateTime.to_date(at)
    today = DateTime.to_date(now)

    day =
      cond do
        date == today -> "Hoy"
        date == Date.add(today, 1) -> "Mañana"
        true -> "#{short_weekday(Date.day_of_week(date))} #{date.day}"
      end

    {day, time(at)}
  end

  @doc "\"Hoy · 17:00\"."
  def session_label(%DateTime{} = at, %DateTime{} = now) do
    {day, time} = session_parts(at, now)
    "#{day} · #{time}"
  end

  @doc "\"hace 2 h\", \"hace 5 min\", \"hace 3 días\"."
  def ago(%DateTime{} = at, %DateTime{} = now) do
    seconds = max(DateTime.diff(now, at, :second), 0)

    cond do
      seconds < 60 -> "hace instantes"
      seconds < 3600 -> "hace #{div(seconds, 60)} min"
      seconds < 86_400 -> "hace #{div(seconds, 3600)} h"
      seconds < 2 * 86_400 -> "hace 1 día"
      true -> "hace #{div(seconds, 86_400)} días"
    end
  end

  @doc "\"1 mensaje nuevo\" / \"3 mensajes nuevos\"."
  def count(1, singular, _plural), do: "1 #{singular}"
  def count(n, _singular, plural) when is_integer(n), do: "#{n} #{plural}"
end
