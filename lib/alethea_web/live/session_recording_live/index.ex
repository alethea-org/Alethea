defmodule AletheaWeb.SessionRecordingLive.Index do
  @moduledoc """
  Patient-scoped session recordings (session-recording S2/S3/S4).

  The professional confirms the patient's consent, then records the session
  in the browser (`SessionRecorder` hook, MediaRecorder). The hook streams the
  audio while recording (session-recording S2): `"start"` creates the
  recording, each `"chunk"` (base64, about every 10 s) is stored encrypted as
  soon as it arrives and acknowledged, and `"finish"` hands it to Oban for
  transcription. There is no file upload. The list follows status changes
  live over PubSub. Each ready (or needs-speakers) recording links to its own
  transcript page, `AletheaWeb.SessionRecordingLive.Show`.
  """
  use AletheaWeb, :live_view

  alias Alethea.Accounts
  alias Alethea.AI
  alias Alethea.ClinicalRecord
  alias Alethea.ClinicalRecord.SessionRecordings

  import AletheaWeb.SessionRecordingLive.Components

  @impl true
  # Rendered inside a tab of the patient view (`AletheaWeb.DashboardLive`).
  def mount(:not_mounted_at_router, %{"patient_id" => patient_id} = session, socket) do
    case AletheaWeb.EmbeddedTab.authenticate(session, socket) do
      {:cont, socket} -> mount(%{"patient_id" => patient_id}, session, socket)
      {:halt, socket} -> {:ok, socket}
    end
  end

  def mount(%{"patient_id" => patient_id}, _session, socket) do
    socket = assign_new(socket, :embedded, fn -> false end)
    professional = socket.assigns.current_professional

    with %{} = patient <- Accounts.get_patient_for_professional(professional.id, patient_id),
         {:ok, recordings} <- ClinicalRecord.list_session_recordings(professional, patient.id) do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Alethea.PubSub, SessionRecordings.topic(patient.id))
      end

      {:ok,
       socket
       |> assign(:page_title, "Sesiones grabadas · #{patient.alias}")
       |> assign(:patient, patient)
       |> assign(:transcription_enabled?, AI.enabled?(:ai_whisper))
       |> assign(:consent?, false)
       |> assign(:consent_form, consent_form(false))
       |> assign(:active_recording_ids, MapSet.new())
       |> assign(:recording_ids, MapSet.new(recordings, & &1.id))
       |> assign(:recordings_empty?, recordings == [])
       |> stream(:recordings, recordings)}
    else
      _unauthorized ->
        {:ok,
         socket
         |> put_flash(:error, "No estás autorizado para ver las sesiones de este paciente.")
         |> push_navigate(to: ~p"/patients")}
    end
  end

  # ── Consent + recording ─────────────────────────────────────────

  @impl true
  def handle_event("toggle_consent", %{"consent" => %{"confirmed" => confirmed}}, socket) do
    consent? = confirmed == "true"

    {:noreply,
     socket
     |> assign(:consent?, consent?)
     |> assign(:consent_form, consent_form(consent?))}
  end

  def handle_event("start", params, socket) do
    %{current_professional: professional, patient: patient} = socket.assigns

    with true <- socket.assigns.consent? and socket.assigns.transcription_enabled?,
         {:ok, recording} <-
           ClinicalRecord.start_session_recording(professional, patient.id, %{
             consent: true,
             content_type: Map.get(params, "content_type")
           }) do
      {:reply, %{id: recording.id},
       socket
       |> assign(
         :active_recording_ids,
         MapSet.put(socket.assigns.active_recording_ids, recording.id)
       )
       |> track_recording(recording)
       |> stream_insert(:recordings, recording, at: 0)}
    else
      false ->
        {:reply, %{error: "consent_required"},
         put_flash(socket, :error, "Confirmá el consentimiento del paciente antes de grabar.")}

      {:error, _reason} ->
        {:reply, %{error: "start_failed"},
         put_flash(socket, :error, "No se pudo iniciar la grabación.")}
    end
  end

  def handle_event("chunk", %{"id" => id, "seq" => seq, "data" => data}, socket)
      when is_binary(id) and is_integer(seq) and is_binary(data) do
    %{current_professional: professional, patient: patient} = socket.assigns

    with {:ok, audio} <- Base.decode64(data),
         :ok <-
           ClinicalRecord.append_session_recording_chunk(
             professional,
             patient.id,
             id,
             seq,
             audio
           ) do
      {:reply, %{ok: true, seq: seq}, track_active(socket, id)}
    else
      :error -> {:reply, %{error: "invalid_chunk"}, socket}
      {:error, reason} -> {:reply, %{error: chunk_error(reason)}, socket}
    end
  end

  def handle_event("chunk", _params, socket),
    do: {:reply, %{error: "invalid_chunk"}, socket}

  def handle_event("finish", %{"id" => id}, socket) when is_binary(id) do
    %{current_professional: professional, patient: patient} = socket.assigns

    case ClinicalRecord.finish_session_recording(professional, patient.id, id) do
      {:ok, recording} ->
        message =
          if recording.status == "failed",
            do: "La grabación no tenía audio, así que no se guardó.",
            else: "Grabación guardada. La transcripción está en curso."

        {:reply, %{ok: true},
         socket
         |> assign(:active_recording_ids, MapSet.delete(socket.assigns.active_recording_ids, id))
         |> stream_insert(:recordings, recording, at: 0)
         |> put_flash(if(recording.status == "failed", do: :error, else: :info), message)}

      {:error, _reason} ->
        {:reply, %{error: "finish_failed"},
         put_flash(socket, :error, "No se pudo finalizar la grabación.")}
    end
  end

  def handle_event("finish", _params, socket),
    do: {:reply, %{error: "finish_failed"}, socket}

  # ── Row actions ─────────────────────────────────────────────────────

  def handle_event("retry", %{"id" => id}, socket) do
    %{current_professional: professional, patient: patient} = socket.assigns

    case ClinicalRecord.retry_session_recording(professional, patient.id, id) do
      {:ok, recording} ->
        {:noreply,
         socket
         |> stream_insert(:recordings, recording)
         |> put_flash(:info, "Reintentando la transcripción.")}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Esta grabación ya no se puede reintentar: su audio fue eliminado."
         )}
    end
  end

  @impl true
  def handle_info({:session_recording_updated, id}, socket) do
    %{current_professional: professional, patient: patient} = socket.assigns

    case ClinicalRecord.get_session_recording(professional, patient.id, id) do
      {:ok, recording} ->
        {:noreply,
         socket
         |> track_recording(recording)
         |> stream_insert(:recordings, recording, at: 0)}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end

  # After a reconnect the LiveView process is new: the first chunk it
  # receives marks that recording as being recorded on this page again.
  defp track_active(socket, id) do
    %{current_professional: professional, patient: patient, active_recording_ids: ids} =
      socket.assigns

    with false <- MapSet.member?(ids, id),
         {:ok, recording} <- ClinicalRecord.get_session_recording(professional, patient.id, id) do
      socket
      |> assign(:active_recording_ids, MapSet.put(ids, id))
      |> stream_insert(:recordings, recording)
    else
      _ -> socket
    end
  end

  # Codes the hook understands: it stops resending on a permanent error.
  defp chunk_error(:not_recording), do: "not_recording"
  defp chunk_error(:chunk_too_large), do: "chunk_too_large"
  defp chunk_error(:recording_too_long), do: "recording_too_long"
  defp chunk_error(_reason), do: "invalid_chunk"

  defp track_recording(socket, recording) do
    socket
    |> assign(:recordings_empty?, false)
    |> assign(:recording_ids, MapSet.put(socket.assigns.recording_ids, recording.id))
  end

  defp consent_form(confirmed?),
    do: to_form(%{"confirmed" => to_string(confirmed?)}, as: "consent")

  defp count_label(1), do: "1 sesión"
  defp count_label(count), do: "#{count} sesiones"

  # A ready recording opens its transcript; one that needs speakers opens the
  # page where they are identified.
  defp opens_page?(%{status: status}), do: status in ["ready", "needs_speakers"]

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:capture_enabled?, assigns.consent? and assigns.transcription_enabled?)
      |> assign(:recordings_count, MapSet.size(assigns.recording_ids))

    ~H"""
    <div class={["session-recordings rec-sessions", @embedded && "is-embedded"]}>
      <div :if={!@embedded} class="rec-standalone-head">
        <.link
          id="back-to-dashboard-link"
          navigate={~p"/dashboard/patients/#{@patient.id}"}
          class="rec-back"
        >
          ← Volver al dashboard
        </.link>
        <h1 class="rec-title">Sesiones grabadas · {@patient.alias}</h1>
      </div>

      <div class="rec-sessions__columns">
        <section aria-label="Nueva sesión" class="rec-recorder">
          <span class="rec-recorder__eyebrow">Nueva sesión</span>

          <div
            id="session-recorder"
            phx-hook="SessionRecorder"
            data-enabled={to_string(@capture_enabled?)}
            class="rec-recorder__body"
          >
            <div id="session-recorder-clock" phx-update="ignore">
              <span class="rec-recorder__elapsed" data-recorder-elapsed>00:00</span>
            </div>

            <div
              :if={!@transcription_enabled?}
              id="transcription-disabled-notice"
              class="rec-recorder__notice"
              role="status"
            >
              <.icon name="hero-information-circle" class="size-5" />
              <div>
                <p class="rec-recorder__notice-title">Transcripción no configurada</p>
                <p class="rec-recorder__notice-text">
                  Este entorno no tiene un servicio de transcripción configurado, así que no se pueden grabar sesiones.
                </p>
              </div>
            </div>

            <.form
              for={@consent_form}
              id="consent-form"
              phx-change="toggle_consent"
              class="rec-recorder__consent"
            >
              <.input
                id="consent-confirmed"
                field={@consent_form[:confirmed]}
                type="checkbox"
                label="El paciente dio su consentimiento para grabar la sesión"
                disabled={!@transcription_enabled?}
              />
            </.form>

            <div id="session-recorder-controls" phx-update="ignore" class="rec-recorder__controls">
              <button
                type="button"
                class="rec-recorder__button rec-recorder__button--primary"
                data-recorder-action="start"
                disabled
              >
                Grabar
              </button>
              <button
                type="button"
                class="rec-recorder__button"
                data-recorder-action="pause"
                disabled
              >
                Pausar
              </button>
              <button
                type="button"
                class="rec-recorder__button"
                data-recorder-action="stop"
                disabled
              >
                Finalizar
              </button>
              <span class="rec-recorder__saved" data-recorder-saved></span>
              <span class="rec-recorder__status" data-recorder-status></span>
            </div>
          </div>

          <p class="rec-recorder__note">
            El audio se guarda cifrado mientras grabás. La transcripción se suma a la historia clínica del paciente y el audio se elimina al terminar.
          </p>
        </section>

        <section aria-label="Grabaciones" class="rec-history">
          <div class="rec-history__head">
            <h2 class="rec-h2">Grabaciones</h2>
            <span id="session-recordings-count" class="rec-history__count">
              {count_label(@recordings_count)}
            </span>
          </div>

          <div :if={@recordings_empty?} id="session-recordings-empty" class="rec-empty">
            <p class="rec-empty__title">Sin sesiones grabadas</p>
            <p class="rec-empty__text">Las sesiones que grabes aparecen acá.</p>
          </div>

          <div
            id="session-recordings-panel"
            class={["rec-history__panel", @recordings_empty? && "rec-history__panel--empty"]}
            tabindex="0"
            role="group"
            aria-label="Historial de grabaciones"
          >
            <div id="session-recordings-list" phx-update="stream">
              <%= for {dom_id, recording} <- @streams.recordings do %>
                <%= if opens_page?(recording) do %>
                  <.link
                    id={dom_id}
                    navigate={~p"/patients/#{@patient.id}/sessions/#{recording.id}"}
                    class="rec-row rec-row--link"
                  >
                    <span class="rec-row__date">{format_datetime(recording.recorded_at)}</span>
                    <span class="rec-row__detail">
                      {if recording.status == "ready",
                        do: minutes(recording.audio_duration_seconds),
                        else: "Se detectaron varias voces."}
                    </span>
                    <.status_pill status={recording.status} />
                    <.icon name="hero-chevron-right" class="size-4 rec-row__chevron" />
                  </.link>
                <% else %>
                  <div id={dom_id} class="rec-row">
                    <span class="rec-row__date">{format_datetime(recording.recorded_at)}</span>
                    <.row_detail recording={recording} active_recording_ids={@active_recording_ids} />
                    <.status_pill status={recording.status} />
                    <button
                      :if={SessionRecordings.retryable?(recording)}
                      type="button"
                      id={"retry-recording-#{recording.id}"}
                      class="rec-button"
                      phx-click="retry"
                      phx-value-id={recording.id}
                    >
                      Reintentar
                    </button>
                  </div>
                <% end %>
              <% end %>
            </div>
          </div>
          <span :if={!@recordings_empty?} class="rec-history__hint">
            Tocá una sesión para ver su transcripción.
          </span>
        </section>
      </div>
    </div>
    """
  end

  attr :recording, :map, required: true
  attr :active_recording_ids, :any, required: true

  defp row_detail(assigns) do
    ~H"""
    <%= case @recording.status do %>
      <% "recording" -> %>
        <span id={"recording-live-#{@recording.id}"} class="rec-row__detail">
          <%= if MapSet.member?(@active_recording_ids, @recording.id) do %>
            Grabando. El audio se guarda cada pocos segundos.
          <% else %>
            Grabación interrumpida: se procesará automáticamente.
          <% end %>
        </span>
      <% "transcribing" -> %>
        <span class="rec-row__detail">Transcribiendo la sesión. Esta lista se actualiza sola.</span>
      <% "failed" -> %>
        <span id={"recording-error-#{@recording.id}"} class="rec-row__detail">
          {error_message(@recording.error_code)}
          <span :if={!SessionRecordings.retryable?(@recording)} class="rec-row__subtle">
            El audio ya se eliminó, así que no se puede reintentar. Volvé a grabar la sesión.
          </span>
        </span>
    <% end %>
    """
  end
end
