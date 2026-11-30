defmodule AletheaWeb.AccountSettingsLive do
  @moduledoc """
  The professional's own Configuración (`/settings`): name, email, the
  crisis containment message every patient receives when risk language
  is detected, the default timezone for new patients, and the plan.

  Payments stay in `AletheaWeb.BillingLive` (`/billing`); this page only
  shows the plan's status and links there.
  """
  use AletheaWeb, :live_view

  alias Alethea.Accounts
  alias Alethea.Billing

  @impl true
  def mount(_params, _session, socket) do
    professional = socket.assigns.current_professional

    {:ok,
     socket
     |> assign(:page_title, "Configuración")
     |> assign(:billing_enabled, Billing.enabled?())
     |> assign(:subscription, Billing.current_subscription(professional))
     |> assign_forms(professional)}
  end

  @impl true
  def handle_event("save_name", %{"professional" => %{"full_name" => name}}, socket) do
    save(
      socket,
      %{full_name: String.trim(name)},
      "Nombre actualizado.",
      "Ingresá tu nombre y apellido."
    )
  end

  def handle_event(
        "save_crisis_message",
        %{"professional" => %{"crisis_message" => message}},
        socket
      ) do
    save(
      socket,
      %{crisis_message: message},
      "Mensaje de contención actualizado.",
      "No se pudo guardar el mensaje."
    )
  end

  def handle_event("save_timezone", %{"professional" => %{"timezone" => timezone}}, socket) do
    save(
      socket,
      %{timezone: String.trim(timezone)},
      "Zona horaria actualizada.",
      "Zona horaria inválida."
    )
  end

  defp save(socket, attrs, ok_message, error_message) do
    professional = socket.assigns.current_professional

    case Accounts.update_professional(professional, attrs) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(:current_professional, updated)
         |> assign_forms(updated)
         |> put_flash(:info, ok_message)}

      {:error, _changeset} ->
        {:noreply,
         socket
         |> assign_forms(professional)
         |> put_flash(:error, error_message)}
    end
  end

  defp assign_forms(socket, professional) do
    socket
    |> assign(:name_form, to_form(%{"full_name" => professional.full_name}, as: :professional))
    |> assign(
      :crisis_form,
      to_form(%{"crisis_message" => professional.crisis_message}, as: :professional)
    )
    |> assign(
      :timezone_form,
      to_form(%{"timezone" => professional.timezone || "Etc/UTC"}, as: :professional)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="pt ptd-wrap" id="account-settings">
      <section class="ptx-panel">
        <div class="ptx-panel__head">
          <div>
            <h1 class="ptx-title">Configuración</h1>
            <p class="ptx-desc">Tu cuenta y lo que aplica a todos tus pacientes.</p>
          </div>
        </div>

        <div class="ptx-settings">
          <div class="ptx-row">
            <div class="ptx-row__meta">
              <h2 class="ptx-row__title">Nombre y apellido</h2>
              <p class="ptx-desc">Así te nombra Alethea ante tus pacientes.</p>
            </div>
            <.form
              for={@name_form}
              id="account-name-form"
              phx-submit="save_name"
              class="ptx-row__controls"
            >
              <div class="ptx-fields">
                <div class="ptx-field ptx-field--grow">
                  <.input
                    type="text"
                    field={@name_form[:full_name]}
                    class="ptx-input ptx-input--lg"
                    aria-label="Nombre y apellido"
                    autocomplete="name"
                  />
                </div>
              </div>
              <button type="submit" class="ptx-button">Guardar nombre</button>
            </.form>
          </div>

          <div class="ptx-row">
            <div class="ptx-row__meta">
              <h2 class="ptx-row__title">Email</h2>
              <p class="ptx-desc">Con el que ingresás a Alethea.</p>
            </div>
            <div class="ptx-row__controls">
              <p id="account-email" class="ptx-value">{@current_professional.email}</p>
            </div>
          </div>

          <div class="ptx-row">
            <div class="ptx-row__meta">
              <h2 class="ptx-row__title">Mensaje de contención</h2>
              <p class="ptx-desc">
                Lo recibe tu paciente al instante si escribe lenguaje de riesgo. La IA no responde
                y vos recibís la alerta. Aplica a todos tus pacientes.
              </p>
            </div>
            <.form
              for={@crisis_form}
              id="crisis-message-form"
              phx-submit="save_crisis_message"
              class="ptx-row__controls ptx-row__controls--stack"
            >
              <.input
                type="textarea"
                field={@crisis_form[:crisis_message]}
                rows="4"
                class="ptx-input ptx-textarea"
                aria-label="Mensaje de contención"
                placeholder="Ej: Gracias por escribirlo. No estás solo. Si sentís que corrés peligro, llamá ahora al 135 o al 911."
              />
              <button type="submit" class="ptx-button">Guardar mensaje</button>
            </.form>
          </div>

          <div class="ptx-row">
            <div class="ptx-row__meta">
              <h2 class="ptx-row__title">Zona horaria</h2>
              <p class="ptx-desc">La que toma cada paciente nuevo. Después se cambia por paciente.</p>
            </div>
            <.form
              for={@timezone_form}
              id="professional-timezone-form"
              phx-submit="save_timezone"
              class="ptx-row__controls"
            >
              <div class="ptx-fields">
                <div class="ptx-field ptx-field--grow">
                  <.input
                    type="text"
                    field={@timezone_form[:timezone]}
                    class="ptx-input ptx-input--lg"
                    aria-label="Zona horaria por defecto"
                    placeholder="America/Argentina/Buenos_Aires"
                  />
                </div>
              </div>
              <button type="submit" class="ptx-button">Guardar zona horaria</button>
            </.form>
          </div>

          <div id="account-plan" class="ptx-row">
            <div class="ptx-row__meta">
              <h2 class="ptx-row__title">Plan y pagos</h2>
              <p class="ptx-desc">Tu suscripción, el medio de pago y las facturas.</p>
            </div>
            <div class="ptx-row__controls">
              <span :if={@billing_enabled} class="pt-pill">
                {AletheaWeb.BillingLive.status_label(@subscription)}
              </span>
              <span :if={!@billing_enabled} class="pt-pill pt-pill--neutral">
                Pagos desactivados en este entorno
              </span>
              <.link navigate={~p"/billing"} class="ptx-button ptx-button--ghost">
                Ver plan y pagos
              </.link>
            </div>
          </div>
        </div>
      </section>
    </div>
    """
  end
end
