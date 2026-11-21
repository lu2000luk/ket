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
    field :op, :string
    field :resource_type, :string
    field :resource_id, :string
    field :changes, Ket.Types.JSON, default: %{}
    field :request_id, :string
    field :ip, :string
    field :user_agent, :string
    timestamps(updated_at: false)
  end
end
