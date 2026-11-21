defmodule Ket.Flags.Revision do
  @moduledoc """
  Immutable flag revision (`flag_revisions`, 05 §2.1): full state JSON; `env_id` nil = definition.

  The id is an internal UUIDv7 with no public prefix (05 §2.1: a revision is exposed as flag + env + `version`).
  The column always held the raw 16 bytes, so rows written while this schema used the `rev_` prefix (which the
  01 §4.2 registry assigns to revenue sources) load unchanged: no data migration.
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "flag_revisions" do
    field :flag_id, Ket.ID.Type, prefix: "flg"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :version, :integer
    field :state, Ket.Types.JSON
    field :actor_kind, :string
    field :actor_id, :string
    field :comment, :string
    timestamps(updated_at: false)
  end

  @doc "A new revision id (UUIDv7, canonical string form)."
  def new_id, do: Ecto.UUID.load!(Ket.ID.uuid7())
end
