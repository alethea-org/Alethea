defmodule AletheaWeb.EmbeddedTab do
  @moduledoc """
  Mounts a per-patient LiveView inside a tab of `AletheaWeb.DashboardLive`.

  The patient view renders Chat clínico, Notas clínicas, Sesiones grabadas
  and Triggers with `live_render/3`. A child LiveView is not mounted at the
  router, so the `live_session` `on_mount` hooks never run for it: this
  module runs the same chain (`mount_current_professional`,
  `require_authenticated_professional`, `require_entitled_professional`)
  from the session the parent passes (`"professional_id"`,
  `"patient_id"`).

  Each child still authorizes the patient itself in its own `mount/3`
  (through `get_patient_for_professional/2` or `Consultation.open/2`), so
  a forged `patient_id` is refused exactly as on its standalone route.
  """

  alias AletheaWeb.Plugs.ProfessionalAuth

  @hooks [
    :mount_current_professional,
    :require_authenticated_professional,
    :require_entitled_professional
  ]

  @doc """
  Runs the professional on_mount chain for an embedded child. Returns
  `{:cont, socket}` with `:current_professional` and `embedded: true`
  assigned, or `{:halt, socket}` when a hook refuses.
  """
  def authenticate(session, socket) do
    Enum.reduce_while(@hooks, {:cont, socket}, fn hook, {:cont, socket} ->
      case ProfessionalAuth.on_mount(hook, :not_mounted_at_router, session, socket) do
        {:cont, socket} -> {:cont, {:cont, socket}}
        {:halt, socket} -> {:halt, {:halt, socket}}
      end
    end)
    |> case do
      {:cont, socket} -> {:cont, Phoenix.Component.assign(socket, :embedded, true)}
      halted -> halted
    end
  end
end
