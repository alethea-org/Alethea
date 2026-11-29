defmodule AletheaWeb.SessionRecordingLive.Components do
  @moduledoc """
  View helpers shared by the recorded-sessions list
  (`AletheaWeb.SessionRecordingLive.Index`) and the transcript page
  (`AletheaWeb.SessionRecordingLive.Show`): status pills, labels and the
  speaker-assignment form.
  """
  use AletheaWeb, :html

  @months ~w(enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre)
  @weekdays ~w(Lunes Martes Miércoles Jueves Viernes Sábado Domingo)

  attr :status, :string, required: true
  attr :id, :string, default: nil

  def status_pill(assigns) do
    ~H"""
    <span id={@id} class={["rec-pill", status_class(@status)]}>{status_label(@status)}</span>
    """
  end

  attr :recording, :map, required: true
  attr :samples, :any, default: nil

  @doc "Who-is-who form for a `needs_speakers` recording (session-recording S3)."
  def speaker_form(assigns) do
    ~H"""
    <section id={"speakers-#{@recording.id}"} class="rec-speakers" aria-label="Identificar hablantes">
      <%= if @samples do %>
        <form
          id={"speakers-form-#{@recording.id}"}
          phx-submit="assign_speakers"
          class="rec-speakers__form"
        >
          <input type="hidden" name="recording_id" value={@recording.id} />
          <p class="rec-speakers__hint">
            Indicá quién habla en cada caso. Si hay más de dos voces, marcá cada una como vos o como el paciente.
          </p>
          <fieldset
            :for={%{speaker: speaker, samples: lines} <- @samples}
            id={"speaker-#{@recording.id}-#{speaker}"}
            class="rec-speakers__speaker"
          >
            <legend class="rec-speakers__legend">Hablante {speaker + 1}</legend>
            <blockquote :for={line <- lines} class="rec-speakers__sample">{line}</blockquote>
            <div class="rec-choices">
              <label
                :for={{value, label} <- [{"therapist", "Vos (profesional)"}, {"patient", "Paciente"}]}
                class="rec-choice"
              >
                <input
                  type="radio"
                  id={"speaker-#{@recording.id}-#{speaker}-#{value}"}
                  name={"speakers[#{speaker}]"}
                  value={value}
                  required
                />
                {label}
              </label>
            </div>
          </fieldset>
          <div class="rec-speakers__actions">
            <button type="submit" class="rec-button rec-button--primary">Guardar hablantes</button>
          </div>
        </form>
      <% else %>
        <p class="rec-speakers__hint">
          Se detectaron varias voces. Indicá quién es quién para sumar la transcripción a la historia clínica.
        </p>
        <button
          type="button"
          id={"show-speakers-#{@recording.id}"}
          class="rec-button rec-button--primary"
          phx-click="show_speakers"
          phx-value-id={@recording.id}
        >
          Identificar hablantes
        </button>
      <% end %>
    </section>
    """
  end

  def status_label("recording"), do: "Grabando…"
  def status_label("transcribing"), do: "Transcribiendo"
  def status_label("needs_speakers"), do: "Falta identificar hablantes"
  def status_label("ready"), do: "Lista"
  def status_label("failed"), do: "Falló"

  defp status_class("recording"), do: "rec-pill--warn"
  defp status_class("transcribing"), do: "rec-pill--neutral"
  defp status_class("needs_speakers"), do: "rec-pill--warn"
  defp status_class("ready"), do: "rec-pill--ok"
  defp status_class("failed"), do: "rec-pill--danger"

  def error_message("provider_timeout"),
    do: "El servicio de transcripción no respondió a tiempo."

  def error_message("transcription_disabled"), do: "La transcripción no está configurada."
  def error_message("empty_transcript"), do: "No se detectó habla en la grabación."
  def error_message("empty_recording"), do: "La grabación terminó sin audio."

  def error_message("stalled"),
    do: "La transcripción se interrumpió y no pudo completarse."

  def error_message("audio_unavailable"), do: "El audio de la grabación no estaba disponible."
  def error_message(_code), do: "El servicio de transcripción devolvió un error."

  def speaker_label("patient"), do: "Paciente"
  def speaker_label("therapist"), do: "Profesional"
  def speaker_label(_unknown), do: "Sesión"

  @doc "`mm:ss` for a number of seconds."
  def timestamp(seconds) when is_number(seconds) do
    total = trunc(seconds)
    minutes = div(total, 60) |> Integer.to_string() |> String.pad_leading(2, "0")
    secs = rem(total, 60) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{minutes}:#{secs}"
  end

  @doc "`N min` (at least 1) for a duration in seconds, or `nil`."
  def minutes(nil), do: nil
  def minutes(seconds) when is_number(seconds), do: "#{max(div(trunc(seconds) + 30, 60), 1)} min"

  def format_datetime(%DateTime{} = datetime), do: Calendar.strftime(datetime, "%d/%m/%Y %H:%M")

  def format_time(%DateTime{} = datetime), do: Calendar.strftime(datetime, "%H:%M")

  @doc "`Viernes 20 de noviembre`."
  def long_date(%DateTime{} = datetime) do
    date = DateTime.to_date(datetime)
    weekday = Enum.at(@weekdays, Date.day_of_week(date) - 1)
    month = Enum.at(@months, date.month - 1)
    "#{weekday} #{date.day} de #{month}"
  end
end
