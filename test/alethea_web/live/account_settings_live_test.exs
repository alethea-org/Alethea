defmodule AletheaWeb.AccountSettingsLiveTest do
  @moduledoc """
  The professional's own Configuración page (`/settings`): account data,
  the crisis containment message, the default timezone and the plan.
  It replaces the "Configuración de tu bot" block that sat under the
  dashboard (patient-tabs L16).
  """
  use AletheaWeb.ConnCase, async: false

  import Alethea.RagFixtures
  import Phoenix.LiveViewTest

  alias Alethea.Accounts

  setup %{conn: conn} do
    professional = create_professional!()

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:professional_id, professional.id)

    %{conn: conn, professional: professional}
  end

  test "is linked from the sidebar as Configuración", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, ~s(a[href="/settings"]), "Configuración")
  end

  test "shows the account rows with the email read-only", %{
    conn: conn,
    professional: professional
  } do
    {:ok, view, _html} = live(conn, ~p"/settings")

    for id <-
          ~w(account-name-form account-email crisis-message-form professional-timezone-form account-plan) do
      assert has_element?(view, "##{id}")
    end

    assert has_element?(view, "#account-email", professional.email)
    refute has_element?(view, "#account-email input")
    assert has_element?(view, ~s(#account-plan a[href="/billing"]))
  end

  test "renames the professional", %{conn: conn, professional: professional} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view
    |> form("#account-name-form", professional: %{full_name: "  Laura Méndez  "})
    |> render_submit()

    assert render(view) =~ "Nombre actualizado."
    assert Accounts.get_professional!(professional.id).full_name == "Laura Méndez"
  end

  test "refuses a blank name", %{conn: conn, professional: professional} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view |> form("#account-name-form", professional: %{full_name: "   "}) |> render_submit()

    assert Accounts.get_professional!(professional.id).full_name == professional.full_name
  end

  test "saves the crisis containment message and shows it back", %{
    conn: conn,
    professional: professional
  } do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view
    |> form("#crisis-message-form", professional: %{crisis_message: "Estoy acá, no estás solo."})
    |> render_submit()

    assert render(view) =~ "Mensaje de contención actualizado."
    assert has_element?(view, "#crisis-message-form textarea", "Estoy acá, no estás solo.")

    assert Accounts.get_professional!(professional.id).crisis_message ==
             "Estoy acá, no estás solo."
  end

  test "saves a valid default timezone", %{conn: conn, professional: professional} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view
    |> form("#professional-timezone-form",
      professional: %{timezone: "America/Argentina/Buenos_Aires"}
    )
    |> render_submit()

    assert render(view) =~ "Zona horaria actualizada."

    assert Accounts.get_professional!(professional.id).timezone ==
             "America/Argentina/Buenos_Aires"
  end

  test "rejects an invalid timezone and keeps the saved one", %{
    conn: conn,
    professional: professional
  } do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view
    |> form("#professional-timezone-form", professional: %{timezone: "Invalid/Zone"})
    |> render_submit()

    assert render(view) =~ "Zona horaria inválida."
    assert Accounts.get_professional!(professional.id).timezone == "Etc/UTC"
  end

  test "the dashboard no longer carries the bot settings", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/dashboard")

    refute has_element?(view, "#bot-settings")
    refute has_element?(view, "#welcome-message-form")
    refute html =~ "Configuración de tu bot"
  end
end
