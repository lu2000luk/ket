defmodule Ket.Otel.Read do
  @moduledoc """
  Reads of the customer telemetry the OTLP receiver stores (12 §6.4, #237): `traces/3` (the `otel_traces` rollup, a
  trace's rows merged by `trace_id`, newest first, with a duration histogram and the services on the first page),
  `trace/3` (a trace's spans from `otel_spans` plus the AI proxy requests and crash occurrences that carry its trace
  id) and `logs/3` (`otel_logs` search). Metrics are `Ket.Otel.Metrics`.

  The statements are ClickHouse-flavoured like every analytics reader: `Ket.Analytics` runs them on ClickHouse,
  DuckDB (its compat shim) and Doris (`Ket.Analytics.Doris.Compat`); `statement/3` builds each one without running
  it, for the per-dialect goldens. Every value is a bound parameter. Ids are TypeIDs out (`usr_`, `air_`, `iss_`)
  and lowercase hex trace / span ids as stored.

  `opts`: `:conn` (default `:read`), `:database` (default `Ket.Analytics.database/0`), `:mask_pii` (true:
  `distinct_id` is nil).
  """

  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @hex ~r/\A[0-9a-f]{32}\z/
  @zero "00000000-0000-0000-0000-000000000000"
  @max_limit 200
  @max_spans 5000
  @max_links 100

  @kinds %{
    0 => "unspecified",
    1 => "internal",
    2 => "server",
    3 => "client",
    4 => "producer",
    5 => "consumer"
  }
  @statuses %{0 => "unset", 1 => "ok", 2 => "error"}

  @doc "Span kinds by their OTLP number."
  def kinds, do: @kinds

  @doc """
  Traces of `env_id` that started in `[from, to)`, newest first. `filters`: `from` / `to` (DateTime, required),
  `service` (the root span's service), `q` (case-insensitive text in the root span's name), `min_duration_ms`,
  `max_duration_ms`, `errors` (true: only traces with an error span), `user_uuid` (traces with a span of that user),
  `trace_id`, `name` (the root span's exact name), `order` (`:slowest`: longest first, one page, no `after`),
  `limit` (1..200, default 50), `after`. `{:ok, %{traces, next, histogram, services}}`; `histogram`
  (`[%{min_ms, max_ms, count}]`, power-of-two buckets) and `services` come with the first page only (nil after).
  """
  @spec traces(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def traces(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)
    filters = if opts[:from_spans], do: Map.put(filters, :from_spans, true), else: filters

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, cursor} <- cursor(filters[:after]),
         {:ok, rows} <- run(opts, statement(:traces, {env, db}, {filters, cursor, limit})) do
      page = rows |> Enum.take(limit) |> Enum.map(&trace_row(&1, opts))

      next =
        if length(rows) > limit and filters[:order] != :slowest,
          do: encode_cursor(List.last(page))

      with {:ok, extra} <- first_page(cursor, {env, db}, filters, opts),
           do: {:ok, Map.merge(%{traces: page, next: next}, extra)}
    end
  end

  defp first_page(nil, ed, filters, opts) do
    with {:ok, hist} <- run(opts, statement(:histogram, ed, filters)),
         {:ok, services} <- run(opts, statement(:services, ed, filters)) do
      {:ok, %{histogram: histogram(hist), services: Enum.map(services, &hd/1)}}
    end
  end

  defp first_page(_cursor, _ed, _filters, _opts), do: {:ok, %{histogram: nil, services: nil}}

  # bucket i holds durations in [2^i, 2^(i+1)) ms (0 also counts in bucket 0)
  defp histogram(rows) do
    for [b, n] <- Enum.sort_by(rows, &hd/1) do
      i = trunc(b)

      %{
        min_ms: if(i == 0, do: 0, else: Integer.pow(2, i)),
        max_ms: Integer.pow(2, i + 1),
        count: n
      }
    end
  end

  @doc """
  One trace of `env_id` by its 32-character hex id: `{:ok, %{trace_id, start, start_ns, duration_ms, span_count,
  error_count, services, spans, truncated, ai_requests, crashes}}` (spans in start order with `offset_ns` from the
  trace's start; the first #{@max_spans}) or `not_found`. `filters`: `from` / `to` (DateTime) bound the read;
  `links` (default `[:ai_requests, :crashes]`) names the linked rows to read.
  """
  @spec trace(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def trace(env_id, trace_id, filters \\ %{}, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, tid} <- trace_hex(trace_id),
         {:ok, rows} <- run(opts, statement(:spans, {env, db}, {tid, filters})) do
      case rows do
        [] -> {:error, Error.new(:not_found, "trace not found")}
        rows -> with_links(spans(tid, rows, opts), {env, db}, filters, opts)
      end
    end
  end

  defp spans(tid, rows, opts) do
    spans = rows |> Enum.take(@max_spans) |> Enum.map(&span_row(&1, opts))
    start = spans |> Enum.map(& &1.start_ns) |> Enum.min()
    finish = spans |> Enum.map(&(&1.start_ns + &1.duration_ns)) |> Enum.max()

    %{
      trace_id: tid,
      start: DateTime.from_unix!(div(start, 1_000_000), :millisecond),
      duration_ms: (finish - start) / 1_000_000,
      start_ns: start,
      span_count: length(spans),
      error_count: Enum.count(spans, &(&1.status == "error")),
      services: spans |> Enum.map(& &1.service) |> Enum.uniq(),
      spans:
        Enum.map(
          spans,
          &(&1 |> Map.put(:offset_ns, &1.start_ns - start) |> Map.delete(:start_ns))
        ),
      truncated: length(rows) > @max_spans
    }
  end

  defp with_links(trace, ed, filters, opts) do
    links = Map.get(filters, :links, [:ai_requests, :crashes])

    with {:ok, ai} <- link(:ai_requests in links, :ai_requests, ed, trace.trace_id, opts),
         {:ok, crashes} <- link(:crashes in links, :crashes, ed, trace.trace_id, opts) do
      {:ok,
       Map.merge(trace, %{
         ai_requests: ai && Enum.map(ai, &ai_row/1),
         crashes: crashes && Enum.map(crashes, &crash_row/1)
       })}
    end
  end

  defp link(false, _kind, _ed, _tid, _opts), do: {:ok, nil}
  defp link(true, kind, ed, tid, opts), do: run(opts, statement(kind, ed, tid))

  @doc """
  Log records of `env_id`, newest first. `filters`: `from` / `to` (DateTime, required), `severity` (minimum
  severity number, 1..24), `service`, `q` (case-insensitive text in the body), `trace_id`, `span_id`, `user_uuid`,
  `attributes` and `resource` (record and resource attributes, `[{key, value}]`, all must equal), `limit`
  (1..500, default 100), `after`.
  `{:ok, %{logs, next}}`; with `opts` `time_ns: true` each record keeps its `time_ns` (the federation merges by it).
  """
  @spec logs(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def logs(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 100, 500)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, cursor} <- cursor(filters[:after]),
         {:ok, rows} <- run(opts, statement(:logs, {env, db}, {filters, cursor, limit})) do
      page = rows |> Enum.take(limit) |> Enum.map(&log_row(&1, opts))
      next = if length(rows) > limit, do: encode_log_cursor(List.last(page))
      logs = if opts[:time_ns], do: page, else: Enum.map(page, &Map.delete(&1, :time_ns))
      {:ok, %{logs: logs, next: next}}
    end
  end

  @doc """
  The spans of several traces of `env_id` (lowercase hex ids), each with its absolute `start_ns`, in start order:
  `{:ok, %{spans: %{trace_id => [span]}, truncated}}` (at most `:max_spans` in all, default #{@max_spans * 10}).
  `filters`: `from` / `to` (DateTime) bound the read. The Tempo and Jaeger query APIs (21 §5.3.2) answer from it.
  """
  @spec spans_in(String.t(), [String.t()], map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def spans_in(env_id, tids, filters \\ %{}, opts \\ []) do
    max = Keyword.get(opts, :max_spans, @max_spans * 10)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, rows} <- spans_in_rows(tids, {env, db}, filters, max, opts) do
      spans =
        rows
        |> Enum.take(max)
        |> Enum.group_by(&hd/1, &span_row(tl(&1), opts))

      {:ok, %{spans: spans, truncated: length(rows) > max}}
    end
  end

  defp spans_in_rows([], _ed, _filters, _max, _opts), do: {:ok, []}

  defp spans_in_rows(tids, ed, filters, max, opts),
    do: run(opts, statement(:spans_in, ed, {tids, filters, max}))

  # ---- statements ----

  @doc """
  The statement (`%{sql, params, settings}`) of one read, for `run/2` and the goldens: `kind` is `:traces`,
  `:histogram`, `:services`, `:spans`, `:spans_in`, `:ai_requests`, `:crashes` or `:logs`; `{env_uuid, database}`
  and the read's arguments as the public functions pass them.
  """
  @spec statement(atom(), {String.t(), String.t()}, term()) :: map()
  def statement(:traces, {env, db}, {filters, cursor, limit}) do
    {conds, params} = trace_conds(filters)

    {conds, params} =
      case cursor do
        nil ->
          {conds, params}

        {at, id} ->
          seek =
            Ket.Analytics.dialect().tuple_gt(["{c_ts:Int64}", "{c_id:String}"], ["s", "trace_id"])

          {[seek | conds], Map.merge(params, %{"c_ts" => at, "c_id" => id})}
      end

    sql = """
    SELECT trace_id, s, e, root_service, root_name, spans, errors, u FROM (
    #{trace_rollup(db, filters)}
    ) AS t
    WHERE #{Enum.join(conds, " AND ")}
    ORDER BY #{if filters[:order] == :slowest, do: "e - s DESC, ", else: ""}s DESC, trace_id DESC LIMIT {limit:UInt32}
    """

    stmt(sql, Map.merge(params, %{"env" => env, "limit" => limit + 1}))
  end

  def statement(:histogram, {env, db}, filters) do
    {conds, params} = trace_conds(filters)

    sql = """
    SELECT floor(log2(greatest(e - s, 1))) AS b, count() AS n FROM (
    #{trace_rollup(db, filters)}
    ) AS t
    WHERE #{Enum.join(conds, " AND ")}
    GROUP BY b
    """

    stmt(sql, Map.put(params, "env", env))
  end

  def statement(:services, {env, db}, filters) do
    sql = """
    SELECT DISTINCT service_name FROM #{db}.otel_spans
    WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name != ''
    ORDER BY service_name LIMIT 200
    """

    stmt(sql, %{"env" => env, "from" => ms(filters[:from]), "to" => ms(filters[:to])})
  end

  def statement(:spans, {env, db}, {tid, filters}) do
    {conds, params} = range(filters, [])

    sql = """
    SELECT span_id, parent_span_id, name, kind, status_code, status_message, service_name, scope_name,
           toString(start_ns), toString(duration_ns), attrs, resource_attrs, events, links, toString(user_id),
           distinct_id, toString(session_id)
    FROM #{db}.otel_spans
    WHERE #{Enum.join(["env_id = {env:UUID}", "trace_id = {trace:String}" | conds], " AND ")}
    ORDER BY start_ns, span_id LIMIT {limit:UInt32}
    """

    stmt(sql, Map.merge(params, %{"env" => env, "trace" => tid, "limit" => @max_spans + 1}))
  end

  def statement(:spans_in, {env, db}, {tids, filters, max}) do
    {conds, params} = range(filters, [])

    sql = """
    SELECT trace_id, span_id, parent_span_id, name, kind, status_code, status_message, service_name, scope_name,
           toString(start_ns), toString(duration_ns), attrs, resource_attrs, events, links, toString(user_id),
           distinct_id, toString(session_id)
    FROM #{db}.otel_spans
    WHERE #{Enum.join(["env_id = {env:UUID}", "trace_id IN {traces:Array(String)}" | conds], " AND ")}
    ORDER BY trace_id, start_ns, span_id LIMIT {limit:UInt32}
    """

    stmt(sql, Map.merge(params, %{"env" => env, "traces" => tids, "limit" => max + 1}))
  end

  def statement(:ai_requests, {env, db}, tid) do
    sql = """
    SELECT toString(uuid), toUnixTimestamp64Milli(ts), span_id, requested_model, status, latency_ms
    FROM #{db}.ai_requests
    WHERE env_id = {env:UUID} AND trace_id = {trace:String}
    ORDER BY ts LIMIT #{@max_links}
    """

    stmt(sql, %{"env" => env, "trace" => tid})
  end

  def statement(:crashes, {env, db}, tid) do
    sql = """
    SELECT toString(uuid), toUnixTimestamp64Milli(ts), level, exception_type, message, toString(issue_id)
    FROM #{db}.crash_occurrences
    WHERE env_id = {env:UUID} AND trace_id = {trace:String}
    ORDER BY ts LIMIT #{@max_links}
    """

    stmt(sql, %{"env" => env, "trace" => tid})
  end

  def statement(:logs, {env, db}, {filters, cursor, limit}) do
    {conds, params} = log_conds(filters)

    {conds, params} =
      case cursor do
        nil ->
          {conds, params}

        {at, ns} ->
          seek =
            Ket.Analytics.dialect().tuple_gt(
              ["fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC')", "{c_ns:UInt64}"],
              ["ts", "time_ns"]
            )

          {[seek | conds], Map.merge(params, %{"c_ts" => at, "c_ns" => ns})}
      end

    sql = """
    SELECT toUnixTimestamp64Milli(ts), toString(time_ns), severity_number, severity_text, body, event_name,
           service_name, trace_id, span_id, scope_name, attrs, resource_attrs, toString(user_id), distinct_id
    FROM #{db}.otel_logs
    WHERE #{Enum.join(["env_id = {env:UUID}" | conds], " AND ")}
    ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}
    """

    stmt(sql, Map.merge(params, %{"env" => env, "limit" => limit + 1}))
  end

  defp stmt(sql, params), do: %{sql: sql, params: params, settings: []}

  @doc """
  One row per trace (`trace_id, s, e, root_service, root_name, spans, errors, u`) from its (day, user) rows of
  `otel_traces`; the days of `{from:Int64}`..`{to:Int64}` bound the read and `extra` (SQL) narrows it. With
  `filters[:from_spans]` it reads the spans themselves, for a reader who may see only some of them.
  """
  def trace_rollup(db, filters, extra \\ nil)

  def trace_rollup(db, %{from_spans: true} = filters, extra) do
    mine = if filters[:user_uuid], do: ", countIf(user_id = {user:UUID}) AS mine", else: ""
    extra = if extra, do: " AND " <> extra, else: ""
    d = Ket.Analytics.dialect()
    root = &d.arg_min(&1, "ts", "parent_span_id = ''")

    # an hour around the range: a trace that starts in it may end after it
    """
      SELECT trace_id, toUnixTimestamp64Milli(min(ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
             #{root.("service_name")} AS root_service, #{root.("name")} AS root_name,
             count() AS spans, countIf(status_code = 2) AS errors, toString(max(user_id)) AS u#{mine}
      FROM #{db}.otel_spans
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64} - 3600000, 'UTC')
        AND ts < fromUnixTimestamp64Milli({to:Int64} + 3600000, 'UTC')#{extra}
      GROUP BY trace_id\
    """
  end

  def trace_rollup(db, filters, extra) do
    mine = if filters[:user_uuid], do: ", countIf(user_id = {user:UUID}) AS mine", else: ""
    extra = if extra, do: " AND " <> extra, else: ""
    d = Ket.Analytics.dialect()

    """
      SELECT trace_id, toUnixTimestamp64Milli(min(start_ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
             #{d.merge(:arg_min, "root_service")} AS root_service, #{d.merge(:arg_min, "root_name")} AS root_name,
             sum(span_count) AS spans, sum(error_count) AS errors, toString(max(user_id)) AS u#{mine}
      FROM #{db}.otel_traces
      WHERE env_id = {env:UUID} AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
        AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))#{extra}
      GROUP BY trace_id\
    """
  end

  @doc false
  # the WHERE clauses and params of a trace filter over `trace_rollup/3` (`Ket.Otel.Stats` shares them)
  def trace_conds(filters) do
    base =
      {["s >= {from:Int64}", "s < {to:Int64}"],
       %{"from" => ms(filters[:from]), "to" => ms(filters[:to])}}

    [
      {filters[:service], "root_service = {service:String}", "service"},
      {filters[:q], "positionCaseInsensitiveUTF8(root_name, {q:String}) > 0", "q"},
      {filters[:name], "root_name = {name:String}", "name"},
      {filters[:min_duration_ms], "e - s >= {min_d:Int64}", "min_d"},
      {filters[:max_duration_ms], "e - s <= {max_d:Int64}", "max_d"},
      {if(filters[:errors], do: true), "errors > 0", nil},
      {filters[:user_uuid], "mine > 0", "user"},
      {filters[:trace_id], "trace_id = {trace:String}", "trace"}
    ]
    |> Enum.reject(fn {v, _, _} -> is_nil(v) or v == "" end)
    |> Enum.reduce(base, &put_cond/2)
  end

  @doc false
  # the WHERE clauses and params of a log filter over `otel_logs` (`Ket.Otel.Stats` shares them)
  def log_conds(filters) do
    base = range(filters, [])

    attrs =
      attr_conds(filters[:attributes], "attrs", "av") ++
        attr_conds(filters[:resource], "resource_attrs", "rv")

    [
      {filters[:severity], "severity_number >= {sev:UInt8}", "sev"},
      {filters[:service], "service_name = {service:String}", "service"},
      {filters[:q], "positionCaseInsensitiveUTF8(body, {q:String}) > 0", "q"},
      {filters[:trace_id], "trace_id = {trace:String}", "trace"},
      {filters[:span_id], "span_id = {span:String}", "span"},
      {filters[:user_uuid], "user_id = {user:UUID}", "user"}
      | attrs
    ]
    |> Enum.reject(fn {v, _, _} -> is_nil(v) or v == "" end)
    |> Enum.reduce(base, &put_cond/2)
  end

  # the key is a quoted literal (the dialect's JSON path), the value a parameter
  defp attr_conds(pairs, column, prefix) do
    (pairs || [])
    |> Enum.with_index()
    |> Enum.map(fn {{k, v}, i} ->
      {v, "#{Ket.Analytics.dialect().json_text(column, [k])} = {#{prefix}#{i}:String}",
       "#{prefix}#{i}"}
    end)
  end

  defp put_cond({_v, clause, nil}, {cs, p}), do: {cs ++ [clause], p}

  defp put_cond({v, clause, name}, {cs, p}), do: {cs ++ [clause], Map.put(p, name, v)}

  defp range(filters, conds) do
    [
      {filters[:from], "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')", "from"},
      {filters[:to], "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')", "to"}
    ]
    |> Enum.reject(fn {v, _, _} -> is_nil(v) end)
    |> Enum.reduce({conds, %{}}, fn {v, c, n}, {cs, p} -> {cs ++ [c], Map.put(p, n, ms(v))} end)
  end

  # ---- rows ----

  defp trace_row([tid, s, e, service, name, spans, errors, user], _opts) do
    %{
      trace_id: tid,
      start: DateTime.from_unix!(s, :millisecond),
      duration_ms: e - s,
      root_service: service,
      root_name: name,
      span_count: spans,
      error_count: errors,
      user_id: usr(user)
    }
  end

  defp span_row(
         [
           sid,
           parent,
           name,
           kind,
           status,
           message,
           service,
           scope,
           start,
           dur,
           attrs,
           res,
           events,
           links
         ] ++
           [user, distinct, session],
         opts
       ) do
    start = String.to_integer(start)

    %{
      span_id: sid,
      parent_span_id: blank(parent),
      name: name,
      kind: Map.get(@kinds, kind, "unspecified"),
      status: Map.get(@statuses, status, "unset"),
      status_message: blank(message),
      service: service,
      scope: blank(scope),
      start_ns: start,
      duration_ns: String.to_integer(dur),
      ts: DateTime.from_unix!(div(start, 1_000_000), :millisecond),
      attributes: json(attrs, %{}),
      resource: json(res, %{}),
      events: events |> json([]) |> Enum.map(&event(&1, start)),
      links: json(links, []),
      user_id: usr(user),
      distinct_id: if(opts[:mask_pii] || distinct == "", do: nil, else: distinct),
      session_id: if(session == @zero, do: nil, else: session)
    }
  end

  defp event(%{} = e, start) do
    %{
      name: e["name"] || "",
      offset_ns: (e["time_ns"] || start) - start,
      attributes: e["attributes"] || %{}
    }
  end

  defp event(_e, _start), do: %{name: "", offset_ns: 0, attributes: %{}}

  defp ai_row([id, ts, span, model, status, latency]) do
    %{
      id: Ket.ID.encode("air", Ecto.UUID.dump!(id)),
      ts: DateTime.from_unix!(ts, :millisecond),
      span_id: blank(span),
      model: model,
      status: status,
      latency_ms: latency
    }
  end

  defp crash_row([id, ts, level, type, message, issue]) do
    %{
      id: id,
      ts: DateTime.from_unix!(ts, :millisecond),
      level: level,
      exception_type: type,
      message: message,
      issue_id: if(issue == @zero, do: nil, else: Ket.ID.encode("iss", Ecto.UUID.dump!(issue)))
    }
  end

  defp log_row(
         [
           ts,
           ns,
           sev,
           sev_text,
           body,
           event,
           service,
           tid,
           sid,
           scope,
           attrs,
           res,
           user,
           distinct
         ],
         opts
       ) do
    %{
      ts: DateTime.from_unix!(ts, :millisecond),
      time_ns: String.to_integer(ns),
      severity_number: sev,
      severity: severity(sev, sev_text),
      body: body,
      event_name: blank(event),
      service: service,
      trace_id: blank(tid),
      span_id: blank(sid),
      scope: blank(scope),
      attributes: json(attrs, %{}),
      resource: json(res, %{}),
      user_id: usr(user),
      distinct_id: if(opts[:mask_pii] || distinct == "", do: nil, else: distinct)
    }
  end

  @doc "The severity name of an OTLP severity number (`severity_text` when the number is unset)."
  @spec severity(integer(), String.t()) :: String.t()
  def severity(n, _text) when n in 1..4, do: "trace"
  def severity(n, _text) when n in 5..8, do: "debug"
  def severity(n, _text) when n in 9..12, do: "info"
  def severity(n, _text) when n in 13..16, do: "warn"
  def severity(n, _text) when n in 17..20, do: "error"
  def severity(n, _text) when n in 21..24, do: "fatal"
  def severity(_n, text) when text in ["", nil], do: "unspecified"
  def severity(_n, text), do: String.downcase(text)

  defp json(text, default) do
    with true <- is_binary(text) and text != "",
         {:ok, v} when is_map(v) or is_list(v) <- Jason.decode(text) do
      v
    else
      _ -> default
    end
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  defp usr(nil), do: nil
  defp usr(@zero), do: nil
  defp usr(""), do: nil
  defp usr(uuid), do: Ket.ID.encode("usr", Ecto.UUID.dump!(uuid))

  # ---- plumbing ----

  @doc false
  # `creds`: run as another database user (a share's scope, `Ket.Analytics.scope_ensure/2`)
  def run(opts, %{sql: sql, params: params}) do
    query_opts =
      [conn: Keyword.get(opts, :conn, :read)] ++
        (opts[:creds] || []) ++
        if(opts[:timeout], do: [timeout: opts[:timeout]], else: [])

    case Ket.Analytics.query({sql, params}, query_opts) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp encode_cursor(%{start: s, trace_id: id}),
    do: Base.url_encode64("#{DateTime.to_unix(s, :millisecond)}:#{id}", padding: false)

  defp encode_log_cursor(%{ts: ts, time_ns: ns}),
    do: Base.url_encode64("#{DateTime.to_unix(ts, :millisecond)}:#{ns}", padding: false)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) when is_binary(s) do
    with {:ok, raw} <- Base.url_decode64(s, padding: false),
         [a, b] <- String.split(raw, ":", parts: 2),
         {at, ""} <- Integer.parse(a) do
      {:ok, {at, cursor_tail(b)}}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid after cursor")}
    end
  end

  # a log cursor ends in the record's nanoseconds, a trace cursor in its hex id
  defp cursor_tail(b) do
    case Integer.parse(b) do
      {n, ""} when byte_size(b) < 32 -> n
      _ -> b
    end
  end

  @doc "The lowercase 32-character hex trace id of `s`, or `invalid_input`."
  @spec trace_hex(term()) :: {:ok, String.t()} | {:error, Error.t()}
  def trace_hex(s) when is_binary(s) do
    s = String.downcase(s)

    if s =~ @hex,
      do: {:ok, s},
      else: {:error, Error.new(:invalid_input, "trace_id is 32 hex characters")}
  end

  def trace_hex(_s), do: {:error, Error.new(:invalid_input, "trace_id is 32 hex characters")}

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  @doc false
  def env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  @doc false
  def database(opts) do
    db = Keyword.get_lazy(opts, :database, &Ket.Analytics.database/0)
    if db =~ @ident, do: {:ok, db}, else: {:error, Error.new(:internal, "invalid database name")}
  end
end
