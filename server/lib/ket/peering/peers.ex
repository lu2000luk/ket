defmodule Ket.Peering.Peers do
  @moduledoc """
  The local side (21 §8.3–§8.4): a remote Ket instance is an integration of kind `ket`.

  Pairing: `request/2` asks the remote (HTTP, outside any transaction), `start/4` stores the pairing and queues
  `Ket.Peering.Jobs.Pair`, whose `poll/1` waits for the answer, opens the sealed key and creates the integration.

  Handshake: `fetch/2` reads `peering.hello` and, when the remote's Ops changed, every page of `peering.ops`;
  `store/2` pins the instance id, keeps the hello and replaces the cached schemas. A remote whose id is not the
  pinned one stores `peer_identity_changed` and changes nothing else until a handshake with `confirm:` that id.
  `op_call/3` and `trim/2` are what a remote Op call sends (#412): the cached hash and only the fields the remote
  knows.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Integrations, Repo, Vault}
  alias Ket.Integrations.Integration
  alias Ket.Peering.{Client, Instance, Pairing, Peer, PeerSchema, Requests, Rows, Scope, Seal}
  alias Ket.Peering.Jobs.Pair, as: PairJob
  alias Ket.Repo.Page

  @requests "/api/v1/peering/requests"
  @page 100
  # a remote that never ends its Op list with pages too small for the byte budget; far above any real list
  @max_pages 200
  # what is kept of an answer: a remote cannot fill the database with fields nobody reads
  @hello ~w(instance_id name ket_version peering_protocol min_protocol api_version analytics_backend
    analytics_capabilities share limits environments row_schemas ops_hash)
  @op ~w(name summary description risk scope method path input_schema output_schema schema_hash)

  # --- pairing ------------------------------------------------------------------------------------------------------

  @doc """
  Asks the instance at `url` for `requested`. `{:ok, asked}` is what `start/4` stores. The code is computed here
  from our own key: one that differs from the remote's answer means something between the two changed the request.
  """
  @spec request(String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def request(url, requested) do
    {public, private} = Seal.keypair()

    with {:ok, url} <- base_url(url),
         {:ok, requested} <- cast_scope(requested),
         {:ok, public_url} <- public_url(),
         body = %{
           instance_id: Instance.id(),
           name: Instance.name(),
           url: public_url,
           version: Instance.version(),
           protocol: elem(Instance.protocols(), 1),
           public_key: Base.encode64(public),
           requested: Map.reject(requested, &(elem(&1, 1) == nil))
         },
         {:ok, a} <- Client.request(:post, url, @requests, body: body, max: Client.max_hello()),
         {:ok, answer} <- pairing_answer(a, public) do
      {:ok,
       Map.merge(answer, %{url: url, private: private, public: public, requested: requested})}
    end
  end

  defp base_url(url) do
    with {:error, msg} <- Client.base_url(url),
         do: {:error, Error.new(:invalid_input, "remote_url " <> msg)}
  end

  defp cast_scope(requested) do
    with {:error, errors} <- Scope.cast(requested),
         do: {:error, Error.new(:invalid_input, "requested: " <> Enum.join(errors, "; "))}
  end

  defp public_url do
    case Instance.public_url() do
      nil ->
        {:error,
         Error.new(
           :invalid_input,
           "set this instance's public URL first (KET_PUBLIC_URL or the instance setting public_url): the other admin sees who asks"
         )}

      url ->
        {:ok, url}
    end
  end

  defp pairing_answer(a, public) do
    with %{"id" => id, "code" => code, "poll_secret" => secret, "expires_at" => expires} <- a,
         true <- Enum.all?([id, code, secret, expires], &is_binary/1),
         {:ok, _} <- Ket.ID.decode(id, "kpr"),
         {:ok, nonce} <- Base.decode64(a["nonce"] || ""),
         {:ok, expires, _} <- DateTime.from_iso8601(expires) do
      if Seal.code(id, public, Instance.id(), nonce) == code,
        do:
          {:ok,
           %{
             id: id,
             code: code,
             poll_secret: secret,
             expires_at: expires,
             remote_name: short(get_in(a, ["instance", "name"])),
             remote_instance_id: short(get_in(a, ["instance", "id"]))
           }},
        else:
          {:error,
           Error.new(
             :upstream_error,
             "the pairing code does not match this request: something between the two instances changed it",
             %{reason: "code_mismatch"}
           )}
    else
      _ -> {:error, unexpected()}
    end
  end

  defp unexpected,
    do: Error.new(:upstream_error, "the other instance answered something unexpected", %{})

  defp short(v) when is_binary(v), do: String.slice(v, 0, 200)
  defp short(_), do: nil

  @doc "Stores the pairing `asked` (`request/2`) named `name` for `target`'s environment and starts polling."
  @spec start(map(), String.t(), map(), String.t() | nil) ::
          {:ok, Pairing.t()} | {:error, term()}
  def start(target, name, asked, by) do
    secrets =
      Jason.encode!(%{
        private: Base.encode64(asked.private),
        public: Base.encode64(asked.public),
        poll_secret: asked.poll_secret
      })

    Repo.transact_write(fn ->
      with :ok <- free(target, name),
           {:ok, enc, kid} <- vault(Vault.encrypt(secrets, aad(asked.id))),
           {:ok, p} <-
             %Pairing{
               id: asked.id,
               org_id: target.org_id,
               project_id: target.project_id,
               env_id: target.env_id,
               name: name,
               remote_url: asked.url,
               remote_name: asked.remote_name,
               remote_instance_id: asked.remote_instance_id,
               code: asked.code,
               requested: asked.requested,
               secrets_enc: enc,
               kid: kid,
               expires_at: asked.expires_at,
               created_by: by
             }
             |> Ecto.Changeset.change()
             |> Ecto.Changeset.unique_constraint(:id, name: :ket_pairings_pkey)
             |> Repo.insert(),
           {:ok, _} <- Oban.insert(PairJob.new(%{id: p.id})) do
        {:ok, p}
      end
    end)
  end

  @doc "`:ok`, or a `conflict` when an integration `name` is already visible from `target`."
  def free(target, name) do
    case Integrations.get(target, name) do
      {:error, %Error{code: :not_found}} ->
        :ok

      {:ok, _} ->
        {:error,
         Error.new(:conflict, "an integration named #{name} exists here; choose another name")}
    end
  end

  defp vault({:ok, _, _} = ok), do: ok

  defp vault({:error, _}),
    do:
      {:error,
       Error.new(
         :unavailable,
         "the pairing key cannot be encrypted: set KET_ENCRYPTION_KEYS (or KET_KMS_URI)"
       )}

  defp aad(id), do: "ket_pairings:" <> id

  @doc "The pairing `id` of environment `env_id`."
  @spec pairing(String.t(), String.t()) :: {:ok, Pairing.t()} | {:error, Error.t()}
  def pairing(env_id, id) do
    with {:ok, id} <- Ecto.Type.cast(Pairing.__schema__(:type, :id), id),
         %Pairing{} = p <-
           Repo.one(from p in Pairing, where: p.id == ^id and p.env_id == ^env_id) do
      {:ok, p}
    else
      _ -> {:error, Error.new(:not_found, "pairing not found")}
    end
  end

  @doc "One page of the environment's pairings, newest first; `opts[:open]`: only the pending ones."
  @spec pairings(String.t(), keyword()) ::
          {:ok, {[Pairing.t()], String.t() | nil}} | {:error, Error.t()}
  def pairings(env_id, opts) do
    q = from(p in Pairing, where: p.env_id == ^env_id)
    q = if opts[:open], do: from(p in q, where: p.status == :pending), else: q
    Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc "One poll of a pairing: `:pending` (ask again later) or `:done`."
  @spec poll(String.t()) :: :pending | :done
  def poll(id) do
    case Repo.get(Pairing, id) do
      %Pairing{status: :pending} = p ->
        if DateTime.after?(DateTime.utc_now(), p.expires_at),
          do: finish(p, :expired, "nobody approved the request in time"),
          else: poll_remote(p)

      _ ->
        :done
    end
  end

  defp poll_remote(p) do
    with {:ok, s} <- secrets(p),
         {:ok, answer} <-
           Client.request(:get, p.remote_url, "#{@requests}/#{p.id}",
             headers: [{"ket-poll-secret", s.poll_secret}],
             max: Client.max_hello()
           ) do
      answered(p, s, answer)
    else
      {:error, :vault} ->
        finish(p, :failed, "this server can no longer decrypt the pairing key; pair again")

      {:error, %Error{details: %{remote_status: 404}}} ->
        finish(p, :failed, "the other instance no longer knows this request; pair again")

      # unreachable or busy: the request stays valid until it expires
      {:error, %Error{} = e} ->
        note(p, e.message)
        :pending
    end
  end

  defp secrets(p) do
    with {:ok, text} <- Vault.decrypt(p.secrets_enc || "", aad(p.id)),
         {:ok, %{"private" => priv, "public" => pub, "poll_secret" => secret}} <-
           Jason.decode(text) do
      {:ok, %{keys: {Base.decode64!(pub), Base.decode64!(priv)}, poll_secret: secret}}
    else
      _ -> {:error, :vault}
    end
  end

  defp answered(p, s, %{"status" => "approved", "sealed" => sealed}) do
    case Seal.open(sealed, s.keys, Requests.context(p.id, Instance.id())) do
      {:ok, key} ->
        connect(p, key)

      {:error, _} ->
        finish(p, :failed, "the key the other instance sent does not open; pair again")
    end
  end

  defp answered(p, _s, %{"status" => "pending"}) do
    if p.error, do: note(p, nil)
    :pending
  end

  defp answered(p, _s, %{"status" => "rejected"} = a),
    do: finish(p, :rejected, short(a["reason"]) || "the other admin rejected the request")

  defp answered(p, _s, %{"status" => "expired"}),
    do: finish(p, :expired, "nobody approved the request in time")

  defp answered(p, _s, _answer),
    do: finish(p, :failed, "the key was already taken; pair again")

  defp connect(p, key) do
    case create(p, key) do
      {:ok, i} ->
        # the remote drops the sealed key on this first hello; a failure is retried by the health check
        handshake(i, p.env_id)
        :done

      {:error, _} ->
        finish(p, :failed, "the integration #{p.name} could not be created; pair again")
    end
  end

  # the name may be taken since the request: the key is worth more than the name
  defp create(p, key) do
    with {:error, %Ecto.Changeset{}} <- create(p, key, p.name),
         do: create(p, key, "#{String.slice(p.name, 0, 56)}-#{String.slice(p.id, -6, 6)}")
  end

  # the integration and the end of the pairing together: a crash in the handshake leaves a connected pairing
  defp create(p, key, name) do
    attrs = %{
      kind: "ket",
      name: name,
      config: %{"url" => p.remote_url},
      credentials: %{"share_key" => key}
    }

    Repo.transact_write(fn ->
      target = Map.take(p, [:org_id, :project_id, :env_id])

      with {:ok, i, _} <- Integrations.create(target, attrs, p.created_by) do
        finish(p, :connected, nil, integration_id: i.id)
        {:ok, i}
      end
    end)
  end

  defp note(p, message), do: p |> Ecto.Changeset.change(error: message) |> Repo.update()

  defp finish(p, status, error, extra \\ []) do
    set = [status: status, error: error, secrets_enc: nil, kid: nil] ++ extra
    {:ok, _} = p |> Ecto.Changeset.change(set) |> Repo.update()
    :done
  end

  # --- handshake ----------------------------------------------------------------------------------------------------

  @doc "The peer row of integration `id`, or nil before the first handshake."
  @spec get(String.t()) :: Peer.t() | nil
  def get(id), do: Repo.get(Peer, id)

  @doc "`fetch/2` and `store/2` with the credentials integration `i` has in `env_id`."
  @spec handshake(Integration.t(), String.t() | nil, keyword()) ::
          {:ok, Peer.t()} | {:error, Error.t()}
  def handshake(i, env_id, opts \\ []) do
    with {:ok, inst} <- Integrations.resolved(i, env_id), do: inst |> fetch(opts) |> store(opts)
  end

  @doc """
  Reads the remote's hello and changed schemas: `{:ok, %{id, hello, schemas}}` (`schemas` nil: unchanged) or
  `{:error, id, error}`. No database writes. `:force` reads the schemas again.
  """
  @spec fetch(map(), keyword()) :: {:ok, map()} | {:error, String.t() | nil, Error.t()}
  def fetch(inst, opts \\ []) do
    peer = inst.id && get(inst.id)

    with {:ok, hello} <- hello(inst),
         {:ok, schemas} <- schemas(inst, hello, peer, opts) do
      {:ok, %{id: inst.id, hello: hello, schemas: schemas}}
    else
      {:error, e} -> {:error, inst.id, e}
    end
  end

  @doc "One `peering.hello` call with install `inst`'s key, checked for a protocol both speak."
  @spec hello(map()) :: {:ok, map()} | {:error, Error.t()}
  def hello(inst) do
    {oldest, current} = Instance.protocols()

    query = %{
      protocol: current,
      instance_id: Instance.id(),
      name: Instance.name(),
      ket_version: Instance.version()
    }

    with {:ok, hello, _} <-
           get_json(inst, "/api/v1/peering/hello", query: query, max: Client.max_hello()),
         {:ok, v} <- spoken(hello) do
      if v >= oldest,
        do: {:ok, Map.take(hello, @hello)},
        else:
          {:error,
           Error.new(
             :peer_upgrade_required,
             "the other instance speaks peering protocol #{v}, this one needs #{oldest} or newer: upgrade the other instance",
             %{min_protocol: oldest}
           )}
    end
  end

  defp spoken(%{"instance_id" => id, "peering_protocol" => v})
       when is_binary(id) and is_integer(v) do
    if id =~ ~r/\A[A-Za-z0-9-]{8,64}\z/, do: {:ok, v}, else: {:error, unexpected()}
  end

  defp spoken(_hello), do: {:error, unexpected()}

  defp get_json(inst, path, opts) do
    opts = Keyword.put(opts, :key, inst.credentials["share_key"])
    Client.sized(:get, String.trim_trailing(inst.config["url"], "/"), path, opts)
  end

  defp schemas(inst, hello, peer, opts) do
    if opts[:force] != true and peer != nil and peer.schemas_at != nil and
         is_binary(hello["ops_hash"]) and peer.ops_hash == hello["ops_hash"],
       do: {:ok, nil},
       else: pages(inst, nil, [], {@max_pages, Client.max_answer()})
  end

  # one byte budget for all pages together
  defp pages(_inst, _cursor, _acc, {0, _max}), do: {:error, unexpected()}

  defp pages(inst, cursor, acc, {left, {bytes, setting} = max}) do
    query = %{limit: @page, after: cursor}

    case get_json(inst, "/api/v1/peering/ops", query: query, max: max) do
      {:ok, %{"ops" => ops} = page, read} when is_list(ops) ->
        acc =
          acc ++
            for %{"name" => n, "schema_hash" => h} = o <- ops,
                name?(n),
                is_binary(h),
                do: Map.take(o, @op)

        case page["next"] do
          next when is_binary(next) ->
            pages(inst, next, acc, {left - 1, {max(bytes - read, 1), setting}})

          _ ->
            {:ok, Enum.uniq_by(acc, & &1["name"])}
        end

      {:ok, _, _} ->
        {:error, unexpected()}

      error ->
        error
    end
  end

  defp name?(n), do: is_binary(n) and n =~ ~r/\A[a-z][a-z0-9_]{0,99}\.[a-z][a-z0-9_]{0,99}\z/

  @doc """
  Keeps a `fetch/2` result. `confirm: id` pins that id instead of the present one, if the remote has it. A failed
  fetch is stored on the peer row and returned.
  """
  @spec store({:ok, map()} | {:error, String.t() | nil, Error.t()}, keyword()) ::
          {:ok, Peer.t()} | {:error, Error.t()}
  def store(result, opts \\ [])

  def store({:error, id, %Error{} = e}, _opts) do
    if id,
      do:
        put(get(id) || %Peer{integration_id: id}, error_code: to_string(e.code), error: e.message)

    {:error, e}
  end

  def store({:ok, %{id: id, hello: hello} = r}, opts) do
    remote = hello["instance_id"]

    Repo.transact_write(fn ->
      peer = get(id) || %Peer{integration_id: id}

      if peer.instance_id in [nil, remote] or opts[:confirm] == remote,
        do: save(peer, remote, r),
        else: {:error, {:changed, peer}}
    end)
    |> case do
      {:error, {:changed, peer}} -> {:error, changed(peer, remote)}
      result -> result
    end
  end

  defp changed(peer, remote) do
    e =
      Error.new(
        :peer_identity_changed,
        "the address now answers as another Ket instance (#{remote}, pinned #{peer.instance_id}). If that is expected, an admin confirms it with ket_peers.handshake {confirm_instance_id: \"#{remote}\"}",
        %{pinned_instance_id: peer.instance_id, seen_instance_id: remote}
      )

    put(peer, seen_instance_id: remote, error_code: to_string(e.code), error: e.message)
    e
  end

  defp save(peer, remote, %{hello: hello, schemas: schemas}) do
    now = DateTime.utc_now()
    pinned = if peer.instance_id == remote, do: peer.pinned_at || now, else: now

    set = [
      instance_id: remote,
      pinned_at: pinned,
      seen_instance_id: nil,
      name: short(hello["name"]),
      hello: hello,
      kinds_unsupported: Rows.unsupported(hello["row_schemas"]),
      last_handshake_at: now,
      error_code: nil,
      error: nil
    ]

    set =
      if schemas, do: set ++ [ops_hash: short(hello["ops_hash"]), schemas_at: now], else: set

    with {:ok, peer} <- put(peer, set) do
      if schemas, do: replace(peer.integration_id, schemas, short(hello["ket_version"]), now)
      {:ok, peer}
    end
  end

  # the health check and the pairing may both write the first row
  defp put(peer, set) do
    peer
    |> Ecto.Changeset.change(set)
    |> Repo.insert_or_update(
      on_conflict: {:replace, [:updated_at | Keyword.keys(set)]},
      conflict_target: :integration_id
    )
  end

  defp replace(id, schemas, version, now) do
    Repo.delete_all(from s in PeerSchema, where: s.integration_id == ^id)

    rows =
      for o <- schemas,
          do: %{
            integration_id: id,
            op: o["name"],
            schema_hash: short(o["schema_hash"]),
            ket_version: version,
            spec: o,
            inserted_at: now
          }

    for chunk <- Enum.chunk_every(rows, 100),
        do: Repo.insert_all(PeerSchema, chunk, on_conflict: :nothing)

    :ok
  end

  @doc "Whether the peer of `i` is due for its regular handshake: never done, failed, or older than the interval."
  @spec due?(Peer.t() | nil) :: boolean()
  def due?(%Peer{last_handshake_at: %DateTime{} = at, error: nil}),
    do: DateTime.diff(DateTime.utc_now(), at) >= Instance.setting(:peering_handshake_s)

  def due?(_peer), do: true

  # --- the cached Ops ----------------------------------------------------------------------------------------------

  @doc "One page of the cached Ops of integration `id` by name: `limit`, `after`, `q`."
  def ops(id, opts) do
    from(s in PeerSchema, where: s.integration_id == ^id)
    |> Page.search([:op], opts[:q])
    |> Page.query([asc: :op], opts[:limit], opts[:after])
  end

  @doc "Every cached Op of integration `id` as `{name, spec}`, by name."
  @spec op_specs(String.t()) :: [{String.t(), map()}]
  def op_specs(id),
    do:
      Repo.all(
        from s in PeerSchema,
          where: s.integration_id == ^id,
          order_by: s.op,
          select: {s.op, s.spec}
      )

  @doc "The cached Op `op` of integration `id`, or nil."
  @spec op_schema(String.t(), String.t()) :: PeerSchema.t() | nil
  def op_schema(id, op), do: Repo.get_by(PeerSchema, integration_id: id, op: op)

  @doc """
  What a call of the peer's Op sends: `{input, hash}`, `input` without the optional fields the remote's schema does
  not have (21 §8.4), so a newer local caller still works.
  """
  @spec op_call(PeerSchema.t(), map()) :: {map(), String.t()}
  def op_call(%PeerSchema{spec: spec, schema_hash: hash}, input),
    do: {trim(input, spec["input_schema"] || %{}), hash}

  @doc "`input` without the properties a closed (`additionalProperties: false`) object of `schema` does not list."
  @spec trim(term(), term()) :: term()
  def trim(input, %{"properties" => props} = schema) when is_map(input) and is_map(props) do
    input =
      if schema["additionalProperties"] == false,
        do: Map.take(input, Map.keys(props)),
        else: input

    Map.new(input, fn {k, v} -> {k, trim(v, props[k])} end)
  end

  def trim(input, %{"items" => items}) when is_list(input), do: Enum.map(input, &trim(&1, items))
  def trim(input, _schema), do: input

  # --- cleanup ------------------------------------------------------------------------------------------------------

  @doc "The hourly sweep: pairings past their expiry end, old ones go, peers of deleted integrations go."
  @spec sweep(pos_integer()) :: :ok
  def sweep(keep_days) do
    now = DateTime.utc_now()
    old = DateTime.add(now, -keep_days * 86_400, :second)

    Repo.update_all(from(p in Pairing, where: p.status == :pending and p.expires_at <= ^now),
      set: [status: :expired, secrets_enc: nil, kid: nil, updated_at: now]
    )

    Repo.delete_all(from p in Pairing, where: p.status != :pending and p.updated_at < ^old)

    gone = from(i in Integration, where: not is_nil(i.deleted_at), select: i.id)
    Repo.delete_all(from s in PeerSchema, where: s.integration_id in subquery(gone))
    Repo.delete_all(from p in Peer, where: p.integration_id in subquery(gone))
    :ok
  end
end
