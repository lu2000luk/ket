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
  use Boundary,
    deps: [Ket.Actor, Ket.ID, Ket.Repo, Ket.Trace, Ket.Types.JSON],
    exports: [Cache, Grants, Key, UserToken]

  import Ecto.Query

  alias Ket.Keys.{Cache, Grants, Key, Usage, UserToken}
  alias Ket.Repo
  alias Ket.Repo.Page

  @doc """
  Creates a key and returns its plaintext (shown once). Needs `:kind`, `:org_id`, `:name`; `:env_id` for
  `pk`/`sk`/`vk`; `:member_id` for `pat`/`mcp`/`mcr`/`agt`, which also need `:expires_at` within their lifetime
  (`pat` 1 y, `mcp` 1 h, `mcr` 30 d, `agt` 2 h; `sat`, `sk`, `pk` may expire, R-19). Optional `:scopes`, `:grants`
  (`pat`/`sat`/`sk`; required for `sat`), `:ip_allow`, `:surfaces`, `:description`, `:client_id`, `:created_by`,
  `:family_id`, `:rotated_from`, `:binding` (`sk` with surfaces `["sdk"]`: the key works only through
  `authenticate_bound/2`, 28 §6.1). The environment, member and client must belong to `:org_id`. `mcr` rows are stored
  but never authenticate (01 4.3). The creator ceiling (01 §4.5) is the `keys.create` Op's check, not this one's.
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

  @surface_atoms %{"rest" => :rest, "mcp" => :mcp, "git" => :git, "sdk" => :sdk, "obs" => :obs}

  @doc """
  ETS-only authentication: the actor, or `:error` for anything unusable (unknown, revoked, expired, malformed).
  R-19 key restrictions of `pat`/`sat`/`sk` (01 §4.3): `surface` (`"rest"`, `"mcp"`, `"git"`, `"sdk"` = the edge
  endpoints, `"obs"` = the `/obs/v1/` query APIs) must be in the key's `surfaces` (nil skips that check: internal callers), and `ip` (the client address
  as `KetWeb.Plugs.ClientIP` resolves it behind `KET_TRUSTED_PROXIES`, 12 §3.2) must be inside its `ip_allow` when
  that is not empty; an unknown ip (nil) fails a non-empty allowlist. A bound key (28 §6.1) is refused here on every
  surface, nil included. The actor gets `key_id` and `via` (the surface).
  """
  @spec authenticate(term(), String.t() | nil, String.t() | nil) :: {:ok, Ket.Actor.t()} | :error
  def authenticate(token, surface \\ nil, ip \\ nil)

  def authenticate(token, surface, ip) when is_binary(token) do
    with true <- valid_format?(token),
         digest = hash(token),
         {:ok, actor, key_id, expires_at, limits} <- Cache.fetch(digest),
         false <- expired?(expires_at),
         true <- allowed?(limits, surface, ip) do
      Cache.touch(key_id, ip)
      actor = %{actor | key_id: key_id, via: Map.get(@surface_atoms, surface)}

      # the request trace's auth and env variables (13 §16.2); the first authentication of a request wins
      Ket.Trace.actor(actor)
      # Ops count themselves (`count_call/4`); git and the edge count per authenticated request
      if surface in ["git", "sdk"],
        do: Cache.count(key_id, surface, surface, usage_ip(actor, ip), true)

      {:ok, actor}
    else
      _ -> :error
    end
  end

  def authenticate(_, _, _), do: :error

  # a public key calls from every end user's browser: its usage keeps no IPs
  defp usage_ip(%{key_kind: :pk}, _ip), do: nil
  defp usage_ip(_actor, ip), do: ip

  @doc """
  Counts one Op call of a key actor for `keys.usage` (#146): an ETS counter per key, hour, Op, surface and IP,
  added to `api_key_usage` every 60 s (`Ket.Keys.Cache`). Actors without a key are not counted.
  """
  @spec count_call(Ket.Actor.t(), String.t(), String.t() | nil, boolean()) :: :ok | :error
  def count_call(%Ket.Actor{key_id: id, via: via} = actor, op, ip, ok?) when is_binary(id),
    do: Cache.count(id, op, via, usage_ip(actor, ip), ok?)

  def count_call(_actor, _op, _ip, _ok?), do: :ok

  @doc """
  Marks a call of deprecated Op `op` on the calling key (08 §3.2): `api_keys.last_deprecated_call_at` /
  `last_deprecated_op`, coalesced by the 60 s flush of `Ket.Keys.Cache`. Actors without a key (sessions) are skipped.
  """
  @spec note_deprecated(Ket.Actor.t(), String.t()) :: :ok | :error
  def note_deprecated(%Ket.Actor{key_id: id}, op) when is_binary(id),
    do: Cache.note_deprecated(id, op)

  def note_deprecated(_actor, _op), do: :ok

  @socket_salt "ket socket token v1"
  @socket_ttl_s 3600

  @doc """
  A 1 h token for the realtime socket (`/socket`, 08 §2.7), signed with `KET_SECRET_KEY_BASE`. `claims` names the
  credential (`%{"s" => session_id}`, `%{"k" => key_id}` or `%{"m" => member_id}`); the socket re-checks it on
  connect, so a revoked key or ended session stops working there too. `{token, expires_at}`.
  """
  @spec socket_token(map()) :: {String.t(), DateTime.t()}
  def socket_token(claims) when is_map(claims) do
    # Plug.Crypto checks the age against os_time; Erlang system time can run ahead of it, making the token "future"
    now = System.os_time(:second)

    {Plug.Crypto.sign(socket_secret(), @socket_salt, claims, signed_at: now),
     DateTime.from_unix!(now + @socket_ttl_s)}
  end

  @doc "The claims of a live socket token, or `:error` (forged, expired, malformed)."
  @spec verify_socket_token(term()) :: {:ok, map()} | :error
  def verify_socket_token(token) when is_binary(token) do
    case Plug.Crypto.verify(socket_secret(), @socket_salt, token, max_age: @socket_ttl_s) do
      {:ok, claims} when is_map(claims) -> {:ok, claims}
      _ -> :error
    end
  end

  def verify_socket_token(_token), do: :error

  # shortcut: dev and test installs without KET_SECRET_KEY_BASE share a fixed secret (boot requires it in prod)
  defp socket_secret,
    do: Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-socket-token-secret"

  @usage_rows 100_000

  @doc """
  The `api_key_usage` rows (hourly counts) of `key_ids` from `:since` (a `DateTime`) on, oldest first, optionally
  only `:op`, `:surface` or `:ip` ("" = unknown); `{rows, truncated?}` with at most #{@usage_rows} rows. Calls of
  the last minute may still be in a node's ETS table.
  """
  @spec usage([String.t()], keyword()) :: {[Usage.t()], boolean()}
  def usage(key_ids, opts) do
    since = Keyword.fetch!(opts, :since)

    hour =
      DateTime.from_unix!(div(DateTime.to_unix(since), 3600) * 3600 * 1_000_000, :microsecond)

    q =
      from(u in Usage,
        where: u.key_id in ^key_ids and u.hour >= ^hour,
        order_by: [asc: u.hour, asc: u.op, asc: u.surface, asc: u.ip, asc: u.key_id],
        limit: ^(@usage_rows + 1)
      )

    q =
      Enum.reduce([:op, :surface, :ip], q, fn f, q ->
        case opts[f] do
          nil -> q
          v -> from(u in q, where: field(u, ^f) == ^v)
        end
      end)

    rows = Repo.all(q)
    {Enum.take(rows, @usage_rows), length(rows) > @usage_rows}
  end

  @doc "The ids of every key in `key`'s rotation family (the audit identity, 01 §4.3), `key` included."
  @spec family_ids(Key.t()) :: [String.t()]
  def family_ids(%Key{} = key) do
    fid = key.family_id || key.id

    from(k in Key,
      where: k.org_id == ^key.org_id and (k.id == ^fid or k.family_id == ^fid),
      select: k.id
    )
    |> Repo.all()
  end

  defp allowed?(:any, _surface, _ip), do: true
  defp allowed?({{:bound, _}, _cidrs}, _surface, _ip), do: false

  defp allowed?({surfaces, cidrs}, surface, ip),
    do: (is_nil(surface) or surface in surfaces) and Grants.ip_allowed?(cidrs, ip)

  @doc """
  `authenticate/3` for the edge (surface `sdk`): only `pk` and `sk` keys, as `%{kind, env_id, org_id, key_id}`;
  anything else is `:error`. `ip` is checked against an `sk` key's allowlist (`pk` ignores it).
  """
  @spec authenticate_public(term(), String.t() | nil) ::
          {:ok, %{kind: :pk | :sk, env_id: String.t(), org_id: String.t(), key_id: String.t()}}
          | :error
  def authenticate_public(token, ip \\ nil) do
    case authenticate(token, "sdk", ip) do
      {:ok, %{key_kind: kind, env_ids: [env_id]} = actor} when kind in [:pk, :sk] ->
        {:ok, %{kind: kind, env_id: env_id, org_id: actor.org_id, key_id: actor.key_id}}

      _ ->
        :error
    end
  end

  @doc """
  Authenticates a bound `sk` key (28 §6.1) on the ingest path of the resource it names; the caller compares
  `binding` with the path. Every other key is `:error`, as a bound key is for `authenticate/3`.
  """
  @spec authenticate_bound(term(), String.t() | nil) ::
          {:ok,
           %{
             kind: :sk,
             env_id: String.t(),
             org_id: String.t(),
             key_id: String.t(),
             binding: %{String.t() => String.t()}
           }}
          | :error
  def authenticate_bound(token, ip) when is_binary(token) do
    with true <- valid_format?(token),
         {:ok, %{env_ids: [env_id]} = actor, key_id, expires_at, {{:bound, binding}, cidrs}} <-
           Cache.fetch(hash(token)),
         false <- expired?(expires_at),
         true <- Grants.ip_allowed?(cidrs, ip) do
      Cache.touch(key_id, ip)
      Ket.Trace.actor(%{actor | key_id: key_id, via: :sdk})
      Cache.count(key_id, "sdk", "sdk", ip, true)

      {:ok, %{kind: :sk, env_id: env_id, org_id: actor.org_id, key_id: key_id, binding: binding}}
    else
      _ -> :error
    end
  end

  def authenticate_bound(_token, _ip), do: :error

  @doc """
  The key rows of `org_id` (metadata, never a token), newest first, `limit`/`after` paged (01 §9.4). Opts: `kind`,
  `env_id`, `member_id` (the member a pat/mcp/agt acts for), `revoked` (include revoked keys, default false),
  `kinds` (default every kind but `mcr`, `krm` and `shr`).
  """
  @spec list(String.t(), keyword()) :: {:ok, {[Key.t()], String.t() | nil}} | {:error, term()}
  def list(org_id, opts \\ []) do
    kinds =
      if opts[:kind],
        do: [opts[:kind]],
        # KRM monitor tokens and enrollment keys are managed with their monitors (`Ket.Krm`, 26 §9.2), share keys
        # with their shares (`Ket.Peering`, 21 §8.2)
        else: opts[:kinds] || Key.kinds() -- [:mcr, :krm, :shr]

    q = from(k in Key, where: k.org_id == ^org_id and k.kind in ^kinds)
    q = if opts[:env_id], do: from(k in q, where: k.env_id == ^opts[:env_id]), else: q

    q = for_member(q, opts[:member_id])

    q = if opts[:revoked], do: q, else: from(k in q, where: is_nil(k.revoked_at))
    Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  defp for_member(q, nil), do: q

  defp for_member(q, member_id) do
    case Ecto.Type.cast(Key.__schema__(:type, :member_id), member_id) do
      {:ok, id} -> from(k in q, where: k.member_id == ^id)
      :error -> from(k in q, where: false)
    end
  end

  @doc "One key row of `org_id` by id, or nil."
  @spec get(String.t(), String.t()) :: Key.t() | nil
  def get(org_id, key_id) do
    case Ecto.Type.cast(Key.__schema__(:type, :id), key_id) do
      {:ok, id} -> Repo.one(from(k in Key, where: k.id == ^id and k.org_id == ^org_id))
      :error -> nil
    end
  end

  @doc """
  Changes a live key's name, description, grants, IP allowlist or surfaces (`Key.update_changeset/2`) and puts the
  new row on every node. The caller (the `keys.update` Op) checks that grants only shrink.
  """
  @spec update(Key.t(), map()) :: {:ok, Key.t()} | {:error, Ecto.Changeset.t() | :not_live}
  def update(%Key{revoked_at: nil} = key, attrs) do
    Repo.transact_write(fn ->
      with {:ok, key} <- Repo.update(Key.update_changeset(key, attrs)), do: republish(key)
    end)
  end

  def update(_key, _attrs), do: {:error, :not_live}

  # the changed row on every node (after the outermost commit)
  defp republish(key) do
    with {:ok, row} <- live_row(key) do
      if row, do: broadcast({:put, row})
      {:ok, key}
    end
  end

  @doc """
  Rotation (01 §4.3): a new token with the same kind, grants, restrictions and `family_id`; the old row's
  `expires_at` becomes `min(expires_at, now + grace_s)`. Returns the new plaintext once.
  """
  @spec rotate(Key.t(), non_neg_integer(), String.t() | nil) ::
          {:ok, String.t(), Key.t()} | {:error, Ecto.Changeset.t() | :not_live}
  def rotate(%Key{revoked_at: nil} = old, grace_s, created_by) do
    until = DateTime.add(DateTime.utc_now(), grace_s, :second)

    ends =
      if old.expires_at && DateTime.compare(old.expires_at, until) == :lt,
        do: old.expires_at,
        else: until

    attrs =
      old
      |> Map.take(
        [:kind, :org_id, :env_id, :client_id, :member_id, :name, :description, :scopes] ++
          [
            :grants,
            :ip_allow,
            :surfaces,
            :expires_at,
            :monitor_id,
            :krm_enroll,
            :share_id,
            :binding
          ]
      )
      |> Map.merge(%{
        family_id: old.family_id || old.id,
        rotated_from: old.id,
        created_by: created_by
      })

    Repo.transact_write(fn ->
      with {:ok, token, new} <- issue(attrs),
           {:ok, old} <- Repo.update(Key.update_changeset(old, %{expires_at: ends})),
           {:ok, _} <- republish(old),
           do: {:ok, {token, new}}
    end)
    |> case do
      {:ok, {token, new}} -> {:ok, token, new}
      error -> error
    end
  end

  def rotate(_key, _grace_s, _created_by), do: {:error, :not_live}

  @doc """
  What a stored key acts as, built from the DB like its cache row (`keys.check`): `{:ok, actor, expires_at_us,
  limits}` (`limits` as in `Ket.Keys.Cache`), or `:error` when it is revoked or its org, project or env is gone.
  """
  @spec actor(Key.t()) :: {:ok, Ket.Actor.t(), integer() | nil, term()} | :error
  def actor(%Key{kind: :mcr}), do: :error

  def actor(%Key{id: id}) do
    case load(id) do
      [{_, actor, ^id, _, _, _, expires, limits}] -> {:ok, %{actor | key_id: id}, expires, limits}
      _ -> :error
    end
  end

  @doc """
  The actor of the newest live, unexpired key of rotation family `family_id` (an audit identity: a key's
  `family_id`, or its own id before any rotation) in `org_id`; `:error` when there is none. Things a key created
  (a linked git remote) keep acting as that key across rotations.
  """
  @spec family_actor(String.t(), String.t()) :: {:ok, Ket.Actor.t()} | :error
  def family_actor(org_id, family_id) do
    with {:ok, fid} <- Ecto.Type.cast(Key.__schema__(:type, :id), family_id) do
      from(k in Key,
        where:
          k.org_id == ^org_id and (k.id == ^fid or k.family_id == ^fid) and is_nil(k.revoked_at),
        order_by: [desc: k.inserted_at]
      )
      |> Repo.all()
      |> Enum.find_value(:error, &unexpired_actor/1)
    end
  end

  defp unexpired_actor(key) do
    case actor(key) do
      {:ok, actor, expires, _} -> if not expired?(expires), do: {:ok, actor}
      :error -> nil
    end
  end

  @doc "The client each live key of `env_id` is bound to (02 §6.5 step 5): `%{key_id => client_id}`."
  @spec client_bindings(String.t()) :: %{String.t() => String.t()}
  def client_bindings(env_id) do
    from(k in Key,
      where: k.env_id == ^env_id and not is_nil(k.client_id) and is_nil(k.revoked_at),
      select: {k.id, k.client_id}
    )
    |> Repo.all()
    |> Map.new()
  end

  # -- Ket user tokens (01 §4.7): the env identity secrets live in the same ETS snapshot as the keys

  @doc """
  Verifies a Ket user token for `env_id` (an ETS read and one or two HMACs): the proven `app_user_id`, or why not.
  Every failure counts on `[:ket, :identity, :token_invalid]`; callers treat it as unverified, never as a rejection.
  """
  @spec verify_user_token(String.t(), term()) :: {:ok, String.t()} | {:error, UserToken.reason()}
  def verify_user_token(env_id, token) do
    result =
      case Cache.identity(env_id) do
        {:ok, secrets, _} -> UserToken.verify(env_id, token, secrets, System.os_time(:second))
        :error -> {:error, :unknown_env}
      end

    with {:error, reason} <- result do
      :telemetry.execute([:ket, :identity, :token_invalid], %{count: 1}, %{reason: reason})
      result
    end
  end

  @doc """
  The identity a public-endpoint caller proves (for `/f/v1`, `/c/v1`, `/ai/v1`, ...): `:trusted` for an `sk` key
  (it may act as any user), `{:ok, app_user_id}` for a pk caller with a valid `ket-user-token`, else `:unverified`.
  `auth` is what `authenticate_public/1` returns.
  """
  @spec user_identity(%{kind: :pk | :sk, env_id: String.t()}, String.t() | nil) ::
          :trusted | {:ok, String.t()} | :unverified
  def user_identity(%{kind: :sk}, _token), do: :trusted
  def user_identity(_auth, nil), do: :unverified

  def user_identity(%{env_id: env_id}, token) do
    case verify_user_token(env_id, token) do
      {:ok, sub} -> {:ok, sub}
      {:error, _} -> :unverified
    end
  end

  @doc "Whether the caller proved `app_user_id` (`user_identity/2` is `:trusted` or names that user)."
  @spec verified?(%{kind: :pk | :sk, env_id: String.t()}, String.t() | nil, String.t()) ::
          boolean()
  def verified?(auth, token, app_user_id) do
    case user_identity(auth, token) do
      :trusted -> true
      {:ok, ^app_user_id} -> true
      _ -> false
    end
  end

  @doc """
  The env setting `require_verified_identity` (01 §4.7, OD-19; default on): per-user state over pk needs a verified
  identity. False only when the env opted out; an unknown env is true (fail closed).
  """
  @spec require_verified_identity?(String.t()) :: boolean()
  def require_verified_identity?(env_id) do
    case Cache.identity(env_id) do
      {:ok, _, require?} -> require?
      :error -> true
    end
  end

  @doc "Publishes an environment's identity secrets and settings to every node (after the outermost commit)."
  @spec put_identity(String.t(), [map()], map(), integer()) :: :ok
  def put_identity(env_id, secrets, settings, config_version),
    do: broadcast({:identity, identity_row(env_id, secrets, settings, config_version)})

  @doc false
  # identity rows of every live environment
  def load_identity do
    from(e in "environments",
      join: p in "projects",
      on: p.id == e.project_id,
      join: o in "orgs",
      on: o.id == p.org_id,
      where: is_nil(e.deleted_at) and is_nil(p.deleted_at) and is_nil(o.deleted_at),
      select:
        {e.id, type(e.identity_secrets, Ket.Types.JSON), type(e.settings, Ket.Types.JSON),
         e.config_version}
    )
    |> Repo.all()
    |> Enum.map(fn {id, secrets, settings, version} ->
      identity_row(Ket.ID.encode("env", id), secrets, settings, version)
    end)
  end

  # config_version (bumped under the env row lock) orders the rows: the cache never replaces a row with an older one
  defp identity_row(env_id, secrets, settings, version) do
    {env_id, for(%{"kid" => k, "secret" => s} <- secrets, do: {k, s}),
     Map.get(settings, "require_verified_identity", true) != false, version}
  end

  defp expired?(nil), do: false
  defp expired?(us), do: us <= System.os_time(:microsecond)

  @doc "The ids among `key_ids` (well-formed `key_` ids) that are no key of environment `env_id`; revoked keys count."
  @spec foreign_ids(String.t(), [String.t()]) :: [String.t()]
  def foreign_ids(env_id, key_ids) do
    known =
      from(k in Key, where: k.env_id == ^env_id and k.id in ^key_ids, select: k.id)
      |> Repo.all()
      |> MapSet.new(&Ket.ID.decode/1)

    Enum.reject(key_ids, &MapSet.member?(known, Ket.ID.decode(&1)))
  end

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

  @doc "Revokes every live access token of the OAuth grant family `grant_id` (`aut_`) on every node (07 §4.10)."
  @spec revoke_oauth(String.t()) :: :ok
  def revoke_oauth(grant_id) do
    {_, hashes} =
      Repo.update_all(
        from(k in Key,
          where: k.oauth_grant_id == ^grant_id and is_nil(k.revoked_at),
          select: k.token_hash
        ),
        set: [revoked_at: DateTime.utc_now()]
      )

    Enum.each(hashes, &broadcast({:revoke, &1}))
  end

  @doc "The live keys of a Ket share or of several (21 §8.2), newest first."
  @spec share_keys(String.t() | [String.t()]) :: [Key.t()]
  def share_keys(share_ids) do
    now = DateTime.utc_now()

    Repo.all(
      from(k in Key,
        where: k.share_id in ^List.wrap(share_ids) and is_nil(k.revoked_at),
        where: is_nil(k.expires_at) or k.expires_at > ^now,
        order_by: [desc: k.inserted_at, desc: k.id]
      )
    )
  end

  @doc "The ids of every key the share `share_id` ever had, for its usage."
  @spec share_key_ids(String.t()) :: [String.t()]
  def share_key_ids(share_id),
    do: Repo.all(from(k in Key, where: k.share_id == ^share_id, select: k.id))

  @doc """
  Puts the changed scope of a share on every node (its keys' rows, after the outermost commit). `surfaces` also
  replaces the keys' surfaces.
  """
  @spec share_changed(String.t(), [String.t()] | nil) :: :ok
  def share_changed(share_id, surfaces \\ nil) do
    # `updated_at` moves the fingerprint: a node that missed the broadcast reloads (01 §5.5)
    set = [updated_at: DateTime.utc_now()] ++ if(surfaces, do: [surfaces: surfaces], else: [])

    Repo.update_all(from(k in Key, where: k.share_id == ^share_id and is_nil(k.revoked_at)),
      set: set
    )

    for k <- share_keys(share_id), row <- load(k.id), do: broadcast({:put, row})
    :ok
  end

  @doc "Revokes every live key of the share `share_id` on every node."
  @spec revoke_share(String.t()) :: :ok
  def revoke_share(share_id) do
    {_, hashes} =
      Repo.update_all(
        from(k in Key,
          where: k.share_id == ^share_id and is_nil(k.revoked_at),
          select: k.token_hash
        ),
        set: [revoked_at: DateTime.utc_now()]
      )

    Enum.each(hashes, &broadcast({:revoke, &1}))
  end

  @doc false
  # a new plaintext token of `kind` in the key format (the OAuth refresh token `mcr` is stored by `Ket.OAuth`)
  def new_token(kind), do: generate(kind)

  @doc "Drops every key of a deleted org, project or environment from every node's table."
  @spec evict(:org | :project | :env, String.t()) :: :ok
  def evict(scope, id) when scope in [:org, :project, :env] do
    broadcast({:evict, scope, id})
  end

  @doc false
  # Live keys with the ids the cache needs: keys of a revoked key, a deleted org, environment or project are left out.
  def load(key_id \\ nil) do
    keys = live_keys(key_id)
    envs = if Enum.any?(keys, &env_grants?(elem(&1, 0))), do: env_projects(), else: %{}

    for {key, project_id, share} <- keys,
        key.kind != :mcr,
        do:
          Cache.row(key, project_id && Ket.ID.encode("prj", project_id), envs, share(key, share))
  end

  defp share(%{kind: :shr, share_id: id}, share), do: Map.put(share, :id, id)
  defp share(_key, _share), do: nil

  defp env_grants?(%{grants: [_ | _] = gs}),
    do: Enum.any?(gs, &(is_map(&1) and is_list(&1["envs"])))

  defp env_grants?(_), do: false

  # every live environment's project: env-scoped grants also reach project-level resources (01 §4.5)
  defp env_projects do
    from(e in "environments",
      where: is_nil(e.deleted_at),
      select: {e.id, e.project_id}
    )
    |> Repo.all()
    |> Map.new(fn {e, p} -> {Ket.ID.encode("env", e), Ket.ID.encode("prj", p)} end)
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
        # the scope of a `shr` key (21 §8.1); a revoked share has no live key
        left_join: s in "ket_shares",
        on: s.id == k.share_id,
        where:
          is_nil(k.revoked_at) and is_nil(o.deleted_at) and is_nil(s.revoked_at) and
            (is_nil(k.env_id) or (is_nil(e.deleted_at) and is_nil(p.deleted_at))),
        select:
          {k, p.id,
           %{
             name: s.name,
             projects: type(s.projects, Ket.Types.JSON),
             envs: type(s.envs, Ket.Types.JSON),
             data_kinds: type(s.data_kinds, Ket.Types.JSON),
             row_filters: type(s.row_filters, Ket.Types.JSON),
             mode: s.mode,
             ops: type(s.ops, Ket.Types.JSON),
             allow_destructive: type(s.allow_destructive, :boolean),
             push: type(s.push, Ket.Types.JSON),
             pii: s.pii,
             sql: type(s.sql, :boolean),
             limits: type(s.limits, Ket.Types.JSON),
             ip_allow: type(s.ip_allow, Ket.Types.JSON),
             expires_at: type(s.expires_at, :utc_datetime_usec),
             peer_instance_id: s.peer_instance_id,
             peer: type(s.peer, Ket.Types.JSON)
           }}

    # the snapshot leaves out expired keys; `issue/1` loads its own key by id
    query =
      if key_id,
        do: from([k] in base, where: k.id == ^key_id),
        else: from([k] in base, where: is_nil(k.expires_at) or k.expires_at > ^DateTime.utc_now())

    Repo.all(query)
  end

  @doc false
  def hash(token), do: :crypto.hash(:sha256, token)

  @doc "Whether the key whose token has `digest` (`hash/1`) is still live: cached (not revoked) and not expired."
  @spec live?(binary()) :: boolean()
  def live?(digest) do
    case Cache.fetch(digest) do
      {:ok, _actor, _key_id, expires_at, _surfaces} -> not expired?(expires_at)
      :error -> false
    end
  end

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
