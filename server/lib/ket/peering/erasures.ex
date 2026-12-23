defmodule Ket.Peering.Erasures do
  @moduledoc """
  Erasures follow synced data (21 §9.2, 06 §5.6.2). `pull/3`, in every sync run: the peer's tombstones
  (`peering.dsr_log`: salted hashes of erased distinct ids) are matched against the rows this integration wrote,
  and the matching rows go. A person who has nothing here from anywhere else is erased whole, with a local `erase`
  request (`reference` `peer:<int_ id>`); where data subject requests do not run (DuckDB, Doris), the tables that
  name the user are cleared directly. The synced rows go last: they alone say who the hashes name, so a run that
  failed before that starts over (a second request for the same person changes nothing).

  `dsr_forward` (install option, default off): this instance's own tombstones of the mapped environment go to the
  peer (`peering.dsr_forward`), which files a `manual` request for the subjects it knows (`receive/4`). Hashes of
  every erased person of that environment are sent, with their salt; those of an erasure that came from the peer are
  not.
  """
  alias Ket.{Actor, Analytics, Error}
  alias Ket.Analytics.Schema
  alias Ket.Compliance.{DSR, Tombstones}
  alias Ket.Peering.{Filters, FilterSQL, Instance, Remote}

  @page 1000
  @max_page 5000
  @actor %Actor{kind: :system, id: "peering"}

  @doc "The page sizes of the log: `{default, max}`."
  def limits, do: {@page, @max_page}

  @doc "The condition on (and params of) the rows integration `inst` synced of `kind`."
  @spec synced(String.t(), Remote.inst()) :: {String.t(), map()}
  def synced("events", inst) do
    {"source = 'import:ket' AND #{FilterSQL.property("$import_integration")} = {int:String}",
     %{"int" => inst.id}}
  end

  # the integration's id, not its name: that may change
  def synced(_otel, inst) do
    {:ok, bin} = Ket.ID.decode(inst.id, "int")

    {"startsWith(source, 'peer:') AND integration_id = {int:UUID}",
     %{"int" => Ecto.UUID.load!(bin)}}
  end

  @doc "Applies the peer's new tombstones for mapping `m` and forwards ours: `{:ok, cursor}` or `{:error, msg, cursor}`."
  @spec pull(Remote.inst(), map(), map()) :: {:ok, map()} | {:error, String.t(), map()}
  def pull(inst, m, cursor) do
    with {:ok, cursor} <- apply_log(inst, m, cursor), do: forward(inst, m, cursor)
  end

  # --- the peer's -----------------------------------------------------------------------------------------------------

  defp apply_log(inst, m, cursor) do
    key = "#{m.remote}:#{m.env.id}"
    [ms, _] = get_in(cursor, ["dsr", key]) || [0, ""]
    # the overlap of the rows: one written after its tombstone was applied
    from = max(ms - Instance.setting(:peering_sync_overlap_s) * 1000, 0)
    log(inst, m, {from, ""}, cursor, key)
  end

  defp log(inst, m, {ms, hash}, cursor, key) do
    body = %{env_id: m.remote, after_ms: ms, after_hash: hash, limit: @page}

    with {:ok, %{"salt" => salt, "entries" => entries}} when is_binary(salt) and is_list(entries) <-
           Remote.post(inst, "dsr_log", body),
         entries =
           for(
             %{"hash" => h, "erased_ms" => at} <- entries,
             is_binary(h) and is_integer(at),
             do: {at, h}
           ),
         :ok <- erase(inst, m, salt, Enum.map(entries, &elem(&1, 1))) do
      seen = List.last(entries)
      cursor = if seen, do: put(cursor, "dsr", key, Tuple.to_list(seen)), else: cursor
      if length(entries) < @page, do: {:ok, cursor}, else: log(inst, m, seen, cursor, key)
    else
      {:ok, _} -> {:error, "the peer's answer was not its erasure log", cursor}
      {:error, %Error{message: msg}} -> {:error, msg, cursor}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e).message, cursor}
    end
  end

  defp put(cursor, field, key, v),
    do: Map.update(cursor, field, %{key => v}, &Map.put(&1, key, v))

  defp erase(_inst, _m, _salt, []), do: :ok

  defp erase(inst, m, salt, hashes) do
    env = uuid(m.env.id, "env")

    with {:ok, people} <- people(env, synced("events", inst), salt, hashes),
         {:ok, others} <- others(inst, env, {salt, hashes}, people),
         :ok <- each(Enum.reject(people, &(&1 in others)), &erase_person(inst, m.env, &1)),
         do: delete_synced(inst, env, salt, hashes)
  end

  # stops at the first error
  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn x, :ok ->
      case fun.(x) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # the distinct ids (`{app_user_id | nil, anonymous_id | nil}`) of the rows of `cond` that a hash names
  defp people(env, {cond, params}, salt, hashes, creds \\ [], db \\ nil) do
    sql = """
    SELECT DISTINCT app_user_id, anonymous_id FROM #{db || Analytics.database()}.events
    WHERE env_id = {env:UUID} AND #{cond}
      AND (#{hashed("app_user_id")} OR #{hashed("anonymous_id")})
    LIMIT 100000
    """

    params = Map.merge(params, %{"env" => env, "salt" => salt, "hashes" => hashes})

    with {:ok, %{rows: rows}} <- Analytics.query({sql, params}, [conn: :read] ++ creds),
         do: {:ok, for([app, anon] <- rows, do: {blank(app), blank(anon)})}
  end

  defp hashed(col) do
    d = Analytics.dialect()

    "(#{col} <> '' AND #{d.sha256_hex("concat({salt:String}, ':', #{col})")} IN {hashes:Array(String)})"
  end

  defp blank(v), do: if(v in [nil, ""], do: nil, else: v)

  defp delete_synced(inst, env, salt, hashes) do
    params = %{"env" => env, "salt" => salt, "hashes" => hashes}

    # metrics name no user
    each(~w(events traces logs), fn kind ->
      {cond, more} = synced(kind, inst)

      who =
        if kind == "events",
          do: "(#{hashed("app_user_id")} OR #{hashed("anonymous_id")})",
          else: hashed("distinct_id")

      cond = "env_id = {env:UUID} AND #{cond} AND #{who}"

      delete(Filters.tables()[kind], cond, Map.merge(params, more))
    end)
  end

  defp delete(table, cond, params),
    do: Analytics.delete(table, {cond, params}, conn: :write, mark: true)

  # those of `people` with events that `delete_synced/4` leaves: theirs are this instance's own
  defp others(_inst, _env, _named, []), do: {:ok, MapSet.new()}

  defp others(inst, env, {salt, hashes}, people) do
    {synced, params} = synced("events", inst)

    sql = """
    SELECT DISTINCT app_user_id, anonymous_id FROM #{Analytics.database()}.events
    WHERE env_id = {env:UUID} AND (app_user_id IN {apps:Array(String)} OR anonymous_id IN {anons:Array(String)})
      AND NOT coalesce(#{synced} AND (#{hashed("app_user_id")} OR #{hashed("anonymous_id")}), false)
    LIMIT 100000
    """

    apps = for {a, _} <- people, a != nil, uniq: true, do: a
    anons = for {_, a} <- people, a != nil, uniq: true, do: a

    params =
      Map.merge(params, %{
        "env" => env,
        "apps" => apps,
        "anons" => anons,
        "salt" => salt,
        "hashes" => hashes
      })

    with {:ok, %{rows: rows}} <- Analytics.query({sql, params}, conn: :read) do
      left =
        for [app, anon] <- rows,
            id <- [app, anon],
            id not in [nil, ""],
            into: MapSet.new(),
            do: id

      {:ok, for({a, b} = p <- people, a in left or b in left, into: MapSet.new(), do: p)}
    end
  end

  defp erase_person(inst, env, {app, anon}) do
    subject = if app, do: %{app_user_id: app}, else: %{anonymous_id: anon}
    attrs = %{type: "erase", subject: subject, reference: "peer:" <> inst.id}

    case DSR.create(env, attrs, @actor) do
      {:ok, _, _} ->
        :ok

      # no requests on this backend, or an id no request takes (too long): filing it again would fail for ever
      {:error, %Error{code: code}} when code in [:unsupported_feature, :invalid_input] ->
        clear(env.id, app, anon)

      error ->
        error
    end
  end

  defp clear(env_id, app, anon) do
    users =
      for {kind, id} <- [app_user: app, anonymous: anon],
          id != nil,
          do: env_id |> Ket.ID.derive_user(kind, id) |> uuid("usr")

    params = %{"env" => uuid(env_id, "env"), "users" => users}

    # not the events: all this person has are the synced ones, which `delete_synced/4` takes last. Gone before a later
    # table fails, the next run would not know the person any more
    tables =
      for t <- Schema.tables(),
          t != "events",
          {:subject, cols, _} <- [Schema.table(t).dsr],
          "user_id" in cols,
          do: t

    each(tables, &delete(&1, "env_id = {env:UUID} AND user_id IN {users:Array(UUID)}", params))
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  # --- ours -----------------------------------------------------------------------------------------------------------

  defp forward(%{config: %{"dsr_forward" => true}} = inst, m, cursor) do
    key = "#{m.env.id}:#{m.remote}"
    [ms, hash] = get_in(cursor, ["dsr_sent", key]) || [0, ""]

    case Tombstones.list(m.env.id, {ms, hash}, @page, except: "peer:" <> inst.id) do
      [] ->
        {:ok, cursor}

      rows ->
        body = %{
          env_id: m.remote,
          salt: Tombstones.salt(m.env.id),
          hashes: Enum.map(rows, & &1.subject_hash)
        }

        case Remote.post(inst, "dsr_forward", body) do
          {:ok, _} ->
            last = List.last(rows)
            forward(inst, m, put(cursor, "dsr_sent", key, [last.erased_ms, last.subject_hash]))

          {:error, %Error{message: msg}} ->
            {:error, "erasures not forwarded: #{msg}", cursor}
        end
    end
  end

  defp forward(_inst, _m, cursor), do: {:ok, cursor}

  @doc """
  The remote side of `dsr_forward`: files one `manual` request per person of the shared events of `env` that a hash
  names. `{:ok, how many}`. `creds` and `database` are the share's scope.
  """
  @spec receive(map(), String.t(), {String.t(), [String.t()]}, {keyword(), String.t()}) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def receive(env, peer, {salt, hashes}, {creds, database}) do
    if "manual" in DSR.types() do
      case people(uuid(env.id, "env"), {"true", %{}}, salt, hashes, creds, database) do
        {:ok, people} ->
          people |> subjects() |> Enum.reduce_while({:ok, 0}, &file(env, peer, &1, &2))

        {:error, e} ->
          {:error, Error.ch_unavailable(__MODULE__, e)}
      end
    else
      {:error,
       Error.new(
         :unsupported_feature,
         "this Ket has no manual data subject requests yet: upgrade it, or turn dsr_forward off on the integration",
         %{feature: "dsr_manual"}
       )}
    end
  end

  # one request per person, by the app user id when there is one
  defp subjects(people) do
    Enum.uniq(
      for {app, anon} <- people, do: if(app, do: %{app_user_id: app}, else: %{anonymous_id: anon})
    )
  end

  # a backend without data subject requests says so; a single bad id is only not counted
  defp file(env, peer, subject, {:ok, n}) do
    case DSR.create(env, %{type: "manual", subject: subject, reference: "peer:" <> peer}, @actor) do
      {:ok, _, _} -> {:cont, {:ok, n + 1}}
      {:error, %Error{code: :unsupported_feature} = e} -> {:halt, {:error, e}}
      {:error, _} -> {:cont, {:ok, n}}
    end
  end
end
