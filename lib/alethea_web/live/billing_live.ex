defmodule AletheaWeb.BillingLive do
  @moduledoc """
  The professional's subscription page (`/billing`).

  Reachable without paid access, so a professional who has not paid (or
  whose subscription lapsed) can subscribe, see their status, or log out.

  Checkout runs client-side in Paddle.js overlay (the `PaddleCheckout`
  hook). Completing it only switches this page to a "processing" state:
  access unlocks when `Alethea.Billing` applies the verified webhook and
  broadcasts on the professional's billing topic.
  """
  use AletheaWeb, :live_view

  alias Alethea.Billing

  @impl true
  def mount(_params, _session, socket) do
    professional = socket.assigns.current_professional

    if connected?(socket), do: Billing.subscribe(professional.id)

    {:ok,
     socket
     |> assign(:page_title, "Suscripción")
     |> assign(:processing, false)
     |> assign_billing()}
  end

  @impl true
  def handle_event("checkout_completed", _params, socket) do
    {:noreply, assign(socket, :processing, true)}
  end

  def handle_event("checkout_failed", _params, socket) do
    {:noreply,
     put_flash(socket, :error, "No pudimos abrir el pago. Probá de nuevo en unos minutos.")}
  end

  def handle_event("open_portal", _params, socket) do
    case Billing.customer_portal_url(socket.assigns.current_professional) do
      {:ok, url} ->
        {:noreply, redirect(socket, external: url)}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "No pudimos abrir el portal de pagos. Probá de nuevo en unos minutos."
         )}
    end
  end

  @impl true
  def handle_info({:billing_updated, _professional_id}, socket) do
    was_entitled = socket.assigns.entitled
    socket = assign_billing(socket)

    if socket.assigns.entitled and not was_entitled do
      {:noreply,
       socket
       |> put_flash(:info, "Tu suscripción está activa.")
       |> push_navigate(to: ~p"/dashboard")}
    else
      {:noreply, socket}
    end
  end

  defp assign_billing(socket) do
    professional = socket.assigns.current_professional
    enabled = Billing.enabled?()

    socket
    |> assign(:billing_enabled, enabled)
    |> assign(:subscription, Billing.current_subscription(professional))
    |> assign(:entitled, Billing.entitled?(professional))
    |> assign(:checkout, if(enabled, do: Billing.checkout_config(professional)))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="pt ptd-wrap" id="billing">
      <section class="ptx-panel">
        <div class="ptx-panel__head">
          <div>
            <h1 class="ptx-title">Plan y pagos</h1>
            <p class="ptx-desc">Tu suscripción a Alethea, el medio de pago y las facturas.</p>
          </div>
          <.link :if={@entitled} navigate={~p"/settings"} class="ptx-button ptx-button--ghost">
            Volver a Configuración
          </.link>
        </div>

        <%= cond do %>
          <% not @billing_enabled -> %>
            <div id="billing-disabled" class="ptx-settings">
              <div class="ptx-row">
                <div class="ptx-row__meta">
                  <h2 class="ptx-row__title">Estado</h2>
                  <p class="ptx-desc">Los pagos no están activos en este entorno.</p>
                </div>
                <div class="ptx-row__controls ptx-row__controls--center">
                  <span class="pt-pill pt-pill--ok">Acceso completo</span>
                </div>
              </div>
            </div>
          <% @processing and not @entitled -> %>
            <div
              id="billing-processing"
              class="ptx-settings"
              role="status"
              aria-live="polite"
            >
              <div class="ptx-row">
                <div class="ptx-row__meta">
                  <h2 class="ptx-row__title">Estamos procesando tu pago</h2>
                  <p class="ptx-desc">
                    Paddle nos está confirmando el pago. Esta página se actualiza sola apenas
                    llegue la confirmación; no hace falta que pagues de nuevo.
                  </p>
                </div>
              </div>
            </div>
          <% true -> %>
            <div :if={@subscription} id="billing-status" class="ptx-settings">
              <div class="ptx-row">
                <div class="ptx-row__meta">
                  <h2 class="ptx-row__title">Estado</h2>
                  <p class="ptx-desc">Tu suscripción actual.</p>
                </div>
                <div class="ptx-row__controls ptx-row__controls--center">
                  <span class={["pt-pill", @entitled && "pt-pill--ok"]}>
                    {status_label(@subscription)}
                  </span>
                </div>
              </div>

              <div :if={date = period_date(@subscription)} id="billing-period" class="ptx-row">
                <div class="ptx-row__meta">
                  <h2 class="ptx-row__title">{period_label(@subscription)}</h2>
                </div>
                <div class="ptx-row__controls ptx-row__controls--center">
                  <p class="ptx-value">{date}</p>
                </div>
              </div>

              <div :if={@subscription.paddle_customer_id} class="ptx-row">
                <div class="ptx-row__meta">
                  <h2 class="ptx-row__title">Medio de pago y facturas</h2>
                  <p class="ptx-desc">Se gestionan en el portal seguro de Paddle.</p>
                </div>
                <div class="ptx-row__controls ptx-row__controls--center">
                  <button
                    id="billing-portal"
                    type="button"
                    phx-click="open_portal"
                    class="ptx-button ptx-button--ghost"
                  >
                    Gestionar pago y facturas
                  </button>
                </div>
              </div>
            </div>
        <% end %>
      </section>

      <section
        :if={@billing_enabled and not (@processing and not @entitled) and not @entitled}
        id="billing-plans"
        class="ptx-panel"
        style="margin-top: var(--spacing-lg);"
        phx-hook="PaddleCheckout"
        data-config={Jason.encode!(@checkout)}
      >
        <div class="ptx-panel__head">
          <div>
            <h2 class="ptx-title">Elegí un plan</h2>
            <p class="ptx-desc">
              Para usar el espacio clínico necesitás una suscripción activa. Tus pacientes y tu
              historial se conservan.
            </p>
          </div>
        </div>
        <div class="billing-plans">
          <article
            :for={price_id <- @checkout.price_ids}
            id={"plan-#{price_id}"}
            class="ptx-plan"
            data-price-id={price_id}
          >
            <h3 class="ptx-row__title" data-price-name>Plan</h3>
            <p class="ptx-plan__price" data-price-total>—</p>
            <p class="ptx-desc" data-price-cycle></p>
            <button type="button" class="ptx-button" data-checkout={price_id}>
              Suscribirme
            </button>
          </article>
        </div>
      </section>
    </div>
    """
  end

  @doc "Spanish label for a subscription status (also shown in /settings)."
  def status_label(%{status: "trialing"}), do: "Período de prueba"

  def status_label(%{status: "active", cancel_at_period_end: true}),
    do: "Activa (se cancela al final del período)"

  def status_label(%{status: "active"}), do: "Activa"
  def status_label(%{status: "past_due"}), do: "Pago pendiente"
  def status_label(%{status: "paused"}), do: "Pausada"
  def status_label(%{status: "canceled"}), do: "Cancelada"
  def status_label(_), do: "Sin suscripción"

  defp period_label(%{status: "canceled"}), do: "Acceso hasta"
  defp period_label(%{cancel_at_period_end: true}), do: "Acceso hasta"
  defp period_label(_), do: "Próximo cobro"

  defp period_date(%{current_period_ends_at: %DateTime{} = ends_at}),
    do: Calendar.strftime(ends_at, "%d/%m/%Y")

  defp period_date(_), do: nil
end
