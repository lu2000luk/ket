defmodule Ket.Scripts.Observe.Read do
  @moduledoc """
  Reads of `script_invocations` and `script_logs` (03 §14.1) for the `script_invocations.*` and `script_logs.query`
  Ops. Every value is a bound parameter; ids are TypeIDs in and out (`scr_`, `scv_`, `dpl_`, `inv_`, `usr_`).
  Keyset pagination: newest first, `after` is the previous page's `next`.

  `opts`: `:conn` (default `:read`), `:database` (default: the `KET_CH_URL` database, `ket`).
  """

  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @max_limit 200
  @zero "00000000-0000-0000-0000-000000000000"
  @statuses ~w(ok error timeout rejected shed circuit_open killed filtered effect_rejected)
  @levels %{"debug" => 1, "info" => 2, "warn" => 3, "error" => 4}

  @inv_columns """
  toString(inv_id), toUnixTimestamp64Milli(ts), toString(script_id), toString(version_id),
  toString(deployment_id), hook, toString(hook_class), toString(runtime), trigger_id, toString(user_id),
  toString(status), error_name, error_message, error_frame, wall_us, queue_us, cpu_us, bridge_calls, bridge_us,
  effects, attempt, cold, node, proc, log_lines, ctx_ref, request_id, cache, external_ref
  """

  @doc "The invoke statuses stored in `script_invocations.status`."
  def statuses, do: @statuses

  @doc """
  Invocations of `env_id`, newest first. `filters`: `script_id`, `version_id`, `deployment_id`, `hook`, `status`
  (list), `trigger_id`, `user_id`, `inv_id`, `captured` (only rows with a ctx snapshot), `q` (case-insensitive text
  in the hook, error name or message, or the exact trigger id), `min_wall_us`, `from` / `to` (DateTime,
  `[from, to)`), `limit` (1..200, default 50), `after`. `{:ok, %{invocations, next}}`.
  """
  @spec invocations(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def invocations(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, db} <- database(opts),
         {:ok, conds, params} <- inv_filters(filters),
         {:ok, cursor} <- cursor(filters[:after], 2) do
      {conds, params} =
        case cursor do
          nil ->
            {conds, params}

          [at, id] ->
            {[
               "(ts, inv_id) < (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'), {c_id:UUID})"
               | conds
             ], Map.merge(params, %{"c_ts" => at, "c_id" => id})}
        end

      sql = """
      SELECT #{cols()} FROM #{db}.script_invocations
      WHERE #{Enum.join(["env_id = {env:UUID}" | conds], " AND ")}
      ORDER BY ts DESC, inv_id DESC LIMIT {limit:UInt32}
      """

      with {:ok, rows} <-
             query(opts, sql, Map.merge(params, %{"env" => env, "limit" => limit + 1})) do
        page = rows |> Enum.take(limit) |> Enum.map(&inv_row/1)
        next = next_cursor(rows, page, limit, &[&1.raw_id])
        {:ok, %{invocations: Enum.map(page, &Map.delete(&1, :raw_id)), next: next}}
      end
    end
  end

  @doc """
  Per-version health of `script_id` in `env_id` for invocations after `since` (03 §9.5, the canary monitor):
  `{:ok, %{scv_id => %{n, errors, err, p99_us}}}`; `err` is the share of non-`ok` invocations. Filtered rows are
  per-minute aggregates of skipped calls, not invocations, and are left out.
  """
  @spec version_stats(String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def version_stats(env_id, script_id, %DateTime{} = since, opts \\ []) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, scr} <- uuid(script_id, "scr"),
         {:ok, db} <- database(opts) do
      sql = """
      SELECT toString(version_id), count(), countIf(status != 'ok'), quantile(0.99)(wall_us)
      FROM #{db}.script_invocations
      WHERE env_id = {env:UUID} AND script_id = {scr:UUID} AND status != 'filtered'
        AND ts > fromUnixTimestamp64Milli({since:Int64}, 'UTC')
      GROUP BY version_id
      """

      with {:ok, rows} <-
             query(opts, sql, %{"env" => env, "scr" => scr, "since" => ms(since)}) do
        {:ok,
         Map.new(rows, fn [v, n, e, p99] ->
           {id("scv", v), %{n: n, errors: e, err: e / n, p99_us: round(p99)}}
         end)}
      end
    end
  end

  @doc "One invocation of `env_id` by its `inv_` id: `{:ok, row}` or `not_found`."
  @spec invocation(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def invocation(env_id, inv_id, opts \\ []) do
    case invocations(env_id, %{inv_id: inv_id, limit: 1}, opts) do
      {:ok, %{invocations: [row]}} ->
        {:ok, row}

      {:ok, _} ->
        {:error, Error.new(:not_found, "invocation not found")}

      {:error, %Error{code: :invalid_input}} ->
        {:error, Error.new(:not_found, "invocation not found")}

      error ->
        error
    end
  end

  @doc """
  Log lines of `env_id`, newest first (oldest first with `inv_id`, in sequence). `filters`: `inv_id`,
  `script_id`, `version_id`, `level` (minimum: debug, info, warn, error), `q` (case-insensitive substring of the
  message), `spans` (false: leave out the `bridge spans` lines), `from` / `to`, `limit` (1..500 with `inv_id`,
  else 1..200; default 100), `after`. `{:ok, %{logs, next}}`.
  """
  @spec logs(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def logs(env_id, filters, opts \\ []) do
    one? = filters[:inv_id] != nil
    limit = min(filters[:limit] || 100, if(one?, do: 600, else: @max_limit))
    dir = if one?, do: "ASC", else: "DESC"
    cmp = if one?, do: ">", else: "<"

    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, db} <- database(opts),
         {:ok, conds, params} <- log_filters(filters),
         {:ok, cursor} <- cursor(filters[:after], 3) do
      {conds, params} =
        case cursor do
          nil ->
            {conds, params}

          [at, id, seq] ->
            {[
               "(ts, inv_id, seq) #{cmp} (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'), {c_id:UUID}, {c_seq:UInt16})"
               | conds
             ], Map.merge(params, %{"c_ts" => at, "c_id" => id, "c_seq" => seq})}
        end

      sql = """
      SELECT toUnixTimestamp64Milli(ts), toString(inv_id), toString(script_id), toString(version_id), seq,
             toString(level), message, attrs
      FROM #{db}.script_logs
      WHERE #{Enum.join(["env_id = {env:UUID}" | conds], " AND ")}
      ORDER BY ts #{dir}, inv_id #{dir}, seq #{dir} LIMIT {limit:UInt32}
      """

      with {:ok, rows} <-
             query(opts, sql, Map.merge(params, %{"env" => env, "limit" => limit + 1})) do
        page = rows |> Enum.take(limit) |> Enum.map(&log_row/1)
        next = next_cursor(rows, page, limit, &[&1.raw_id, &1.seq])
        {:ok, %{logs: Enum.map(page, &Map.delete(&1, :raw_id)), next: next}}
      end
    end
  end

  @doc "The `ctx_ref`s of `env_id` matching `filters` (`user_id`), for DSR erasure."
  @spec capture_refs(String.t(), map(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def capture_refs(env_id, %{user_id: user_id}, opts \\ []) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, user} <- uuid(user_id, "usr"),
         {:ok, db} <- database(opts) do
      sql = """
      SELECT DISTINCT ctx_ref FROM #{db}.script_invocations
      WHERE env_id = {env:UUID} AND user_id = {user:UUID} AND ctx_ref != ''
      """

      with {:ok, rows} <- query(opts, sql, %{"env" => env, "user" => user}),
           do: {:ok, Enum.map(rows, &hd/1)}
    end
  end

  @doc "The `ctx_ref`s captured between 10 and 7 days ago, every environment (03 §14.3 lifecycle)."
  @spec expired_refs(keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def expired_refs(opts \\ []) do
    with {:ok, db} <- database(opts) do
      sql = """
      SELECT DISTINCT ctx_ref FROM #{db}.script_invocations
      WHERE ctx_ref != '' AND ts >= now64(3) - INTERVAL 10 DAY AND ts < now64(3) - INTERVAL 7 DAY
      """

      with {:ok, rows} <- query(opts, sql, %{}), do: {:ok, Enum.map(rows, &hd/1)}
    end
  end

  @doc """
  One stored event of `env_id` by its uuid (or `evt_` id), for replay (03 §14.4): `{:ok, %{name, ts, received_at,
  props, session_id, device_id, user_id (usr_), app_user_id, anonymous_id, context}}` or `not_found`.
  """
  @spec event(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def event(env_id, event_id, opts \\ []) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, id} <- event_uuid(event_id),
         {:ok, db} <- database(opts) do
      sql = """
      SELECT event, toString(uuid), toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(received_at),
             toJSONString(properties), toString(session_id), toString(device_id), toString(user_id), app_user_id,
             anonymous_id, os, browser, device_type, country_code, url, app_version, locale
      FROM #{db}.events WHERE env_id = {env:UUID} AND uuid = {id:UUID} LIMIT 1
      """

      case query(opts, sql, %{"env" => env, "id" => id}) do
        {:ok,
         [[name, uuid, ts, rec, props, ses, dev, user, app, anon, os, br, dt, cc, url, av, loc]]} ->
          {:ok,
           %{
             name: name,
             uuid: uuid,
             ts: ts,
             received_at: rec,
             props:
               case Jason.decode(props) do
                 {:ok, %{} = p} -> p
                 _ -> %{}
               end,
             session_id: blank_uuid(ses),
             device_id: blank_uuid(dev),
             user_id: id("usr", user),
             app_user_id: blank(app),
             anonymous_id: blank(anon),
             context:
               %{
                 os: os,
                 browser: br,
                 deviceType: dt,
                 country: cc,
                 url: url,
                 appVersion: av,
                 locale: loc
               }
               |> Map.reject(fn {_, v} -> v in [nil, ""] end)
           }}

        {:ok, []} ->
          {:error, Error.new(:not_found, "event not found")}

        error ->
          error
      end
    end
  end

  @doc """
  Up to `n` stored `name` events of `env_id` since `since` (epoch ms) as uuids, a sample spread over the window
  (ordered by a hash of the uuid, so the same data gives the same sample), for `scripts.test_cases` (07 §5.9).
  """
  @spec sample_events(String.t(), String.t(), integer(), pos_integer(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def sample_events(env_id, name, since, n, opts \\ []) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, db} <- database(opts) do
      sql = """
      SELECT toString(uuid) FROM #{db}.events
      WHERE env_id = {env:UUID} AND event = {name:String} AND ts >= fromUnixTimestamp64Milli({since:Int64})
      ORDER BY cityHash64(uuid) LIMIT {n:UInt32}
      """

      with {:ok, rows} <-
             query(opts, sql, %{"env" => env, "name" => name, "since" => since, "n" => n}),
           do: {:ok, Enum.map(rows, &hd/1)}
    end
  end

  defp event_uuid("evt_" <> rest = id) do
    case Ket.ID.decode(id, "evt") do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> event_uuid(rest)
    end
  end

  defp event_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, u} ->
        {:ok, u}

      :error ->
        with 32 <- byte_size(id),
             {:ok, bin} <- Base.decode16(id, case: :mixed) do
          Ecto.UUID.load(bin)
        else
          _ -> {:error, Error.new(:not_found, "event not found")}
        end
    end
  end

  defp event_uuid(_), do: {:error, Error.new(:not_found, "event not found")}

  defp blank_uuid(u) when u in [nil, @zero], do: nil
  defp blank_uuid(u), do: u
  defp blank(s) when s in [nil, ""], do: nil
  defp blank(s), do: s

  # --- filters --------------------------------------------------------------------------------------------------

  @q_clause "(positionCaseInsensitiveUTF8(hook, {q:String}) > 0 OR " <>
              "positionCaseInsensitiveUTF8(error_name, {q:String}) > 0 OR " <>
              "positionCaseInsensitiveUTF8(error_message, {q:String}) > 0 OR trigger_id = {q:String})"

  defp inv_filters(f) do
    [
      {:script_id, "script_id = {script:UUID}", "script", "scr"},
      {:version_id, "version_id = {version:UUID}", "version", "scv"},
      {:deployment_id, "deployment_id = {dpl:UUID}", "dpl", "dpl"},
      {:user_id, "user_id = {user:UUID}", "user", "usr"},
      {:inv_id, "inv_id = {inv:UUID}", "inv", "inv"}
    ]
    |> id_filters(f)
    |> and_then(fn {conds, params} ->
      {conds, params} =
        [
          {f[:hook], "hook = {hook:String}", "hook"},
          {f[:trigger_id], "trigger_id = {trigger:String}", "trigger"},
          {blank(f[:q]), @q_clause, "q"},
          {f[:min_wall_us], "wall_us >= {min_wall:UInt64}", "min_wall"},
          {f[:from] && ms(f[:from]), "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
           "from"},
          {f[:to] && ms(f[:to]), "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')", "to"}
        ]
        |> plain_filters({conds, params})

      conds = if f[:captured] == true, do: ["ctx_ref != ''" | conds], else: conds

      status_filter(f[:status], conds, params)
    end)
  end

  defp status_filter(s, conds, params) when s in [nil, []], do: {:ok, conds, params}

  defp status_filter(statuses, conds, params) when is_list(statuses) do
    if Enum.all?(statuses, &(&1 in @statuses)),
      do:
        {:ok, ["toString(status) IN {statuses:Array(String)}" | conds],
         Map.put(params, "statuses", statuses)},
      else: {:error, Error.new(:invalid_input, "unknown status", %{allowed: @statuses})}
  end

  defp log_filters(f) do
    [
      {:script_id, "script_id = {script:UUID}", "script", "scr"},
      {:version_id, "version_id = {version:UUID}", "version", "scv"},
      {:inv_id, "inv_id = {inv:UUID}", "inv", "inv"}
    ]
    |> id_filters(f)
    |> and_then(fn {conds, params} ->
      {conds, params} =
        [
          {f[:q], "positionCaseInsensitiveUTF8(message, {q:String}) > 0", "q"},
          {f[:from] && ms(f[:from]), "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
           "from"},
          {f[:to] && ms(f[:to]), "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')", "to"}
        ]
        |> plain_filters({conds, params})

      conds = if f[:spans] == false, do: ["message != 'bridge spans'" | conds], else: conds

      level_filter(f[:level], conds, params)
    end)
  end

  defp level_filter(nil, conds, params), do: {:ok, conds, params}

  defp level_filter(level, conds, params) do
    case Map.fetch(@levels, level) do
      # by name: an enum's number is ClickHouse's (DuckDB's ENUM has no cast to a number)
      {:ok, n} ->
        names = for {name, v} <- @levels, v >= n, do: name

        {:ok, ["has({levels:Array(String)}, toString(level))" | conds],
         Map.put(params, "levels", Enum.sort(names))}

      :error ->
        {:error, Error.new(:invalid_input, "level must be debug, info, warn or error")}
    end
  end

  defp id_filters(specs, f) do
    Enum.reduce_while(specs, {:ok, {[], %{}}}, fn {key, clause, name, prefix}, {:ok, {cs, ps}} ->
      id_filter(f[key], key, prefix, fn u -> {[clause | cs], Map.put(ps, name, u)} end, {cs, ps})
    end)
  end

  defp id_filter(nil, _key, _prefix, _add, acc), do: {:cont, {:ok, acc}}

  defp id_filter(id, key, prefix, add, _acc) do
    case uuid(id, prefix) do
      {:ok, u} -> {:cont, {:ok, add.(u)}}
      {:error, _} -> {:halt, {:error, Error.new(:invalid_input, "invalid #{key}")}}
    end
  end

  # the keyset cursor of the page's last row when there is a next page
  defp next_cursor(rows, page, limit, key) do
    if length(rows) > limit do
      l = List.last(page)
      encode_cursor([DateTime.to_unix(l.ts, :millisecond) | key.(l)])
    end
  end

  defp and_then({:ok, acc}, fun), do: fun.(acc)
  defp and_then(error, _fun), do: error

  defp plain_filters(specs, acc) do
    Enum.reduce(specs, acc, fn
      {nil, _, _}, acc -> acc
      {v, clause, name}, {cs, ps} -> {[clause | cs], Map.put(ps, name, v)}
    end)
  end

  # --- rows -----------------------------------------------------------------------------------------------------

  defp cols, do: String.trim(@inv_columns)

  defp inv_row([
         inv,
         ts,
         script,
         version,
         dpl,
         hook,
         class,
         runtime,
         trigger,
         user,
         status,
         ename,
         emsg,
         eframe,
         wall,
         queue,
         cpu,
         calls,
         bus,
         effects,
         attempt,
         cold,
         node,
         proc,
         lines,
         ref,
         rid,
         cache,
         external
       ]) do
    %{
      raw_id: inv,
      inv_id: id("inv", inv),
      ts: DateTime.from_unix!(ts, :millisecond),
      script_id: id("scr", script),
      version_id: id("scv", version),
      deployment_id: id("dpl", dpl),
      hook: hook,
      hook_class: class,
      runtime: runtime,
      trigger_id: trigger,
      user_id: id("usr", user),
      status: status,
      error: if(ename == "", do: nil, else: %{name: ename, message: emsg, frame: eframe}),
      wall_us: wall,
      queue_us: queue,
      cpu_us: cpu,
      bridge_calls: calls,
      bridge_us: bus,
      effects: effects,
      attempt: attempt,
      cold: cold in [true, 1],
      node: node,
      proc: proc,
      log_lines: lines,
      ctx_ref: if(ref == "", do: nil, else: ref),
      request_id: if(rid == "", do: nil, else: rid),
      cache: if(cache == "", do: nil, else: cache),
      external_ref: if(external == "", do: nil, else: external)
    }
  end

  defp log_row([ts, inv, script, version, seq, level, message, attrs]) do
    %{
      raw_id: inv,
      ts: DateTime.from_unix!(ts, :millisecond),
      inv_id: id("inv", inv),
      script_id: id("scr", script),
      version_id: id("scv", version),
      seq: seq,
      level: level,
      message: message,
      attrs:
        case Jason.decode(attrs) do
          {:ok, a} -> a
          _ -> nil
        end
    }
  end

  defp id(_prefix, nil), do: nil
  defp id(_prefix, "\\N"), do: nil
  defp id(_prefix, @zero), do: nil

  defp id(prefix, uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, bin} -> Ket.ID.encode(prefix, bin)
      :error -> nil
    end
  end

  defp uuid(id, prefix) do
    with true <- is_binary(id),
         {:ok, bin} <- Ket.ID.decode(id, prefix),
         {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid #{prefix}_ id")}
    end
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  defp encode_cursor(parts), do: parts |> Enum.join(":") |> Base.url_encode64(padding: false)

  defp cursor(nil, _n), do: {:ok, nil}

  defp cursor(s, n) when is_binary(s) do
    with {:ok, raw} <- Base.url_decode64(s, padding: false),
         parts when length(parts) == n <- String.split(raw, ":"),
         [ms | rest] = parts,
         {at, ""} <- Integer.parse(ms),
         {:ok, id} <- Ecto.UUID.cast(hd(rest)),
         {:ok, tail} <- ints(tl(rest)) do
      {:ok, [at, id | tail]}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid after cursor")}
    end
  end

  defp cursor(_, _), do: {:error, Error.new(:invalid_input, "invalid after cursor")}

  defp ints(l) do
    Enum.reduce_while(l, {:ok, []}, fn s, {:ok, acc} ->
      case Integer.parse(s) do
        {n, ""} -> {:cont, {:ok, acc ++ [n]}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  @doc "The database `Ket.Analytics.CH.Migrator` created for `KET_CH_URL` (`ket` when it names none)."
  def database(opts \\ []) do
    db =
      opts[:database] ||
        case Application.get_env(:ket, :boot, [])
             |> Keyword.get(:ch_url)
             |> then(&(&1 && URI.parse(&1).path)) do
          p when p in [nil, "", "/"] -> "ket"
          p -> String.trim_leading(p, "/")
        end

    if db =~ @ident, do: {:ok, db}, else: {:error, Error.new(:internal, "invalid database name")}
  end
end
