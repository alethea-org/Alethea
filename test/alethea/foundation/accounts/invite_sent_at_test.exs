defmodule Alethea.Foundation.Accounts.InviteSentAtTest do
  @moduledoc """
  `latest_invites_sent_at/2` — when each legacy patient was last invited to
  Telegram (odd/tasks/app-redesign.md S3 S6), read from the auth codes the
  invite minted.
  """
  use Alethea.DataCase, async: true

  import Alethea.FoundationTestHelper

  alias Alethea.Foundation.Accounts
  alias Alethea.Foundation.Accounts.PatientAuthCode

  setup do
    legacy_pro = legacy_professional_fixture()
    foundation_pro = professional_fixture(%{email: legacy_pro.email})

    %{
      legacy_pro: legacy_pro,
      foundation_pro: foundation_pro,
      invited: legacy_patient_fixture(legacy_pro),
      never_invited: legacy_patient_fixture(legacy_pro)
    }
  end

  test "returns the newest invite time per invited legacy patient", %{
    foundation_pro: foundation_pro,
    invited: invited,
    never_invited: never_invited
  } do
    {:ok, %{foundation_patient: fp}} =
      Accounts.invite_patient_to_telegram(invited.id, foundation_pro)

    {:ok, _again} = Accounts.invite_patient_to_telegram(invited.id, foundation_pro)

    newest =
      Repo.all(from(c in PatientAuthCode, where: c.patient_id == ^fp.id, select: c.inserted_at))
      |> Enum.max(DateTime)

    assert Accounts.latest_invites_sent_at([invited.id, never_invited.id], foundation_pro) ==
             %{invited.id => newest}
  end

  test "ignores invites minted under another professional", %{
    foundation_pro: foundation_pro,
    invited: invited
  } do
    {:ok, _invite} = Accounts.invite_patient_to_telegram(invited.id, foundation_pro)
    stranger = professional_fixture()

    assert Accounts.latest_invites_sent_at([invited.id], stranger) == %{}
  end

  test "an empty id list reads nothing", %{foundation_pro: foundation_pro} do
    assert Accounts.latest_invites_sent_at([], foundation_pro) == %{}
  end
end
