defmodule AletheaWeb.Layouts do
  @moduledoc """
  Application layouts.

  - `root.html.heex` — HTML document shell (fonts, CDN links, body)
  - `auth.html.heex` — Minimal centered layout for login/register
  - `app.html.heex` — Sidebar + topbar shell for authenticated pages

  All positioning uses CSS classes defined in `app.css`; component
  appearance comes from `editorial.css`. The app loads no CSS
  framework and no component CDN.
  """
  use AletheaWeb, :html

  embed_templates("layouts/*")

  # ── App shell ──────────────────────────────────────────────────────
  # Full sidebar + topbar layout for authenticated pages (dashboard, patients, etc.)

  attr(:current_professional, :any, default: nil)
  attr(:flash, :map, required: true)
  slot(:inner_block)

  def app(assigns) do
    ~H"""
    <div id="app-shell" class="app-shell">
      <%!-- ═══ SIDEBAR — brand, the three sections, the professional ═══ --%>
      <aside id="app-sidebar" class="app-sidebar" role="navigation" aria-label="Principal">
        <.link navigate={~p"/dashboard"} class="app-sidebar__header">
          <span class="app-sidebar__logo" aria-hidden="true">
            <img src={~p"/images/logo.svg"} alt="" width="16" />
          </span>
          <span class="app-sidebar__brand-name">Alethea</span>
        </.link>

        <nav class="app-sidebar__nav">
          <.link
            :for={item <- nav_items()}
            navigate={item.path}
            id={"nav-#{item.id}"}
            class={[
              "app-sidebar__link",
              nav_section(assigns) == item.section && "app-sidebar__link--active"
            ]}
            aria-current={nav_section(assigns) == item.section && "page"}
          >
            {item.label}
          </.link>
        </nav>

        <div class="app-sidebar__footer">
          <div class="app-sidebar__user">
            <span class="app-sidebar__avatar" aria-hidden="true">{initials(assigns)}</span>

            <div class="app-sidebar__user-meta">
              <span class="app-sidebar__user-name">{name(assigns)}</span>
              <span class="app-sidebar__user-role">Psicólogo clínico</span>
            </div>

            <.link
              href={~p"/logout"}
              method="delete"
              class="app-sidebar__logout"
              title="Cerrar sesión"
              aria-label="Cerrar sesión"
            >
              <.icon name="hero-arrow-left-on-rectangle" class="size-4" />
            </.link>
          </div>
        </div>
      </aside>
      <%!-- Mobile overlay — closes sidebar --%>
      <div
        id="sidebar-overlay"
        class="sidebar-overlay"
        phx-click={JS.remove_class("app-shell--sidebar-open", to: "#app-shell")}
      >
      </div>
      <%!-- ═══ MAIN ═══ --%>
      <div class="app-main">
        <%!-- Topbar — mobile only: the sidebar already shows the professional. --%>
        <header class="app-topbar">
          <button
            type="button"
            class="sidebar-hamburger"
            aria-label="Abrir menú"
            phx-click={JS.toggle_class("app-shell--sidebar-open", to: "#app-shell")}
          >
            <.icon name="hero-bars-3" class="size-5" />
          </button>
          <span class="app-topbar__brand">Alethea</span>
        </header>
        <%!-- Page content --%>
        <main class="app-content">{@inner_content}</main>
      </div>
    </div>
    <.flash_group flash={@flash} />
    """
  end

  # ── Flash group ────────────────────────────────────────────────────

  attr(:flash, :map, required: true)
  attr(:id, :string, default: "flash-group")

  def flash_group(assigns) do
    ~H"""
    <div id={@id} class="flash-stack" aria-live="polite">
      <.flash kind={:info} flash={@flash} /> <.flash kind={:error} flash={@flash} />
    </div>
    """
  end

  # ── Helpers ────────────────────────────────────────────────────────

  defp nav_items do
    [
      %{id: "week", label: "Mi semana", path: ~p"/dashboard", section: :week},
      %{id: "patients", label: "Pacientes", path: ~p"/patients", section: :patients},
      %{id: "settings", label: "Configuración", path: ~p"/settings", section: :settings}
    ]
  end

  # LiveViews that show one patient: "Pacientes" is their section.
  @patient_views [
    AletheaWeb.PatientLive.Index,
    AletheaWeb.TargetBehaviorLive.New,
    AletheaWeb.TargetBehaviorLive.Review,
    AletheaWeb.ConsultationLive,
    AletheaWeb.ClinicalNoteLive.Index,
    AletheaWeb.SessionRecordingLive.Index,
    AletheaWeb.TriggersLive.Index,
    AletheaWeb.TriggersLive.MessageView
  ]

  # Which sidebar item is active. The dashboard index is "Mi semana"; a
  # patient opened inside the dashboard, and every per-patient page,
  # belongs to "Pacientes".
  defp nav_section(assigns) do
    view =
      case assigns[:socket] do
        %{view: view} -> view
        _ -> nil
      end

    cond do
      view == AletheaWeb.DashboardLive and assigns[:live_action] == :index -> :week
      view == AletheaWeb.DashboardLive -> :patients
      view == AletheaWeb.AccountSettingsLive -> :settings
      view in @patient_views -> :patients
      patient_view?(view) -> :patients
      true -> nil
    end
  end

  # Per-patient pages added under these namespaces later (for example a
  # recording transcript) are "Pacientes" too.
  defp patient_view?(view) when is_atom(view) and not is_nil(view) do
    name = Atom.to_string(view)

    Enum.any?(
      ~w(TargetBehaviorLive SessionRecordingLive ClinicalNoteLive TriggersLive),
      &String.starts_with?(name, "Elixir.AletheaWeb.#{&1}.")
    )
  end

  defp patient_view?(_view), do: false

  defp name(assigns) do
    user = assigns[:current_professional]

    cond do
      is_nil(user) -> "Invitado"
      is_binary(user.full_name) and user.full_name != "" -> user.full_name
      is_binary(user.email) -> user.email
      true -> "Usuario"
    end
  end

  defp initials(assigns) do
    name(assigns)
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map(&(String.first(&1) |> String.upcase()))
    |> Enum.join()
    |> case do
      "" -> "U"
      s -> s
    end
  end
end
