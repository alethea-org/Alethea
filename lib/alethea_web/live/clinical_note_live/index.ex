defmodule AletheaWeb.ClinicalNoteLive.Index do
  @moduledoc """
  Patient-scoped clinical notes view.
  Displays immutable clinical notes in reverse chronological order and provides
  a creation form with an explicit immutability warning.
  """
  use AletheaWeb, :live_view

  alias Alethea.Accounts
  alias Alethea.ClinicalRecord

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

    case Accounts.get_patient_for_professional(professional.id, patient_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "No estás autorizado para ver las notas clínicas de este paciente.")
         |> push_navigate(to: ~p"/patients")}

      patient ->
        case ClinicalRecord.list_clinical_notes_page(professional, patient_id, []) do
          {:ok, %{entries: notes} = page} ->
            socket =
              socket
              |> assign(:page_title, "Notas clínicas · #{patient.alias}")
              |> assign(:patient, patient)
              |> assign(:form, empty_form())
              |> assign(:notes_empty?, notes == [])
              |> stream(:clinical_notes, notes)
              |> assign_notes_page(page)

            {:ok, socket}

          {:error, :unauthorized} ->
            {:ok,
             socket
             |> put_flash(
               :error,
               "No estás autorizado para ver las notas clínicas de este paciente."
             )
             |> push_navigate(to: ~p"/patients")}
        end
    end
  end

  @impl true
  def handle_event("load_more_notes", _params, %{assigns: %{notes_end?: true}} = socket),
    do: {:noreply, socket}

  def handle_event("load_more_notes", _params, socket) do
    professional = socket.assigns.current_professional

    case ClinicalRecord.list_clinical_notes_page(professional, socket.assigns.patient.id,
           before: socket.assigns.notes_cursor
         ) do
      {:ok, %{entries: notes} = page} ->
        {:noreply,
         socket
         |> stream(:clinical_notes, notes)
         |> assign_notes_page(page)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudieron cargar más notas clínicas.")}
    end
  end

  def handle_event("save_note", %{"clinical_note" => %{"body" => body} = params}, socket) do
    trimmed_body = String.trim(body)
    risk_change = parse_risk_change(params["risk_change"])

    if trimmed_body == "" do
      {:noreply,
       socket
       |> put_flash(:error, "El contenido de la nota clínica no puede estar vacío.")}
    else
      professional = socket.assigns.current_professional
      patient = socket.assigns.patient

      case ClinicalRecord.create_clinical_note(professional, patient.id, trimmed_body,
             risk_change: risk_change
           ) do
        {:ok, note} ->
          note_with_body = %{note | body: trimmed_body, professional: professional}
          notify_risk_change(socket, patient.id, risk_change)

          {:noreply,
           socket
           |> assign(:notes_empty?, false)
           |> assign(:form, empty_form())
           |> assign(:patient, apply_risk_flag(patient, risk_change))
           |> stream_insert(:clinical_notes, note_with_body, at: 0)
           |> put_flash(:info, "Nota clínica creada exitosamente.")}

        {:error, :risk_already_active} ->
          {:noreply, put_flash(socket, :error, "El paciente ya tiene un riesgo activo.")}

        {:error, :risk_not_active} ->
          {:noreply, put_flash(socket, :error, "El paciente no tiene un riesgo activo.")}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "No se pudo crear la nota clínica.")}
      end
    end
  end

  # Keeps the keyset cursor at the oldest note loaded so far. A page with no
  # entries keeps the previous cursor.
  defp assign_notes_page(socket, %{entries: entries, has_more?: has_more?}) do
    cursor =
      case List.last(entries) do
        nil -> Map.get(socket.assigns, :notes_cursor)
        note -> {note.inserted_at, note.id}
      end

    socket
    |> assign(:notes_cursor, cursor)
    |> assign(:notes_end?, !has_more?)
  end

  defp empty_form, do: to_form(%{"body" => "", "risk_change" => "none"}, as: "clinical_note")

  defp parse_risk_change("activated"), do: :activated
  defp parse_risk_change("deactivated"), do: :deactivated
  defp parse_risk_change(_), do: nil

  # Inside the patient view the header is the risk signal, so the parent
  # DashboardLive learns about the change and redraws it without a reload.
  defp notify_risk_change(%{parent_pid: parent}, patient_id, risk_change)
       when is_pid(parent) and risk_change in [:activated, :deactivated],
       do: send(parent, {:patient_risk_changed, patient_id, risk_change == :activated})

  defp notify_risk_change(_socket, _patient_id, _risk_change), do: :ok

  defp apply_risk_flag(patient, :activated), do: %{patient | urgent_intervention: true}
  defp apply_risk_flag(patient, :deactivated), do: %{patient | urgent_intervention: false}
  defp apply_risk_flag(patient, nil), do: patient

  defp risk_change_label("activated"), do: "Riesgo activado"
  defp risk_change_label("deactivated"), do: "Riesgo desactivado"

  defp format_datetime(%DateTime{} = datetime) do
    Calendar.strftime(datetime, "%d/%m/%Y %H:%M")
  end

  defp format_datetime(nil), do: ""

  @impl true
  def render(assigns) do
    ~H"""
    <section
      aria-label="Notas clínicas"
      class={["clinical-notes-container rec-notes", @embedded && "is-embedded"]}
    >
      <.link
        :if={!@embedded}
        id="back-to-dashboard-link"
        navigate={~p"/dashboard/patients/#{@patient.id}"}
        class="rec-back"
      >
        ← Volver al dashboard
      </.link>
      <h1 :if={!@embedded} class="rec-title">Notas clínicas · {@patient.alias}</h1>

      <div class="rec-notes__head">
        <h2 class="rec-h2">Notas clínicas</h2>
        <span
          :if={!@embedded}
          id="patient-risk-status"
          class={[
            "rec-pill",
            if(@patient.urgent_intervention, do: "rec-pill--danger", else: "rec-pill--ok")
          ]}
        >
          {if @patient.urgent_intervention, do: "Riesgo activo", else: "Sin riesgo activo"}
        </span>
      </div>

      <.form for={@form} id="clinical-note-form" phx-submit="save_note" class="rec-note-form">
        <.input
          id="clinical-note-body-input"
          field={@form[:body]}
          type="textarea"
          label="Nueva nota clínica"
          placeholder="Describí las observaciones clínicas, evolución o aspectos relevantes..."
          rows="4"
          class="rec-note-form__textarea"
        />
        <fieldset id="risk-change-fieldset" class="rec-choices rec-note-form__risk">
          <legend class="rec-note-form__legend">Riesgo del paciente</legend>
          <label
            :for={
              {value, label} <- [
                {"none", "Sin cambios"},
                {"activated", "Activar riesgo"},
                {"deactivated", "Desactivar riesgo"}
              ]
            }
            for={"risk-change-#{value}"}
            class="rec-choice"
          >
            <input
              type="radio"
              id={"risk-change-#{value}"}
              name={@form[:risk_change].name}
              value={value}
              checked={@form[:risk_change].value == value}
            />
            {label}
          </label>
        </fieldset>
        <div class="rec-note-form__footer">
          <span id="immutability-notice" class="rec-note-form__notice">
            <.icon name="hero-lock-closed" class="size-4" />
            Una vez guardada, no se puede editar ni eliminar.
          </span>
          <button
            type="submit"
            id="save-clinical-note-button"
            class="rec-button rec-button--primary"
          >
            Guardar nota clínica
          </button>
        </div>
      </.form>

      <h3 class="rec-h3">Historial de notas</h3>

      <div :if={@notes_empty?} id="clinical-notes-empty" class="rec-empty">
        <p class="rec-empty__title">Sin notas clínicas registradas</p>
        <p class="rec-empty__text">
          Este paciente todavía no tiene notas clínicas. Utilizá el formulario superior para registrar la primera nota.
        </p>
      </div>

      <div
        id="clinical-notes-list"
        class="scroll-panel rec-notes__list"
        phx-update="stream"
        phx-viewport-bottom={!@notes_end? && "load_more_notes"}
      >
        <article :for={{dom_id, note} <- @streams.clinical_notes} id={dom_id} class="rec-note">
          <div class="rec-note__meta">
            <span class="rec-note__author">
              {if note.professional,
                do: note.professional.full_name || note.professional.email,
                else: "Profesional"}
            </span>
            <span class="rec-note__date">{format_datetime(note.inserted_at)}</span>
            <span
              :if={note.risk_change}
              class={[
                "risk-change-badge rec-pill",
                if(note.risk_change == "activated", do: "rec-pill--danger", else: "rec-pill--ok")
              ]}
            >
              {risk_change_label(note.risk_change)}
            </span>
          </div>
          <p class="rec-note__body">{note.body}</p>
        </article>
      </div>

      <button
        :if={!@notes_end?}
        type="button"
        id="load-more-notes"
        class="rec-button rec-notes__more"
        phx-click="load_more_notes"
      >
        Cargar más
      </button>
    </section>
    """
  end
end
