defmodule Ket.Keys do
  @moduledoc """
  API keys and tokens (01 §4.3): `ket_<kind>_<30 random base62><6 base62 CRC32 of the preceding part>`,
  stored as `SHA-256(token)` plus the first 12 characters. The plaintext is returned once by `issue/1`.

  `authenticate/1` is an ETS read (`Ket.Keys.Cache`), never a DB call. A key unknown to this node is
  rejected: there is no DB fallback (deviation from 01 §4.3), so every node must hear about new keys.
  The snapshot is loaded at boot; `issue/1`, `revoke/1` and `evict/2` update the local table and broadcast
  to every node on `keys:all` (01 §7.2) after the outermost transaction commits. Deviation: one topic, not
  `keys:<hash8>`, since a node would need a subscription per key to hear those. Anti-entropy: `Ket.Keys.Cache`
  re-checks the DB every 10 s (01 §5.5) and reloads in full every ~5 min and after a node reconnects.
  """
  use Boundary, deps: [Ket.Actor, Ket.ID, Ket.Repo, Ket.Types.JSON], exports: [Cache]

  import Ecto.Query

  alias Ket.Keys.{Cache, Key}
  alias Ket.Repo

  @doc """
  Creates a key and returns its plaintext (shown once). Needs `:kind`, `:org_id`, `:name`; `:env_id` for
  `pk`/`sk`/`vk`; `:member_id` for `pat`/`mcp`/`mcr`/`agt`, which also need `:expires_at` within their lifetime
  (`pat` 1 y, `mcp` 1 h, `mcr` 30 d, `agt` 2 h). Optional `:scopes`, `:client_id`, `:created_by`. The
  environment, member and client must belong to `:org_id`. `mcr` rows are stored but never authenticate (01 4.3).
  """
  @spec issue(map()) :: {:ok, String.t(), Key.t()} | {:error, Ecto.Changeset.t() | :not_live}
  def issue(attrs) do
    changeset = Key.changeset(%Key{}, attrs)

    if changeset.valid? do
      kind = Ecto.Changeset.get_field(changeset, :kind)
      token = generate(kind)

      insert =
        Ecto.Changeset.change(changeset,
          token_hash: hash(token),
          display_prefix: binary_part(token, 0, 12)
        )

      insert |> insert_tx() |> publish(token)
    else
      {:error, %{changeset | action: :insert}}
    end
  end

  defp insert_tx(insert) do
    case Repo.transact_write(fn -> insert_live(insert) end) do
      {:error, %Ecto.Changeset{} = cs} ->
        # the hash and prefix must not leave with a failed changeset
        {:error, %{cs | changes: Map.drop(cs.changes, [:token_hash, :display_prefix])}}

      result ->
        result
    end
  end

  defp publish({:ok, {key, row}}, token) do
    # broadcast/1 applies it locally too, after the outermost commit
    if row, do: broadcast({:put, row})

    {:ok, token, key}
  end

  defp publish(error, _token), do: error

  # one transaction: insert, same-org check, liveness. A rollback leaves no row behind.
  defp insert_live(changeset) do
    with {:ok, key} <- Repo.insert(changeset),
         :ok <- same_org(key, changeset),
         {:ok, row} <- live_row(key) do
      {:ok, {key, row}}
    else
      {:error, _} = error -> error
    end
  end

  defp same_org(key, changeset) do
    checks = [
      env_id:
        from(k in Key,
          join: e in "environments",
          on: e.id == k.env_id,
          join: p in "projects",
          on: p.id == e.project_id,
          where: p.org_id == k.org_id
        ),
      client_id:
        from(k in Key,
          join: c in "clients",
          on: c.id == k.client_id,
          join: p in "projects",
          on: p.id == c.project_id,
          where: p.org_id == k.org_id
        ),
      member_id:
        from(k in Key,
          join: m in "memberships",
          on: m.member_id == k.member_id and m.org_id == k.org_id
        )
    ]

    bad =
      for {field, q} <- checks,
          not is_nil(Map.fetch!(key, field)),
          not Repo.exists?(from k in q, where: k.id == ^key.id),
          do: field

    case bad do
      [] ->
        :ok

      fields ->
        cs =
          Enum.reduce(
            fields,
            changeset,
            &Ecto.Changeset.add_error(&2, &1, "does not belong to the org")
          )

        {:error, %{cs | action: :insert}}
    end
  end

  # `mcr` never enters the cache (it cannot authenticate), so only its own row is checked
  defp live_row(%{kind: :mcr} = key) do
    if live_keys(key.id) == [], do: {:error, :not_live}, else: {:ok, nil}
  end

  defp live_row(key) do
    case load(key.id) do
      [row] -> {:ok, row}
      # the org, environment or project is deleted: not a usable key
      [] -> {:error, :not_live}
    end
  end

  @doc "ETS-only authentication: the actor, or `:error` for anything unusable (unknown, revoked, expired, malformed)."
  @spec authenticate(term()) :: {:ok, Ket.Actor.t()} | :error
  def authenticate(token) when is_binary(token) do
    with true <- valid_format?(token),
         digest = hash(token),
         {:ok, actor, key_id, expires_at} <- Cache.fetch(digest),
         false <- expired?(expires_at) do
      Cache.touch(key_id)
      {:ok, %{actor | key_id: key_id}}
    else
      _ -> :error
    end
  end

  def authenticate(_), do: :error

  @doc """
  `authenticate/1` for the edge: only `pk` and `sk` keys, as `%{kind, env_id, org_id, key_id}`; anything else is `:error`.
  """
  @spec authenticate_public(term()) ::
          {:ok, %{kind: :pk | :sk, env_id: String.t(), org_id: String.t(), key_id: String.t()}}
          | :error
  def authenticate_public(token) do
    case authenticate(token) do
      {:ok, %{key_kind: kind, env_ids: [env_id]} = actor} when kind in [:pk, :sk] ->
        {:ok, %{kind: kind, env_id: env_id, org_id: actor.org_id, key_id: actor.key_id}}

      _ ->
        :error
    end
  end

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
    for {key, project_id} <- live_keys(key_id),
        key.kind != :mcr,
        do: Cache.row(key, project_id && Ket.ID.encode("prj", project_id))
  end

  defp live_keys(key_id) do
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

    Repo.all(query)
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
  # mcr is a refresh token: it only mints mcp tokens and never authenticates an API call
  @kinds Key.kinds() |> List.delete(:mcr) |> Enum.map(&Atom.to_string/1)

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
