defmodule Ket.Cloudflare.BoundKey do
  @moduledoc """
  The `ket_sk_` keys of Cloudflare deliveries (28 §6.1): each works only on the ingest path of the row it is bound to
  (`Ket.Keys.authenticate_bound/2`). Shared by OTLP destinations (`cloudflare_destination`, `cfd_`) and Logpush jobs
  (`cloudflare_logpush`, `cfj_`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Cloudflare, Error, Keys, Repo}
  alias Ket.Proxy.{CIDR, Parse, Ranges}

  @doc """
  With `KET_CLOUDFLARE_RESTRICT_IPS` a bound key works only from Cloudflare's published addresses (28 §19 idea 11).
  Off by default: Cloudflare does not say from which addresses it exports.
  """
  @spec from_cloudflare(String.t() | nil) :: :ok | {:error, Error.t()}
  def from_cloudflare(ip) do
    if Cloudflare.setting(:cloudflare_restrict_ips) and not cloudflare?(ip),
      do:
        {:error,
         Error.new(
           :forbidden,
           "This key works only from Cloudflare's addresses (KET_CLOUDFLARE_RESTRICT_IPS), and the request came from " <>
             "#{ip || "an unknown address"}. If Cloudflare sent it, turn that setting off. Behind a proxy of your " <>
             "own, set KET_TRUSTED_PROXIES so that Ket sees the sender.",
           %{reason: "not_cloudflare"}
         )},
      else: :ok
  end

  defp cloudflare?(ip) do
    case Parse.addr(ip) do
      {:ok, ip} -> "cloudflare" |> Ranges.list() |> CIDR.compile() |> CIDR.member?(ip)
      :error -> false
    end
  end

  @doc "Issues a key for row `id`; `family_id` continues the rotation family of an older one. `{:ok, token, key}`."
  @spec issue(String.t(), String.t(), String.t(), map(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t(), Keys.Key.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def issue(kind, id, name, target, created_by, family_id \\ nil) do
    %{
      kind: :sk,
      org_id: target.org_id,
      env_id: target.env_id,
      name: "Cloudflare: #{name}",
      surfaces: ["sdk"],
      binding: %{"kind" => kind, "id" => id},
      created_by: created_by,
      family_id: family_id
    }
    |> Keys.issue()
    |> alive()
  end

  @doc """
  The next key of row `id` whose key is `key_id`: the old token works `grace_s` more seconds; one that was revoked or
  has expired is replaced at once. `{:ok, token, key}`.
  """
  @spec rotate(
          String.t(),
          %{:id => String.t(), :name => String.t(), :key_id => String.t(), optional(any) => any},
          map(),
          non_neg_integer(),
          String.t() | nil
        ) :: {:ok, String.t(), Keys.Key.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def rotate(kind, row, target, grace_s, created_by) do
    old = Keys.get(target.org_id, row.key_id)

    if live?(old),
      do: old |> Keys.rotate(grace_s, created_by) |> alive(),
      else: issue(kind, row.id, row.name, target, created_by, family(old))
  end

  @doc "The rotation family of a key row (nil: none)."
  @spec family(Keys.Key.t() | nil) :: String.t() | nil
  def family(key), do: key && (key.family_id || key.id)

  defp alive({:error, :not_live}),
    do: {:error, Error.new(:not_found, "the environment is deleted")}

  defp alive(result), do: result

  @doc "Revokes every key of the family of `key_id` on every node, those in their grace included."
  @spec revoke(String.t(), String.t()) :: :ok
  def revoke(org_id, key_id) do
    if key = Keys.get(org_id, key_id),
      do: key |> Keys.family_ids() |> Enum.each(&Keys.revoke/1)

    :ok
  end

  @doc "The key rows of `rows` (which have a `key_id`) by id."
  @spec by_id([map()]) :: %{String.t() => Keys.Key.t()}
  def by_id(rows) do
    ids = Enum.map(rows, & &1.key_id)
    Repo.all(from(k in Keys.Key, where: k.id in ^ids)) |> Map.new(&{&1.id, &1})
  end

  @doc "Whether a key row still authenticates."
  @spec live?(Keys.Key.t() | nil) :: boolean()
  def live?(nil), do: false

  def live?(key),
    do:
      is_nil(key.revoked_at) and
        (is_nil(key.expires_at) or DateTime.compare(key.expires_at, DateTime.utc_now()) == :gt)
end
