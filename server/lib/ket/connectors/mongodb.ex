defmodule Ket.Connectors.MongoDB do
  @moduledoc """
  The `mongodb` connector (MongoDB, Atlas, DocumentDB, Cosmos DB for MongoDB; 03 §12.2): a `mongodb_driver`
  topology of `pool_size` connections to one server (`type: :single`: replica-set discovery would connect to
  member names the egress guard never saw, so point the connector at the primary or a mongos).

  Settings: `host`, `port` (27017), `database` (required), `auth_source` (default `admin` with credentials),
  `tls`. Credentials: optional `username` and `password` (SCRAM).

  `kind_op` `collection.<method>` with payload `{collection, args}` (the `MongoCollection` of
  `@ket/script-types`). Read access: `find(filter, {limit, skip, sort, projection})`, `findOne(filter,
  {projection, sort, skip})`, `countDocuments(filter, {limit, skip})`, `estimatedDocumentCount()`,
  `distinct(field, filter)` and `aggregate(pipeline)` without `$out` / `$merge`. Write access adds `insertOne`,
  `insertMany` (at most 1000), `updateOne`, `updateMany`, `replaceOne` (option `upsert`), `deleteOne`,
  `deleteMany` and aggregations with `$out` / `$merge`. Reads carry `maxTimeMS` (the statement timeout) and
  return at most `max_rows` documents (one batch, the cursor is closed by the server).

  Values: filters and documents are extended JSON in (`{"$oid": hex}`, `{"$date": iso or ms}`,
  `{"$numberDecimal": s}`, `{"$numberLong": s}`, `{"$base64": b}`), and plain JSON out: ObjectIds as hex strings,
  dates ISO 8601, Decimal128 as strings, binaries as `{"$base64": ...}`. A `sort` with several keys keeps its
  order only as a list of pairs (`[["a", 1], ["b", -1]]`); a JSON object's keys are not ordered.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  @read ~w(find findOne countDocuments estimatedDocumentCount distinct aggregate)
  @write ~w(insertOne insertMany updateOne updateMany replaceOne deleteOne deleteMany)
  @max_insert 1000
  # MaxTimeMSExpired
  @time_limit 50
  @unauthorized [13, 18]

  @doc "The read and write methods."
  def methods, do: %{read: @read, write: @write}

  @impl true
  def host(settings), do: settings["host"]

  @impl true
  def validate(settings, creds) do
    db = settings["database"]

    checks = [
      {is_binary(db) and db =~ ~r/\A[^\/\\. "$\x00]{1,63}\z/,
       "settings.database is required (at most 63 bytes, no / \\ . space \" $)"},
      {is_nil(settings["auth_source"]) or is_binary(settings["auth_source"]),
       "settings.auth_source must be a database name"},
      {Enum.all?(["username", "password"], &(is_nil(creds[&1]) or is_binary(creds[&1]))),
       "credentials.username and credentials.password must be strings"},
      {is_binary(creds["username"]) == is_binary(creds["password"]),
       "credentials need both username and password"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      {_, msg} -> {:error, msg}
      nil -> Driver.validate_target(settings, 27_017)
    end
  end

  @impl true
  def start(cfg) do
    opts =
      Keyword.merge(opts(cfg), pool_size: cfg.pool_size, backoff_min: 1_000, backoff_max: 30_000)

    with {:ok, top} <- Mongo.start_link(opts),
         do: {:ok, %{top: top, ready: :atomics.new(1, [])}}
  end

  @impl true
  def stop(%{top: pid}) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  # shortcut: the driver serves calls before its topology is consistent (a server selected without its connection
  # or session pool fails, or crashes the topology), so a pool's first call waits for both through the internal
  # Mongo.Topology.get_state/1; drop when the driver orders its startup
  defp await_ready(%{top: top, ready: ready}, timeout) do
    if :atomics.get(ready, 1) == 1,
      do: :ok,
      else: await_ready(top, ready, System.monotonic_time(:millisecond) + timeout)
  end

  defp await_ready(top, ready, deadline) do
    cond do
      ready?(top) ->
        :atomics.put(ready, 1, 1)
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, {:connect, "no reachable MongoDB server"}}

      true ->
        Process.sleep(10)
        await_ready(top, ready, deadline)
    end
  end

  defp ready?(top) do
    st = Mongo.Topology.get_state(top)

    map_size(st.connection_pools) > 0 and st.session_pool != nil and
      Enum.any?(st.topology.servers, fn {_, s} -> s.type != :unknown end)
  catch
    :exit, _ -> false
  end

  # shortcut: an IPv6 address is written into the driver's "host:port" seed unbracketed; bracket it if v6 targets
  # are needed
  defp opts(cfg) do
    s = cfg.settings
    c = cfg.credentials
    tls = Driver.tls(cfg)

    auth =
      if is_binary(c["username"]),
        do: [
          username: c["username"],
          password: c["password"],
          auth_source: s["auth_source"] || "admin"
        ],
        else: []

    [
      hostname: cfg.ip |> :inet.ntoa() |> to_string(),
      port: Map.get(s, "port", 27_017),
      database: s["database"],
      type: :single,
      appname: "ket",
      ssl: tls != false,
      ssl_opts: if(tls, do: tls, else: []),
      socket_options: if(tuple_size(cfg.ip) == 8, do: [:inet6], else: []),
      connect_timeout: 5_000,
      retryable_writes: false,
      show_sensitive_data_on_connection_error: false
    ] ++ auth
  end

  @impl true
  def ping(cfg, timeout) do
    task =
      Task.async(fn ->
        Process.flag(:trap_exit, true)
        connect_and_ping(cfg, timeout)
      end)

    case Task.yield(task, timeout * 2 + 1_000) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> {:error, "timeout"}
    end
  end

  # shortcut: Mongo.MongoDBConnection is the driver's DBConnection module, used for the real connect error (a
  # topology only reports "no server"); pinned by mix.lock, replace if the driver grows a public one-shot connect
  defp connect_and_ping(cfg, timeout) do
    opts =
      cfg
      |> opts()
      |> Keyword.merge(
        connect_timeout: timeout,
        timeout: timeout,
        connection_type: :client,
        topology_pid: self()
      )
      # keeps the password out of the opts (the driver's password safe)
      |> Mongo.UrlParser.parse_url()

    case Mongo.MongoDBConnection.connect(opts) do
      {:ok, state} ->
        result =
          case Mongo.MongoDBConnection.ping(state) do
            {:ok, _state} -> :ok
            {:disconnect, e, _state} -> {:error, Driver.reason(e)}
          end

        Mongo.MongoDBConnection.disconnect(:ping_done, state)
        result

      {:error, e} ->
        {:error, Driver.reason(e)}
    end
  end

  @impl true
  def query(handle, "collection." <> method, %{"collection" => coll} = payload, opts)
      when is_binary(coll) do
    args = Map.get(payload, "args", [])

    with :ok <- collection_name(coll),
         true <- is_list(args) or invalid("args must be a list"),
         {:ok, need} <- access(method, args),
         :ok <- allowed(method, need, opts.access),
         args = Enum.map(args, &ejson_in/1),
         :ok <- await_ready(handle, opts.timeout) do
      run(handle.top, coll, method, args, opts)
    end
  catch
    {:invalid, msg} -> invalid(msg)
  end

  def query(_top, "collection." <> _, _payload, _opts),
    do: invalid("collection ops need payload {collection, args}")

  def query(_top, op, _payload, _opts),
    do: invalid("mongodb connectors run collection.<method>, not #{op}")

  defp collection_name(c) do
    if byte_size(c) in 1..255 and not String.starts_with?(c, ["$", "system."]) and
         not String.contains?(c, <<0>>),
       do: :ok,
       else: invalid("collection must be a name of at most 255 bytes, not $... or system.*")
  end

  defp access("aggregate", [pipeline | _]) when is_list(pipeline) do
    if Enum.any?(pipeline, &output_stage?/1), do: {:ok, :write}, else: {:ok, :read}
  end

  defp access(m, _args) when m in @read, do: {:ok, :read}
  defp access(m, _args) when m in @write, do: {:ok, :write}
  defp access(m, _args), do: invalid("mongodb #{m} is not a known collection method")

  defp output_stage?(%{} = stage),
    do: Map.has_key?(stage, "$out") or Map.has_key?(stage, "$merge")

  defp output_stage?(_stage), do: false

  defp allowed(_m, :read, _access), do: :ok
  defp allowed(_m, :write, :write), do: :ok

  defp allowed("aggregate", :write, _),
    do:
      {:error, Error.new(:forbidden, "mongodb aggregate with $out or $merge needs write access")}

  defp allowed(m, :write, _),
    do: {:error, Error.new(:forbidden, "mongodb #{m} needs write access")}

  # --- methods ----------------------------------------------------------------------------------------------------

  defp run(top, coll, "find", args, opts) do
    [filter, o] = args(args, 2)
    n = limit(o["limit"], opts.max_rows)

    cmd =
      [find: coll, filter: doc(filter), limit: n, batchSize: n, singleBatch: true]
      |> Keyword.merge(find_opts(o))
      |> Keyword.put(:maxTimeMS, opts.statement_timeout_ms)

    with {:ok, reply} <- command(top, cmd, :read, opts), do: {:ok, batch(reply, n)}
  end

  defp run(top, coll, "findOne", args, opts) do
    [filter, o] = args(args, 2)

    cmd =
      [find: coll, filter: doc(filter), limit: 1, batchSize: 1, singleBatch: true]
      |> Keyword.merge(find_opts(Map.take(o, ["projection", "sort", "skip"])))
      |> Keyword.put(:maxTimeMS, opts.statement_timeout_ms)

    with {:ok, reply} <- command(top, cmd, :read, opts),
         do: {:ok, reply |> batch(1) |> List.first()}
  end

  defp run(top, coll, "countDocuments", args, opts) do
    [filter, o] = args(args, 2)

    pipeline =
      [%{"$match" => doc(filter)}] ++
        if(o["skip"], do: [%{"$skip" => int!(o["skip"], "skip")}], else: []) ++
        if(o["limit"], do: [%{"$limit" => int!(o["limit"], "limit")}], else: []) ++
        [%{"$group" => %{"_id" => nil, "n" => %{"$sum" => 1}}}]

    cmd = [aggregate: coll, pipeline: pipeline, cursor: %{}, maxTimeMS: opts.statement_timeout_ms]

    with {:ok, reply} <- command(top, cmd, :read, opts) do
      case batch(reply, 1) do
        [%{"n" => n}] -> {:ok, n}
        _ -> {:ok, 0}
      end
    end
  end

  defp run(top, coll, "estimatedDocumentCount", _args, opts) do
    cmd = [count: coll, maxTimeMS: opts.statement_timeout_ms]
    with {:ok, reply} <- command(top, cmd, :read, opts), do: {:ok, trunc(reply["n"] || 0)}
  end

  defp run(top, coll, "distinct", args, opts) do
    case args(args, 2) do
      [field, filter] when is_binary(field) ->
        cmd = [
          distinct: coll,
          key: field,
          query: doc(filter),
          maxTimeMS: opts.statement_timeout_ms
        ]

        with {:ok, reply} <- command(top, cmd, :read, opts),
             do: {:ok, reply |> Map.get("values", []) |> Enum.take(opts.max_rows) |> out()}

      _ ->
        invalid("distinct takes (field, filter)")
    end
  end

  defp run(top, coll, "aggregate", args, opts) do
    case args(args, 2) do
      [pipeline, o] when is_list(pipeline) and length(pipeline) <= 100 ->
        aggregate(top, coll, pipeline, limit(o["maxRows"], opts.max_rows), opts)

      _ ->
        invalid("aggregate takes (pipeline) with at most 100 stages")
    end
  end

  defp run(top, coll, "insertOne", args, opts) do
    case args(args, 1) do
      [%{} = d] ->
        {id, d} = with_id(d)

        with {:ok, _} <- write(top, [insert: coll, documents: [d]], opts),
             do: {:ok, %{insertedId: out(id)}}

      _ ->
        invalid("insertOne takes (document)")
    end
  end

  defp run(top, coll, "insertMany", args, opts) do
    case args(args, 1) do
      [docs] when is_list(docs) and length(docs) in 1..@max_insert ->
        unless Enum.all?(docs, &is_map/1), do: throw({:invalid, "insertMany takes documents"})
        {ids, docs} = docs |> Enum.map(&with_id/1) |> Enum.unzip()

        with {:ok, reply} <- write(top, [insert: coll, documents: docs, ordered: true], opts),
             do: {:ok, %{insertedIds: out(ids), insertedCount: reply["n"]}}

      _ ->
        invalid("insertMany takes (documents), 1..#{@max_insert}")
    end
  end

  defp run(top, coll, m, args, opts) when m in ["updateOne", "updateMany", "replaceOne"] do
    case args(args, 3) do
      [filter, update, o] when is_map(update) or is_list(update) ->
        u = %{
          q: doc(filter),
          u: update_doc(m, update),
          upsert: o["upsert"] == true,
          multi: m == "updateMany"
        }

        with {:ok, reply} <- write(top, [update: coll, updates: [u]], opts),
             do: {:ok, updated(reply)}

      _ ->
        invalid("#{m} takes (filter, update, {upsert})")
    end
  end

  defp run(top, coll, m, args, opts) when m in ["deleteOne", "deleteMany"] do
    [filter] = args(args, 1)
    limit = if m == "deleteOne", do: 1, else: 0

    with {:ok, reply} <-
           write(top, [delete: coll, deletes: [%{q: doc(filter), limit: limit}]], opts),
         do: {:ok, %{deleted: reply["n"] || 0}}
  end

  # reads get a closing $limit; $out / $merge pipelines (write access) run as they are
  defp aggregate(top, coll, pipeline, n, opts) do
    write? = opts.access == :write and match?({:ok, :write}, access("aggregate", [pipeline]))
    stages = if write?, do: pipeline, else: pipeline ++ [%{"$limit" => n}]

    cmd = [
      aggregate: coll,
      pipeline: Enum.map(stages, &doc/1),
      cursor: %{batchSize: n},
      maxTimeMS: opts.statement_timeout_ms
    ]

    with {:ok, reply} <- command(top, cmd, if(write?, do: :write, else: :read), opts),
         _ <- kill_cursor(top, coll, reply, opts),
         do: {:ok, batch(reply, n)}
  end

  defp update_doc(_m, pipeline) when is_list(pipeline), do: Enum.map(pipeline, &doc/1)

  defp update_doc("replaceOne", d) do
    if Enum.any?(Map.keys(d), &String.starts_with?(to_string(&1), "$")),
      do: throw({:invalid, "replaceOne takes a document without $ operators"}),
      else: d
  end

  defp update_doc(_m, d), do: doc(d)

  defp updated(reply) do
    upserted = reply["upserted"] || []

    %{
      matched: (reply["n"] || 0) - length(upserted),
      modified: reply["nModified"] || 0,
      upsertedId: upserted |> List.first() |> then(&(&1 && out(&1["_id"])))
    }
  end

  defp write(top, cmd, opts) do
    with {:ok, reply} <- command(top, cmd, :write, opts) do
      case reply do
        %{"writeErrors" => [e | _]} -> {:error, mongo_error(e["code"], e["errmsg"])}
        %{"writeConcernError" => e} -> {:error, mongo_error(e["code"], e["errmsg"])}
        _ -> {:ok, reply}
      end
    end
  end

  # pads args to `n` with nil / %{} (the last one is the options object)
  defp args(args, n) do
    if length(args) > n, do: throw({:invalid, "too many arguments"})
    padded = Enum.take(args ++ List.duplicate(nil, n), n)

    case List.last(padded) do
      _ when n == 1 -> padded
      nil -> List.replace_at(padded, n - 1, %{})
      %{} -> padded
      _ -> throw({:invalid, "the last argument must be an options object"})
    end
  end

  defp doc(nil), do: %{}
  defp doc(%{} = d), do: d
  defp doc(_), do: throw({:invalid, "filters and documents must be objects"})

  defp limit(nil, max), do: max
  defp limit(n, max) when is_integer(n) and n > 0, do: min(n, max)
  defp limit(_, _), do: throw({:invalid, "limit must be a positive integer"})

  defp int!(n, _what) when is_integer(n) and n >= 0, do: n
  defp int!(_, what), do: throw({:invalid, "#{what} must be a non-negative integer"})

  defp find_opts(o) do
    Enum.flat_map(o, fn
      {"skip", v} -> [skip: int!(v, "skip")]
      {"sort", v} -> [sort: sort(v)]
      {"projection", %{} = v} -> [projection: v]
      {"hint", v} when is_binary(v) or is_map(v) -> [hint: v]
      {"limit", _} -> []
      {k, _} -> throw({:invalid, "unknown find option #{k}"})
    end)
  end

  defp sort(%{} = s), do: s

  defp sort(pairs) when is_list(pairs) do
    Enum.map(pairs, fn
      [k, d] when is_binary(k) -> {k, d}
      _ -> throw({:invalid, "sort pairs are [field, 1 | -1]"})
    end)
  end

  defp sort(_), do: throw({:invalid, "sort must be an object or a list of [field, direction]"})

  defp with_id(%{"_id" => id} = d) when not is_nil(id), do: {id, d}

  defp with_id(d) do
    id = Mongo.object_id()
    {id, Map.put(d, "_id", id)}
  end

  defp batch(reply, n) do
    (get_in(reply, ["cursor", "firstBatch"]) || [])
    |> Enum.take(n)
    |> cap()
  end

  # cut at 4 MiB of JSON
  defp cap(docs) do
    docs
    |> Enum.reduce_while({[], 0}, fn d, {acc, bytes} ->
      d = out(d)
      bytes = bytes + Driver.size(d)
      if bytes > Driver.max_bytes(), do: {:halt, {acc, bytes}}, else: {:cont, {[d | acc], bytes}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp kill_cursor(top, coll, %{"cursor" => %{"id" => id}}, opts) when is_integer(id) and id != 0,
    do: command(top, [killCursors: coll, cursors: [%BSON.LongNumber{value: id}]], :read, opts)

  defp kill_cursor(_top, _coll, _reply, _opts), do: :ok

  defp command(top, cmd, type, opts) do
    case Mongo.issue_command(top, cmd, type,
           timeout: opts.timeout,
           checkout_timeout: opts.timeout
         ) do
      {:ok, reply} -> {:ok, reply}
      {:error, e} -> {:error, error(e)}
    end
  rescue
    # the driver's session start does not match its own "server no longer available" error
    e in CaseClauseError ->
      case e.term do
        {:error, %Mongo.Error{message: m}} -> {:error, {:connect, m}}
        _ -> reraise e, __STACKTRACE__
      end
  catch
    :exit, {:timeout, _} -> {:error, {:connect, "no reachable MongoDB server"}}
    :exit, reason -> {:error, {:connect, Driver.reason(reason)}}
  end

  # network errors carry the host, server errors a code
  defp error(%Mongo.Error{host: h} = e) when is_binary(h), do: {:connect, Exception.message(e)}
  defp error(%Mongo.Error{code: nil, message: "The server " <> _ = m}), do: {:connect, m}
  defp error(%Mongo.Error{code: code, message: m}), do: mongo_error(code, m)
  defp error(%Mongo.WriteError{write_errors: [e | _]}), do: mongo_error(e["code"], e["errmsg"])
  defp error(%DBConnection.ConnectionError{} = e), do: {:connect, e.message}
  defp error(e) when is_exception(e), do: Error.new(:connector_error, Exception.message(e))
  defp error(e), do: Error.new(:connector_error, Driver.reason(e))

  defp mongo_error(@time_limit, _m), do: Error.new(:deadline_exceeded, "the operation timed out")

  defp mongo_error(code, m) when code in @unauthorized,
    do: Error.new(:forbidden, "mongodb: " <> to_string(m), %{mongo_code: code})

  defp mongo_error(code, m), do: Error.new(:connector_error, to_string(m), %{mongo_code: code})

  # --- extended JSON ----------------------------------------------------------------------------------------------

  @doc false
  def ejson_in(%{"$oid" => hex}) when is_binary(hex) and byte_size(hex) == 24 do
    case BSON.ObjectId.decode(hex) do
      {:ok, id} -> id
      _ -> throw({:invalid, "invalid $oid"})
    end
  end

  def ejson_in(%{"$date" => ms}) when is_integer(ms), do: DateTime.from_unix!(ms, :millisecond)

  def ejson_in(%{"$date" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> throw({:invalid, "invalid $date"})
    end
  end

  def ejson_in(%{"$numberDecimal" => s}) when is_binary(s) do
    case Decimal.parse(s) do
      {d, ""} -> d
      _ -> throw({:invalid, "invalid $numberDecimal"})
    end
  end

  def ejson_in(%{"$numberLong" => s}) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> %BSON.LongNumber{value: n}
      _ -> throw({:invalid, "invalid $numberLong"})
    end
  end

  def ejson_in(%{"$base64" => b}) when is_binary(b) do
    case Base.decode64(b) do
      {:ok, bin} -> %BSON.Binary{binary: bin}
      :error -> throw({:invalid, "invalid $base64"})
    end
  end

  def ejson_in(%{} = m) when map_size(m) == 1 and is_map_key(m, "$oid"),
    do: throw({:invalid, "invalid $oid: 24 hex characters"})

  def ejson_in(%{} = m), do: Map.new(m, fn {k, v} -> {k, ejson_in(v)} end)
  def ejson_in(l) when is_list(l), do: Enum.map(l, &ejson_in/1)
  def ejson_in(v), do: v

  @doc false
  def out(%BSON.ObjectId{} = id), do: BSON.ObjectId.encode!(id)
  def out(%BSON.Binary{binary: b}), do: %{"$base64" => Base.encode64(b)}
  def out(%BSON.LongNumber{value: v}), do: v
  def out(%BSON.Timestamp{value: t, ordinal: i}), do: %{"t" => t, "i" => i}
  def out(%BSON.Regex{pattern: p, options: o}), do: %{"$regex" => p, "$options" => o}
  def out(%BSON.JavaScript{code: code}), do: code
  def out(%{__struct__: _} = s), do: Driver.json(s)
  def out(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), out(v)} end)
  def out(l) when is_list(l), do: Enum.map(l, &out/1)
  def out(v) when v in [:BSON_min, :BSON_max, :inf, :"-inf", :NaN], do: Atom.to_string(v)
  def out(v), do: Driver.json(v)

  defp invalid(m), do: {:error, Error.new(:invalid_input, m)}
end
