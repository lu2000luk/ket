defmodule Ket.Keys.Key do
  @moduledoc false
  use Ket.ID.Schema, prefix: "key"

  schema "api_keys" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :client_id, Ket.ID.Type, prefix: "cli"
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :kind, Ecto.Enum, values: [:pk, :sk, :vk, :pat, :sat, :mcp, :agt]
    field :name, :string
    field :display_prefix, :string
    field :token_hash, :binary

    # list of scopes, ["all"] = unrestricted (01 4.6 has the JSON string "all", which Ket.Types.JSON cannot carry)
    field :scopes, Ket.Types.JSON, default: ["all"]
    field :expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :created_by, Ket.ID.Type, prefix: "mem"
    timestamps(updated_at: false)
  end
end
