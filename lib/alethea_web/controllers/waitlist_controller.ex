defmodule AletheaWeb.WaitlistController do
  @moduledoc """
  Waitlist sign-up from the public landing (`POST /waitlist`).

  `website` is a honeypot: people never see it, bots fill it. A filled
  honeypot gets the same success response and nothing is stored.

  A new sign-up also sets the `:waitlist_tracked` flash, which makes the
  landing push the `lista_espera_enviada` analytics event once. Failed
  validation, honeypot hits and emails already on the list never push it.
  """
  use AletheaWeb, :controller

  alias Alethea.Waitlist

  @joined "¡Listo! Te avisamos por email cuando Alethea esté disponible."

  def create(conn, %{"waitlist" => %{"website" => trap}}) when trap != "" do
    joined(conn, false)
  end

  def create(conn, %{"waitlist" => params}) do
    case Waitlist.join(Map.take(params, ["name", "email"])) do
      :ok ->
        joined(conn, true)

      :already_joined ->
        joined(conn, false)

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> put_view(AletheaWeb.PageHTML)
        |> render(:home,
          waitlist_form: Phoenix.Component.to_form(changeset, as: :waitlist),
          show_login?: not Alethea.Accounts.AdmissionPolicy.restricted?()
        )
    end
  end

  def create(conn, _params), do: redirect(conn, to: ~p"/#lista-de-espera")

  defp joined(conn, tracked?) do
    conn
    |> put_flash(:waitlist, @joined)
    |> then(&if(tracked?, do: put_flash(&1, :waitlist_tracked, "true"), else: &1))
    |> redirect(to: ~p"/#lista-de-espera")
  end
end
