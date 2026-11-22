defmodule Ket.Keys.Key do
  @moduledoc false
  use Ket.ID.Schema, prefix: "key"

  @kinds [:pk, :sk, :vk, :pat, :sat, :mcp, :mcr, :agt]
  @env_kinds [:pk, :sk, :vk]
  # kinds acting for a member, and the longest lifetime (seconds) of the kinds that must expire (01 4.3)
  @member_kinds [:pat, :mcp, :mcr, :agt]
  @max_ttl %{pat: 365 * 86_400, mcp: 3_600, mcr: 30 * 86_400, agt: 7_200}

  @derive {Inspect, except: [:token_hash, :display_prefix]}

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
    # R-19 surfaces the key may be used on (01 §4.3); `pk`/`vk` ignore it
    field :surfaces, Ket.Types.JSON, default: ["rest", "mcp", "git"]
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
      :surfaces,
      :expires_at,
      :created_by
    ])
    |> validate_required([:org_id, :kind, :name])
    |> validate_env()
    |> validate_surfaces()
    |> validate_member()
    |> validate_expiry()
    |> foreign_key_constraint(:org_id)
    |> foreign_key_constraint(:env_id)
  end

  defp validate_env(cs) do
    if get_field(cs, :kind) in @env_kinds and is_nil(get_field(cs, :env_id)),
      do: add_error(cs, :env_id, "is required for this kind"),
      else: cs
  end

  @surfaces ["rest", "mcp", "git"]

  defp validate_surfaces(cs) do
    case get_field(cs, :surfaces) do
      list when is_list(list) and list != [] ->
        if Enum.all?(list, &(&1 in @surfaces)),
          do: cs,
          else: add_error(cs, :surfaces, "must be a subset of rest, mcp, git")

      _ ->
        add_error(cs, :surfaces, "must be a non-empty list")
    end
  end

  defp validate_member(cs) do
    if get_field(cs, :kind) in @member_kinds and is_nil(get_field(cs, :member_id)),
      do: add_error(cs, :member_id, "is required for this kind"),
      else: cs
  end

  defp validate_expiry(cs) do
    case @max_ttl[get_field(cs, :kind)] do
      nil -> cs
      ttl -> check_expiry(cs, get_field(cs, :expires_at), ttl, DateTime.utc_now())
    end
  end

  defp check_expiry(cs, nil, _, _), do: add_error(cs, :expires_at, "is required for this kind")

  defp check_expiry(cs, at, ttl, now) do
    cond do
      DateTime.compare(at, now) != :gt -> add_error(cs, :expires_at, "must be in the future")
      DateTime.diff(at, now) > ttl -> add_error(cs, :expires_at, "is too far in the future")
      true -> cs
    end
  end
end
