defmodule Ket.Test.FakeRedis do
  @moduledoc """
  A RESP2 server for connector tests (no Redis container, Milestone B ruling): strings, hashes, sets, lists, sorted
  sets, TTLs, AUTH (optional `password`/`username`), SELECT (one keyspace per db), SCAN (one page) and a log of
  every command received. `GET __block__` holds its reply until `release/1`, telling `notify` `{:fake_redis_blocked,
  conn_pid}` first.
  """
  use Boundary, deps: [], exports: []

  defstruct [:port, :store, :listener]

  def start(opts \\ []) do
    {:ok, store} =
      Agent.start(fn ->
        %{
          data: %{},
          ttl: %{},
          log: [],
          blocked: [],
          password: opts[:password],
          username: opts[:username]
        }
      end)

    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    notify = opts[:notify]
    acceptor = spawn(fn -> accept(l, store, notify) end)
    :ok = :gen_tcp.controlling_process(l, acceptor)
    %__MODULE__{port: port, store: store, listener: acceptor}
  end

  def stop(%__MODULE__{store: store, listener: l}) do
    Process.exit(l, :kill)
    Agent.stop(store)
  end

  @doc "Every command received, oldest first, names upcased."
  def commands(%__MODULE__{store: s}), do: Agent.get(s, &Enum.reverse(&1.log))

  def put(%__MODULE__{store: s}, key, value, db \\ 0),
    do: Agent.update(s, &put_in(&1, [:data, {db, key}], value))

  def get(%__MODULE__{store: s}, key, db \\ 0), do: Agent.get(s, &get_in(&1, [:data, {db, key}]))

  def release(%__MODULE__{store: s}) do
    for pid <- Agent.get_and_update(s, &{&1.blocked, %{&1 | blocked: []}}),
        do: send(pid, :release)

    :ok
  end

  defp accept(l, store, notify) do
    case :gen_tcp.accept(l) do
      {:ok, sock} ->
        pid =
          spawn(fn ->
            receive(do: (:go -> loop(sock, store, notify, %{db: 0, auth: nil}, "")))
          end)

        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, :go)
        accept(l, store, notify)

      {:error, _} ->
        :ok
    end
  end

  defp loop(sock, store, notify, conn, buf) do
    case parse(buf) do
      {:ok, cmd, rest} ->
        {reply, conn} = handle(cmd, store, notify, conn)
        :ok = :gen_tcp.send(sock, encode(reply))
        loop(sock, store, notify, conn, rest)

      :more ->
        case :gen_tcp.recv(sock, 0) do
          {:ok, data} -> loop(sock, store, notify, conn, buf <> data)
          {:error, _} -> :ok
        end
    end
  end

  # --- RESP ----------------------------------------------------------------------------------------------------

  defp parse("*" <> _ = buf) do
    with [n, rest] <- :binary.split(buf, "\r\n"),
         {count, ""} <- Integer.parse(String.trim_leading(n, "*")) do
      args(rest, count, [])
    else
      _ -> :more
    end
  end

  defp parse(_), do: :more

  defp args(rest, 0, acc), do: {:ok, Enum.reverse(acc), rest}

  defp args("$" <> _ = buf, n, acc) do
    with [len, rest] <- :binary.split(buf, "\r\n"),
         {size, ""} <- Integer.parse(String.trim_leading(len, "$")),
         <<arg::binary-size(^size), "\r\n", rest::binary>> <- rest do
      args(rest, n - 1, [arg | acc])
    else
      _ -> :more
    end
  end

  defp args(_, _, _), do: :more

  defp encode({:simple, s}), do: "+#{s}\r\n"
  defp encode({:err, s}), do: "-#{s}\r\n"
  defp encode(n) when is_integer(n), do: ":#{n}\r\n"
  defp encode(nil), do: "$-1\r\n"
  defp encode(s) when is_binary(s), do: "$#{byte_size(s)}\r\n#{s}\r\n"
  defp encode(l) when is_list(l), do: ["*#{length(l)}\r\n" | Enum.map(l, &encode/1)]

  # --- commands ----------------------------------------------------------------------------------------------------

  defp handle([name | args], store, notify, conn) do
    name = String.upcase(name)
    Agent.update(store, &%{&1 | log: [[name | args] | &1.log]})
    %{password: pw, username: user} = Agent.get(store, &Map.take(&1, [:password, :username]))

    cond do
      name == "AUTH" -> auth(args, user, pw, conn)
      pw != nil and conn.auth != :ok -> {{:err, "NOAUTH Authentication required."}, conn}
      name == "SELECT" -> {{:simple, "OK"}, %{conn | db: String.to_integer(hd(args))}}
      true -> {run(name, args, store, notify, conn.db), conn}
    end
  end

  defp auth([p], nil, p, conn), do: {{:simple, "OK"}, %{conn | auth: :ok}}
  defp auth([u, p], u, p, conn), do: {{:simple, "OK"}, %{conn | auth: :ok}}
  defp auth(_, _, _, conn), do: {{:err, "WRONGPASS invalid username-password pair"}, conn}

  defp run("PING", _, _s, _n, _db), do: {:simple, "PONG"}

  defp run("GET", ["__block__"], s, notify, _db) do
    me = self()
    Agent.update(s, &%{&1 | blocked: [me | &1.blocked]})
    if notify, do: send(notify, {:fake_redis_blocked, self()})
    receive do: (:release -> "released")
  end

  defp run(name, args, s, _notify, db), do: Agent.get_and_update(s, &cmd(name, args, db, &1))

  # one clause per command: `{reply, state}`; `v/3` reads and `store/4` writes a key of database `db`
  defp cmd("GET", [key], db, st), do: {str(v(st, db, key)), st}
  defp cmd("MGET", keys, db, st), do: {Enum.map(keys, &str(v(st, db, &1))), st}

  defp cmd("SET", [key, val | opts], db, st) do
    opts = Enum.map(opts, &String.upcase/1)
    exists = Map.has_key?(st.data, {db, key})

    if ("NX" in opts and exists) or ("XX" in opts and not exists),
      do: {nil, st},
      else: {{:simple, "OK"}, store(st, db, key, val)}
  end

  defp cmd("DEL", keys, db, st),
    do:
      {Enum.count(keys, &Map.has_key?(st.data, {db, &1})),
       %{st | data: Map.drop(st.data, Enum.map(keys, &{db, &1}))}}

  defp cmd("EXISTS", keys, db, st), do: {Enum.count(keys, &Map.has_key?(st.data, {db, &1})), st}

  defp cmd("INCRBY", [key, by], db, st) do
    n = String.to_integer(v(st, db, key) || "0") + String.to_integer(by)
    {n, store(st, db, key, Integer.to_string(n))}
  end

  defp cmd("STRLEN", [key], db, st), do: {byte_size(v(st, db, key) || ""), st}

  defp cmd("HSET", [key | pairs], db, st) do
    h = v(st, db, key) || %{}
    new = pairs |> Enum.chunk_every(2) |> Map.new(fn [f, x] -> {f, x} end)
    {map_size(Map.drop(new, Map.keys(h))), store(st, db, key, Map.merge(h, new))}
  end

  defp cmd("HGET", [key, f], db, st), do: {(v(st, db, key) || %{})[f], st}
  defp cmd("HMGET", [key | fs], db, st), do: {Enum.map(fs, &(v(st, db, key) || %{})[&1]), st}

  defp cmd("HGETALL", [key], db, st),
    do: {Enum.flat_map(v(st, db, key) || %{}, fn {f, x} -> [f, x] end), st}

  defp cmd("HLEN", [key], db, st), do: {map_size(v(st, db, key) || %{}), st}

  defp cmd("HDEL", [key | fs], db, st) do
    h = v(st, db, key) || %{}
    {Enum.count(fs, &Map.has_key?(h, &1)), store(st, db, key, Map.drop(h, fs))}
  end

  defp cmd("SADD", [key | ms], db, st) do
    set = v(st, db, key) || MapSet.new()
    added = ms |> Enum.uniq() |> Enum.count(&(not MapSet.member?(set, &1)))
    {added, store(st, db, key, MapSet.union(set, MapSet.new(ms)))}
  end

  defp cmd("SMEMBERS", [key], db, st),
    do: {(v(st, db, key) || MapSet.new()) |> MapSet.to_list() |> Enum.sort(), st}

  defp cmd("SISMEMBER", [key, m], db, st),
    do: {if(MapSet.member?(v(st, db, key) || MapSet.new(), m), do: 1, else: 0), st}

  defp cmd("SCARD", [key], db, st), do: {MapSet.size(v(st, db, key) || MapSet.new()), st}

  defp cmd("ZADD", [key | pairs], db, st) do
    z = v(st, db, key) || %{}
    new = pairs |> Enum.chunk_every(2) |> Map.new(fn [sc, m] -> {m, sc} end)
    {map_size(Map.drop(new, Map.keys(z))), store(st, db, key, Map.merge(z, new))}
  end

  defp cmd("ZSCORE", [key, m], db, st), do: {(v(st, db, key) || %{})[m], st}
  defp cmd("ZCARD", [key], db, st), do: {map_size(v(st, db, key) || %{}), st}

  defp cmd("ZRANGE", [key, a, b], db, st) do
    members =
      (v(st, db, key) || %{})
      |> Enum.sort_by(fn {_m, sc} -> String.to_integer(sc) end)
      |> Enum.map(&elem(&1, 0))

    {slice(members, a, b), st}
  end

  defp cmd("RPUSH", [key | vs], db, st) do
    l = (v(st, db, key) || []) ++ vs
    {length(l), store(st, db, key, l)}
  end

  defp cmd("LPUSH", [key | vs], db, st) do
    l = Enum.reverse(vs) ++ (v(st, db, key) || [])
    {length(l), store(st, db, key, l)}
  end

  defp cmd("LRANGE", [key, a, b], db, st), do: {slice(v(st, db, key) || [], a, b), st}
  defp cmd("LLEN", [key], db, st), do: {length(v(st, db, key) || []), st}

  defp cmd("EXPIRE", [key, secs], db, st) do
    if Map.has_key?(st.data, {db, key}),
      do: {1, put_in(st, [:ttl, {db, key}], String.to_integer(secs))},
      else: {0, st}
  end

  defp cmd("TTL", [key], db, st), do: {ttl(st, {db, key}), st}
  defp cmd("TYPE", [key], db, st), do: {{:simple, type(v(st, db, key))}, st}

  defp cmd("SCAN", [_cursor | _opts], db, st),
    do: {["0", Enum.sort(for({{^db, key}, _} <- st.data, do: key))], st}

  defp cmd(name, _args, _db, st), do: {{:err, "ERR unknown command '#{name}'"}, st}

  defp v(st, db, key), do: st.data[{db, key}]
  defp store(st, db, key, val), do: put_in(st, [:data, {db, key}], val)

  defp str(v) when is_binary(v) or is_nil(v), do: v
  defp str(_), do: nil

  defp ttl(st, key) do
    cond do
      not Map.has_key?(st.data, key) -> -2
      Map.has_key?(st.ttl, key) -> st.ttl[key]
      true -> -1
    end
  end

  defp type(nil), do: "none"
  defp type(v) when is_binary(v), do: "string"
  defp type(v) when is_list(v), do: "list"
  defp type(%MapSet{}), do: "set"
  defp type(%{}), do: "hash"

  defp slice(list, a, b) do
    {a, b} = {String.to_integer(a), String.to_integer(b)}
    b = if b < 0, do: length(list) + b, else: b
    Enum.slice(list, a..b//1)
  end
end
