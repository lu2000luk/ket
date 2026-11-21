defmodule Ket.Flags.Revision do
  @moduledoc "Immutable flag revision (`flag_revisions`, 05 §2.1): full state JSON; `env_id` nil = definition."
  use Ket.ID.Schema, prefix: "rev"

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
end
