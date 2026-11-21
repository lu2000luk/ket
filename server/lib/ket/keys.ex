defmodule Ket.Keys do
  @moduledoc """
  API keys and tokens (01 §4.3): `ket_<kind>_<30 random base62><6 base62 CRC32 of the preceding part>`,
  stored as `SHA-256(token)` plus the first 12 characters. The plaintext is returned once by `issue/1`.

  `authenticate/1` is an ETS read (`Ket.Keys.Cache`), never a DB call. A key unknown to this node is
  rejected: there is no DB fallback (deviation from 01 §4.3), so every node must hear about new keys.
  The snapshot is loaded at boot; `issue/1`, `revoke/1` and `evict/2` update the local table and broadcast
  to every node on `keys:all` (01 §7.2). Deviation: one topic, not `keys:<hash8>`, since a node would
  need a subscription per key to hear those. Not covered yet: anti-entropy after a netsplit.
  """
  use Boundary, deps: [Ket.Actor, Ket.ID, Ket.Repo, Ket.Types.JSON], exports: [Cache]

  import Ecto.Query

  alias Ket.Keys.{Cache, Key}
  alias Ket.Repo

  @doc """
  Creates a key and returns its plaintext (shown once). Needs `:kind`, `:org_id`, `:name`; `:env_id` for
  `pk`/`sk`/`vk`. Optional `:scopes`, `:expires_at`, `:member_id`, `:client_id`, `:created_by`.
  """
  @spec issue(map()) :: {:ok, String.t(), Key.t()} | {:error, Ecto.Changeset.t() | :not_live}
  def issue(attrs) do
    changeset = Key.changeset(%Key{}, attrs)

    with {:ok, kind} <- Ecto.Changeset.fetch_change(changeset, :kind) |> or_error(changeset) do
      token = generate(kind)

      changeset =
        Ecto.Changeset.change(changeset,
          token_hash: hash(token),
          display_prefix: binary_part(token, 0, 12)
        )

      with {:ok, key} <- Repo.insert(changeset),
           [row] <- load(key.id) do
        broadcast({:put, row})
        {:ok, token, key}
      else
        # the org, environment or project is deleted: not a usable key
        [] -> {:error, :not_live}
        error -> error
      end
    end
  end

  defp or_error({:ok, v}, _), do: {:ok, v}
  defp or_error(:error, changeset), do: {:error, %{changeset | action: :insert}}

  @doc "ETS-only authentication: the actor, or `:error` for anything unusable (unknown, revoked, expired, malformed)."
  @spec authenticate(term()) :: {:ok, Ket.Actor.t()} | :error
  def authenticate(token) when is_binary(token) do
    with true <- valid_format?(token),
         digest = hash(token),
         {:ok, actor, key_id, expires_at} <- Cache.fetch(digest),
         false <- expired?(expires_at) do
      Cache.touch(key_id)
      {:ok, actor}
    else
      _ -> :error
    end
  end

  def authenticate(_), do: :error

  defp expired?(nil), do: false
  defp expired?(us), do: us <= System.os_time(:microsecond)

  @doc "Revokes a key on every node."
  @spec revoke(String.t()) :: :ok | {:error, :not_found}
  def revoke(key_id) do
    with {:ok, id} <- Ecto.Type.cast(Key.__schema__(:type, :id), key_id),
         {1, [hash]} <-
           Repo.update_all(
             from(k in Key, where: k.id == ^id and is_nil(k.revoked_at), select: k.token_hash),
             set: [revoked_at: DateTime.utc_now()]
           ) do
      broadcast({:revoke, hash})
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Drops every key of a deleted org, project or environment from every node's table."
  @spec evict(:org | :project | :env, String.t()) :: :ok
  def evict(scope, id) when scope in [:org, :project, :env] do
    broadcast({:evict, scope, id})
  end

  @doc false
  # Live keys with the ids the cache needs: keys of a revoked key, a deleted org, environment or project are left out.
  def load(key_id \\ nil) do
    base =
      from k in Key,
        join: o in "orgs",
        on: o.id == k.org_id,
        left_join: e in "environments",
        on: e.id == k.env_id,
        left_join: p in "projects",
        on: p.id == e.project_id,
        where:
          is_nil(k.revoked_at) and is_nil(o.deleted_at) and
            (is_nil(k.env_id) or (is_nil(e.deleted_at) and is_nil(p.deleted_at))),
        select: {k, p.id}

    # the snapshot leaves out expired keys; `issue/1` loads its own key by id
    query =
      if key_id,
        do: from([k] in base, where: k.id == ^key_id),
        else: from([k] in base, where: is_nil(k.expires_at) or k.expires_at > ^DateTime.utc_now())

    for {key, project_id} <- Repo.all(query),
        do: Cache.row(key, project_id && Ket.ID.encode("prj", project_id))
  end

  @doc false
  def hash(token), do: :crypto.hash(:sha256, token)

  @doc false
  # after the outermost transaction commits (none: now), so no node applies, or a reload undoes, uncommitted state;
  # applied locally first so the caller reads its own write
  def broadcast(msg) do
    Repo.after_commit(fn ->
      Cache.apply_change(msg)
      Phoenix.PubSub.broadcast(Ket.PubSub, Cache.topic(), msg)
    end)
  end

  @alphabet "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  @kinds Enum.map(Key.kinds(), &Atom.to_string/1)

  defp generate(kind) do
    body = "ket_#{kind}_" <> random_base62(30)
    body <> checksum(body)
  end

  # rejection sampling: bytes >= 248 would bias the first 8 characters
  defp random_base62(n) do
    s =
      for <<b <- :crypto.strong_rand_bytes(n * 2)>>, b < 248,
        into: "",
        do: <<:binary.at(@alphabet, rem(b, 62))>>

    if byte_size(s) >= n, do: binary_part(s, 0, n), else: random_base62(n)
  end

  # 6 base62 characters of the CRC32 (62^6 > 2^32)
  defp checksum(body), do: body |> :erlang.crc32() |> base62(6, "")

  defp base62(_, 0, acc), do: acc

  defp base62(n, left, acc),
    do: base62(div(n, 62), left - 1, <<:binary.at(@alphabet, rem(n, 62)), acc::binary>>)

  # offline typo check (01 §4.3): rejects before any lookup
  defp valid_format?("ket_" <> rest) do
    with [kind, tail] when byte_size(tail) == 36 <- String.split(rest, "_", parts: 2),
         true <- kind in @kinds do
      {body, sum} = String.split_at("ket_#{kind}_" <> tail, -6)
      checksum(body) == sum
    else
      _ -> false
    end
  end

  defp valid_format?(_), do: false
end
