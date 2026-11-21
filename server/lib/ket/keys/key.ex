defmodule Ket.Keys.Key do
  @moduledoc false
  use Ket.ID.Schema, prefix: "key"

  @kinds [:pk, :sk, :vk, :pat, :sat, :mcp, :agt]
  @env_kinds [:pk, :sk, :vk]

  schema "api_keys" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :client_id, Ket.ID.Type, prefix: "cli"
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :kind, Ecto.Enum, values: @kinds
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

  def kinds, do: @kinds

  def changeset(key, attrs) do
    key
    |> cast(attrs, [
      :org_id,
      :env_id,
      :client_id,
      :member_id,
      :kind,
      :name,
      :scopes,
      :expires_at,
      :created_by
    ])
    |> validate_required([:org_id, :kind, :name])
    |> validate_env()
    |> foreign_key_constraint(:org_id)
    |> foreign_key_constraint(:env_id)
  end

  defp validate_env(cs) do
    if get_field(cs, :kind) in @env_kinds and is_nil(get_field(cs, :env_id)),
      do: add_error(cs, :env_id, "is required for this kind"),
      else: cs
  end
end
