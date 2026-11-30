defmodule Alethea.Triggers.TriggerFiring do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "trigger_firings" do
    field :status, :string, default: "fired"
    field :fired_at, :utc_datetime
    field :scheduled_at, :utc_datetime
    # The (trigger_id, scheduled_at) uniqueness only applies to "active"
    # (scheduled) firings; reactive firings are unique per message instead.
    field :kind, :string, default: "active"
    # Plaintext of the message this firing delivered, filled only by the
    # history listing after decrypting it with the patient's key. Never
    # persisted; nil for skipped firings, which sent nothing.
    field :sent_text, :string, virtual: true, redact: true

    belongs_to :trigger, Alethea.Triggers.Trigger
    belongs_to :message, Alethea.Clinical.Message

    timestamps(type: :utc_datetime)
  end

  @valid_statuses ["fired", "skipped", "not_delivered"]

  def changeset(firing, attrs) do
    firing
    |> cast(attrs, [:trigger_id, :message_id, :status, :fired_at, :scheduled_at, :kind])
    |> default_scheduled_at()
    |> validate_required([:trigger_id, :status, :fired_at, :scheduled_at])
    |> validate_inclusion(:status, @valid_statuses)
    |> validate_inclusion(:kind, ["active", "reactive"])
    |> validate_message_by_status()
    |> check_constraint(:message_id,
      name: :trigger_firings_status_message_check,
      message:
        "must be present for fired or not_delivered triggers and absent for skipped triggers"
    )
    |> unique_constraint([:trigger_id, :scheduled_at],
      name: :trigger_firings_trigger_id_scheduled_at_index
    )
    |> unique_constraint([:trigger_id, :message_id],
      name: :trigger_firings_trigger_id_message_id_index
    )
  end

  defp validate_message_by_status(changeset) do
    status = get_field(changeset, :status)
    message_id = get_field(changeset, :message_id)

    case status do
      s when s in ["fired", "not_delivered"] ->
        if is_nil(message_id) do
          add_error(changeset, :message_id, "can't be blank")
        else
          changeset
        end

      "skipped" ->
        if not is_nil(message_id) do
          add_error(changeset, :message_id, "must be absent for skipped firings")
        else
          changeset
        end

      _ ->
        changeset
    end
  end

  defp default_scheduled_at(changeset) do
    case get_field(changeset, :scheduled_at) do
      nil ->
        case get_field(changeset, :fired_at) do
          nil -> changeset
          fired_at -> put_change(changeset, :scheduled_at, fired_at)
        end

      _ ->
        changeset
    end
  end
end
