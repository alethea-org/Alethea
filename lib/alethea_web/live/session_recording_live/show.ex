defmodule AletheaWeb.SessionRecordingLive.Show do
  @moduledoc """
  Transcript page of one recorded session (app-redesign S9).

  Authorization matches `AletheaWeb.SessionRecordingLive.Index`: the
  professional must treat the patient, and the recording must belong to that
  patient. The transcript is read through `ClinicalRecord.get_session_transcript/3`
  (decryption and denial audit stay in the context). A `needs_speakers`
  recording shows the who-is-who form here; once assigned, the transcript
  appears.
  """
  use AletheaWeb, :live_view

  alias Alethea.Accounts
  alias Alethea.ClinicalRecord
  alias Alethea.ClinicalRecord.SessionRecordings

  import AletheaWeb.SessionRecordingLive.Components

  @impl true
  def mount(%{"patient_id" => patient_id, "id" => id}, _session, socket) do
    professional = socket.assigns.current_professional

    case Accounts.get_patient_for_professional(professional.id, patient_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "No estás autorizado para ver las sesiones de este paciente.")
         |> push_navigate(to: ~p"/patients")}

      patient ->
        case ClinicalRecord.get_session_recording(professional, patient.id, id) do
          {:ok, recording} ->
            if connected?(socket) do
              Phoenix.PubSub.subscribe(Alethea.PubSub, SessionRecordings.topic(patient.id))
            end

            {:ok,
             socket
             |> assign(:page_title, "Transcripción · #{patient.alias}")
             |> assign(:patient, patient)
             |> assign(:speaker_samples, nil)
             |> assign_recording(recording)}

          {:error, _reason} ->
            {:ok,
             socket
             |> put_flash(:error, "No se encontró la grabación.")
             |> push_navigate(to: ~p"/dashboard/patients/#{patient.id}/sesiones")}
        end
    end
  end

  @impl true
  def handle_event("show_speakers", %{"id" => id}, socket) do
    %{current_professional: professional, patient: patient} = socket.assigns

    case ClinicalRecord.session_recording_speaker_samples(professional, patient.id, id) do
      {:ok, samples} ->
        {:noreply, assign(socket, :speaker_samples, samples)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudieron cargar los hablantes.")}
    end
  end

  def handle_event("assign_speakers", %{"recording_id" => id} = params, socket) do
    %{current_professional: professional, patient: patient} = socket.assigns
    mapping = Map.get(params, "speakers", %{})

    case ClinicalRecord.assign_session_recording_speakers(professional, patient.id, id, mapping) do
      {:ok, recording} ->
        {:noreply,
         socket
         |> assign(:speaker_samples, nil)
         |> assign_recording(recording)
         |> put_flash(
           :info,
           "Hablantes asignados. La transcripción ya forma parte de la historia clínica."
         )}

      {:error, :invalid_speaker_mapping} ->
        {:noreply, put_flash(socket, :error, "Indicá si cada hablante sos vos o el paciente.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudieron asignar los hablantes.")}
    end
  end

  @impl true
  def handle_info({:session_recording_updated, id}, %{assigns: %{recording: %{id: id}}} = socket) do
    %{current_professional: professional, patient: patient} = socket.assigns

    case ClinicalRecord.get_session_recording(professional, patient.id, id) do
      {:ok, recording} -> {:noreply, assign_recording(socket, recording)}
      {:error, _reason} -> {:noreply, socket}
    end
  end

  def handle_info({:session_recording_updated, _other_id}, socket), do: {:noreply, socket}

  # Loads the transcript spans for a ready recording through the context
  # (decryption stays there).
  defp assign_recording(socket, recording) do
    %{current_professional: professional, patient: patient} = socket.assigns

    spans =
      with "ready" <- recording.status,
           transcript_id when is_binary(transcript_id) <- recording.session_transcript_id,
           {:ok, transcript} <-
             ClinicalRecord.get_session_transcript(professional, patient.id, transcript_id) do
        transcript.spans
      else
        _not_available -> nil
      end

    socket
    |> assign(:recording, recording)
    |> assign(:spans, spans)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <article class="rec-transcript-page">
      <.link
        id="back-to-sessions-link"
        navigate={~p"/dashboard/patients/#{@patient.id}/sesiones"}
        class="rec-back"
      >
        ← {@patient.alias} · Sesiones grabadas
      </.link>

      <header class="rec-transcript-page__header">
        <span class="rec-eyebrow">Transcripción de sesión</span>
        <h1 id="transcript-title" class="rec-title">{long_date(@recording.recorded_at)}</h1>
        <div class="rec-transcript-page__meta">
          <span id="recording-meta" class="rec-meta">
            {[format_time(@recording.recorded_at), minutes(@recording.audio_duration_seconds)]
            |> Enum.reject(&is_nil/1)
            |> Enum.join(" · ")}
          </span>
          <.status_pill id="recording-status" status={@recording.status} />
          <span :if={!@recording.audio_stored?} id="audio-deleted-notice" class="rec-meta">
            El audio ya se eliminó.
          </span>
        </div>
      </header>

      <%= case @recording.status do %>
        <% "needs_speakers" -> %>
          <.speaker_form recording={@recording} samples={@speaker_samples} />
        <% "ready" -> %>
          <div :if={@spans} id={"transcript-#{@recording.id}"} class="rec-transcript">
            <div :for={span <- @spans} class="rec-line">
              <span class="rec-line__time">{timestamp(span.start)}</span>
              <div class="rec-line__content">
                <span class={["rec-line__speaker", span.speaker == "patient" && "is-patient"]}>
                  {speaker_label(span.speaker)}
                </span>
                <p class="rec-line__text">{span.text}</p>
              </div>
            </div>
          </div>
          <p :if={!@spans} id="transcript-unavailable" class="rec-meta">
            No se pudo cargar la transcripción.
          </p>
        <% "failed" -> %>
          <p id={"recording-error-#{@recording.id}"} class="rec-meta">
            {error_message(@recording.error_code)}
          </p>
        <% _in_progress -> %>
          <p class="rec-meta">
            La transcripción todavía está en curso. Esta página se actualiza sola.
          </p>
      <% end %>
    </article>
    """
  end
end
