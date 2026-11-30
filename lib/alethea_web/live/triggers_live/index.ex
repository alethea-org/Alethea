defmodule AletheaWeb.TriggersLive.Index do
  @moduledoc """
  Patient-scoped Triggers tab (Issue #440, #442, #448; redesign S10, S11).

  Shows the trigger counters, two columns (scheduled "Triggers activos" and
  "Triggers reactivos") and the firing history. "Nuevo trigger" and "Editar"
  open one two-step modal: the fields first, then the exact message the
  patient will receive. Creating or saving persists the instruction together
  with that message, so there is no approval state.
  """
  use AletheaWeb, :live_view

  alias Alethea.Accounts
  alias Alethea.Triggers
  alias Alethea.Triggers.Schedule

  @tz_database Tz.TimeZoneDatabase
  @default_timezone "America/Santiago"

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

    with {:ok, valid_patient_id} <- Ecto.UUID.cast(patient_id),
         %Accounts.Patient{} = patient <-
           Accounts.get_patient_for_professional(professional.id, valid_patient_id) do
      with {:ok, active_page} <-
             Triggers.list_triggers_page(professional, patient.id, kind: "active"),
           {:ok, reactive_page} <-
             Triggers.list_triggers_page(professional, patient.id, kind: "reactive"),
           {:ok, firings_page} <- Triggers.list_firings_page(professional, patient.id) do
        socket =
          socket
          |> assign(:page_title, "Triggers · #{patient.alias}")
          |> assign(:patient, patient)
          |> assign(:modal, nil)
          |> assign(:approving, false)
          |> assign(:reactive_approving, false)
          |> assign(:saving, false)
          |> reset_forms()
          |> assign(:firings_empty?, firings_page.entries == [])
          |> refresh_summary()
          |> put_page(:active_triggers, active_page)
          |> put_page(:reactive_triggers, reactive_page)
          |> put_page(:firings, firings_page)

        {:ok, socket}
      else
        {:error, :unauthorized} ->
          {:ok,
           socket
           |> put_flash(:error, "No estás autorizado para acceder a este paciente.")
           |> push_navigate(to: ~p"/patients")}
      end
    else
      _ ->
        {:ok,
         socket
         |> put_flash(:error, "No estás autorizado para acceder a este paciente.")
         |> push_navigate(to: ~p"/patients")}
    end
  end

  # Per-list assigns holding the keyset cursor and the "no more pages" flag.
  @page_keys %{
    active_triggers: {:active_triggers_cursor, :active_triggers_end?},
    reactive_triggers: {:reactive_triggers_cursor, :reactive_triggers_end?},
    firings: {:firings_cursor, :firings_end?}
  }

  # Appends one page to a list stream and tracks its cursor and end flag.
  defp put_page(socket, list, %{entries: entries, more?: more?, cursor: cursor}) do
    {cursor_key, end_key} = Map.fetch!(@page_keys, list)
    cursor = cursor || socket.assigns[cursor_key]

    socket
    |> stream(list, entries)
    |> assign(cursor_key, cursor)
    |> assign(end_key, not more?)
  end

  # Fetches only the page after the stored cursor; a no-op once the end is reached.
  defp load_more(socket, list, fetch) do
    {cursor_key, end_key} = Map.fetch!(@page_keys, list)

    if socket.assigns[end_key] do
      {:noreply, socket}
    else
      case fetch.(socket.assigns.current_professional, socket.assigns.patient.id,
             before: socket.assigns[cursor_key]
           ) do
        {:ok, page} -> {:noreply, put_page(socket, list, page)}
        {:error, _reason} -> {:noreply, socket}
      end
    end
  end

  @impl true
  def handle_event("load_more_active_triggers", _params, socket) do
    load_more(socket, :active_triggers, fn pro, patient_id, opts ->
      Triggers.list_triggers_page(pro, patient_id, [kind: "active"] ++ opts)
    end)
  end

  def handle_event("load_more_reactive_triggers", _params, socket) do
    load_more(socket, :reactive_triggers, fn pro, patient_id, opts ->
      Triggers.list_triggers_page(pro, patient_id, [kind: "reactive"] ++ opts)
    end)
  end

  def handle_event("load_more_firings", _params, socket) do
    load_more(socket, :firings, &Triggers.list_firings_page/3)
  end

  # --- Modal (S11) ---

  def handle_event("open_trigger_modal", _params, socket) do
    {:noreply,
     socket
     |> reset_forms()
     |> assign(:modal, %{
       mode: :new,
       kind: "active",
       step: :form,
       trigger_id: nil,
       expected_revision: nil,
       when_label: nil
     })}
  end

  def handle_event(
        "switch_trigger_kind",
        %{"kind" => kind},
        %{assigns: %{modal: %{mode: :new, step: :form} = modal}} = socket
      )
      when kind in ["active", "reactive"] do
    {:noreply, assign(socket, :modal, %{modal | kind: kind})}
  end

  def handle_event("switch_trigger_kind", _params, socket), do: {:noreply, socket}

  def handle_event("close_trigger_modal", _params, socket) do
    {:noreply, socket |> assign(:modal, nil) |> reset_forms()}
  end

  def handle_event("back_to_trigger_form", _params, %{assigns: %{modal: %{} = modal}} = socket) do
    {:noreply, assign(socket, :modal, %{modal | step: :form})}
  end

  def handle_event("back_to_trigger_form", _params, socket), do: {:noreply, socket}

  def handle_event("edit_trigger", %{"id" => trigger_id}, socket) do
    open_edit(socket, trigger_id)
  end

  def handle_event("edit_reactive_trigger", %{"id" => trigger_id}, socket) do
    open_edit(socket, trigger_id)
  end

  # --- Reactive triggers (#448) ---

  def handle_event("validate_reactive", %{"reactive_trigger" => params}, socket) do
    # The preview is bound to the condition and instruction it was drafted
    # for; editing either discards it.
    socket =
      if socket.assigns.reactive_preview_draft != nil and
           reactive_inputs(params) !=
             {socket.assigns.reactive_preview_condition,
              socket.assigns.reactive_preview_instruction} do
        clear_reactive_preview(socket)
      else
        socket
      end

    {:noreply, assign_reactive_form(socket, params)}
  end

  def handle_event("generate_reactive_preview", %{"reactive_trigger" => params}, socket) do
    socket = assign_reactive_form(socket, params)

    case reactive_inputs(params) do
      {"", _instruction} ->
        {:noreply,
         socket
         |> clear_reactive_preview()
         |> put_flash(:error, "La condición no puede estar vacía.")}

      {_condition, ""} ->
        {:noreply,
         socket
         |> clear_reactive_preview()
         |> put_flash(:error, "La instrucción no puede estar vacía.")}

      {condition, instruction} ->
        professional = socket.assigns.current_professional
        patient = socket.assigns.patient

        case Triggers.generate_preview(professional, patient.id, instruction) do
          {:ok, %{draft: draft}} ->
            {:noreply,
             socket
             |> assign(:reactive_preview_draft, draft)
             |> assign(:reactive_preview_condition, condition)
             |> assign(:reactive_preview_instruction, instruction)
             |> show_preview_step()}

          {:error, :unauthorized} ->
            {:noreply,
             socket
             |> clear_reactive_preview()
             |> put_flash(:error, "No estás autorizado para generar vistas previas.")}

          {:error, _reason} ->
            {:noreply,
             socket
             |> clear_reactive_preview()
             |> put_flash(:error, "No se pudo generar la vista previa. Inténtalo nuevamente.")}
        end
    end
  end

  def handle_event("approve_reactive_trigger", _params, %{assigns: %{modal: %{mode: :edit}}} = s),
    do: {:noreply, s}

  def handle_event("approve_reactive_trigger", _params, socket) do
    draft = socket.assigns.reactive_preview_draft

    cond do
      socket.assigns.reactive_approving ->
        {:noreply, socket}

      is_nil(draft) or String.trim(draft) == "" ->
        {:noreply, put_flash(socket, :error, "Debes generar una vista previa antes de aprobar.")}

      true ->
        professional = socket.assigns.current_professional
        patient = socket.assigns.patient

        # Bound strictly to the server-owned preview snapshot.
        attrs = %{
          "condition" => socket.assigns.reactive_preview_condition,
          "instruction" => socket.assigns.reactive_preview_instruction,
          "draft_message" => draft,
          "approved_text" => draft
        }

        attrs = Map.merge(attrs, reactive_options(socket.assigns.reactive_form.params))

        socket = assign(socket, :reactive_approving, true)

        case Triggers.create_and_approve_reactive_trigger(professional, patient.id, attrs) do
          {:ok, trigger} ->
            {:noreply,
             socket
             |> assign(:reactive_approving, false)
             |> assign(:modal, nil)
             |> reset_forms()
             |> stream_insert(:reactive_triggers, trigger, at: 0)
             |> refresh_summary()
             |> put_flash(:info, "Trigger reactivo creado exitosamente.")}

          {:error, :unauthorized} ->
            {:noreply,
             socket
             |> assign(:reactive_approving, false)
             |> put_flash(:error, "No estás autorizado para modificar este paciente.")}

          {:error, :reactive_limit_reached} ->
            {:noreply,
             socket
             |> assign(:reactive_approving, false)
             |> put_flash(:error, reactive_limit_message())}

          {:error, _reason} ->
            {:noreply,
             socket
             |> assign(:reactive_approving, false)
             |> put_flash(
               :error,
               "No se pudo crear el trigger reactivo. Revisa los datos e inténtalo nuevamente."
             )}
        end
    end
  end

  # --- Scheduled (active) triggers ---

  def handle_event("validate", %{"trigger" => params}, socket) do
    new_instruction = Map.get(params, "instruction", "") |> String.trim()
    preview_instruction = socket.assigns[:preview_instruction]

    # B2: Invalidate displayed/server-owned preview if instruction has changed
    socket =
      if preview_instruction != nil and preview_instruction != new_instruction do
        clear_active_preview(socket)
      else
        socket
      end

    {:noreply, assign(socket, :form, to_form(params, as: "trigger"))}
  end

  def handle_event("generate_preview", %{"trigger" => params}, socket) do
    instruction = Map.get(params, "instruction", "") |> String.trim()
    socket = assign(socket, :form, to_form(params, as: "trigger"))

    if instruction == "" do
      {:noreply,
       socket
       |> clear_active_preview()
       |> put_flash(:error, "La instrucción no puede estar vacía.")}
    else
      professional = socket.assigns.current_professional
      patient = socket.assigns.patient

      case Triggers.generate_preview(professional, patient.id, instruction) do
        {:ok, %{draft: draft}} ->
          {:noreply,
           socket
           |> assign(:preview_draft, draft)
           |> assign(:preview_instruction, instruction)
           |> show_preview_step()}

        {:error, :unauthorized} ->
          {:noreply,
           socket
           |> clear_active_preview()
           |> put_flash(:error, "No estás autorizado para generar vistas previas.")}

        {:error, _reason} ->
          {:noreply,
           socket
           |> clear_active_preview()
           |> put_flash(:error, "No se pudo generar la vista previa. Inténtalo nuevamente.")}
      end
    end
  end

  def handle_event("generate_preview", _params, socket) do
    params = socket.assigns.form.params || %{}
    handle_event("generate_preview", %{"trigger" => params}, socket)
  end

  def handle_event("approve_trigger", _params, %{assigns: %{modal: %{mode: :edit}}} = socket),
    do: {:noreply, socket}

  def handle_event("approve_trigger", _params, socket) do
    if socket.assigns[:approving] do
      {:noreply, socket}
    else
      preview_draft = socket.assigns.preview_draft
      preview_instruction = socket.assigns.preview_instruction
      params = socket.assigns.form.params || %{}
      instruction = Map.get(params, "instruction", "") |> String.trim()
      schedule_type = Map.get(params, "schedule_type", "once")
      date = Map.get(params, "date", "")
      time = Map.get(params, "time", "")
      weekdays = Map.get(params, "weekdays", [])
      end_date = Map.get(params, "end_date", "")

      cond do
        is_nil(preview_draft) or String.trim(preview_draft) == "" ->
          {:noreply,
           put_flash(socket, :error, "Debes generar una vista previa antes de aprobar.")}

        is_nil(preview_instruction) or preview_instruction != instruction ->
          {:noreply,
           socket
           |> clear_active_preview()
           |> put_flash(
             :error,
             "La instrucción cambió. Debes generar una nueva vista previa antes de aprobar."
           )}

        instruction == "" ->
          {:noreply, put_flash(socket, :error, "La instrucción no puede estar vacía.")}

        schedule_type == "once" and (date == "" or time == "") ->
          {:noreply, put_flash(socket, :error, "Debes especificar fecha y hora.")}

        schedule_type in ["daily", "weekly"] and time == "" ->
          {:noreply, put_flash(socket, :error, "Debes especificar la hora de envío.")}

        schedule_type == "weekly" and (is_nil(weekdays) or weekdays == []) ->
          {:noreply, put_flash(socket, :error, "Debes seleccionar al menos un día de la semana.")}

        true ->
          attrs = %{
            "instruction" => instruction,
            "draft_message" => preview_draft,
            "approved_text" => preview_draft,
            "schedule_type" => schedule_type,
            "date" => date,
            "time" => time,
            "weekdays" => weekdays,
            "end_date" => end_date
          }

          create_active_trigger(assign(socket, :approving, true), attrs)
      end
    end
  end

  # --- Edit (S11): instruction and the shown message are saved together ---

  def handle_event("save_trigger_edit", _params, %{assigns: %{modal: %{mode: :edit}}} = socket) do
    modal = socket.assigns.modal
    {draft, attrs} = edit_snapshot(socket, modal.kind)

    cond do
      socket.assigns.saving ->
        {:noreply, socket}

      is_nil(draft) or String.trim(draft) == "" ->
        {:noreply, put_flash(socket, :error, "Debes generar una vista previa antes de aprobar.")}

      true ->
        attrs =
          Map.merge(attrs, %{
            "expected_revision" => modal.expected_revision,
            "approved_text" => draft,
            "draft_message" => draft
          })

        socket = assign(socket, :saving, true)

        socket.assigns.current_professional
        |> Triggers.revise_trigger(socket.assigns.patient.id, modal.trigger_id, attrs)
        |> handle_revise_result(assign(socket, :saving, false))
    end
  end

  def handle_event("save_trigger_edit", _params, socket) do
    {:noreply, put_flash(socket, :error, "Debes generar una vista previa antes de aprobar.")}
  end

  # --- Status actions ---

  def handle_event("deactivate_trigger", %{"id" => trigger_id}, socket) do
    professional = socket.assigns.current_professional
    patient = socket.assigns.patient

    case Triggers.deactivate_trigger(professional, patient.id, trigger_id) do
      {:ok, updated_trigger} ->
        {:noreply,
         socket
         |> put_trigger(updated_trigger)
         |> refresh_summary()
         |> put_flash(:info, "Trigger desactivado.")}

      {:error, :already_fired} ->
        {:noreply,
         put_flash(socket, :error, "El trigger ya fue ejecutado y no puede ser modificado.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "No estás autorizado para modificar este trigger.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Trigger no encontrado.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo desactivar el trigger.")}
    end
  end

  def handle_event("archive_trigger", %{"id" => trigger_id}, socket) do
    professional = socket.assigns.current_professional
    patient = socket.assigns.patient

    case Triggers.archive_trigger(professional, patient.id, trigger_id) do
      {:ok, archived} ->
        stream = if reactive?(archived), do: :reactive_triggers, else: :active_triggers

        {:noreply,
         socket
         |> stream_delete(stream, archived)
         |> refresh_summary()
         |> put_flash(:info, "Trigger eliminado.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "No estás autorizado para modificar este trigger.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Trigger no encontrado.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo eliminar el trigger.")}
    end
  end

  def handle_event("activate_trigger", %{"id" => trigger_id}, socket) do
    professional = socket.assigns.current_professional
    patient = socket.assigns.patient

    case Triggers.activate_trigger(professional, patient.id, trigger_id) do
      {:ok, updated_trigger} ->
        {:noreply,
         socket
         |> put_trigger(updated_trigger)
         |> refresh_summary()
         |> put_flash(:info, "Trigger activado exitosamente.")}

      {:error, :unapproved} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "No se puede activar un trigger sin mensaje aprobado. Editalo para ver y guardar su mensaje."
         )}

      {:error, {:expired_schedule, msg}} ->
        {:noreply, put_flash(socket, :error, msg)}

      {:error, {:end_date_passed, msg}} ->
        {:noreply, put_flash(socket, :error, msg)}

      {:error, :already_fired} ->
        {:noreply,
         put_flash(socket, :error, "El trigger ya fue ejecutado y no puede ser modificado.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "No estás autorizado para modificar este trigger.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Trigger no encontrado.")}

      {:error, :reactive_limit_reached} ->
        {:noreply, put_flash(socket, :error, reactive_limit_message())}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo activar el trigger.")}
    end
  end

  def handle_event("resume_trigger", %{"id" => trigger_id}, socket) do
    professional = socket.assigns.current_professional
    patient = socket.assigns.patient

    case Triggers.resume_trigger(professional, patient.id, trigger_id) do
      {:ok, updated_trigger} ->
        {:noreply,
         socket
         |> put_trigger(updated_trigger)
         |> refresh_summary()
         |> put_flash(:info, "Trigger reanudado exitosamente.")}

      {:error, :unapproved} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "No se puede reanudar un trigger sin mensaje aprobado. Editalo para ver y guardar su mensaje."
         )}

      {:error, {:expired_schedule, msg}} ->
        {:noreply, put_flash(socket, :error, msg)}

      {:error, {:end_date_passed, msg}} ->
        {:noreply, put_flash(socket, :error, msg)}

      {:error, :already_fired} ->
        {:noreply,
         put_flash(socket, :error, "El trigger ya fue ejecutado y no puede ser modificado.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "No estás autorizado para modificar este trigger.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Trigger no encontrado.")}

      {:error, :reactive_limit_reached} ->
        {:noreply, put_flash(socket, :error, reactive_limit_message())}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo reanudar el trigger.")}
    end
  end

  # --- Helpers ---

  defp create_active_trigger(socket, attrs) do
    professional = socket.assigns.current_professional
    patient = socket.assigns.patient

    case Triggers.create_and_approve_trigger(professional, patient.id, attrs) do
      {:ok, trigger} ->
        {:noreply,
         socket
         |> assign(:approving, false)
         |> assign(:modal, nil)
         |> reset_forms()
         |> stream_insert(:active_triggers, trigger, at: 0)
         |> refresh_summary()
         |> put_flash(:info, "Trigger programado exitosamente.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:approving, false)
         |> put_flash(:error, create_error_message(reason))}
    end
  end

  defp create_error_message({tag, msg})
       when tag in [:gap, :ambiguous, :invalid_end_date, :empty_weekdays] and is_binary(msg),
       do: msg

  defp create_error_message(:invalid_end_date),
    do: "La fecha de fin no puede ser anterior al primer envío."

  defp create_error_message(:empty_weekdays),
    do: "Debes seleccionar al menos un día de la semana."

  defp create_error_message(:past_schedule),
    do: "La fecha y hora programada debe ser en el futuro."

  defp create_error_message(:empty_instruction), do: "La instrucción no puede estar vacía."
  defp create_error_message(:empty_approved_text), do: "El texto aprobado no puede estar vacío."

  defp create_error_message(_reason),
    do: "No se pudo programar el trigger. Revisa los datos e inténtalo nuevamente."

  defp open_edit(socket, trigger_id) do
    professional = socket.assigns.current_professional
    patient = socket.assigns.patient

    case Triggers.get_trigger(professional, patient.id, trigger_id) do
      {:ok, %{status: "fired"}} ->
        {:noreply,
         put_flash(socket, :error, "El trigger ya fue ejecutado y no puede ser modificado.")}

      {:ok, trigger} ->
        kind = if reactive?(trigger), do: "reactive", else: "active"

        socket =
          socket
          |> reset_forms()
          |> assign(:modal, %{
            mode: :edit,
            kind: kind,
            step: :form,
            trigger_id: trigger.id,
            expected_revision: trigger.approval_revision,
            when_label: when_label(trigger)
          })

        socket =
          if kind == "reactive" do
            assign_reactive_form(socket, %{
              "condition" => trigger.decrypted_condition || "",
              "instruction" => trigger.decrypted_instruction || "",
              "cooldown_hours" => to_string(trigger.cooldown_hours),
              "fire_once" => to_string(trigger.fire_once)
            })
          else
            assign(
              socket,
              :form,
              to_form(
                Map.put(
                  default_active_params(),
                  "instruction",
                  trigger.decrypted_instruction || ""
                ),
                as: "trigger"
              )
            )
          end

        {:noreply, socket}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "No estás autorizado para modificar este trigger.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Trigger no encontrado.")}
    end
  end

  # The server-owned preview and the fields it was drafted for.
  defp edit_snapshot(socket, "active") do
    {socket.assigns.preview_draft, %{"instruction" => socket.assigns.preview_instruction}}
  end

  defp edit_snapshot(socket, "reactive") do
    attrs =
      Map.merge(
        %{
          "instruction" => socket.assigns.reactive_preview_instruction,
          "condition" => socket.assigns.reactive_preview_condition
        },
        reactive_options(socket.assigns.reactive_form.params)
      )

    {socket.assigns.reactive_preview_draft, attrs}
  end

  defp handle_revise_result({:ok, trigger}, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> reset_forms()
     |> put_trigger(trigger)
     |> refresh_summary()
     |> put_flash(:info, "Trigger actualizado exitosamente.")}
  end

  defp handle_revise_result({:error, :stale_revision}, socket) do
    %{modal: modal, current_professional: professional, patient: patient} = socket.assigns

    socket =
      case Triggers.get_trigger(professional, patient.id, modal.trigger_id) do
        {:ok, trigger} ->
          socket
          |> put_trigger(trigger)
          |> assign(:modal, %{modal | expected_revision: trigger.approval_revision, step: :form})

        _ ->
          assign(socket, :modal, %{modal | step: :form})
      end

    {:noreply,
     socket
     |> clear_active_preview()
     |> clear_reactive_preview()
     |> put_flash(
       :error,
       "El trigger fue modificado concurrentemente. Debes generar una nueva vista previa antes de aprobar."
     )}
  end

  defp handle_revise_result({:error, reason}, socket) do
    {:noreply, put_flash(socket, :error, revise_error_message(reason, socket.assigns.modal))}
  end

  defp revise_error_message({tag, msg}, _modal)
       when tag in [:expired_schedule, :end_date_passed] and is_binary(msg),
       do: msg

  defp revise_error_message(:empty_instruction, _), do: "La instrucción no puede estar vacía."
  defp revise_error_message(:empty_condition, _), do: "La condición no puede estar vacía."

  defp revise_error_message(:empty_approved_text, _),
    do: "El texto aprobado no puede estar vacío."

  defp revise_error_message(:already_fired, _),
    do: "El trigger ya fue ejecutado y no puede ser modificado."

  defp revise_error_message(:unauthorized, _),
    do: "No estás autorizado para modificar este trigger."

  defp revise_error_message(:not_found, _), do: "Trigger no encontrado."

  defp revise_error_message(%Ecto.Changeset{}, %{kind: "reactive"}),
    do: "El enfriamiento debe ser de al menos 1 hora."

  defp revise_error_message(_reason, _modal),
    do: "No se pudo guardar el trigger. Inténtalo nuevamente."

  defp show_preview_step(%{assigns: %{modal: %{} = modal}} = socket),
    do: assign(socket, :modal, %{modal | step: :preview})

  defp show_preview_step(socket), do: socket

  defp refresh_summary(socket) do
    summary =
      case Triggers.get_trigger_summary(
             socket.assigns.current_professional,
             socket.assigns.patient.id
           ) do
        {:ok, summary} -> summary
        _ -> empty_summary()
      end

    assign(socket, :summary, summary)
  end

  defp empty_summary do
    kind = %{total: 0, active: 0, inactive: 0, fired: 0}
    %{total: 0, by_kind: %{active: kind, reactive: kind}, by_status: %{active: 0, fired: 0}}
  end

  # Inactivos covers everything that neither sends nor ended: inactive,
  # paused, and legacy rows without a message.
  defp inactive_count(summary),
    do: summary.total - summary.by_status.active - summary.by_status.fired

  defp reset_forms(socket) do
    socket
    |> assign(:form, to_form(default_active_params(), as: "trigger"))
    |> clear_active_preview()
    |> assign_reactive_form(default_reactive_params())
    |> clear_reactive_preview()
  end

  defp default_active_params do
    %{
      "instruction" => "",
      "schedule_type" => "once",
      "date" => "",
      "time" => "",
      "weekdays" => [],
      "end_date" => ""
    }
  end

  defp clear_active_preview(socket) do
    socket
    |> assign(:preview_draft, nil)
    |> assign(:preview_instruction, nil)
  end

  defp reactive?(%{kind: "reactive"}), do: true
  defp reactive?(_trigger), do: false

  # Routes an updated trigger to the stream of its column.
  defp put_trigger(socket, trigger) do
    if reactive?(trigger),
      do: stream_insert(socket, :reactive_triggers, trigger),
      else: stream_insert(socket, :active_triggers, trigger)
  end

  defp reactive_inputs(params) do
    {params |> Map.get("condition", "") |> to_string() |> String.trim(),
     params |> Map.get("instruction", "") |> to_string() |> String.trim()}
  end

  defp default_reactive_params do
    %{
      "condition" => "",
      "instruction" => "",
      "cooldown_hours" => "24",
      "fire_once" => "false"
    }
  end

  # Cooldown and fire-once as sent by the forms; absent keys keep the
  # context defaults.
  defp reactive_options(params) do
    (params || %{})
    |> Map.take(["cooldown_hours", "fire_once"])
    |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
  end

  defp reactive_limit_message do
    "Este paciente ya tiene #{Triggers.max_active_reactive_triggers()} triggers reactivos activos. " <>
      "Desactiva uno antes de crear o activar otro."
  end

  defp assign_reactive_form(socket, params),
    do: assign(socket, :reactive_form, to_form(params, as: "reactive_trigger"))

  defp clear_reactive_preview(socket) do
    socket
    |> assign(:reactive_preview_draft, nil)
    |> assign(:reactive_preview_condition, nil)
    |> assign(:reactive_preview_instruction, nil)
  end

  # --- Presentation ---

  # A trigger without an approved message (legacy two-phase edit) cannot
  # send, so it reads as inactive; there is no approval state (S11).
  defp display_status(%{status: "fired"}), do: "fired"
  defp display_status(%{approved_text: nil}), do: "inactive"
  defp display_status(%{status: status}), do: status

  defp unapproved?(%{approved_text: nil}), do: true
  defp unapproved?(_trigger), do: false

  defp status_label("active"), do: "Activo"
  defp status_label("inactive"), do: "Inactivo"
  defp status_label("paused_by_crisis"), do: "Pausado por crisis"
  defp status_label("paused_by_delivery_failures"), do: "Pausado por fallas de entrega"
  defp status_label("paused_by_patient"), do: "Pausado por el paciente"
  defp status_label("fired"), do: "Finalizado"
  defp status_label(other), do: other

  defp status_tone("active"), do: "ok"
  defp status_tone("paused_" <> _reason), do: "warn"
  defp status_tone(_status), do: "neutral"

  defp paused?(status),
    do: status in ["paused_by_crisis", "paused_by_delivery_failures", "paused_by_patient"]

  defp timezone(%{timezone: tz}) when is_binary(tz) and tz != "", do: tz
  defp timezone(_), do: @default_timezone

  defp local(%DateTime{} = dt, tz) do
    case DateTime.shift_zone(dt, tz, @tz_database) do
      {:ok, local} -> local
      _ -> dt
    end
  end

  defp weekday_name(%{} = date), do: date |> Date.day_of_week() |> Schedule.weekday_short_name()

  defp hhmm(%{hour: h, minute: m}),
    do: "#{String.pad_leading(to_string(h), 2, "0")}:#{String.pad_leading(to_string(m), 2, "0")}"

  defp day_month(%{day: d, month: m}), do: "#{d}/#{m}"

  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%d/%m/%Y")
  defp format_date(_), do: ""

  # "Una sola vez · Dom 29/11 · 11:00", "Semanal · Lun, Mié · 18:00",
  # "Diario · 08:30 · Hasta: 15/12/2026".
  defp schedule_line(trigger) do
    tz = timezone(trigger)

    base =
      case trigger.schedule_type do
        "daily" ->
          Enum.join(["Diario", time_label(trigger, tz)], " · ")

        "weekly" ->
          days =
            trigger.weekdays
            |> List.wrap()
            |> Enum.sort()
            |> Enum.map(&Schedule.weekday_short_name/1)

          Enum.join(["Semanal", Enum.join(days, ", "), time_label(trigger, tz)], " · ")

        _once ->
          case trigger.scheduled_at do
            %DateTime{} = at ->
              local = local(at, tz)
              "Una sola vez · #{weekday_name(local)} #{day_month(local)} · #{hhmm(local)}"

            _ ->
              "Una sola vez"
          end
      end

    if trigger.end_date, do: "#{base} · Hasta: #{format_date(trigger.end_date)}", else: base
  end

  defp time_label(%{time: %Time{} = time}, _tz), do: hhmm(time)
  defp time_label(%{scheduled_at: %DateTime{} = at}, tz), do: hhmm(local(at, tz))
  defp time_label(_trigger, _tz), do: ""

  defp reactive_when(trigger) do
    cooldown = "Enfriamiento: #{trigger.cooldown_hours} h"
    if trigger.fire_once, do: "Solo una vez · #{cooldown}", else: cooldown
  end

  defp when_label(trigger) do
    if reactive?(trigger), do: reactive_when(trigger), else: schedule_line(trigger)
  end

  # "dom 29/11 · 11:00" in the patient's timezone.
  defp next_send(%DateTime{} = at, tz) do
    local = local(at, tz)
    "#{String.downcase(weekday_name(local))} #{day_month(local)} · #{hhmm(local)}"
  end

  defp next_send(_at, _tz), do: nil

  # "Jue 26/11 · 18:00" in the patient's timezone.
  defp firing_when(%DateTime{} = at, tz) do
    local = local(at, tz)
    "#{weekday_name(local)} #{day_month(local)} · #{hhmm(local)}"
  end

  defp firing_when(_at, _tz), do: ""

  defp firing_status(firing) do
    cond do
      firing.status == "skipped" -> {"skipped", "Omitido"}
      reactive?(firing.trigger) -> {"reactive", "Reactivo"}
      firing.status == "not_delivered" -> {"failed", "No entregado"}
      firing.message && firing.message.delivery_state == "failed" -> {"failed", "No entregado"}
      firing.message && firing.message.delivery_state == "sent" -> {"sent", "Enviado"}
      true -> {"queued", "En cola"}
    end
  end

  # A scheduled firing that sent something shows exactly what the patient
  # received. Skipped and reactive firings have no outbound message of their
  # own (a reactive one points at the patient's inbound message), so they show
  # the trigger's message for context.
  defp firing_text(%{sent_text: text}) when is_binary(text), do: text

  defp firing_text(%{trigger: %{decrypted_approved_text: text}} = firing)
       when is_binary(text) do
    if is_nil(firing.message_id) or reactive?(firing.trigger), do: text
  end

  defp firing_text(_firing), do: nil

  # Closes a sentence with one period even when it already ends in one
  # (aliases are often initials, such as "Martín R.").
  defp sentence(text), do: String.trim_trailing(text, ".") <> "."

  # What step 2 says about "Cuándo" for a trigger being created.
  defp preview_when(%{mode: :edit, when_label: label}, _form, _reactive_form), do: label

  defp preview_when(%{kind: "reactive"}, _form, reactive_form) do
    params = reactive_form.params || %{}
    cooldown = "Enfriamiento: #{Map.get(params, "cooldown_hours", "24")} h"

    if Map.get(params, "fire_once") in ["true", true],
      do: "Solo una vez · #{cooldown}",
      else: cooldown
  end

  defp preview_when(_modal, form, _reactive_form) do
    params = form.params || %{}
    time = Map.get(params, "time", "")
    end_date = Map.get(params, "end_date", "")

    base =
      case Map.get(params, "schedule_type", "once") do
        "daily" ->
          Enum.join(["Diario", time], " · ")

        "weekly" ->
          days =
            params
            |> Map.get("weekdays", [])
            |> List.wrap()
            |> Enum.map(&parse_weekday/1)
            |> Enum.sort()
            |> Enum.map(&Schedule.weekday_short_name/1)

          Enum.join(["Semanal", Enum.join(days, ", "), time], " · ")

        _once ->
          case Date.from_iso8601(Map.get(params, "date", "")) do
            {:ok, date} -> "Una sola vez · #{weekday_name(date)} #{day_month(date)} · #{time}"
            _ -> Enum.join(["Una sola vez", time], " · ")
          end
      end

    case Date.from_iso8601(end_date) do
      {:ok, date} -> "#{base} · Hasta: #{format_date(date)}"
      _ -> base
    end
  end

  defp parse_weekday(value) do
    case Integer.parse(to_string(value)) do
      {day, ""} -> day
      _ -> 0
    end
  end

  defp timezone_city(patient) do
    patient
    |> timezone()
    |> String.split("/")
    |> List.last()
    |> String.replace("_", " ")
  end

  defp schedule_type(form), do: (form.params || %{}) |> Map.get("schedule_type", "once")

  defp weekday_checked?(form, day) do
    to_string(day) in (form.params
                       |> Map.get("weekdays", [])
                       |> List.wrap()
                       |> Enum.map(&to_string/1))
  end

  defp confirm_event(%{mode: :edit}), do: "save_trigger_edit"
  defp confirm_event(%{kind: "reactive"}), do: "approve_reactive_trigger"
  defp confirm_event(_modal), do: "approve_trigger"

  attr :id, :string, required: true
  attr :status, :string, required: true

  defp status_tag(assigns) do
    ~H"""
    <span id={@id} class={["tg-tag", "tg-tag--#{status_tone(@status)}"]}>
      {status_label(@status)}
    </span>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="triggers-page" class={["tg-page", @embedded && "is-embedded"]}>
      <.link
        :if={!@embedded}
        id="back-to-dashboard-link"
        navigate={~p"/dashboard/patients/#{@patient.id}"}
        class="tg-back"
      >
        ← Volver al paciente
      </.link>

      <div class="tg-head">
        <div class="tg-head__intro">
          <h2 class="tg-head__title">Triggers</h2>
          <p class="tg-head__lead">
            Mensajes que Alethea envía por vos: programados en un horario o reactivos a lo que escribe tu paciente. Al crearlo ves el mensaje exacto que va a recibir.
          </p>
          <button
            type="button"
            id="new-trigger-button"
            class="tg-btn tg-btn--primary"
            phx-click="open_trigger_modal"
          >
            Nuevo trigger
          </button>
        </div>
        <div id="triggers-counters" class="tg-counters">
          <div class="tg-counter">
            <span id="trigger-metric-active" class="tg-counter__value">
              {@summary.by_status.active}
            </span>
            <span class="tg-counter__label">Activos</span>
          </div>
          <div class="tg-counter">
            <span id="trigger-metric-inactive" class="tg-counter__value">
              {inactive_count(@summary)}
            </span>
            <span class="tg-counter__label">Inactivos</span>
          </div>
          <div class="tg-counter">
            <span id="trigger-metric-fired" class="tg-counter__value">
              {@summary.by_status.fired}
            </span>
            <span class="tg-counter__label">Finalizados</span>
          </div>
        </div>
      </div>

      <div class="tg-columns">
        <section
          id="active-triggers-column"
          class="tg-column"
          aria-label="Triggers programados"
        >
          <div class="tg-column__head">
            <div class="tg-column__titles">
              <h3 class="tg-column__title">Triggers activos</h3>
              <span class="tg-column__sub">programados por horario</span>
            </div>
            <span id="active-triggers-total" class="tg-column__sub">
              {@summary.by_kind.active.total} en total
            </span>
          </div>

          <div
            :if={@summary.by_kind.active.total == 0}
            id="active-triggers-empty"
            class="tg-empty"
          >
            No hay triggers activos programados para este paciente.
          </div>

          <div
            id="active-triggers"
            class="tg-list"
            phx-update="stream"
            phx-viewport-bottom={!@active_triggers_end? && "load_more_active_triggers"}
          >
            <article :for={{id, trigger} <- @streams.active_triggers} id={id} class="tg-card">
              <div id={"active-trigger-#{trigger.id}"} class="tg-card__inner">
                <div class="tg-card__meta">
                  <.status_tag
                    id={"trigger-status-badge-#{trigger.id}"}
                    status={display_status(trigger)}
                  />
                  <span id={"trigger-schedule-badge-#{trigger.id}"} class="tg-card__when">
                    {schedule_line(trigger)}
                  </span>
                </div>

                <p :if={trigger.decrypted_approved_text} class="tg-card__message">
                  {trigger.decrypted_approved_text}
                </p>
                <p :if={unapproved?(trigger)} class="tg-card__message tg-card__message--missing">
                  Todavía no tiene mensaje. Editalo para ver el mensaje y guardarlo.
                </p>

                <span class="tg-card__note">
                  Instrucción original: {trigger.decrypted_instruction || "(Cifrada)"}
                </span>

                <p
                  :if={trigger.status == "paused_by_delivery_failures"}
                  id={"trigger-pause-reason-#{trigger.id}"}
                  class="tg-card__pause"
                >
                  Pausado automáticamente tras 3 fallas consecutivas de entrega. Puedes reanudarlo cuando el canal esté disponible.
                </p>
                <p
                  :if={trigger.status == "paused_by_patient"}
                  id={"trigger-pause-reason-#{trigger.id}"}
                  class="tg-card__pause"
                >
                  El paciente pausó este trigger con el comando /pausa. Podés reanudarlo cuando corresponda.
                </p>

                <div class="tg-card__foot">
                  <span
                    :if={
                      display_status(trigger) == "active" &&
                        next_send(trigger.scheduled_at, timezone(trigger))
                    }
                    class="tg-card__next"
                  >
                    Próximo envío: {next_send(trigger.scheduled_at, timezone(trigger))}
                  </span>
                  <div class="tg-card__actions">
                    <%= if trigger.status != "fired" do %>
                      <button
                        type="button"
                        id={"edit-trigger-button-#{trigger.id}"}
                        class="tg-action"
                        phx-click="edit_trigger"
                        phx-value-id={trigger.id}
                      >
                        Editar
                      </button>
                      <%= cond do %>
                        <% unapproved?(trigger) -> %>
                        <% trigger.status == "active" -> %>
                          <button
                            type="button"
                            id={"deactivate-trigger-button-#{trigger.id}"}
                            class="tg-action"
                            phx-click="deactivate_trigger"
                            phx-value-id={trigger.id}
                          >
                            Desactivar
                          </button>
                        <% paused?(trigger.status) -> %>
                          <button
                            type="button"
                            id={"resume-trigger-button-#{trigger.id}"}
                            class="tg-action"
                            phx-click="resume_trigger"
                            phx-value-id={trigger.id}
                          >
                            Reanudar
                          </button>
                        <% true -> %>
                          <button
                            type="button"
                            id={"activate-trigger-button-#{trigger.id}"}
                            class="tg-action"
                            phx-click="activate_trigger"
                            phx-value-id={trigger.id}
                          >
                            Activar
                          </button>
                      <% end %>
                    <% end %>
                    <button
                      type="button"
                      id={"archive-trigger-button-#{trigger.id}"}
                      class="tg-action tg-action--danger"
                      phx-click="archive_trigger"
                      phx-value-id={trigger.id}
                      data-confirm="¿Eliminar este trigger? Deja de enviarse y desaparece de la lista. Su historial de envíos se conserva."
                    >
                      Eliminar
                    </button>
                  </div>
                </div>
              </div>
            </article>
          </div>
          <div :if={!@active_triggers_end?} class="tg-more">
            <button
              type="button"
              id="load-more-active-triggers"
              class="tg-action"
              phx-click="load_more_active_triggers"
            >
              Cargar más
            </button>
          </div>
        </section>

        <section
          id="reactive-triggers-column"
          class="tg-column"
          aria-label="Triggers reactivos"
        >
          <div class="tg-column__head">
            <div class="tg-column__titles">
              <h3 class="tg-column__title">Triggers reactivos</h3>
              <span class="tg-column__sub">por lo que escribe</span>
            </div>
            <span id="reactive-triggers-total" class="tg-column__sub">
              {@summary.by_kind.reactive.total} en total
            </span>
          </div>

          <div
            :if={@summary.by_kind.reactive.total == 0}
            id="reactive-triggers-empty"
            class="tg-empty"
          >
            No hay triggers reactivos para este paciente.
          </div>

          <div
            id="reactive-triggers"
            class="tg-list"
            phx-update="stream"
            phx-viewport-bottom={!@reactive_triggers_end? && "load_more_reactive_triggers"}
          >
            <article :for={{id, trigger} <- @streams.reactive_triggers} id={id} class="tg-card">
              <div id={"reactive-trigger-#{trigger.id}"} class="tg-card__inner">
                <div class="tg-card__meta">
                  <.status_tag
                    id={"reactive-trigger-status-badge-#{trigger.id}"}
                    status={display_status(trigger)}
                  />
                  <span class="tg-card__when">
                    <span
                      :if={trigger.fire_once}
                      id={"reactive-trigger-fire-once-badge-#{trigger.id}"}
                    >
                      Solo una vez ·
                    </span>
                    Enfriamiento: {trigger.cooldown_hours} h
                  </span>
                </div>

                <div class="tg-card__field">
                  <span class="tg-card__label">Condición</span>
                  <p class="tg-card__message">{trigger.decrypted_condition || "(Cifrada)"}</p>
                </div>
                <div class="tg-card__field">
                  <span class="tg-card__label">Mensaje aprobado</span>
                  <p :if={trigger.decrypted_approved_text} class="tg-card__message">
                    {trigger.decrypted_approved_text}
                  </p>
                  <p
                    :if={unapproved?(trigger)}
                    class="tg-card__message tg-card__message--missing"
                  >
                    Todavía no tiene mensaje. Editalo para ver el mensaje y guardarlo.
                  </p>
                </div>

                <div class="tg-card__foot tg-card__foot--end">
                  <div class="tg-card__actions">
                    <button
                      :if={trigger.status != "fired"}
                      type="button"
                      id={"edit-reactive-trigger-button-#{trigger.id}"}
                      class="tg-action"
                      phx-click="edit_trigger"
                      phx-value-id={trigger.id}
                    >
                      Editar
                    </button>
                    <%= cond do %>
                      <% unapproved?(trigger) -> %>
                      <% trigger.status == "active" -> %>
                        <button
                          type="button"
                          id={"deactivate-reactive-trigger-button-#{trigger.id}"}
                          class="tg-action"
                          phx-click="deactivate_trigger"
                          phx-value-id={trigger.id}
                        >
                          Desactivar
                        </button>
                      <% trigger.status == "paused_by_crisis" -> %>
                        <button
                          type="button"
                          id={"resume-reactive-trigger-button-#{trigger.id}"}
                          class="tg-action"
                          phx-click="resume_trigger"
                          phx-value-id={trigger.id}
                        >
                          Reanudar
                        </button>
                      <% trigger.status == "inactive" -> %>
                        <button
                          type="button"
                          id={"activate-reactive-trigger-button-#{trigger.id}"}
                          class="tg-action"
                          phx-click="activate_trigger"
                          phx-value-id={trigger.id}
                        >
                          Activar
                        </button>
                      <% true -> %>
                    <% end %>
                    <button
                      type="button"
                      id={"archive-reactive-trigger-button-#{trigger.id}"}
                      class="tg-action tg-action--danger"
                      phx-click="archive_trigger"
                      phx-value-id={trigger.id}
                      data-confirm="¿Eliminar este trigger? Deja de enviarse y desaparece de la lista. Su historial de envíos se conserva."
                    >
                      Eliminar
                    </button>
                  </div>
                </div>
              </div>
            </article>
          </div>
          <div :if={!@reactive_triggers_end?} class="tg-more">
            <button
              type="button"
              id="load-more-reactive-triggers"
              class="tg-action"
              phx-click="load_more_reactive_triggers"
            >
              Cargar más
            </button>
          </div>
        </section>
      </div>

      <section id="trigger-firings-section" class="tg-history" aria-label="Historial de envíos">
        <h3 class="tg-history__title">Historial de envíos</h3>

        <div :if={@firings_empty?} id="trigger-firings-empty" class="tg-empty">
          No hay envíos en el historial.
        </div>

        <div
          id="trigger-firings"
          phx-update="stream"
          phx-viewport-bottom={!@firings_end? && "load_more_firings"}
        >
          <div :for={{id, firing} <- @streams.firings} id={id} class="tg-history__item">
            <div id={"firing-#{firing.id}"} class="tg-history__row">
              <span
                id={"firing-status-#{firing.id}"}
                class={["tg-pill", "tg-pill--#{elem(firing_status(firing), 0)}"]}
              >
                {elem(firing_status(firing), 1)}
              </span>
              <span class="tg-history__when">
                {firing_when(firing.fired_at, timezone(firing.trigger || @patient))}
              </span>
              <span class="tg-history__text">{firing_text(firing)}</span>
              <%!-- A reactive firing points at the patient's own message, not a produced one;
                   a skipped firing (#444) has no message at all --%>
              <.link
                :if={firing.message_id && not reactive?(firing.trigger)}
                id={"firing-message-link-#{firing.id}"}
                navigate={~p"/patients/#{@patient.id}/triggers/messages/#{firing.message_id}"}
                class="tg-history__link"
              >
                Ver mensaje
              </.link>
            </div>
          </div>
        </div>
        <div :if={!@firings_end?} class="tg-more">
          <button
            type="button"
            id="load-more-firings"
            class="tg-action"
            phx-click="load_more_firings"
          >
            Cargar más
          </button>
        </div>
      </section>

      <div :if={@modal} id="trigger-modal-backdrop" class="tg-modal-backdrop">
        <div
          id="trigger-modal"
          class="tg-modal"
          role="dialog"
          aria-modal="true"
          aria-labelledby="trigger-modal-title"
          phx-window-keydown="close_trigger_modal"
          phx-key="escape"
          phx-click-away="close_trigger_modal"
          phx-mounted={JS.focus_first()}
        >
          <div class="tg-modal__head">
            <div class="tg-modal__titles">
              <h2 :if={@modal.step == :form} id="trigger-modal-title" class="tg-modal__title">
                {if @modal.mode == :edit, do: "Editar trigger", else: "Nuevo trigger"}
              </h2>
              <p :if={@modal.step == :form} class="tg-modal__sub">
                {sentence("Para #{@patient.alias}")}
              </p>
              <h2 :if={@modal.step == :preview} id="trigger-modal-title" class="tg-modal__title">
                Este es el mensaje
              </h2>
              <p :if={@modal.step == :preview} class="tg-modal__sub">
                Así lo va a recibir {@patient.alias} por Telegram.
              </p>
            </div>
            <button
              type="button"
              id="trigger-modal-close"
              class="tg-modal__close"
              aria-label="Cerrar"
              phx-click="close_trigger_modal"
            >
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </div>

          <%= if @modal.step == :form do %>
            <div
              :if={@modal.mode == :new}
              class="tg-switch"
              role="tablist"
              aria-label="Tipo de trigger"
            >
              <button
                type="button"
                role="tab"
                id="trigger-kind-active"
                aria-selected={to_string(@modal.kind == "active")}
                class={["tg-switch__option", @modal.kind == "active" && "is-selected"]}
                phx-click="switch_trigger_kind"
                phx-value-kind="active"
              >
                Activo · por horario
              </button>
              <button
                type="button"
                role="tab"
                id="trigger-kind-reactive"
                aria-selected={to_string(@modal.kind == "reactive")}
                class={["tg-switch__option", @modal.kind == "reactive" && "is-selected"]}
                phx-click="switch_trigger_kind"
                phx-value-kind="reactive"
              >
                Reactivo · por lo que escribe
              </button>
            </div>

            <.form
              :if={@modal.kind == "active"}
              for={@form}
              id="trigger-form"
              class="tg-form"
              phx-change="validate"
              phx-submit="generate_preview"
            >
              <.input
                id="trigger-instruction-input"
                field={@form[:instruction]}
                type="textarea"
                label="Instrucción terapéutica"
                placeholder="Escribe la instrucción en lenguaje clínico (ej. Preguntar cómo se sintió con el ejercicio de respiración)..."
                rows="3"
                required
              />

              <p :if={@modal.mode == :edit} id="trigger-edit-when" class="tg-form__note">
                Cuándo: {@modal.when_label}
              </p>

              <%= if @modal.mode == :new do %>
                <fieldset class="tg-fieldset">
                  <legend class="tg-fieldset__legend">Frecuencia</legend>
                  <label
                    :for={
                      {label, value} <- [
                        {"Una sola vez", "once"},
                        {"Diario", "daily"},
                        {"Semanal", "weekly"}
                      ]
                    }
                    class={["tg-pill-option", schedule_type(@form) == value && "is-selected"]}
                  >
                    <input
                      type="radio"
                      id={"trigger-schedule-type-#{value}"}
                      name="trigger[schedule_type]"
                      value={value}
                      checked={schedule_type(@form) == value}
                    />
                    {label}
                  </label>
                </fieldset>

                <fieldset
                  :if={schedule_type(@form) == "weekly"}
                  id="trigger-weekdays-selector"
                  class="tg-fieldset"
                >
                  <legend class="tg-fieldset__legend">Días de la semana</legend>
                  <label
                    :for={day <- 1..7}
                    class={["tg-day-option", weekday_checked?(@form, day) && "is-selected"]}
                  >
                    <input
                      type="checkbox"
                      id={"trigger-weekday-#{day}"}
                      name="trigger[weekdays][]"
                      value={to_string(day)}
                      checked={weekday_checked?(@form, day)}
                    />
                    {Schedule.weekday_short_name(day)}
                  </label>
                </fieldset>

                <div class="tg-form__grid">
                  <.input
                    :if={schedule_type(@form) == "once"}
                    id="trigger-date-input"
                    field={@form[:date]}
                    type="date"
                    label="Fecha de envío"
                    required
                  />
                  <.input
                    id="trigger-time-input"
                    field={@form[:time]}
                    type="time"
                    label="Hora de envío"
                    required
                  />
                  <.input
                    :if={schedule_type(@form) != "once"}
                    id="trigger-end-date-input"
                    field={@form[:end_date]}
                    type="date"
                    label="Fecha de fin (opcional)"
                  />
                </div>
                <span class="tg-form__note">
                  Horario de {timezone_city(@patient)}, el del paciente.
                </span>
              <% end %>

              <div class="tg-modal__foot">
                <span class="tg-modal__hint">
                  En el paso siguiente ves el mensaje exacto que recibe el paciente y lo creás.
                </span>
                <div class="tg-modal__buttons">
                  <button
                    type="button"
                    id="cancel-trigger-modal-button"
                    class="tg-btn tg-btn--secondary"
                    phx-click="close_trigger_modal"
                  >
                    Cancelar
                  </button>
                  <button
                    type="submit"
                    id="generate-preview-button"
                    class="tg-btn tg-btn--primary"
                    phx-disable-with="Generando..."
                  >
                    Ver mensaje
                  </button>
                </div>
              </div>
            </.form>

            <.form
              :if={@modal.kind == "reactive"}
              for={@reactive_form}
              id="reactive-trigger-form"
              class="tg-form"
              phx-change="validate_reactive"
              phx-submit="generate_reactive_preview"
            >
              <p class="tg-form__explain">
                Cuando el paciente escriba algo que coincida con la condición, Alethea envía el mensaje, como máximo una vez por período de enfriamiento.
              </p>
              <.input
                id="reactive-trigger-condition-input"
                field={@reactive_form[:condition]}
                type="textarea"
                label="Condición"
                placeholder="Describe cuándo debe activarse (ej. Habla de una discusión con su madre)..."
                rows="2"
                required
              />
              <.input
                id="reactive-trigger-instruction-input"
                field={@reactive_form[:instruction]}
                type="textarea"
                label="Instrucción terapéutica"
                placeholder="Escribe la instrucción en lenguaje clínico (ej. Retomar el ejercicio de comunicación asertiva)..."
                rows="3"
                required
              />
              <div class="tg-form__row">
                <div class="tg-form__cooldown">
                  <.input
                    id="reactive-trigger-cooldown-input"
                    field={@reactive_form[:cooldown_hours]}
                    type="number"
                    label="Enfriamiento (horas)"
                    min="1"
                    step="1"
                  />
                </div>
                <.input
                  id="reactive-trigger-fire-once-input"
                  field={@reactive_form[:fire_once]}
                  type="checkbox"
                  label="Disparar solo una vez"
                />
              </div>

              <div class="tg-modal__foot">
                <span class="tg-modal__hint">
                  En el paso siguiente ves el mensaje exacto que recibe el paciente y lo creás.
                </span>
                <div class="tg-modal__buttons">
                  <button
                    type="button"
                    id="cancel-trigger-modal-button"
                    class="tg-btn tg-btn--secondary"
                    phx-click="close_trigger_modal"
                  >
                    Cancelar
                  </button>
                  <button
                    type="submit"
                    id="generate-reactive-preview-button"
                    class="tg-btn tg-btn--primary"
                    phx-disable-with="Generando..."
                  >
                    Ver mensaje
                  </button>
                </div>
              </div>
            </.form>
          <% else %>
            <div id="trigger-preview-step" class="tg-preview">
              <div class="tg-preview__chat">
                <p id="trigger-preview-draft" class="tg-preview__bubble">
                  {if @modal.kind == "reactive", do: @reactive_preview_draft, else: @preview_draft}
                </p>
                <span class="tg-preview__caption">Alethea · Telegram</span>
              </div>

              <dl class="tg-preview__facts">
                <div class="tg-preview__fact">
                  <dt>Tipo</dt>
                  <dd id="trigger-preview-kind">
                    {if @modal.kind == "reactive",
                      do: "Reactivo · por lo que escribe",
                      else: "Activo · por horario"}
                  </dd>
                </div>
                <div class="tg-preview__fact">
                  <dt>Cuándo</dt>
                  <dd id="trigger-preview-when">{preview_when(@modal, @form, @reactive_form)}</dd>
                </div>
                <div :if={@modal.kind == "reactive"} class="tg-preview__fact tg-preview__fact--wide">
                  <dt>Condición</dt>
                  <dd id="trigger-preview-condition">{@reactive_preview_condition}</dd>
                </div>
                <div class="tg-preview__fact tg-preview__fact--wide">
                  <dt>Tu instrucción</dt>
                  <dd id="trigger-preview-instruction">
                    {if @modal.kind == "reactive",
                      do: @reactive_preview_instruction,
                      else: @preview_instruction}
                  </dd>
                </div>
              </dl>

              <div class="tg-modal__foot">
                <button
                  type="button"
                  id="trigger-preview-back"
                  class="tg-link-button"
                  phx-click="back_to_trigger_form"
                >
                  ← Cambiar la instrucción
                </button>
                <button
                  type="button"
                  id="create-trigger-button"
                  class="tg-btn tg-btn--primary"
                  phx-click={confirm_event(@modal)}
                  phx-disable-with="Guardando..."
                >
                  {if @modal.mode == :edit, do: "Guardar cambios", else: "Crear trigger"}
                </button>
              </div>
            </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end
end
