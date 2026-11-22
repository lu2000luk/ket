defmodule Ket.Test.FakeMongo do
  @moduledoc """
  A MongoDB wire-protocol server for connector tests (no MongoDB container, Milestone B ruling): the legacy
  OP_QUERY handshake, then OP_MSG (with document sequences). A standalone server (`hello` without `setName` or
  `topologyVersion`), no authentication.

  Commands over an in-memory store: `find` (filter, sort on one key, skip, limit, projection), `aggregate`
  (`$match`, `$sort`, `$skip`, `$limit`, `$project`, `$group` with `$sum`, `$count`, `$out`), `count`, `distinct`,
  `insert`, `update` (`$set`, `$inc`, `$unset`, replacement, upsert, multi), `delete`, `killCursors`, `ping`,
  `endSessions`. Filters: equality, dotted paths, `$eq $ne $gt $gte $lt $lte $in $nin $exists $and $or`. A read on
  the collection `slow` waits its `maxTimeMS` and fails with code 50 (MaxTimeMSExpired). OP_MSG commands dispatch
  on the first field of the body, as mongod does (an unknown one fails with code 59). `commands/1` lists every
  command received (name and document), oldest first.
  """
  use Boundary, check: [in: false, out: false]

  defstruct [:port, :store, :listener]

  @op_reply 1
  @op_query 2004
  @op_msg 2013
  @commands ~w(hello isMaster ismaster find aggregate count distinct insert update delete getMore killCursors ping
    endSessions buildInfo saslStart)

  def start(collections \\ %{}) do
    {:ok, store} = Agent.start(fn -> %{colls: collections, log: []} end)
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    acceptor = spawn(fn -> accept(l, store) end)
    :ok = :gen_tcp.controlling_process(l, acceptor)
    %__MODULE__{port: port, store: store, listener: acceptor}
  end

  def stop(%__MODULE__{store: store, listener: l}) do
    Process.exit(l, :kill)
    Agent.stop(store)
  end

  @doc "Every command received as `{name, document}`, oldest first (handshakes and heartbeats left out)."
  def commands(%__MODULE__{store: s}), do: Agent.get(s, &Enum.reverse(&1.log))

  def collection(%__MODULE__{store: s}, name), do: Agent.get(s, &Map.get(&1.colls, name, []))

  defp accept(l, store) do
    case :gen_tcp.accept(l) do
      {:ok, sock} ->
        pid = spawn(fn -> receive(do: (:go -> loop(sock, store, ""))) end)
        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, :go)
        accept(l, store)

      {:error, _} ->
        :ok
    end
  end

  defp loop(sock, store, buf) do
    case buf do
      <<len::32-little-signed, rest::binary>> when byte_size(rest) >= len - 4 ->
        size = len - 4
        <<msg::binary-size(^size), rest::binary>> = rest
        <<req::32-little-signed, _to::32-little-signed, op::32-little-signed, body::binary>> = msg
        :ok = :gen_tcp.send(sock, handle(op, req, body, store))
        loop(sock, store, rest)

      _ ->
        case :gen_tcp.recv(sock, 0) do
          {:ok, data} -> loop(sock, store, buf <> data)
          {:error, _} -> :ok
        end
    end
  end

  defp handle(@op_query, req, body, store) do
    <<_flags::32, rest::binary>> = body
    [_coll, rest] = :binary.split(rest, <<0>>)
    <<_skip::32, _ret::32, doc::binary>> = rest
    {cmd, _} = BSON.Decoder.document(doc)
    reply = cmd |> command(store) |> BSON.Encoder.document() |> IO.iodata_to_binary()
    frame(@op_reply, req, [<<0::32, 0::64, 0::32, 1::32-little>>, reply])
  end

  defp handle(@op_msg, req, body, store) do
    {:op_msg, _flags, sections} = Mongo.Messages.decode_msg(body)

    cmd =
      Enum.reduce(sections, %{}, fn
        {:section, 0, {:payload, doc, nil}}, acc -> Map.merge(acc, doc)
        {:section, 1, {:payload, nil, {:sequence, _, id, docs}}}, acc -> Map.put(acc, id, docs)
      end)

    reply =
      cmd |> command(store, first_key(body)) |> BSON.Encoder.document() |> IO.iodata_to_binary()

    frame(@op_msg, req, [<<0::32>>, <<0>>, reply])
  end

  defp frame(op, req, body) do
    body = IO.iodata_to_binary(body)
    <<byte_size(body) + 16::32-little, 0::32, req::32-little-signed, op::32-little, body::binary>>
  end

  # --- commands -----------------------------------------------------------------------------------------------------

  # mongod takes the first field of the body document as the command name (decoding to a map loses the order)
  defp first_key(<<_flags::32, sections::binary>>), do: section_key(sections)

  defp section_key(<<0, _len::32, _type, rest::binary>>), do: rest |> :binary.split(<<0>>) |> hd()

  defp section_key(<<1, size::32-little-signed, rest::binary>>),
    do: rest |> binary_part(size - 4, byte_size(rest) - size + 4) |> section_key()

  defp command(cmd, store, name \\ nil) do
    name =
      name || Enum.find(@commands, &Map.has_key?(cmd, &1)) || cmd |> Map.keys() |> List.first()

    unless name in ~w(hello isMaster ismaster),
      do: Agent.update(store, &%{&1 | log: [{name, cmd} | &1.log]})

    run(name, cmd, store)
  end

  defp run(name, _cmd, _store) when name in ~w(hello isMaster ismaster) do
    %{
      "ok" => 1.0,
      "helloOk" => true,
      "isWritablePrimary" => true,
      "ismaster" => true,
      "maxWireVersion" => 17,
      "minWireVersion" => 0,
      "maxBsonObjectSize" => 16_777_216,
      "maxMessageSizeBytes" => 48_000_000,
      "maxWriteBatchSize" => 100_000,
      "localTime" => DateTime.utc_now()
    }
  end

  defp run(name, _cmd, _store) when name in ~w(ping endSessions buildInfo killCursors),
    do: %{"ok" => 1.0, "version" => "7.0.0-ket-fake"}

  defp run("find", %{"find" => "slow"} = cmd, _store), do: slow(cmd)
  defp run("aggregate", %{"aggregate" => "slow"} = cmd, _store), do: slow(cmd)

  defp run("find", cmd, store) do
    docs =
      store
      |> docs(cmd["find"])
      |> Enum.filter(&match(&1, cmd["filter"] || %{}))
      |> sort(cmd["sort"])
      |> Enum.drop(cmd["skip"] || 0)
      |> limit(cmd["limit"])
      |> Enum.map(&project(&1, cmd["projection"]))

    cursor(cmd["find"], docs)
  end

  defp run("aggregate", cmd, store) do
    {docs, out} =
      Enum.reduce(cmd["pipeline"], {docs(store, cmd["aggregate"]), nil}, &stage(&1, &2))

    if out do
      Agent.update(store, &put_in(&1, [:colls, out], docs))
      cursor(cmd["aggregate"], [])
    else
      cursor(cmd["aggregate"], docs)
    end
  end

  defp run("count", cmd, store) do
    n = store |> docs(cmd["count"]) |> Enum.count(&match(&1, cmd["query"] || %{}))
    %{"ok" => 1.0, "n" => n}
  end

  defp run("distinct", cmd, store) do
    values =
      store
      |> docs(cmd["distinct"])
      |> Enum.filter(&match(&1, cmd["query"] || %{}))
      |> Enum.map(&get(&1, cmd["key"]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    %{"ok" => 1.0, "values" => values}
  end

  defp run("insert", cmd, store) do
    new = cmd["documents"]
    Agent.update(store, &update_in(&1, [:colls, cmd["insert"]], fn d -> (d || []) ++ new end))
    %{"ok" => 1.0, "n" => length(new)}
  end

  defp run("update", cmd, store) do
    coll = cmd["update"]

    {n, modified, upserted} =
      cmd["updates"]
      |> Enum.with_index()
      |> Enum.reduce({0, 0, []}, fn {u, i}, acc ->
        Agent.get_and_update(store, &update_one(&1, coll, u, i, acc))
      end)

    reply = %{"ok" => 1.0, "n" => n, "nModified" => modified}
    if upserted == [], do: reply, else: Map.put(reply, "upserted", upserted)
  end

  defp run("delete", cmd, store) do
    coll = cmd["delete"]

    n =
      Enum.reduce(cmd["deletes"], 0, fn d, n ->
        Agent.get_and_update(store, &delete_one(&1, coll, d, n))
      end)

    %{"ok" => 1.0, "n" => n}
  end

  defp run(name, _cmd, _store),
    do: %{"ok" => 0.0, "errmsg" => "no such command: '#{name}'", "code" => 59}

  defp update_one(st, coll, u, i, {n, m, ups}) do
    docs = Map.get(st.colls, coll, [])
    matched = Enum.filter(docs, &match(&1, u["q"]))
    matched = if u["multi"], do: matched, else: Enum.take(matched, 1)

    cond do
      matched != [] ->
        changed = Enum.map(matched, &apply_update(&1, u["u"]))
        mods = matched |> Enum.zip(changed) |> Enum.count(fn {a, b} -> a != b end)

        {{n + length(matched), m + mods, ups},
         put_in(st, [:colls, coll], (docs -- matched) ++ changed)}

      u["upsert"] ->
        base = u["q"] |> Enum.reject(fn {k, _} -> String.starts_with?(k, "$") end) |> Map.new()
        doc = base |> Map.put_new("_id", Mongo.object_id()) |> apply_update(u["u"])

        {{n + 1, m, ups ++ [%{"index" => i, "_id" => doc["_id"]}]},
         put_in(st, [:colls, coll], docs ++ [doc])}

      true ->
        {{n, m, ups}, st}
    end
  end

  defp delete_one(st, coll, d, n) do
    docs = Map.get(st.colls, coll, [])
    hits = Enum.filter(docs, &match(&1, d["q"]))
    hits = if d["limit"] == 1, do: Enum.take(hits, 1), else: hits
    {n + length(hits), put_in(st, [:colls, coll], docs -- hits)}
  end

  defp slow(cmd) do
    Process.sleep(cmd["maxTimeMS"] || 0)

    %{
      "ok" => 0.0,
      "errmsg" => "operation exceeded time limit",
      "code" => 50,
      "codeName" => "MaxTimeMSExpired"
    }
  end

  defp cursor(coll, docs),
    do: %{"ok" => 1.0, "cursor" => %{"id" => 0, "ns" => "db.#{coll}", "firstBatch" => docs}}

  defp docs(store, coll), do: Agent.get(store, &Map.get(&1.colls, coll, []))

  defp limit(docs, n) when is_integer(n) and n > 0, do: Enum.take(docs, n)
  defp limit(docs, _), do: docs

  defp sort(docs, nil), do: docs
  defp sort(docs, s) when map_size(s) == 0, do: docs

  defp sort(docs, s) do
    [{k, dir}] = s |> Enum.to_list() |> Enum.take(1)
    Enum.sort_by(docs, &get(&1, k), if(dir < 0, do: :desc, else: :asc))
  end

  defp project(doc, nil), do: doc
  defp project(doc, p) when map_size(p) == 0, do: doc

  defp project(doc, p) do
    keep = for {k, v} <- p, v in [1, true], do: k
    drop_id = p["_id"] in [0, false]
    doc = Map.take(doc, ["_id" | keep])
    if drop_id, do: Map.delete(doc, "_id"), else: doc
  end

  defp stage(%{"$match" => f}, {docs, out}), do: {Enum.filter(docs, &match(&1, f)), out}
  defp stage(%{"$sort" => s}, {docs, out}), do: {sort(docs, s), out}
  defp stage(%{"$skip" => n}, {docs, out}), do: {Enum.drop(docs, n), out}
  defp stage(%{"$limit" => n}, {docs, out}), do: {Enum.take(docs, n), out}
  defp stage(%{"$project" => p}, {docs, out}), do: {Enum.map(docs, &project(&1, p)), out}
  defp stage(%{"$count" => field}, {docs, out}), do: {[%{field => length(docs)}], out}
  defp stage(%{"$out" => coll}, {docs, _out}), do: {docs, coll}

  defp stage(%{"$group" => g}, {docs, out}) do
    key = fn d ->
      if is_binary(g["_id"]), do: get(d, String.trim_leading(g["_id"], "$")), else: g["_id"]
    end

    groups =
      docs
      |> Enum.group_by(key)
      |> Enum.map(fn {id, members} ->
        g
        |> Map.delete("_id")
        |> Map.new(fn {field, %{"$sum" => what}} ->
          {field,
           Enum.reduce(
             members,
             0,
             &(&2 +
                 if(is_binary(what), do: get(&1, String.trim_leading(what, "$")) || 0, else: what))
           )}
        end)
        |> Map.put("_id", id)
      end)

    {groups, out}
  end

  # --- filters and updates ------------------------------------------------------------------------------------------

  defp match(doc, filter) do
    Enum.all?(filter, fn
      {"$and", fs} -> Enum.all?(fs, &match(doc, &1))
      {"$or", fs} -> Enum.any?(fs, &match(doc, &1))
      {k, %{} = cond} when not is_struct(cond) -> ops(get(doc, k), cond, Map.has_key?(doc, k))
      {k, v} -> get(doc, k) == v
    end)
  end

  defp ops(v, cond, present) do
    if Enum.all?(Map.keys(cond), &String.starts_with?(&1, "$")) do
      Enum.all?(cond, fn
        {"$eq", x} -> v == x
        {"$ne", x} -> v != x
        {"$gt", x} -> not is_nil(v) and v > x
        {"$gte", x} -> not is_nil(v) and v >= x
        {"$lt", x} -> not is_nil(v) and v < x
        {"$lte", x} -> not is_nil(v) and v <= x
        {"$in", xs} -> v in xs
        {"$nin", xs} -> v not in xs
        {"$exists", e} -> present == e
      end)
    else
      v == cond
    end
  end

  defp get(doc, path) do
    path
    |> String.split(".")
    |> Enum.reduce(doc, fn k, acc -> if is_map(acc), do: Map.get(acc, k) end)
  end

  defp apply_update(doc, %{} = u) do
    if Enum.any?(Map.keys(u), &String.starts_with?(&1, "$")) do
      Enum.reduce(u, doc, fn
        {"$set", s}, d -> Map.merge(d, s)
        {"$unset", s}, d -> Map.drop(d, Map.keys(s))
        {"$inc", s}, d -> inc(d, s)
      end)
    else
      Map.put(u, "_id", doc["_id"])
    end
  end

  defp inc(doc, s), do: Enum.reduce(s, doc, fn {k, by}, d -> Map.update(d, k, by, &(&1 + by)) end)
end
