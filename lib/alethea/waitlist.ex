defmodule Alethea.Waitlist do
  @moduledoc """
  Launch waitlist collected from the public landing page.
  """
  import Ecto.Query, only: [from: 2]

  alias Alethea.Repo
  alias Alethea.Waitlist.Entry

  @doc "A blank changeset for the landing form."
  def change_entry(attrs \\ %{}), do: Entry.changeset(%Entry{}, attrs)

  @doc """
  Adds someone to the waitlist.

  Returns `:ok` for a new entry and `:already_joined` when the email is
  already on the list. The stored entry is left unchanged, and callers show
  the same confirmation for both, so the form never reveals who is on it.
  """
  def join(attrs) do
    changeset = change_entry(attrs)

    if changeset.valid? do
      # `insert_all` reports how many rows it wrote, which tells a new entry
      # apart from a skipped duplicate (the id is generated client-side, so
      # `insert/2` returns a full struct either way).
      entry = Ecto.Changeset.apply_changes(changeset)
      now = DateTime.utc_now(:second)

      row = %{
        id: Ecto.UUID.generate(),
        name: entry.name,
        email: entry.email,
        inserted_at: now,
        updated_at: now
      }

      case Repo.insert_all(Entry, [row], on_conflict: :nothing, conflict_target: :email) do
        {1, _} -> :ok
        {0, _} -> :already_joined
      end
    else
      {:error, %{changeset | action: :insert}}
    end
  end

  @doc "Every signup, newest first."
  def list_entries do
    Repo.all(from(e in Entry, order_by: [desc: e.inserted_at, desc: e.id]))
  end
end
