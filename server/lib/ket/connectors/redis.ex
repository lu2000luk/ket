defmodule Ket.Connectors.Redis do
  @moduledoc """
  The `redis` connector (Redis, Valkey, KeyDB, Dragonfly; 03 §12.2): `pool_size` Redix connections, picked round
  robin. Settings: `host`, `port` (6379), `database` (0..15 `SELECT`), `tls`. Credentials: optional `username`
  (ACL user) and `password`.

  Every command is checked against the allowlist of the caller's access before it is sent. Read: GET MGET HGET HGETALL HMGET EXISTS
  TTL PTTL TYPE SMEMBERS SISMEMBER SCARD ZSCORE ZRANGE ZRANGEBYSCORE ZCARD LRANGE LLEN STRLEN SCAN (SCAN `COUNT` at
  most 1000). Write adds SET DEL INCRBY HSET HDEL EXPIRE ZADD SADD SREM LPUSH RPUSH. Everything
  else (EVAL*, FUNCTION, CONFIG, FLUSH*, KEYS, MONITOR, SUBSCRIBE, CLIENT, DEBUG, MODULE, ...) is never sent.

  `kind_op` is a helper name with payload `{args: [...]}` (the `RedisClient` of `@ket/script-types`), or `command`
  (`args: [[name, ...]]`, raw reply) and `pipeline` (`args: [[[name, ...], ...]]`, at most 100 commands, raw
  replies with Redis errors as `{"error": message}`). Helpers shape their reply: `hgetall` an object,
  `sismember`/`expire` booleans, `zscore` a number or null, `scan` `{cursor, keys}`, `set` `"OK"` or null (options
  `{pxMs, exSeconds, nx, xx}`), `hset` takes `{field: value}`, `zadd` `[key, score, member]` or `[key, {member:
  score}]`. Replies larger than 4 MiB fail with `connector_error`. Collection reads are bounded by `max_rows` before
  they are sent: an `LRANGE`/`ZRANGE` index range that may cover more elements, and `SMEMBERS`, `HGETALL`,
  `ZRANGEBYSCORE` and option-carrying `ZRANGE` without a `LIMIT` of at most `max_rows`, first ask the element
  count (`LLEN`, `ZCARD`, `SCARD`, `HLEN`, `ZCOUNT`) and fail with `connector_error` above it. Single values (one
  huge string) are not checked before their reply arrives.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  @impl true
  def host(settings), do: settings["host"]

  @read ~w(GET MGET HGET HGETALL HMGET EXISTS TTL PTTL TYPE SMEMBERS SISMEMBER SCARD ZSCORE ZRANGE ZRANGEBYSCORE
    ZCARD LRANGE LLEN STRLEN SCAN)
  @write ~w(SET DEL INCRBY HSET HDEL EXPIRE ZADD SADD SREM LPUSH RPUSH)
  @max_args 1000
  @max_pipeline 100
  @max_scan 1000

  @doc "The read and write command allowlists."
  def allowlist, do: %{read: @read, write: @write}

  @impl true
  def validate(settings, creds) do
    db = settings["database"]

    cond do
      not (is_nil(db) or (is_integer(db) and db in 0..15)) ->
        {:error, "settings.database must be 0..15"}

      not Enum.all?(["username", "password"], &(is_nil(creds[&1]) or is_binary(creds[&1]))) ->
        {:error, "credentials.username and credentials.password must be strings"}

      is_binary(creds["username"]) and not is_binary(creds["password"]) ->
        {:error, "credentials.password is required with a username"}

      true ->
        Driver.validate_target(settings, 6379)
    end
  end

  @impl true
  def start(cfg) do
    conns =
      for _ <- 1..cfg.pool_size do
        {:ok, pid} = Redix.start_link(opts(cfg, sync_connect: false))
        pid
      end

    {:ok, %{conns: List.to_tuple(conns), next: :atomics.new(1, [])}}
  end

  @impl true
  def stop(%{conns: conns}) do
    for pid <- Tuple.to_list(conns), do: Redix.stop(pid)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp opts(cfg, extra) do
    s = cfg.settings
    tls = Driver.tls(cfg)

    [
      host: cfg.ip |> :inet.ntoa() |> to_string(),
      port: Map.get(s, "port", 6379),
      database: s["database"],
      username: cfg.credentials["username"],
      password: cfg.credentials["password"],
      ssl: tls != false,
      socket_opts:
        if(tls, do: tls, else: []) ++ if(tuple_size(cfg.ip) == 8, do: [:inet6], else: []),
      timeout: 5_000,
      backoff_initial: 500,
      backoff_max: 30_000
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Keyword.merge(extra)
  end

  @impl true
  def ping(cfg, timeout) do
    # in a trapping task: a failed sync connect exits the linked Redix process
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

  defp connect_and_ping(cfg, timeout) do
    case Redix.start_link(
           opts(cfg, sync_connect: true, exit_on_disconnection: true, timeout: timeout)
         ) do
      {:ok, pid} ->
        result = pong(Redix.command(pid, ["PING"], timeout: timeout))
        Redix.stop(pid)
        result

      {:error, e} ->
        {:error, Driver.reason(e)}
    end
  end

  defp pong({:ok, "PONG"}), do: :ok
  defp pong({:ok, other}), do: {:error, "unexpected PING reply #{inspect(other)}"}
  defp pong({:error, e}), do: {:error, Driver.reason(e)}

  @impl true
  def query(handle, op, payload, opts) do
    args = Map.get(payload, "args", [])

    with true <- is_list(args) or invalid("args must be a list"),
         {:ok, commands, shape} <- build(op, args),
         :ok <- Enum.reduce_while(commands, :ok, &allowed(&1, opts.access, &2)) do
      send_commands(handle, commands, shape, opts)
    end
  end

  defp send_commands(handle, commands, shape, opts) do
    conn = pick(handle)
    timeout = opts.timeout

    result =
      with :ok <- bounded(conn, commands, opts.max_rows, timeout) do
        case commands do
          [one] when shape != :pipeline -> Redix.command(conn, one, timeout: timeout)
          many -> Redix.pipeline(conn, many, timeout: timeout)
        end
      end

    case result do
      {:error, %Error{} = e} ->
        {:error, e}

      {:ok, reply} ->
        data = reply |> shape(shape) |> Driver.json()

        if Driver.size(data) > Driver.max_bytes(),
          do: {:error, Error.new(:connector_error, "the reply is larger than 4 MiB")},
          else: {:ok, data}

      {:error, %Redix.Error{message: m}} ->
        {:error, Error.new(:connector_error, m)}

      {:error, %Redix.ConnectionError{reason: :timeout}} ->
        {:error, Error.new(:deadline_exceeded, "redis did not answer in time")}

      {:error, %Redix.ConnectionError{} = e} ->
        {:error, {:connect, Driver.reason(e)}}
    end
  catch
    :exit, reason -> {:error, {:connect, Driver.reason(reason)}}
  end

  # Redix buffers a whole reply: ask the element count first where a read could return more than `max` elements
  defp bounded(conn, commands, max, timeout) do
    case commands |> Enum.map(&count_cmd(&1, max)) |> Enum.reject(&is_nil/1) do
      [] ->
        :ok

      checks ->
        with {:ok, counts} <-
               Redix.pipeline(conn, Enum.map(checks, &elem(&1, 0)), timeout: timeout),
             do: checks |> Enum.zip(counts) |> Enum.find_value(:ok, &over(&1, max))
    end
  end

  # a Redis error here (WRONGTYPE) is left to the command itself
  defp over({{_check, count, what}, n}, max) do
    if is_integer(n) and count.(n) > max, do: too_many(what, count.(n), max)
  end

  defp too_many(what, n, max),
    do:
      {:error,
       Error.new(
         :connector_error,
         "#{what} has #{n} elements, more than max_rows (#{max}); ask for a smaller range"
       )}

  # `{count command, fun(count) -> elements returned, label}`, or nil when the reply is bounded already
  defp count_cmd([name | args], max) do
    case {String.upcase(name), args} do
      {op, [k, a, b]} when op in ["LRANGE", "ZRANGE"] ->
        index_range(op, k, int(a), int(b), max)

      {"ZRANGE", [k, _, _ | rest]} ->
        unless limited?(rest, max), do: {["ZCARD", k], & &1, "ZRANGE"}

      {"ZRANGEBYSCORE", [k, lo, hi | rest]} ->
        zcount(k, lo, hi, rest, max)

      {"SMEMBERS", [k]} ->
        {["SCARD", k], & &1, "SMEMBERS"}

      {"HGETALL", [k]} ->
        {["HLEN", k], & &1, "HGETALL"}

      _ ->
        nil
    end
  end

  defp index_range(_op, _k, {:ok, a}, {:ok, b}, max) when a >= 0 and b >= 0 and b - a + 1 <= max,
    do: nil

  defp index_range(op, k, {:ok, a}, {:ok, b}, _max),
    do: {[if(op == "LRANGE", do: "LLEN", else: "ZCARD"), k], &range(&1, a, b), op}

  # not integers: Redis rejects the command itself
  defp index_range(_op, _k, _a, _b, _max), do: nil

  defp zcount(k, lo, hi, rest, max),
    do: unless(limited?(rest, max), do: {["ZCOUNT", k, lo, hi], & &1, "ZRANGEBYSCORE"})

  defp int(v) do
    case Integer.parse(v) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  # the number of elements `start..stop` covers in a list of `len` (Redis index rules, negative from the end)
  defp range(len, a, b) do
    a = if a < 0, do: max(a + len, 0), else: a
    b = if b < 0, do: b + len, else: min(b, len - 1)
    max(b - a + 1, 0)
  end

  defp limited?(opts, max) do
    opts
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.any?(fn [k, _offset, n] ->
      String.upcase(k) == "LIMIT" and match?({:ok, c} when c in 0..max//1, int(n))
    end)
  end

  defp pick(%{conns: conns, next: next}) do
    i = :atomics.add_get(next, 1, 1)
    elem(conns, rem(i, tuple_size(conns)))
  end

  # --- commands ---------------------------------------------------------------------------------------------------

  defp allowed(cmd, access, :ok) do
    name = cmd |> hd() |> String.upcase()

    cond do
      name in @read -> scan_count(name, cmd)
      name in @write and access == :write -> {:cont, :ok}
      name in @write -> {:halt, forbidden("redis #{name} needs write access")}
      true -> {:halt, forbidden("redis #{name} is not allowed for connectors")}
    end
  end

  defp scan_count("SCAN", cmd) do
    # Redis uses the last COUNT: every one must be in range
    counts =
      for [k, v] <- Enum.chunk_every(cmd, 2, 1, :discard), String.upcase(k) == "COUNT", do: v

    if Enum.all?(counts, &match?({n, ""} when n in 1..@max_scan, Integer.parse(&1))),
      do: {:cont, :ok},
      else: {:halt, invalid("SCAN COUNT must be 1..#{@max_scan}")}
  end

  defp scan_count(_name, _cmd), do: {:cont, :ok}

  defp build("command", [cmd]), do: with({:ok, c} <- command(cmd), do: {:ok, [c], :raw})

  defp build("pipeline", [cmds]) when is_list(cmds) and length(cmds) in 1..@max_pipeline do
    Enum.reduce_while(cmds, {:ok, []}, fn cmd, {:ok, acc} ->
      case command(cmd) do
        {:ok, c} -> {:cont, {:ok, [c | acc]}}
        e -> {:halt, e}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc), :pipeline}
      e -> e
    end)
  end

  defp build("pipeline", _),
    do: invalid("pipeline takes one list of 1..#{@max_pipeline} commands")

  defp build(op, args) do
    case helper(String.downcase(op), args) do
      {:ok, cmd, shape} -> with({:ok, c} <- command(cmd), do: {:ok, [c], shape})
      :error -> invalid("redis #{op} is not a known command helper or has invalid arguments")
    end
  end

  defp command([name | _] = cmd) when is_binary(name) and length(cmd) <= @max_args do
    if Enum.all?(cmd, &(is_binary(&1) or is_number(&1))),
      do: {:ok, Enum.map(cmd, &arg/1)},
      else: invalid("redis arguments must be strings or numbers")
  end

  defp command(_),
    do: invalid("a redis command is a list [name, ...args] of at most #{@max_args}")

  defp arg(a) when is_binary(a), do: a
  defp arg(a) when is_integer(a), do: Integer.to_string(a)
  defp arg(a) when is_float(a), do: Float.to_string(a)

  @plain ~w(get exists ttl pttl type smembers scard zcard llen strlen del sadd srem lpush rpush hdel hget)
  defp helper(op, [_ | _] = args) when op in @plain, do: {:ok, [String.upcase(op) | args], :raw}
  defp helper("mget", [keys]) when is_list(keys) and keys != [], do: {:ok, ["MGET" | keys], :raw}
  defp helper("hmget", [k, fields]) when is_list(fields), do: {:ok, ["HMGET", k | fields], :raw}
  defp helper("hgetall", [k]), do: {:ok, ["HGETALL", k], :map}
  defp helper("sismember", [k, m]), do: {:ok, ["SISMEMBER", k, m], :bool}
  defp helper("zscore", [k, m]), do: {:ok, ["ZSCORE", k, m], :number}
  defp helper("zrange", [k, a, b]), do: {:ok, ["ZRANGE", k, a, b], :raw}
  defp helper("zrangebyscore", [k, a, b]), do: {:ok, ["ZRANGEBYSCORE", k, a, b], :raw}
  defp helper("lrange", [k, a, b]), do: {:ok, ["LRANGE", k, a, b], :raw}
  defp helper("incrby", [k, by]) when is_integer(by), do: {:ok, ["INCRBY", k, by], :raw}
  defp helper("expire", [k, s]) when is_integer(s), do: {:ok, ["EXPIRE", k, s], :bool}
  defp helper("set", [k, v]), do: {:ok, ["SET", k, v], :raw}
  defp helper("set", [k, v, %{} = o]), do: {:ok, ["SET", k, v | set_opts(o)], :raw}

  defp helper("hset", [k, %{} = fields]) when map_size(fields) > 0,
    do: {:ok, ["HSET", k | Enum.flat_map(fields, fn {f, v} -> [f, v] end)], :raw}

  defp helper("zadd", [k, score, member]) when is_number(score),
    do: {:ok, ["ZADD", k, score, member], :raw}

  defp helper("zadd", [k, %{} = members]) when map_size(members) > 0,
    do: {:ok, ["ZADD", k | Enum.flat_map(members, fn {m, s} -> [s, m] end)], :raw}

  defp helper("scan", [cursor]), do: helper("scan", [cursor, %{}])

  defp helper("scan", [cursor, %{} = o]) do
    extra =
      Enum.flat_map([{"match", "MATCH"}, {"count", "COUNT"}, {"type", "TYPE"}], fn {k, name} ->
        if o[k], do: [name, o[k]], else: []
      end)

    {:ok, ["SCAN", cursor | extra], :scan}
  end

  defp helper(_op, _args), do: :error

  defp set_opts(o) do
    Enum.flat_map(o, fn
      {"pxMs", ms} when is_integer(ms) -> ["PX", ms]
      {"exSeconds", s} when is_integer(s) -> ["EX", s]
      {"nx", true} -> ["NX"]
      {"xx", true} -> ["XX"]
      _ -> []
    end)
  end

  defp shape(reply, :raw), do: reply
  defp shape(replies, :pipeline), do: Enum.map(replies, &pipeline_reply/1)
  defp shape(nil, :map), do: %{}

  defp shape(flat, :map) when is_list(flat),
    do: flat |> Enum.chunk_every(2) |> Map.new(fn [k, v] -> {k, v} end)

  defp shape(n, :bool), do: n == 1
  defp shape(nil, :number), do: nil

  defp shape(s, :number) when is_binary(s) do
    case Float.parse(s) do
      {f, ""} -> f
      _ -> s
    end
  end

  defp shape([cursor, keys], :scan), do: %{cursor: cursor, keys: keys}
  defp shape(other, _), do: other

  defp pipeline_reply(%Redix.Error{message: m}), do: %{"error" => m}
  defp pipeline_reply(r), do: r

  defp invalid(m), do: {:error, Error.new(:invalid_input, m)}
  defp forbidden(m), do: {:error, Error.new(:forbidden, m)}
end
