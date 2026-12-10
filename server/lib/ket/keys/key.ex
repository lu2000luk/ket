defmodule Ket.Keys.Key do
  @moduledoc false
  use Ket.ID.Schema, prefix: "key"

  alias Ket.Keys.Grants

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
    # R-19 grant list (01 §4.5, `Ket.Keys.Grants`); nil = legacy `scopes`
    field :grants, Ket.Types.JSON
    # R-19 CIDR allowlist, empty = any
    field :ip_allow, Ket.Types.JSON, default: []

    # R-19 surfaces the key may be used on (01 §4.3; `sdk` = the edge endpoints, Milestone B); `pk`/`vk` ignore it
    field :surfaces, Ket.Types.JSON, default: ["rest", "mcp", "git", "sdk", "obs"]
    field :family_id, Ket.ID.Type, prefix: "key"
    field :rotated_from, Ket.ID.Type, prefix: "key"
    # an OAuth access token's grant family (07 §4.10, `Ket.OAuth`)
    field :oauth_grant_id, Ket.ID.Type, prefix: "aut"
    field :description, :string
    field :expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :last_used_ip, :string
    # 08 §3.2: the newest call of a deprecated Op over this key (written by the 60 s usage flush)
    field :last_deprecated_call_at, :utc_datetime_usec
    field :last_deprecated_op, :string
    field :revoked_at, :utc_datetime_usec
    field :created_by, Ket.ID.Type, prefix: "mem"
    field :updated_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end

  def kinds, do: @kinds

  # kinds that carry R-19 restrictions (grants, ip_allow, surfaces); the others ignore them
  @restricted_kinds [:pat, :sat, :sk]
  def restricted_kinds, do: @restricted_kinds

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
      :grants,
      :ip_allow,
      :surfaces,
      :description,
      :expires_at,
      :created_by,
      :family_id,
      :rotated_from,
      :oauth_grant_id
    ])
    |> validate_required([:org_id, :kind, :name])
    |> validate_length(:name, max: 200)
    |> validate_length(:description, max: 2000)
    |> validate_env()
    |> validate_grants()
    |> validate_ip_allow()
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

  @doc "Changes the R-19 restrictions and labels of a stored key (`keys.update`, `keys.rotate`)."
  def update_changeset(key, attrs) do
    key
    |> cast(attrs, [:name, :description, :grants, :ip_allow, :surfaces, :expires_at])
    |> validate_required([:name])
    |> validate_length(:name, max: 200)
    |> validate_length(:description, max: 2000)
    |> validate_grants()
    |> validate_ip_allow()
    |> validate_surfaces()
    |> put_change(:updated_at, DateTime.utc_now())
  end

  # grants only on the restricted kinds; a `sat` has no authority without them (01 §4.5)
  defp validate_grants(cs) do
    kind = get_field(cs, :kind)

    case get_field(cs, :grants) do
      nil when kind == :sat ->
        add_error(cs, :grants, "is required for a service account token")

      nil ->
        cs

      # an OAuth token's project/env restriction (07 §4.10) is a grant list too
      grants when kind in @restricted_kinds or kind == :mcp ->
        case Grants.validate(grants) do
          {:ok, normalized} -> put_change(cs, :grants, normalized)
          {:error, msg} -> add_error(cs, :grants, msg)
        end

      _ ->
        add_error(cs, :grants, "are not supported for this kind")
    end
  end

  defp validate_ip_allow(cs) do
    case Grants.validate_cidrs(get_field(cs, :ip_allow)) do
      {:ok, list} -> put_change(cs, :ip_allow, list)
      {:error, msg} -> add_error(cs, :ip_allow, msg)
    end
  end

  @surfaces ["rest", "mcp", "git", "sdk", "obs"]

  defp validate_surfaces(cs) do
    case get_field(cs, :surfaces) do
      list when is_list(list) and list != [] ->
        if Enum.all?(list, &(&1 in @surfaces)),
          do: cs,
          else: add_error(cs, :surfaces, "must be a subset of rest, mcp, git, sdk, obs")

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
