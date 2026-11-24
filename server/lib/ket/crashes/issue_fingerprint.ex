defmodule Ket.Crashes.IssueFingerprint do
  @moduledoc """
  The merge map (`issue_fingerprints`, 06 §2.6 step 6): a fingerprint (hex) of `env_id` routed to an issue other
  than the one it derives, written only by `issues.merge`.
  """
  use Ecto.Schema

  @primary_key false

  schema "issue_fingerprints" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :fingerprint, :string, primary_key: true
    field :issue_id, Ket.ID.Type, prefix: "iss"
    field :inserted_at, :utc_datetime_usec
  end
end
