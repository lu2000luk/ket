defmodule Ket.Audit.Entry do
  @moduledoc false
  use Ket.ID.Schema, prefix: "aud"

  schema "audit_entries" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :actor_kind, :string
    field :actor_id, :string
    field :on_behalf_of, :string
    # R-19: the authenticating api_keys row and the surface it came over (01 §4.6)
    field :key_id, Ket.ID.Type, prefix: "key"
    field :via, :string
    field :op, :string
    field :resource_type, :string
    field :resource_id, :string
    field :changes, Ket.Types.JSON, default: %{}
    field :request_id, :string
    field :ip, :string
    field :user_agent, :string
    timestamps(updated_at: false)
  end

  @required [:org_id, :actor_kind, :actor_id, :op, :resource_type]

  def changeset(entry, attrs) do
    entry
    |> cast(
      attrs,
      @required ++
        [:project_id, :env_id, :on_behalf_of, :resource_id, :changes] ++
        [:request_id, :ip, :user_agent, :key_id, :via]
    )
    |> validate_required(@required)
  end
end
