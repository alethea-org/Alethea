defmodule AletheaWeb.TargetBehaviorLive.Review do
  @moduledoc """
  Clinical review workbench for one target behavior (PR3,
  sdd/alethea/issue-195-clinical-review-workbench, GitHub #195).

  Thin shell over `Alethea.ClinicalRecord` — this module never touches
  `Alethea.Repo`, `Alethea.Encryption.PatientVault`, or any
  `Alethea.Accounts.load_*` key-loading function directly. Every read and
  write goes through a `ClinicalRecord` public function, and every
  `handle_event/3` re-authorizes by passing `socket.assigns.current_professional`
  (assigned by the `:require_authenticated_professional` `live_session`'s
  `on_mount`) — a stale or forged client id in event params can never
  substitute for it, because no event reads a professional id from params.

  Provenance is rendered as three structurally distinct card kinds
  (`review-item--evidence`, `review-item--observation`,
  `review-item--proposal`) mirroring `Alethea.ClinicalRecord.review_timeline/3`'s
  table-identity provenance model (design A1) — never a shared "kind"
  label alone. AI proposals always carry a `badge--provisional` badge and
  their `status`; they are never rendered with clinical-note typography,
  and no code path in this module ever calls `create_clinical_note/3` as a
  side effect of accepting/editing/discarding a proposal or saving the
  draft (spec: note creation stays a distinct, explicit action).

  `suggest_patterns` is the only handler that enqueues AI generation
  (design D2 — clinician-triggered only, never automatic on evidence
  change). The PubSub topic `"target_behavior:\#{target_behavior_id}"` is
  subscribed to now so PR4's `AletheaJobs.AIProposalWorker` can broadcast
  `{:ai_proposals_ready, _}` / `{:ai_proposals_failed, _}` without another
  change to this file.
  """
  use AletheaWeb, :live_view

  # The two analysis steps (`?paso=evidencias` / `?paso=analisis`) live in
  # `review/*.html.heex`; they are compiled into this module, so they share
  # its private helpers.
  embed_templates "review/*"

  alias Alethea.AI.Chains.FunctionalAnalysisDraftChain
  alias Alethea.AI.Sanitizer
  alias Alethea.ClinicalRecord
  alias Alethea.ClinicalRecord.EvidenceSource
  alias Alethea.ClinicalRecord.FunctionalAnalysisContent
  alias Alethea.ClinicalRecord.FunctionalAnalysisDraft
  alias Alethea.ClinicalRecord.FunctionalAnalysisVersion
  alias AletheaWeb.TargetBehaviorLive.AudioMarker
  alias Phoenix.LiveView.AsyncResult

  # Mirrors the editable form fieldset labels (:2398-2497) for the read-only
  # version view (GitHub #364). Kept as a function, not `@foo` usage inside
  # `~H`, since that always reads `assigns.foo`, never a module attribute.
  @version_view_sections_data [
    {"E", "Antecedentes",
     [
       {:antecedents_distal, "Antecedentes distales"},
       {:antecedents_immediate, "Antecedentes inmediatos"}
     ]},
    {"O", "Organismo",
     [
       {:organism_sleep, "Sueño"},
       {:organism_pain_or_discomfort, "Dolor o malestar"},
       {:organism_hunger_or_nutrition, "Hambre o nutrición"},
       {:organism_learning_history, "Historia de aprendizaje"}
     ]},
    {"R", "Respuesta",
     [
       {:response_physiological, "Fisiológica"},
       {:response_cognitive, "Cognitiva"},
       {:response_motor, "Motora o conductual"}
     ]},
    {"C", "Consecuencias",
     [
       {:consequences_short_term, "A corto plazo"},
       {:consequences_long_term, "A largo plazo"}
     ]}
  ]

  defp version_view_sections, do: @version_view_sections_data

  @search_source_filters [
    %{id: "all", label: "Todos"},
    %{id: "telegram", label: "Telegram"},
    %{id: "notes", label: "Notas"},
    %{id: "sessions", label: "Sesiones"}
  ]

  @impl true
  def mount(%{"patient_id" => patient_id, "id" => target_behavior_id}, _session, socket) do
    professional = socket.assigns.current_professional

    case load_review(professional, patient_id, target_behavior_id) do
      {:ok, target_behavior, items} ->
        patient_alias = (target_behavior.patient && target_behavior.patient.alias) || "Paciente"
        target_behavior_description = target_behavior.description || "Conducta objetivo"

        evidence_count = Enum.count(items, &(&1.kind == :consultation_evidence))
        observation_count = Enum.count(items, &(&1.kind == :clinician_observation))
        proposal_count = Enum.count(items, &(&1.kind == :ai_proposal))
        accepted_proposal_count = Enum.count(items, &accepted_proposal?/1)
        has_sufficient_evidence = evidence_count > 0

        {functional_analysis_content, draft_tombstoned_at, draft_lock_version} =
          case ClinicalRecord.get_functional_analysis_draft(
                 professional,
                 patient_id,
                 target_behavior_id
               ) do
            {:ok, nil} ->
              {%FunctionalAnalysisContent{}, nil, 0}

            {:ok, {:legally_deleted, deleted_at}} ->
              {%FunctionalAnalysisContent{}, deleted_at, nil}

            {:ok, %FunctionalAnalysisDraft{body: body, lock_version: lv}} ->
              {_format, content} = FunctionalAnalysisContent.parse(body)
              {content, nil, lv}

            {:error, _reason} ->
              {%FunctionalAnalysisContent{}, nil, 0}
          end

        draft_status = compute_draft_status(draft_tombstoned_at, functional_analysis_content)
        initial_content_params = content_params(functional_analysis_content)

        if connected?(socket) do
          Phoenix.PubSub.subscribe(Alethea.PubSub, "target_behavior:#{target_behavior_id}")
        end

        socket =
          socket
          |> assign(:page_title, "Revisión clínica · #{patient_alias}")
          |> assign(:patient_id, patient_id)
          |> assign(:target_behavior_id, target_behavior_id)
          |> assign(:patient_alias, patient_alias)
          |> assign(:target_behavior_description, target_behavior_description)
          |> assign(:evidence_count, evidence_count)
          |> assign(:observation_count, observation_count)
          |> assign(:proposal_count, proposal_count)
          |> assign(:accepted_proposal_count, accepted_proposal_count)
          |> assign(:has_sufficient_evidence, has_sufficient_evidence)
          |> assign(:step, nil)
          |> assign(:draft_status, draft_status)
          |> assign(:functional_analysis_lock_version, draft_lock_version)
          |> assign(:last_saved_functional_analysis_params, initial_content_params)
          |> assign(:autosave_seq, 0)
          |> assign(:generation_pending, false)
          |> assign(:draft_generation_pending, false)
          |> assign(:editing_proposal_id, nil)
          |> assign(:observation_form_open, false)
          |> assign(:citation_step, nil)
          |> stream_configure(:evidence_sources, dom_id: &"evidence-source-#{&1.id}")
          |> stream(:evidence_sources, [])
          |> assign(:evidence_sources_empty?, true)
          |> assign(:evidence_sources_cursor, nil)
          |> assign(:evidence_sources_end?, true)
          |> assign(:selected_evidence_source, nil)
          |> assign(:citation_excerpt, nil)
          |> assign(:citation_error, nil)
          |> assign(:citation_form, to_form(%{"excerpt" => ""}, as: "citation"))
          |> assign(:trimming_candidate_id, nil)
          |> assign(:trim_form, nil)
          |> assign(:trim_error, nil)
          |> assign(:search_query, "")
          |> assign(:search_form, to_form(%{"query" => ""}, as: "search"))
          |> assign(:search_source_filter, "all")
          |> assign(:search_source_filters, @search_source_filters)
          |> assign(:cited_chunk_ids, MapSet.new())
          |> assign(
            :search_results,
            Phoenix.LiveView.AsyncResult.ok(%Phoenix.LiveView.AsyncResult{}, [])
          )
          |> assign(:timeline_index, timeline_index(items))
          |> assign(:observation_form, to_form(%{"body" => ""}, as: "observation"))
          |> assign(
            :functional_analysis_form,
            to_form(initial_content_params, as: "functional_analysis")
          )
          |> assign(:draft_tombstoned_at, draft_tombstoned_at)
          |> assign(:version_form, version_form(""))
          |> assign(
            :version_summaries,
            load_version_summaries(professional, patient_id, target_behavior_id)
          )
          |> assign(:selected_version, nil)
          |> assign(:selected_version_content, nil)
          |> assign(:continue_confirmation_pending, false)
          |> assign(:ai_proposal_pending, false)
          |> assign(:ai_proposal_original_draft, nil)
          |> assign(:ai_proposal_original_status, nil)
          |> assign(:ai_proposal_evidence_ids, nil)
          |> assign(:ai_proposal_draft_baseline, nil)
          |> assign(:draft_generation_pending, false)
          |> assign(:draft_generation_token, nil)
          |> assign(:draft_generation_request_values, nil)
          |> load_suggested_candidates("all")
          |> configure_timeline_streams()
          |> stream_timeline(items, false)

        {:ok, socket}

      {:error, :unauthorized} ->
        {:ok, redirect_to_patients(socket, :unauthorized)}

      {:error, :not_found} ->
        {:ok, redirect_to_patients(socket, :not_found)}

      {:error, reason} ->
        {:ok, redirect_to_patients(socket, reason)}
    end
  end

  # `?paso=evidencias` / `?paso=analisis` picks the step. Without it the page
  # opens on the analysis once the conduct already has one (a saved or
  # legally deleted draft, or registered versions), otherwise on evidence.
  @impl true
  def handle_params(params, _uri, %{assigns: %{target_behavior_id: _id}} = socket) do
    step = requested_step(params, socket.assigns)
    previous_step = socket.assigns.step

    socket =
      if previous_step != nil and previous_step != step do
        # The step's stream containers are new DOM, so the timeline is
        # re-streamed; an in-progress citation belongs to the left step only.
        socket
        |> reset_citation()
        |> load_timeline()
      else
        socket
      end

    {:noreply, assign(socket, :step, step)}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event("search_evidence", %{"search" => %{"query" => query}}, socket) do
    query = String.trim(query)

    if query == "" do
      {:noreply, reset_evidence_search(socket)}
    else
      {:noreply,
       socket
       |> assign(:search_query, query)
       |> assign(:search_form, to_form(%{"query" => query}, as: "search"))
       |> trigger_evidence_search(query, socket.assigns.search_source_filter)}
    end
  end

  @impl true
  def handle_event("filter_search_source", %{"source" => source}, socket) do
    source = normalize_search_source_filter(source)
    socket = assign(socket, :search_source_filter, source)

    # With no query the panel shows the suggestions, so the filter reloads
    # them; with a query it reruns the search.
    if socket.assigns.search_query == "" do
      {:noreply, load_suggested_candidates(socket, source)}
    else
      {:noreply, trigger_evidence_search(socket, socket.assigns.search_query, source)}
    end
  end

  @impl true
  def handle_event("clear_evidence_search", _params, socket) do
    {:noreply, reset_evidence_search(socket)}
  end

  @impl true
  def handle_event("toggle_observation_form", _params, socket) do
    {:noreply, assign(socket, :observation_form_open, !socket.assigns.observation_form_open)}
  end

  @impl true
  def handle_event("cancel_observation", _params, socket) do
    {:noreply,
     socket
     |> assign(:observation_form_open, false)
     |> assign(:observation_form, to_form(%{"body" => ""}, as: "observation"))}
  end

  @impl true
  def handle_event("add_observation", %{"observation" => %{"body" => body}}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    case ClinicalRecord.add_clinician_observation(
           professional,
           patient_id,
           target_behavior_id,
           body
         ) do
      {:ok, _observation} ->
        {:noreply,
         socket
         |> assign(:observation_form, to_form(%{"body" => ""}, as: "observation"))
         |> assign(:observation_form_open, false)
         |> load_timeline()
         |> put_flash(:info, "Observación clínica agregada.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo guardar la observación.")}
    end
  end

  @impl true
  def handle_event("open_evidence_citation", _params, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id

    case ClinicalRecord.list_evidence_sources_page(professional, patient_id, []) do
      {:ok, %{entries: sources} = page} ->
        {:noreply,
         socket
         |> reset_citation()
         |> assign(:citation_step, :select)
         |> assign(:evidence_sources_empty?, sources == [])
         |> stream(:evidence_sources, sources, reset: true)
         |> assign_evidence_sources_page(page)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> reset_citation()
         |> assign(:citation_step, :select)
         |> assign(:citation_error, "No se pudieron cargar las fuentes de evidencia.")}
    end
  end

  @impl true
  def handle_event("load_more_sources", _params, socket) do
    if socket.assigns.citation_step == :select and not socket.assigns.evidence_sources_end? do
      case ClinicalRecord.list_evidence_sources_page(
             socket.assigns.current_professional,
             socket.assigns.patient_id,
             before: socket.assigns.evidence_sources_cursor
           ) do
        {:ok, %{entries: sources} = page} ->
          {:noreply,
           socket
           |> stream(:evidence_sources, sources)
           |> assign_evidence_sources_page(page)}

        {:error, _reason} ->
          {:noreply,
           assign(socket, :citation_error, "No se pudieron cargar más fuentes de evidencia.")}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("select_evidence_source", %{"id" => id, "kind" => kind}, socket) do
    # The feed is a stream (not kept server-side), so the selected source is
    # re-fetched, scoped to the authorized patient. Only listed kinds qualify.
    source =
      with true <- kind in ["clinical_note", "message"],
           {:ok, source} <-
             ClinicalRecord.get_evidence_source(
               socket.assigns.current_professional,
               socket.assigns.patient_id,
               kind,
               id
             ) do
        source
      else
        _ -> nil
      end

    if source do
      {:noreply,
       socket
       |> assign(:citation_step, :excerpt)
       |> assign(:selected_evidence_source, source)
       |> assign(:citation_excerpt, nil)
       |> assign(:citation_error, nil)
       |> assign(:citation_form, to_form(%{"excerpt" => ""}, as: "citation"))}
    else
      {:noreply,
       assign(
         socket,
         :citation_error,
         "La fuente seleccionada no está disponible para este paciente."
       )}
    end
  end

  @impl true
  def handle_event("prepare_evidence_citation", %{"citation" => %{"excerpt" => excerpt}}, socket) do
    source = socket.assigns.selected_evidence_source

    cond do
      is_nil(source) ->
        {:noreply, assign(socket, :citation_error, "Seleccioná una fuente antes de continuar.")}

      excerpt == "" or String.trim(excerpt) == "" ->
        {:noreply,
         socket
         |> assign(:citation_form, to_form(%{"excerpt" => excerpt}, as: "citation"))
         |> assign(:citation_error, "Ingresá el fragmento exacto que querés citar.")}

      not String.contains?(source.content, excerpt) ->
        {:noreply,
         socket
         |> assign(:citation_form, to_form(%{"excerpt" => excerpt}, as: "citation"))
         |> assign(:citation_error, "El fragmento debe coincidir exactamente con la fuente.")}

      true ->
        {:noreply,
         socket
         |> assign(:citation_step, :confirm)
         |> assign(:citation_excerpt, excerpt)
         |> assign(:citation_error, nil)
         |> assign(:citation_form, to_form(%{"excerpt" => excerpt}, as: "citation"))}
    end
  end

  @impl true
  def handle_event("confirm_evidence_citation", _params, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id
    source = socket.assigns.selected_evidence_source
    excerpt = socket.assigns.citation_excerpt

    result =
      if source && is_binary(excerpt) do
        ClinicalRecord.cite_evidence_source(
          professional,
          patient_id,
          target_behavior_id,
          %{
            source_kind: Atom.to_string(source.kind),
            source_id: source.id,
            excerpt: excerpt
          }
        )
      else
        {:error, :invalid_citation_state}
      end

    case result do
      {:ok, _evidence} ->
        {:noreply,
         socket
         |> reset_citation()
         |> load_timeline()
         |> put_flash(:info, "Evidencia citada correctamente.")}

      {:error, _reason} ->
        {:noreply,
         assign(
           socket,
           :citation_error,
           "No se pudo citar la evidencia. Revisá el fragmento y volvé a intentar."
         )}
    end
  end

  @impl true
  def handle_event("cancel_evidence_citation", _params, socket) do
    {:noreply, reset_citation(socket)}
  end

  @impl true
  def handle_event("cite_suggested_candidate", %{"id" => chunk_id}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    candidate = find_citable_candidate(socket.assigns.suggested_candidates, chunk_id)

    result =
      with %{source_resource_type: resource_type} = candidate when not is_nil(candidate) <-
             candidate,
           {:ok, source_kind} <- citation_source_kind(resource_type) do
        ClinicalRecord.cite_evidence_source(
          professional,
          patient_id,
          target_behavior_id,
          citation_attrs(candidate, source_kind, candidate.content)
        )
      else
        _reason -> {:error, :invalid_suggestion}
      end

    case result do
      {:ok, _evidence} ->
        {:noreply,
         socket
         |> mark_search_result_cited(chunk_id)
         |> remove_suggested_candidate(chunk_id)
         |> load_timeline()
         |> put_flash(:info, "Evidencia citada correctamente.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo citar la sugerencia de evidencia.")}
    end
  end

  @impl true
  def handle_event("open_trim_candidate", %{"id" => chunk_id}, socket) do
    candidate = find_citable_candidate(socket.assigns.suggested_candidates, chunk_id)

    if candidate do
      {:noreply,
       socket
       |> assign(:trimming_candidate_id, chunk_id)
       |> assign(:trim_form, to_form(%{"excerpt" => candidate.content}, as: "trim"))
       |> assign(:trim_error, nil)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("cancel_trim_candidate", _params, socket) do
    {:noreply,
     socket
     |> assign(:trimming_candidate_id, nil)
     |> assign(:trim_form, nil)
     |> assign(:trim_error, nil)}
  end

  @impl true
  def handle_event("confirm_trimmed_candidate", %{"trim" => trim_params}, socket) do
    raw_excerpt = Map.get(trim_params, "excerpt", "")
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id
    chunk_id = socket.assigns.trimming_candidate_id

    candidate = find_citable_candidate(socket.assigns.suggested_candidates, chunk_id)
    trimmed_excerpt = String.trim(raw_excerpt || "")

    cond do
      is_nil(candidate) ->
        {:noreply,
         socket
         |> assign(:trimming_candidate_id, nil)
         |> assign(:trim_form, nil)
         |> assign(:trim_error, nil)
         |> put_flash(:error, "No se encontró la sugerencia a recortar.")}

      trimmed_excerpt == "" ->
        {:noreply,
         socket
         |> assign(:trim_form, to_form(%{"excerpt" => raw_excerpt}, as: "trim"))
         |> assign(:trim_error, "Ingresá el fragmento exacto que querés citar.")}

      not String.contains?(candidate.content, trimmed_excerpt) ->
        {:noreply,
         socket
         |> assign(:trim_form, to_form(%{"excerpt" => raw_excerpt}, as: "trim"))
         |> assign(:trim_error, "El fragmento debe coincidir exactamente con la fuente.")}

      true ->
        result =
          with %{source_resource_type: resource_type} <- candidate,
               {:ok, source_kind} <- citation_source_kind(resource_type) do
            ClinicalRecord.cite_evidence_source(
              professional,
              patient_id,
              target_behavior_id,
              citation_attrs(candidate, source_kind, trimmed_excerpt)
            )
          else
            _reason -> {:error, :invalid_suggestion}
          end

        case result do
          {:ok, _evidence} ->
            {:noreply,
             socket
             |> mark_search_result_cited(chunk_id)
             |> remove_suggested_candidate(chunk_id)
             |> assign(:trimming_candidate_id, nil)
             |> assign(:trim_form, nil)
             |> assign(:trim_error, nil)
             |> load_timeline()
             |> put_flash(:info, "Evidencia citada correctamente.")}

          {:error, :excerpt_not_found} ->
            {:noreply,
             socket
             |> assign(:trim_form, to_form(%{"excerpt" => raw_excerpt}, as: "trim"))
             |> assign(:trim_error, "El fragmento debe coincidir exactamente con la fuente.")}

          {:error, _reason} ->
            {:noreply,
             socket
             |> assign(:trim_form, to_form(%{"excerpt" => raw_excerpt}, as: "trim"))
             |> assign(:trim_error, "No se pudo citar la sugerencia de evidencia.")}
        end
    end
  end

  @impl true
  def handle_event("cite_search_result", %{"id" => chunk_id}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    candidate = find_citable_candidate(socket.assigns.search_results, chunk_id)

    result =
      with %{source_resource_type: resource_type} = candidate when not is_nil(candidate) <-
             candidate,
           {:ok, source_kind} <- citation_source_kind(resource_type) do
        ClinicalRecord.cite_evidence_source(
          professional,
          patient_id,
          target_behavior_id,
          citation_attrs(candidate, source_kind, candidate.content)
        )
      else
        _reason -> {:error, :invalid_search_result}
      end

    case result do
      {:ok, _evidence} ->
        {:noreply,
         socket
         |> mark_search_result_cited(chunk_id)
         |> remove_suggested_candidate(chunk_id)
         |> load_timeline()
         |> put_flash(:info, "Evidencia citada correctamente.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo citar el resultado de búsqueda.")}
    end
  end

  @impl true
  def handle_event("dismiss_suggested_candidate", %{"id" => chunk_id}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    candidate = find_dismissable_candidate(socket.assigns.suggested_candidates, chunk_id)

    result =
      if candidate do
        ClinicalRecord.dismiss_evidence_suggestion(
          professional,
          patient_id,
          target_behavior_id,
          %{
            chunk_id: candidate.chunk_id,
            resource_type: to_string(candidate.source_resource_type)
          }
        )
      else
        {:error, :candidate_not_found}
      end

    case result do
      {:ok, _dismissal} ->
        {:noreply,
         socket
         |> remove_suggested_candidate(chunk_id)
         |> put_flash(:info, "Sugerencia descartada.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo descartar la sugerencia de evidencia.")}
    end
  end

  @impl true
  def handle_event("suggest_patterns", _params, socket) do
    if not socket.assigns.has_sufficient_evidence do
      {:noreply,
       put_flash(
         socket,
         :error,
         "No hay evidencia clínica suficiente para solicitar sugerencias de IA."
       )}
    else
      professional = socket.assigns.current_professional
      patient_id = socket.assigns.patient_id
      target_behavior_id = socket.assigns.target_behavior_id

      case ClinicalRecord.request_ai_proposals(professional, patient_id, target_behavior_id) do
        {:ok, :requested} ->
          {:noreply,
           socket
           |> assign(:generation_pending, true)
           |> put_flash(:info, "Generación de patrones solicitada.")}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "No se pudo solicitar la generación de patrones.")}
      end
    end
  end

  @impl true
  def handle_event("start_edit_proposal", %{"id" => id}, socket) do
    previous_id = socket.assigns.editing_proposal_id

    socket =
      socket
      |> assign(:editing_proposal_id, id)
      |> reinsert_timeline_item(previous_id)
      |> reinsert_timeline_item(id)

    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_edit_proposal", _params, socket) do
    previous_id = socket.assigns.editing_proposal_id

    socket =
      socket
      |> assign(:editing_proposal_id, nil)
      |> reinsert_timeline_item(previous_id)

    {:noreply, socket}
  end

  @impl true
  def handle_event(
        "save_edit_proposal",
        %{"proposal_id" => id, "proposal" => %{"text" => text}},
        socket
      ) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id

    case ClinicalRecord.edit_ai_proposal(professional, patient_id, id, text) do
      {:ok, _proposal} ->
        {:noreply,
         socket
         |> assign(:editing_proposal_id, nil)
         |> load_timeline()
         |> put_flash(:info, "Propuesta editada.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo editar la propuesta.")}
    end
  end

  @impl true
  def handle_event("accept_proposal", %{"id" => id}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id

    case ClinicalRecord.accept_ai_proposal(professional, patient_id, id) do
      {:ok, _proposal} ->
        {:noreply,
         socket
         |> load_timeline()
         |> put_flash(
           :info,
           "Propuesta aceptada. Permanece disponible para clasificación y ubicación manual."
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo aceptar la propuesta.")}
    end
  end

  @impl true
  def handle_event("discard_proposal", %{"id" => id}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id

    case ClinicalRecord.discard_ai_proposal(professional, patient_id, id) do
      {:ok, _proposal} ->
        {:noreply,
         socket
         |> load_timeline()
         |> put_flash(:info, "Propuesta descartada.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo descartar la propuesta.")}
    end
  end

  # Forged/stale write while a version is selected: silent no-op (R5/AD3).
  @impl true
  def handle_event(
        "change_functional_analysis",
        _params,
        %{assigns: %{selected_version: %FunctionalAnalysisVersion{}}} = socket
      ) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("change_functional_analysis", %{"functional_analysis" => params}, socket) do
    current_values = functional_analysis_form_values(socket)
    merged_values = Map.merge(current_values, params)

    socket =
      assign(
        socket,
        :functional_analysis_form,
        to_form(merged_values, as: "functional_analysis")
      )

    cond do
      socket.assigns.draft_tombstoned_at != nil ->
        {:noreply, socket}

      socket.assigns.ai_proposal_pending ->
        # While in proposal preview, autosave is paused!
        {:noreply, socket}

      socket.assigns.draft_generation_pending ->
        # While generation is pending, autosave is paused so late result cannot clobber changed draft
        {:noreply, socket}

      params_equal?(merged_values, socket.assigns.last_saved_functional_analysis_params) ->
        {:noreply, socket}

      true ->
        {:noreply, schedule_functional_analysis_autosave(socket, merged_values)}
    end
  end

  # Forged/stale write while a version is selected: silent no-op (R5/AD3).
  @impl true
  def handle_event(
        "generate_functional_analysis_draft",
        _params,
        %{assigns: %{selected_version: %FunctionalAnalysisVersion{}}} = socket
      ) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("generate_functional_analysis_draft", _params, socket) do
    cond do
      socket.assigns.draft_tombstoned_at ->
        {:noreply, socket}

      socket.assigns.draft_generation_pending ->
        {:noreply, socket}

      socket.assigns.ai_proposal_pending ->
        {:noreply, socket}

      not socket.assigns.has_sufficient_evidence ->
        {:noreply, put_flash(socket, :error, "No hay evidencia citada para generar el borrador.")}

      true ->
        professional = socket.assigns.current_professional
        patient_id = socket.assigns.patient_id
        target_behavior_id = socket.assigns.target_behavior_id
        request_values = functional_analysis_form_values(socket)
        working_draft = Map.delete(request_values, "previous_notes")

        lock_version = socket.assigns.functional_analysis_lock_version

        draft_baseline =
          if lock_version in [nil, 0], do: :no_draft, else: lock_version

        token = System.unique_integer([:positive])

        {:noreply,
         socket
         |> assign(:draft_generation_pending, true)
         |> assign(:draft_generation_token, token)
         |> assign(:draft_generation_request_values, request_values)
         |> assign(:ai_proposal_draft_baseline, draft_baseline)
         |> assign(:autosave_seq, socket.assigns.autosave_seq + 1)
         |> start_async(:functional_analysis_draft, fn ->
           with {:ok, items} <-
                  ClinicalRecord.review_timeline(professional, patient_id, target_behavior_id),
                {:ok, baseline_set} <-
                  fetch_cited_evidence_baseline(professional, patient_id, target_behavior_id),
                annotated_items = annotate_timeline_items(items, baseline_set),
                %{texts: evidence} = selected when evidence != [] <-
                  cited_sanitized_evidence(annotated_items),
                new_evidence =
                  annotated_items
                  |> Enum.filter(
                    &(&1.kind == :consultation_evidence and Map.get(&1, :new_evidence?, false))
                  )
                  |> Enum.map(&Sanitizer.sanitize(&1.text))
                  |> Enum.reject(&(&1 == "")),
                {:ok, generated} <-
                  functional_analysis_draft_chain().run(%{
                    sanitized_evidence: evidence,
                    working_draft: working_draft,
                    new_evidence: new_evidence
                  }) do
             {:ok,
              %{
                token: token,
                generated: generated,
                evidence_ids: selected.ids,
                request_values: request_values,
                draft_baseline: draft_baseline
              }}
           else
             %{texts: []} -> {:error, :no_cited_evidence}
             error -> error
           end
         end)}
    end
  end

  # Forged/stale write while a version is selected: silent no-op (R5/AD3).
  @impl true
  def handle_event(
        "save_functional_analysis",
        _params,
        %{assigns: %{selected_version: %FunctionalAnalysisVersion{}}} = socket
      ) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("save_functional_analysis", %{"functional_analysis" => params}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id
    expected_lock_version = socket.assigns.functional_analysis_lock_version

    case ClinicalRecord.upsert_functional_analysis_content(
           professional,
           patient_id,
           target_behavior_id,
           params,
           expected_lock_version: expected_lock_version
         ) do
      {:ok, draft} ->
        content = FunctionalAnalysisContent.new(params)
        content_map = content_params(content)

        {:noreply,
         socket
         |> assign(:ai_proposal_pending, false)
         |> assign(:ai_proposal_original_draft, nil)
         |> assign(:ai_proposal_original_status, nil)
         |> assign(:ai_proposal_evidence_ids, nil)
         |> assign(:autosave_seq, socket.assigns.autosave_seq + 1)
         |> assign(
           :functional_analysis_form,
           to_form(content_map, as: "functional_analysis")
         )
         |> assign(:functional_analysis_lock_version, draft.lock_version)
         |> assign(:last_saved_functional_analysis_params, content_map)
         |> assign(:draft_status, compute_draft_status(nil, content))
         |> put_flash(:info, "Análisis funcional guardado.")}

      {:error, :conflict} ->
        {:noreply,
         socket
         |> assign(:draft_status, :conflict)
         |> put_flash(:error, "Conflicto: otra sesión modificó el borrador.")}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:draft_status, :save_failed)
         |> put_flash(:error, "No se pudo guardar el análisis funcional.")}
    end
  end

  @impl true
  def handle_event("discard_ai_proposal", _params, socket) do
    cond do
      socket.assigns.ai_proposal_pending ->
        original_values =
          socket.assigns.ai_proposal_original_draft || functional_analysis_form_values(socket)

        original_status = socket.assigns.ai_proposal_original_status || :saved

        socket =
          socket
          |> clear_proposal_state()
          |> assign(
            :functional_analysis_form,
            to_form(original_values, as: "functional_analysis")
          )
          |> assign(:draft_status, original_status)
          |> put_flash(
            :info,
            "Propuesta descartada. Se restauró el borrador de trabajo original."
          )

        {:noreply, resume_functional_analysis_autosave(socket, original_values)}

      socket.assigns.draft_generation_pending ->
        current_values = functional_analysis_form_values(socket)

        socket =
          socket
          |> clear_proposal_state()
          |> put_flash(:info, "Generación cancelada.")

        {:noreply, resume_functional_analysis_autosave(socket, current_values)}

      true ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("apply_ai_proposal", _params, socket) do
    if socket.assigns.ai_proposal_pending do
      professional = socket.assigns.current_professional
      patient_id = socket.assigns.patient_id
      target_behavior_id = socket.assigns.target_behavior_id

      evidence_ids =
        case socket.assigns.ai_proposal_evidence_ids do
          %MapSet{} = set -> MapSet.to_list(set)
          list when is_list(list) -> list
          _ -> []
        end

      draft_baseline =
        case socket.assigns.ai_proposal_draft_baseline do
          :no_draft ->
            :no_draft

          version when is_integer(version) and version > 0 ->
            version

          _ ->
            lv = socket.assigns.functional_analysis_lock_version
            if lv in [nil, 0], do: :no_draft, else: lv
        end

      original_values =
        socket.assigns.ai_proposal_original_draft || functional_analysis_form_values(socket)

      original_status = socket.assigns.ai_proposal_original_status || :saved
      current_values = functional_analysis_form_values(socket)

      opts = [
        draft_baseline: draft_baseline,
        cited_evidence_ids: evidence_ids
      ]

      case ClinicalRecord.apply_functional_analysis_ai_proposal(
             professional,
             patient_id,
             target_behavior_id,
             current_values,
             opts
           ) do
        {:ok, draft} ->
          content = FunctionalAnalysisContent.new(current_values)
          content_map = content_params(content)

          {:noreply,
           socket
           |> clear_proposal_state()
           |> assign(
             :functional_analysis_form,
             to_form(content_map, as: "functional_analysis")
           )
           |> assign(:functional_analysis_lock_version, draft.lock_version)
           |> assign(:last_saved_functional_analysis_params, content_map)
           |> assign(:draft_status, compute_draft_status(nil, content))
           |> put_flash(:info, "Propuesta aplicada al borrador de trabajo.")}

        {:error, :conflict} ->
          {:noreply,
           socket
           |> clear_proposal_state()
           |> assign(
             :functional_analysis_form,
             to_form(original_values, as: "functional_analysis")
           )
           |> assign(:draft_status, :conflict)
           |> put_flash(:error, "Conflicto: otra sesión modificó el borrador.")}

        {:error, :stale_cited_evidence} ->
          socket =
            socket
            |> clear_proposal_state()
            |> assign(
              :functional_analysis_form,
              to_form(original_values, as: "functional_analysis")
            )
            |> assign(:draft_status, original_status)
            |> put_flash(
              :error,
              "La propuesta se invalidó porque la evidencia citada cambió o fue eliminada."
            )

          {:noreply, resume_functional_analysis_autosave(socket, original_values)}

        {:error, :legally_deleted} ->
          {:noreply,
           socket
           |> clear_proposal_state()
           |> assign(:draft_tombstoned_at, DateTime.utc_now())
           |> assign(:draft_status, :tombstoned)
           |> put_flash(:error, "El borrador fue eliminado legalmente.")}

        {:error, :unauthorized} ->
          {:noreply, redirect_to_patients(socket, :unauthorized)}

        {:error, :not_found} ->
          {:noreply, redirect_to_patients(socket, :not_found)}

        {:error, _reason} ->
          {:noreply,
           socket
           |> clear_proposal_state()
           |> assign(
             :functional_analysis_form,
             to_form(original_values, as: "functional_analysis")
           )
           |> assign(:draft_status, :save_failed)
           |> put_flash(:error, "No se pudo guardar el análisis funcional.")}
      end
    else
      {:noreply, socket}
    end
  end

  # Forged/stale write while a version is selected: silent no-op (R5/AD3).
  @impl true
  def handle_event(
        "register_functional_analysis_version",
        _params,
        %{assigns: %{selected_version: %FunctionalAnalysisVersion{}}} = socket
      ) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("register_functional_analysis_version", params, socket) do
    note = version_note_param(params)
    socket = assign(socket, :version_form, version_form(note))

    case version_registration_blocker(socket, note) do
      nil -> register_functional_analysis_version(socket, note)
      {:flash, message} -> {:noreply, put_flash(socket, :error, message)}
      {:note, message} -> {:noreply, assign(socket, :version_form, version_form(note, message))}
    end
  end

  # Pending AI generation blocks selection itself, forged or not (AD4/R8/L5).
  @impl true
  def handle_event(
        "select_functional_analysis_version",
        _params,
        %{assigns: %{draft_generation_pending: true}} = socket
      ) do
    {:noreply, socket}
  end

  def handle_event("select_functional_analysis_version", %{"id" => "working-draft"}, socket) do
    {:noreply, put_selected_version(socket, nil, nil)}
  end

  def handle_event("select_functional_analysis_version", %{"id" => id}, socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    case ClinicalRecord.get_functional_analysis_version(
           professional,
           patient_id,
           target_behavior_id,
           id
         ) do
      {:ok, version} ->
        {_format, content} = FunctionalAnalysisContent.parse(version.body)

        {:noreply, put_selected_version(socket, version, content)}

      {:error, :unauthorized} ->
        {:noreply, redirect_to_patients(socket, :unauthorized)}

      {:error, _reason} ->
        socket
        |> put_selected_version(nil, nil)
        |> put_flash(:error, "La versión no está disponible.")
        |> relist_version_summaries()
    end
  end

  # "Nuevo análisis" in the evolution timeline: the continue-from-version
  # flow applied to the latest registered version. It reuses the exact
  # selection and continuation handlers, so every guard and the replacement
  # confirmation stay in force.
  @impl true
  def handle_event("start_new_analysis", _params, socket) do
    case latest_version_summary(socket.assigns.version_summaries) do
      nil ->
        {:noreply, socket}

      latest ->
        case handle_event("select_functional_analysis_version", %{"id" => latest.id}, socket) do
          {:noreply, %{assigns: %{selected_version: %FunctionalAnalysisVersion{id: id}}} = socket}
          when id == latest.id ->
            handle_event("request_continue_from_version", %{}, socket)

          other ->
            other
        end
    end
  end

  @impl true
  def handle_event("request_continue_from_version", _params, socket) do
    case continuation_blocker(socket.assigns) do
      :noop ->
        {:noreply, socket}

      {:flash, message} ->
        {:noreply, put_flash(socket, :error, message)}

      nil ->
        if working_form_blank?(socket) do
          apply_version_continuation(socket)
        else
          {:noreply, assign(socket, :continue_confirmation_pending, true)}
        end
    end
  end

  @impl true
  def handle_event(
        "confirm_continue_from_version",
        _params,
        %{assigns: %{continue_confirmation_pending: true}} = socket
      ) do
    case continuation_blocker(socket.assigns) do
      :noop ->
        {:noreply, socket}

      {:flash, message} ->
        {:noreply,
         socket
         |> put_flash(:error, message)
         |> assign(:continue_confirmation_pending, false)}

      nil ->
        apply_version_continuation(socket)
    end
  end

  # No pending confirmation: a forged confirm must not bypass the
  # replacement acknowledgement (AD7).
  def handle_event("confirm_continue_from_version", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_continue_from_version", _params, socket) do
    {:noreply, assign(socket, :continue_confirmation_pending, false)}
  end

  @impl true
  def handle_async(
        :functional_analysis_draft,
        {:ok, {:ok, %{generated: generated, evidence_ids: evidence_ids} = payload}},
        socket
      ) do
    payload_token = Map.get(payload, :token)

    if not socket.assigns.draft_generation_pending or
         (payload_token != nil and payload_token != socket.assigns.draft_generation_token) do
      {:noreply, socket}
    else
      request_values =
        Map.get(
          payload,
          :request_values,
          socket.assigns.draft_generation_request_values ||
            functional_analysis_form_values(socket)
        )

      professional = socket.assigns.current_professional
      patient_id = socket.assigns.patient_id
      target_behavior_id = socket.assigns.target_behavior_id
      draft_baseline = socket.assigns.ai_proposal_draft_baseline

      with {:ok, items} <-
             ClinicalRecord.review_timeline(professional, patient_id, target_behavior_id),
           :ok <- cited_evidence_still_live(evidence_ids, items),
           {:ok, current_draft} <-
             ClinicalRecord.get_functional_analysis_draft(
               professional,
               patient_id,
               target_behavior_id
             ) do
        case current_draft do
          {:legally_deleted, deleted_at} ->
            {:noreply,
             socket
             |> clear_proposal_state()
             |> assign(:draft_tombstoned_at, deleted_at)
             |> assign(:draft_status, :tombstoned)
             |> put_flash(:error, "El borrador fue eliminado y no se restauró.")}

          draft ->
            actual_baseline =
              case draft do
                nil -> :no_draft
                %FunctionalAnalysisDraft{lock_version: lv} -> lv
              end

            if draft_baseline != nil and actual_baseline != draft_baseline do
              current_values = functional_analysis_form_values(socket)

              socket =
                socket
                |> clear_proposal_state()
                |> put_flash(:error, "El borrador fue modificado durante la generación.")

              {:noreply, resume_functional_analysis_autosave(socket, current_values)}
            else
              current_form_values = functional_analysis_form_values(socket)

              proposed_values =
                Enum.reduce(
                  FunctionalAnalysisDraftChain.eorc_fields(),
                  current_form_values,
                  fn field, acc ->
                    req_val = Map.get(request_values, field, "")
                    cur_val = Map.get(current_form_values, field, "")

                    if cur_val != req_val do
                      acc
                    else
                      case Map.get(generated, field) do
                        gen_val when is_binary(gen_val) and gen_val != "" ->
                          Map.put(acc, field, gen_val)

                        _ ->
                          acc
                      end
                    end
                  end
                )

              {:noreply,
               socket
               |> assign(:draft_generation_pending, false)
               |> assign(:draft_generation_token, nil)
               |> assign(:draft_generation_request_values, nil)
               |> assign(:ai_proposal_pending, true)
               |> assign(:ai_proposal_original_draft, current_form_values)
               |> assign(:ai_proposal_original_status, socket.assigns.draft_status)
               |> assign(:ai_proposal_evidence_ids, evidence_ids)
               |> assign(:ai_proposal_draft_baseline, draft_baseline || actual_baseline)
               |> assign(:autosave_seq, socket.assigns.autosave_seq + 1)
               |> assign(
                 :functional_analysis_form,
                 to_form(proposed_values, as: "functional_analysis")
               )
               |> put_flash(:info, "Borrador E-O-R-C generado. Revisalo antes de guardar.")}
            end
        end
      else
        {:error, :unauthorized} ->
          {:noreply, redirect_to_patients(socket, :unauthorized)}

        {:error, :not_found} ->
          {:noreply, redirect_to_patients(socket, :not_found)}

        {:error, :stale_cited_evidence} ->
          current_values = functional_analysis_form_values(socket)

          socket =
            socket
            |> clear_proposal_state()
            |> put_flash(:error, "La evidencia citada cambió durante la generación.")

          {:noreply, resume_functional_analysis_autosave(socket, current_values)}

        {:error, _reason} ->
          current_values = functional_analysis_form_values(socket)

          socket =
            socket
            |> draft_generation_error()

          {:noreply, resume_functional_analysis_autosave(socket, current_values)}
      end
    end
  end

  def handle_async(:functional_analysis_draft, {:ok, {:error, :unauthorized}}, socket) do
    {:noreply, redirect_to_patients(socket, :unauthorized)}
  end

  def handle_async(:functional_analysis_draft, {:ok, {:error, :not_found}}, socket) do
    {:noreply, redirect_to_patients(socket, :not_found)}
  end

  def handle_async(:functional_analysis_draft, _result, socket) do
    current_values = functional_analysis_form_values(socket)

    socket =
      socket
      |> draft_generation_error()

    {:noreply, resume_functional_analysis_autosave(socket, current_values)}
  end

  @impl true
  def handle_info({:ai_proposals_ready, target_behavior_id}, socket) do
    if target_behavior_id == socket.assigns.target_behavior_id do
      {:noreply,
       socket
       |> assign(:generation_pending, false)
       |> load_timeline()}
    else
      {:noreply, socket}
    end
  end

  # The worker found the target behavior gone (deleted mid-generation, e.g. by
  # retention): the page cannot be served any more, so leave (GitHub #289).
  @impl true
  def handle_info({:ai_proposals_failed, reason}, socket)
      when reason in [:target_behavior_deleted, :not_found] do
    {:noreply, redirect_to_patients(socket, :not_found)}
  end

  def handle_info({:ai_proposals_failed, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:generation_pending, false)
     |> put_flash(:error, "La generación de patrones de IA falló.")}
  end

  @impl true
  def handle_info({:perform_autosave, params, seq}, socket) do
    if seq == socket.assigns.autosave_seq and is_nil(socket.assigns.draft_tombstoned_at) and
         not socket.assigns.ai_proposal_pending and not socket.assigns.draft_generation_pending do
      professional = socket.assigns.current_professional
      patient_id = socket.assigns.patient_id
      target_behavior_id = socket.assigns.target_behavior_id
      expected_lock_version = socket.assigns.functional_analysis_lock_version

      case ClinicalRecord.upsert_functional_analysis_content(
             professional,
             patient_id,
             target_behavior_id,
             params,
             expected_lock_version: expected_lock_version
           ) do
        {:ok, draft} ->
          content = FunctionalAnalysisContent.new(params)
          content_map = content_params(content)

          {:noreply,
           socket
           |> assign(:functional_analysis_lock_version, draft.lock_version)
           |> assign(:last_saved_functional_analysis_params, content_map)
           |> assign(:draft_status, compute_draft_status(nil, content))}

        {:error, :conflict} ->
          {:noreply,
           socket
           |> assign(:draft_status, :conflict)}

        {:error, _reason} ->
          {:noreply,
           socket
           |> assign(:draft_status, :save_failed)}
      end
    else
      {:noreply, socket}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Ownership gate for mount (GitHub #289): the target behavior must belong
  # to the patient in the URL before any timeline data is read.
  defp load_review(professional, patient_id, target_behavior_id) do
    with {:ok, target_behavior} <-
           ClinicalRecord.get_target_behavior(professional, patient_id, target_behavior_id),
         {:ok, items} <-
           ClinicalRecord.review_timeline(professional, patient_id, target_behavior_id),
         {:ok, baseline_set} <-
           fetch_cited_evidence_baseline(professional, patient_id, target_behavior_id) do
      annotated_items = annotate_timeline_items(items, baseline_set)
      {:ok, target_behavior, annotated_items}
    end
  end

  defp load_timeline(socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    with {:ok, items} <-
           ClinicalRecord.review_timeline(professional, patient_id, target_behavior_id),
         {:ok, baseline_set} <-
           fetch_cited_evidence_baseline(professional, patient_id, target_behavior_id) do
      annotated_items = annotate_timeline_items(items, baseline_set)
      evidence_count = Enum.count(annotated_items, &(&1.kind == :consultation_evidence))
      observation_count = Enum.count(annotated_items, &(&1.kind == :clinician_observation))
      proposal_count = Enum.count(annotated_items, &(&1.kind == :ai_proposal))

      socket
      |> assign(:evidence_count, evidence_count)
      |> assign(:observation_count, observation_count)
      |> assign(:proposal_count, proposal_count)
      |> assign(:accepted_proposal_count, Enum.count(annotated_items, &accepted_proposal?/1))
      |> assign(:has_sufficient_evidence, evidence_count > 0)
      |> assign(:timeline_index, timeline_index(annotated_items))
      |> stream_timeline(annotated_items, true)
    else
      # Access or the target behavior itself is gone since mount, or decryption
      # failed: fail closed and leave rather than keep the previous (now stale)
      # stream on screen (GitHub #289, #366).
      {:error, :unauthorized} ->
        redirect_to_patients(socket, :unauthorized)

      {:error, :not_found} ->
        redirect_to_patients(socket, :not_found)

      {:error, reason} ->
        redirect_to_patients(socket, reason)
    end
  end

  defp fetch_cited_evidence_baseline(professional, patient_id, target_behavior_id) do
    case ClinicalRecord.list_functional_analysis_versions(
           professional,
           patient_id,
           target_behavior_id
         ) do
      {:ok, []} ->
        {:ok, nil}

      {:ok, versions} ->
        latest_version = Enum.max_by(versions, & &1.version_number)

        baseline =
          case latest_version.cited_evidence_baseline_ids do
            ids when is_list(ids) -> MapSet.new(ids)
            _ -> nil
          end

        {:ok, baseline}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp annotate_timeline_items(items, nil) do
    Enum.map(items, &Map.put(&1, :new_evidence?, false))
  end

  defp annotate_timeline_items(items, %MapSet{} = baseline_set) do
    Enum.map(items, fn item ->
      new_evidence? =
        item.kind == :consultation_evidence and
          not MapSet.member?(baseline_set, to_string(item.id))

      Map.put(item, :new_evidence?, new_evidence?)
    end)
  end

  # Mount is already authorized by `load_review/3`; any later error degrades
  # to an empty list rather than failing the whole page.
  defp load_version_summaries(professional, patient_id, target_behavior_id) do
    case ClinicalRecord.list_functional_analysis_version_summaries(
           professional,
           patient_id,
           target_behavior_id
         ) do
      {:ok, summaries} -> summaries
      {:error, _reason} -> []
    end
  end

  # AD5: an :unauthorized/:not_found here means access itself changed, so
  # redirect instead of showing a stale list.
  defp relist_version_summaries(socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    case ClinicalRecord.list_functional_analysis_version_summaries(
           professional,
           patient_id,
           target_behavior_id
         ) do
      {:ok, summaries} -> {:noreply, assign(socket, :version_summaries, summaries)}
      {:error, :unauthorized} -> {:noreply, redirect_to_patients(socket, :unauthorized)}
      {:error, :not_found} -> {:noreply, redirect_to_patients(socket, :not_found)}
    end
  end

  defp version_view_field_id(field),
    do: "functional-analysis-version-view-#{String.replace(Atom.to_string(field), "_", "-")}"

  defp find_citable_candidate(%AsyncResult{ok?: true, result: candidates}, chunk_id) do
    Enum.find(candidates, fn candidate ->
      candidate.chunk_id == chunk_id and citable_candidate?(candidate)
    end)
  end

  defp find_citable_candidate(_async_result, _chunk_id), do: nil

  defp find_dismissable_candidate(%AsyncResult{ok?: true, result: candidates}, chunk_id) do
    Enum.find(candidates, &(&1.chunk_id == chunk_id))
  end

  defp find_dismissable_candidate(_async_result, _chunk_id), do: nil

  defp mark_search_result_cited(socket, chunk_id) do
    cited_chunk_ids = MapSet.put(socket.assigns.cited_chunk_ids, chunk_id)
    assign(socket, :cited_chunk_ids, cited_chunk_ids)
  end

  defp cited_chunk?(cited_chunk_ids, chunk_id) do
    MapSet.member?(cited_chunk_ids, chunk_id)
  end

  defp remove_suggested_candidate(socket, chunk_id) do
    async_result = socket.assigns.suggested_candidates

    socket =
      if socket.assigns[:trimming_candidate_id] == chunk_id do
        assign(socket, trimming_candidate_id: nil, trim_form: nil, trim_error: nil)
      else
        socket
      end

    case async_result do
      %AsyncResult{ok?: true, result: candidates} when is_list(candidates) ->
        candidates = Enum.reject(candidates, &(&1.chunk_id == chunk_id))
        assign(socket, :suggested_candidates, AsyncResult.ok(async_result, candidates))

      _other ->
        socket
    end
  end

  defp load_suggested_candidates(socket, source) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    socket
    |> cancel_async(:suggested_candidates)
    |> assign_async(:suggested_candidates, fn ->
      case ClinicalRecord.suggest_evidence_candidates(
             professional,
             patient_id,
             target_behavior_id,
             source_kind: source,
             limit: 5
           ) do
        {:ok, candidates} -> {:ok, %{suggested_candidates: candidates}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp trigger_evidence_search(socket, query, source) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id

    socket
    |> cancel_async(:search_results)
    |> assign(:search_results, %Phoenix.LiveView.AsyncResult{})
    |> assign_async(:search_results, fn ->
      case ClinicalRecord.search_evidence_candidates(
             professional,
             patient_id,
             target_behavior_id,
             query,
             source_kind: source,
             limit: 10
           ) do
        {:ok, results} -> {:ok, %{search_results: results}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp normalize_search_source_filter(source) when source in ["telegram", "notes", "sessions"],
    do: source

  defp normalize_search_source_filter(_other), do: "all"

  defp citable_candidate?(%{source_resource_type: resource_type}) do
    match?({:ok, _source_kind}, citation_source_kind(resource_type))
  end

  defp citation_source_kind("clinical_note"), do: {:ok, "clinical_note"}
  defp citation_source_kind("patient_message"), do: {:ok, "message"}
  defp citation_source_kind("session_transcript"), do: {:ok, "session_transcript"}
  defp citation_source_kind(_resource_type), do: {:error, :unsupported_source}

  # Builds the trusted attrs for `cite_evidence_source/4`. The span hint
  # (AD2/AD3) comes only from the server-side candidate/result assign — never
  # from client `phx-value-*`/form params, so a forged client speaker or time
  # value can never influence which span is matched or what gets persisted.
  defp citation_attrs(candidate, source_kind, excerpt) do
    base = %{source_kind: source_kind, source_id: candidate.source_resource_id, excerpt: excerpt}

    if candidate.speaker do
      Map.put(base, :span_hint, %{
        speaker: candidate.speaker,
        audio_start_seconds: candidate.audio_start_seconds,
        audio_end_seconds: candidate.audio_end_seconds
      })
    else
      base
    end
  end

  defp reset_evidence_search(socket) do
    socket
    |> cancel_async(:search_results)
    |> assign(:search_query, "")
    |> assign(:search_form, to_form(%{"query" => ""}, as: "search"))
    |> assign(
      :search_results,
      Phoenix.LiveView.AsyncResult.ok(%Phoenix.LiveView.AsyncResult{}, [])
    )
  end

  defp reset_citation(socket) do
    socket
    |> assign(:citation_step, nil)
    |> stream(:evidence_sources, [], reset: true)
    |> assign(:evidence_sources_empty?, true)
    |> assign(:evidence_sources_cursor, nil)
    |> assign(:evidence_sources_end?, true)
    |> assign(:selected_evidence_source, nil)
    |> assign(:citation_excerpt, nil)
    |> assign(:citation_error, nil)
    |> assign(:citation_form, to_form(%{"excerpt" => ""}, as: "citation"))
  end

  # Keeps the keyset cursor at the last source loaded so far. A page with no
  # entries keeps the previous cursor.
  defp assign_evidence_sources_page(socket, %{entries: entries, has_more?: has_more?}) do
    cursor =
      case List.last(entries) do
        nil -> socket.assigns.evidence_sources_cursor
        source -> EvidenceSource.cursor(source)
      end

    socket
    |> assign(:evidence_sources_cursor, cursor)
    |> assign(:evidence_sources_end?, !has_more?)
  end

  defp redirect_to_patients(socket, :unauthorized) do
    socket
    |> put_flash(:error, "No estás autorizado para ver esta línea de tiempo clínica.")
    |> push_navigate(to: ~p"/patients")
  end

  defp redirect_to_patients(socket, :not_found) do
    socket
    |> put_flash(:error, "La conducta objetivo no existe o no pertenece a este paciente.")
    |> push_navigate(to: ~p"/patients")
  end

  defp redirect_to_patients(socket, _reason) do
    socket
    |> put_flash(:error, "No se pudo cargar la línea de tiempo clínica.")
    |> push_navigate(to: ~p"/patients")
  end

  defp timeline_index(items), do: Map.new(items, &{&1.id, &1})

  # The timeline is split into one stream per kind, so each step can place
  # cited evidence, observations and AI proposals in their own section. A
  # tombstone goes to the stream of the kind it replaced. Every stream keeps
  # the `timeline-<id>` DOM id.
  @timeline_streams [:evidence_items, :observation_items, :proposal_items]

  defp configure_timeline_streams(socket) do
    Enum.reduce(@timeline_streams, socket, fn name, socket ->
      stream_configure(socket, name, dom_id: &"timeline-#{&1.id}")
    end)
  end

  defp stream_timeline(socket, items, reset?) do
    grouped = Enum.group_by(items, &timeline_stream/1)

    Enum.reduce(@timeline_streams, socket, fn name, socket ->
      stream(socket, name, Map.get(grouped, name, []), reset: reset?)
    end)
  end

  defp timeline_stream(%{kind: :consultation_evidence}), do: :evidence_items
  defp timeline_stream(%{kind: :clinician_observation}), do: :observation_items
  defp timeline_stream(%{kind: :ai_proposal}), do: :proposal_items

  defp timeline_stream(%{kind: :legally_deleted, resource_type: "clinician_observation"}),
    do: :observation_items

  defp timeline_stream(%{kind: :legally_deleted, resource_type: "ai_proposal"}),
    do: :proposal_items

  defp timeline_stream(_item), do: :evidence_items

  defp accepted_proposal?(%{kind: :ai_proposal, status: "accepted"}), do: true
  defp accepted_proposal?(_item), do: false

  defp requested_step(%{"paso" => "evidencias"}, _assigns), do: :evidencias
  defp requested_step(%{"paso" => "analisis"}, _assigns), do: :analisis

  defp requested_step(_params, assigns) do
    if assigns.version_summaries != [] or assigns.draft_status != :empty,
      do: :analisis,
      else: :evidencias
  end

  defp step_path(patient_id, target_behavior_id, step) do
    ~p"/patients/#{patient_id}/target_behaviors/#{target_behavior_id}/review?#{[paso: step]}"
  end

  defp latest_version_summary([]), do: nil
  defp latest_version_summary(versions), do: Enum.max_by(versions, & &1.version_number)

  defp versions_oldest_first(versions), do: Enum.sort_by(versions, & &1.version_number)

  defp cited_sanitized_evidence(items) do
    items
    |> Enum.filter(&(&1.kind == :consultation_evidence))
    |> Enum.reduce(%{ids: MapSet.new(), texts: []}, fn item, selected ->
      case Sanitizer.sanitize(item.text) do
        "" ->
          selected

        text ->
          %{
            ids: MapSet.put(selected.ids, item.id),
            texts: [text | selected.texts]
          }
      end
    end)
    |> Map.update!(:texts, &Enum.reverse/1)
  end

  defp cited_evidence_still_live(evidence_ids, items) do
    live_ids =
      items
      |> Enum.filter(&(&1.kind == :consultation_evidence))
      |> MapSet.new(& &1.id)

    if MapSet.subset?(evidence_ids, live_ids),
      do: :ok,
      else: {:error, :stale_cited_evidence}
  end

  defp functional_analysis_draft_chain do
    Application.get_env(
      :alethea,
      :functional_analysis_draft_chain,
      FunctionalAnalysisDraftChain
    )
  end

  defp functional_analysis_form_values(socket) do
    fields = ["previous_notes" | FunctionalAnalysisDraftChain.eorc_fields()]

    Map.new(fields, fn field ->
      atom_field = String.to_existing_atom(field)
      {field, socket.assigns.functional_analysis_form[atom_field].value || ""}
    end)
  end

  defp params_equal?(params1, params2) when is_map(params1) and is_map(params2) do
    fields = ["previous_notes" | FunctionalAnalysisDraftChain.eorc_fields()]

    Enum.all?(fields, fn field ->
      (Map.get(params1, field) || "") == (Map.get(params2, field) || "")
    end)
  end

  defp params_equal?(_, _), do: false

  # Bumps seq so any queued stale autosave is ignored by :perform_autosave (:1035).
  defp schedule_functional_analysis_autosave(socket, values) do
    seq = socket.assigns.autosave_seq + 1
    send(self(), {:perform_autosave, values, seq})
    socket |> assign(:autosave_seq, seq) |> assign(:draft_status, :saving)
  end

  defp resume_functional_analysis_autosave(socket, values) do
    cond do
      socket.assigns.draft_tombstoned_at != nil ->
        socket

      params_equal?(values, socket.assigns.last_saved_functional_analysis_params) ->
        socket

      true ->
        schedule_functional_analysis_autosave(socket, values)
    end
  end

  # Single choke point for selecting a version (or the working draft): every
  # caller resets any pending continuation confirmation, so a stale
  # confirmation can never survive a selection change (GitHub #365, AD6/C9).
  defp put_selected_version(socket, version, content) do
    socket
    |> assign(:selected_version, version)
    |> assign(:selected_version_content, content)
    |> assign(:continue_confirmation_pending, false)
  end

  # Mirrors only the `:conflict` row of `version_registration_blocker/2`
  # (AD3): a stale `functional_analysis_lock_version` would make the
  # scheduled upsert re-conflict. `:save_failed`/`:saving` are explicitly
  # allowed (L6/AD1-AD2). Checked before any re-fetch or scheduling so a
  # forged event never causes a needless audited read (AD4).
  defp continuation_blocker(assigns) do
    cond do
      not match?(%FunctionalAnalysisVersion{}, assigns.selected_version) ->
        :noop

      assigns.draft_generation_pending ->
        :noop

      assigns.draft_tombstoned_at != nil ->
        :noop

      assigns.ai_proposal_pending ->
        :noop

      assigns.draft_status == :conflict ->
        {:flash, "Resolvé el conflicto de guardado antes de continuar desde una versión."}

      true ->
        nil
    end
  end

  # Current work is "any unsaved keystroke", not just `draft_status` (AD8):
  # `draft_status` reflects the last save, not the live form.
  defp working_form_blank?(socket) do
    socket
    |> functional_analysis_form_values()
    |> Map.values()
    |> Enum.all?(&(String.trim(&1) == ""))
  end

  # L3: always re-fetches the version rather than trusting
  # `@selected_version_content`, so a version deleted/altered between
  # opening and confirming is never copied stale (C4).
  defp apply_version_continuation(socket) do
    professional = socket.assigns.current_professional
    patient_id = socket.assigns.patient_id
    target_behavior_id = socket.assigns.target_behavior_id
    version_id = socket.assigns.selected_version.id

    case ClinicalRecord.get_functional_analysis_version(
           professional,
           patient_id,
           target_behavior_id,
           version_id
         ) do
      {:ok, version} ->
        {_format, content} = FunctionalAnalysisContent.parse(version.body)
        values = content_params(content)

        socket =
          socket
          |> assign(:functional_analysis_form, to_form(values, as: "functional_analysis"))
          |> put_selected_version(nil, nil)
          |> schedule_functional_analysis_autosave(values)
          |> put_flash(
            :info,
            "Contenido de la Versión #{version.version_number} copiado al borrador de trabajo."
          )

        {:noreply, socket}

      {:error, :unauthorized} ->
        {:noreply, redirect_to_patients(socket, :unauthorized)}

      {:error, _reason} ->
        socket
        |> put_selected_version(nil, nil)
        |> put_flash(:error, "La versión no está disponible.")
        |> relist_version_summaries()
    end
  end

  defp clear_proposal_state(socket) do
    socket
    |> assign(:draft_generation_pending, false)
    |> assign(:draft_generation_token, nil)
    |> assign(:draft_generation_request_values, nil)
    |> assign(:ai_proposal_pending, false)
    |> assign(:ai_proposal_original_draft, nil)
    |> assign(:ai_proposal_original_status, nil)
    |> assign(:ai_proposal_evidence_ids, nil)
    |> assign(:ai_proposal_draft_baseline, nil)
    |> assign(:autosave_seq, socket.assigns.autosave_seq + 1)
  end

  defp draft_generation_error(socket) do
    socket
    |> clear_proposal_state()
    |> put_flash(:error, "No se pudo generar el borrador E-O-R-C.")
  end

  defp compute_draft_status(tombstoned_at, %FunctionalAnalysisContent{} = content) do
    cond do
      tombstoned_at != nil ->
        :tombstoned

      content
      |> Map.from_struct()
      |> Map.values()
      |> Enum.all?(&(String.trim(&1) == "")) ->
        :empty

      true ->
        :saved
    end
  end

  defp version_note_param(%{"version" => %{"change_note" => note}}) when is_binary(note),
    do: note

  defp version_note_param(_params), do: ""

  defp version_form(note, error \\ nil) do
    errors = if error, do: [change_note: {error, []}], else: []
    to_form(%{"change_note" => note}, as: "version", errors: errors)
  end

  # Only a draft that is confirmed persisted and identical to what the
  # professional sees may be registered. Returns nil when registration may
  # proceed, otherwise where the rejection must be shown.
  defp version_registration_blocker(socket, note) do
    assigns = socket.assigns

    cond do
      assigns.draft_tombstoned_at != nil ->
        {:flash, "El borrador fue eliminado legalmente."}

      assigns.ai_proposal_pending ->
        {:flash, "Guardá los cambios pendientes antes de registrar una versión."}

      assigns.draft_status == :conflict ->
        {:flash, "Resolvé el conflicto de guardado antes de registrar una versión."}

      assigns.draft_status == :save_failed ->
        {:flash, "Resolvé el error de guardado antes de registrar una versión."}

      assigns.draft_status == :saving ->
        {:flash, "Esperá a que termine el guardado antes de registrar una versión."}

      not params_equal?(
        functional_analysis_form_values(socket),
        assigns.last_saved_functional_analysis_params
      ) ->
        {:flash, "Guardá los cambios pendientes antes de registrar una versión."}

      assigns.draft_status == :empty or assigns.functional_analysis_lock_version in [nil, 0] ->
        {:flash, "Guardá el análisis funcional antes de registrar una versión."}

      String.trim(note) == "" ->
        {:note, "Ingresá una nota breve del cambio."}

      true ->
        nil
    end
  end

  defp register_functional_analysis_version(socket, note) do
    case ClinicalRecord.register_functional_analysis_version(
           socket.assigns.current_professional,
           socket.assigns.patient_id,
           socket.assigns.target_behavior_id,
           socket.assigns.functional_analysis_lock_version,
           note
         ) do
      {:ok, version} ->
        {:noreply,
         socket
         |> assign(:version_form, version_form(""))
         |> load_timeline()
         |> put_flash(:info, "Versión #{version.version_number} registrada.")}

      {:error, :invalid_change_note} ->
        {:noreply,
         assign(
           socket,
           :version_form,
           version_form(note, "La nota debe tener entre 1 y 500 caracteres.")
         )}

      {:error, :conflict} ->
        {:noreply,
         socket
         |> assign(:draft_status, :conflict)
         |> put_flash(:error, "Conflicto: otra sesión modificó el borrador.")}

      {:error, :legally_deleted} ->
        {:noreply,
         socket
         |> assign(:draft_tombstoned_at, draft_deleted_at(socket))
         |> assign(:draft_status, :tombstoned)
         |> put_flash(:error, "El borrador fue eliminado legalmente.")}

      {:error, :unauthorized} ->
        {:noreply, redirect_to_patients(socket, :unauthorized)}

      {:error, :not_found} ->
        {:noreply, redirect_to_patients(socket, :not_found)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "No se pudo registrar la versión.")}
    end
  end

  defp draft_deleted_at(socket) do
    case ClinicalRecord.get_functional_analysis_draft(
           socket.assigns.current_professional,
           socket.assigns.patient_id,
           socket.assigns.target_behavior_id
         ) do
      {:ok, {:legally_deleted, deleted_at}} -> deleted_at
      _other -> DateTime.utc_now()
    end
  end

  defp content_params(%FunctionalAnalysisContent{} = content) do
    content
    |> Map.from_struct()
    |> Map.new(fn {field, value} -> {Atom.to_string(field), value} end)
  end

  defp draft_status_label(:empty), do: "Borrador vacío"
  defp draft_status_label(:saved), do: "Guardado"
  defp draft_status_label(:saving), do: "Guardando…"
  defp draft_status_label(:save_failed), do: "Error al guardar"
  defp draft_status_label(:conflict), do: "Conflicto al guardar"
  defp draft_status_label(:tombstoned), do: "Eliminado legalmente"

  # Content inside a `phx-update="stream"` container only re-renders on an
  # explicit stream operation (insert/delete/reset) — it does not
  # automatically react to a change in an *outer* assign like
  # `@editing_proposal_id` referenced inside the per-item template.
  # `start_edit_proposal`/`cancel_edit_proposal` toggle that outer assign
  # without touching the timeline data itself, so both the previously- and
  # newly-affected items must be explicitly re-streamed with `stream_insert/3`
  # (same dom_id, same data) to force their `<li>` to actually re-render.
  defp reinsert_timeline_item(socket, nil), do: socket

  defp reinsert_timeline_item(socket, id) do
    case Map.get(socket.assigns.timeline_index, id) do
      nil -> socket
      item -> stream_insert(socket, timeline_stream(item), item)
    end
  end

  defp review_item_class(:consultation_evidence), do: "review-item--evidence"
  defp review_item_class(:clinician_observation), do: "review-item--observation"
  defp review_item_class(:ai_proposal), do: "review-item--proposal"
  defp review_item_class(:legally_deleted), do: "review-item--tombstone"

  defp status_label("pending"), do: "pendiente"
  defp status_label("edited"), do: "editada"
  defp status_label("accepted"), do: "aceptada"
  defp status_label("discarded"), do: "descartada"
  defp status_label(_), do: "desconocido"

  defp speaker_label("patient"), do: "Paciente"
  defp speaker_label("therapist"), do: "Terapeuta"
  defp speaker_label("unknown"), do: "Sesión"

  defp evidence_source_type_label(%{kind: :clinical_note}), do: "Nota clínica"

  defp evidence_source_type_label(%{kind: :message, direction: "inbound"}),
    do: "Mensaje entrante"

  defp evidence_source_type_label(%{kind: :message, direction: "outbound"}),
    do: "Mensaje saliente"

  defp evidence_source_type_label(%{kind: :message}), do: "Mensaje"

  defp evidence_source_provenance(%{kind: :message, behavior_type: "spontaneous"}),
    do: "espontáneo"

  defp evidence_source_provenance(%{kind: :message, behavior_type: "elicited"}),
    do: "provocado"

  defp evidence_source_provenance(%{kind: :message, behavior_type: "crisis_bypass"}),
    do: "respuesta de crisis"

  defp evidence_source_provenance(%{kind: :message, behavior_type: behavior_type}),
    do: behavior_type || "sin clasificación"

  defp evidence_source_provenance(%{kind: :clinical_note}), do: "registro profesional"

  defp evidence_source_card_class(%{kind: :clinical_note}),
    do: "evidence-source-card--clinical-note"

  defp evidence_source_card_class(%{kind: :message, direction: "inbound"}),
    do: "evidence-source-card--inbound"

  defp evidence_source_card_class(%{kind: :message, direction: "outbound"}),
    do: "evidence-source-card--outbound"

  defp evidence_source_card_class(%{kind: :message}), do: "evidence-source-card--message"

  defp source_kind_label("clinical_note"), do: "Nota clínica"
  defp source_kind_label("patient_message"), do: "Mensaje entrante"
  defp source_kind_label("session_transcript"), do: "Transcripción de sesión"
  defp source_kind_label("session_transcripts"), do: "Transcripción de sesión"
  defp source_kind_label("consultation_evidence"), do: "Evidencia citada"
  defp source_kind_label("clinician_observation"), do: "Observación del clínico"
  defp source_kind_label("ai_proposal"), do: "Propuesta de IA (aceptada)"
  defp source_kind_label("functional_analysis_draft"), do: "Borrador de análisis funcional"
  defp source_kind_label(kind), do: Phoenix.Naming.humanize(kind)

  defp format_iso_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp format_iso_datetime(nil), do: ""

  defp format_datetime(%DateTime{} = datetime) do
    Calendar.strftime(datetime, "%d/%m/%Y %H:%M")
  end

  defp format_datetime(_datetime), do: ""

  @impl true
  def render(assigns) do
    ~H"""
    <div id="analysis-review" class="fa-page">
      <.link
        navigate={~p"/dashboard/patients/#{@patient_id}/conductas"}
        id="analysis-back-link"
        class="fa-back"
      >
        ← <span id="patient-alias">{@patient_alias}</span> · Conductas objetivo
      </.link>

      <header id="clinical-workbench-header" class="fa-head">
        <span class="fa-eyebrow">Conducta objetivo</span>
        <h1 id="target-behavior-description" class="fa-title">{@target_behavior_description}</h1>
      </header>

      <nav id="analysis-steps" class="fa-steps" aria-label="Pasos del análisis">
        <.link
          patch={step_path(@patient_id, @target_behavior_id, :evidencias)}
          id="analysis-step-evidencias"
          aria-current={@step == :evidencias && "step"}
          class={["fa-step", @step == :evidencias && "fa-step--active"]}
        >
          <span class="fa-step__num" aria-hidden="true">1</span> Evidencias · {@evidence_count}
        </.link>
        <.link
          patch={step_path(@patient_id, @target_behavior_id, :analisis)}
          id="analysis-step-analisis"
          aria-current={@step == :analisis && "step"}
          class={["fa-step", @step == :analisis && "fa-step--active"]}
        >
          <span class="fa-step__num" aria-hidden="true">2</span> Análisis funcional
        </.link>
      </nav>

      <%= if @step == :evidencias do %>
        {evidence_step(assigns)}
      <% else %>
        {analysis_step(assigns)}
      <% end %>
    </div>
    """
  end

  # -- Shared pieces of the two step templates --------------------------------

  attr :item, :map, required: true

  defp tombstone_text(assigns) do
    ~H"""
    <p class="review-item__text review-item__text--tombstone fa-tombstone">
      <.icon name="hero-lock-closed" class="size-3" />
      Eliminado legalmente el {format_datetime(@item.occurred_at)}
    </p>
    """
  end

  # Source line of a cited excerpt: "Mensaje entrante · 24/11", provenance
  # tag, speaker and audio range for transcripts, and the "new since the
  # last version" marker.
  attr :item, :map, required: true

  defp cited_meta(assigns) do
    ~H"""
    <div class="fa-meta review-item__source">
      <span class="fa-meta__source">{cited_source_label(@item)}</span>
      <span
        :if={cited_provenance(@item)}
        class={["fa-tag", provenance_class(cited_provenance(@item))]}
      >
        {cited_provenance(@item)}
      </span>
      <span
        :if={@item.speaker}
        class={["fa-mono", "badge--speaker", "badge--speaker-#{@item.speaker}"]}
      >
        {speaker_label(@item.speaker)}
      </span>
      <span :if={@item.speaker} class="fa-mono suggested-candidate-card__audio">
        {AudioMarker.format_range(@item.audio_start_seconds, @item.audio_end_seconds)}
      </span>
      <span
        :if={Map.get(@item, :new_evidence?, false)}
        id={"new-evidence-marker-#{@item.id}"}
        class="fa-tag fa-tag--new badge--new-evidence"
      >
        Nueva evidencia citada
      </span>
    </div>
    """
  end

  # Header of a search result or suggested fragment (both are retrieval
  # candidates with the same shape).
  attr :candidate, :map, required: true
  attr :cited, :boolean, default: false
  attr :cited_id, :string, default: nil

  defp candidate_meta(assigns) do
    ~H"""
    <header class="fa-meta suggested-candidate-card__meta">
      <span class="fa-meta__source">
        <span class="badge--source-kind">{source_kind_label(@candidate.source_resource_type)}</span>
        ·
        <time
          datetime={format_iso_datetime(@candidate.source_occurred_at)}
          title={format_datetime(@candidate.source_occurred_at)}
          class="suggested-candidate-card__time"
        >
          {short_date(@candidate.source_occurred_at)}
        </time>
      </span>
      <span
        :if={@candidate.source_resource_type == "clinical_note"}
        class="fa-tag fa-tag--neutral"
      >
        registro profesional
      </span>
      <span
        :if={@candidate.speaker}
        class={["fa-mono", "badge--speaker", "badge--speaker-#{@candidate.speaker}"]}
      >
        {speaker_label(@candidate.speaker)}
      </span>
      <span :if={@candidate.speaker} class="fa-mono suggested-candidate-card__audio">
        {AudioMarker.format_range(@candidate.audio_start_seconds, @candidate.audio_end_seconds)}
      </span>
      <span class={[
        "fa-affinity",
        "badge--affinity",
        "badge--affinity-#{@candidate.affinity_tier}"
      ]}>
        {@candidate.affinity_badge.label}
      </span>
      <span :if={@cited} id={@cited_id} class="fa-added">
        <.icon name="hero-check" class="size-4" /> Agregada
      </span>
    </header>
    """
  end

  defp cited_source_label(%{source: {:ok, %{kind: :clinical_note, occurred_at: at}}}),
    do: "Nota clínica · #{short_date(at)}"

  defp cited_source_label(%{source: {:ok, %{kind: :message, occurred_at: at, reference: ref}}}),
    do:
      "#{evidence_source_type_label(%{kind: :message, direction: ref[:direction]})} · #{short_date(at)}"

  defp cited_source_label(%{source: {:ok, %{kind: :session_transcript, occurred_at: at}}}),
    do: "Transcripción de sesión · #{short_date(at)}"

  defp cited_source_label(_item), do: "Fuente no disponible"

  defp cited_provenance(%{source: {:ok, %{kind: :message, reference: ref}}}),
    do: evidence_source_provenance(%{kind: :message, behavior_type: ref[:behavior_type]})

  defp cited_provenance(%{source: {:ok, %{kind: :clinical_note}}}), do: "registro profesional"
  defp cited_provenance(_item), do: nil

  defp provenance_class("espontáneo"), do: "fa-tag--spontaneous"
  defp provenance_class("provocado"), do: "fa-tag--elicited"
  defp provenance_class("respuesta de crisis"), do: "fa-tag--crisis"
  defp provenance_class(_provenance), do: "fa-tag--neutral"

  defp proposal_status_text(status) when status in ["pending", "edited"],
    do: "Provisional · #{status_label(status)}"

  defp proposal_status_text(status), do: String.capitalize(status_label(status))

  defp count_label(1, singular, _plural), do: "1 #{singular}"
  defp count_label(count, _singular, plural), do: "#{count} #{plural}"

  defp version_author(version) do
    case version.professional do
      %{full_name: full_name, email: email} -> full_name || email
      _other -> nil
    end
  end

  defp short_date(%DateTime{} = datetime), do: Calendar.strftime(datetime, "%d/%m")
  defp short_date(_datetime), do: ""

  defp long_date(%DateTime{} = datetime), do: Calendar.strftime(datetime, "%d/%m/%Y")
  defp long_date(_datetime), do: ""
end
