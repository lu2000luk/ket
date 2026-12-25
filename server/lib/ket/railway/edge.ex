defmodule Ket.Railway.Edge do
  @moduledoc """
  Edge enrichment from Railway (27 §10, #567): Railway's HTTP logs (`httpLogs`) of Ket's requests and of the requests
  Ket never saw, stored in `edge_http_logs` (WAL record kind `edge_http_log`), and Railway's edge and service spans
  of kept traces (`trace`) stored in `otel_spans`.

  **On demand** (`for_trace/4`, the `edge` field of `request_traces.get` and `railway_edge.http_log`): a kept trace
  with an edge request id and no stored row fetches its log once through the instance connection (`httpLogs` of its
  deployment, `@requestId:<id>` around its start, 2 s timeout, on-demand budget) and stores it; a miss (not indexed
  yet, or past Railway's log retention) is not asked again for 60 s (`Ket.Railway.Budget.due?/3`). A trace whose root
  adopted a `traceparent` also gets Railway's spans imported.

  **Edge sync** (`sync/2`, the poller's `edge` stream every minute), mode per install (`edge_sync`):

  | Mode | What is stored |
  |---|---|
  | `off` | nothing |
  | `kept` | the logs of the kept traces of the window with an edge request id and no matched row yet: one `httpLogs` per deployment and batch of ≤ 50 ids (`@requestId:a OR @requestId:b …`) |
  | `errors` (default) | `kept`, plus every `@httpStatus:>=500` log of each tracked public service's deployments; a log no kept trace has is stored with `edge_only = 1` |
  | `all` | `kept`, plus every log of the window (≤ `edge_all_max_per_s` × the window, then cut: `sampled`) |

  A log matched to a kept trace (by `edge_request_id`, in any env) lands in that trace's env with its `request_id`,
  `user_id` and `retention_days`; an edge-only log of Ket's own service in the instance env (like env-less requests),
  one of another tracked service in that service's env with the env's request trace TTL. Matched rows replace
  edge-only rows of the same id (the table's key). Each run reports the edge-only 5xx per service for
  `railway.http.errors_edge_only`.

  **Spans** (27 §10.3, `edge_spans`, default on): when `tracingStatus` (read every 10 minutes) shows edge spans for
  Ket's service, the kept traces of the run that Railway's `traces` lists with an edge get `trace(maxSpans: 64)`
  (≤ 20 a run); spans that are not Ket's own (component `edge`, or another service's) and not stored already become
  `otel_spans` rows with `scope_name = 'railway'`, `service_name` `railway-edge` for the edge, the trace's env,
  user and `retention_days`. `Ket.Traces.Read` shows them as the ancestors of Ket's root.

  As built: the `all` mode reads the window with the same paged query instead of the `httpLogs` subscription,
  whose WebSocket transport is still to be verified (27 §3.4, §25); the subscription replaces `fetch_all/4` then.
  """
  alias Ket.Compliance.PII
  alias Ket.Error
  alias Ket.Ingest.EnvConfig
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Krm.Ingest
  alias Ket.Railway.{Budget, Client, Env, Kind}
  alias Ket.Traces.Edge, as: Match
  alias Ket.Traces.{Read, Settings, Store}

  @modes ~w(off kept errors all)
  @default_mode "errors"
  @batch 50
  @detail_max 1024
  @path_max 2048
  @max_spans 64
  @spans_per_run 20
  @miss_s 60
  @on_demand_ms 2_000
  @all_max_per_s 500
  @max_logs 30_000
  @overlap_ms 120_000
  @first_ms 300_000
  @max_back_ms 3_600_000
  @match_slack_ms 3_600_000
  @tracing_every_ms 600_000
  @id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @zero <<0::128>>
  @kinds %{"internal" => 1, "server" => 2, "client" => 3, "producer" => 4, "consumer" => 5}

  @columns """
  toUnixTimestamp64Milli(ts), edge_request_id, toString(request_id), service_id, deployment_id, replica_id, method,
  path, host, status, total_ms, upstream_ms, edge_region, upstream_address, upstream_proto, downstream_proto,
  upstream_errors, response_details, ip, user_agent, rx_bytes, tx_bytes, edge_only, edge_kind, cache_status,
  security_action, worker_script
  """

  @doc "The edge sync modes, in order of what they store."
  @spec modes() :: [String.t()]
  def modes, do: @modes

  @doc "An install's edge settings: `edge_sync` (mode), `edge_spans`, `edge_all_max_per_s`."
  @spec settings(map()) :: map()
  def settings(config) do
    %{
      edge_sync: if(config["edge_sync"] in @modes, do: config["edge_sync"], else: @default_mode),
      edge_spans: config["edge_spans"] != false,
      edge_all_max_per_s:
        case config["edge_all_max_per_s"] do
          n when is_integer(n) and n in 1..@all_max_per_s -> n
          _ -> @all_max_per_s
        end
    }
  end

  @doc """
  Changes install `i`'s edge settings (`edge_sync`, `edge_spans`, `edge_all_max_per_s`; nil keeps a value).
  `{:ok, install, changes}`.
  """
  @spec update_settings(Integration.t(), map()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t()}
  def update_settings(%Integration{} = i, attrs) do
    cond do
      attrs[:edge_sync] not in [nil | @modes] ->
        {:error, Error.new(:invalid_input, "edge_sync must be one of #{Enum.join(@modes, ", ")}")}

      not per_s?(attrs[:edge_all_max_per_s]) ->
        {:error, Error.new(:invalid_input, "edge_all_max_per_s must be 1..#{@all_max_per_s}")}

      true ->
        old = settings(i.config)
        patch = for {k, v} <- attrs, v != nil, into: %{}, do: {Atom.to_string(k), v}
        config = Map.merge(i.config, patch)
        scope = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}

        with {:ok, i, _} <- Integrations.update(scope, i.id, %{config: config}),
             do: {:ok, i, %{edge: [old, settings(i.config)]}}
    end
  end

  defp per_s?(nil), do: true
  defp per_s?(n), do: is_integer(n) and n in 1..@all_max_per_s

  @doc "The last edge sync of install `i` (its cursor's `edge` entry), or nil."
  @spec last_sync(Integration.t()) :: map() | nil
  def last_sync(%Integration{cursor: cursor}) do
    case (cursor || %{})["edge"] do
      %{} = e ->
        %{
          at: iso(e["at"]),
          stored: e["stored"] || 0,
          edge_only: e["edge_only"] || 0,
          spans_imported: e["spans"] || 0,
          sampled: e["sampled"] == true,
          tracing: e["tracing"]
        }

      _ ->
        nil
    end
  end

  # --- edge sync ----------------------------------------------------------------------------------------------------

  @doc "The calls a sync run makes about (for the poller's budget plan): 0 when off or no tracked service is public."
  @spec calls(map(), map()) :: non_neg_integer()
  def calls(ctx, cursor) do
    case settings(ctx.install.config).edge_sync do
      "off" -> 0
      _ -> length(public(ctx, cursor))
    end
  end

  @doc """
  One edge sync run of a poller context (`Ket.Railway.Poller.context/4`) at `ctx.now`: fetches, matches and stores
  per the install's mode through `ctx.sink`, imports spans, and moves the watermark. `{:ok, cursor, edge_only}`
  with `edge_only` = `[{service, edge-only 5xx stored}]` for the services read, or `{:error, e}`.
  """
  @spec sync(map(), map()) :: {:ok, map(), [{map(), non_neg_integer()}]} | {:error, Error.t()}
  def sync(ctx, cursor) do
    s = settings(ctx.install.config)
    wm = get_in(cursor, ["wm", "edge"])

    from =
      max(
        if(is_integer(wm), do: wm - @overlap_ms, else: ctx.now - @first_ms),
        ctx.now - @max_back_ms
      )

    w = %{from: from, to: ctx.now, mode: s.edge_sync, max_per_s: s.edge_all_max_per_s}
    svcs = public(ctx, cursor)
    own = Enum.find(svcs, fn {svc, _} -> svc.own end)
    ctx = Map.put_new(ctx, :read, [])

    with {:ok, kept} <- kept(ctx, own, w),
         {:ok, more, sampled} <- more(ctx, svcs, kept, w),
         {:ok, matches} <- match_more(ctx, own, more, kept, w),
         rows = rows(svcs, kept, more, matches),
         :ok <- write(ctx.sink, rows),
         {:ok, spans, tracing, cursor} <- spans(ctx, cursor, own, s, kept, w) do
      counts = edge_only(svcs, rows)

      stats = %{
        "at" => ctx.now,
        "stored" => length(rows),
        "edge_only" => Enum.sum_by(counts, &elem(&1, 1)),
        "spans" => spans,
        "sampled" => sampled,
        "tracing" => tracing
      }

      cursor =
        cursor
        |> put_in([Access.key("wm", %{}), "edge"], ctx.now)
        |> Map.update("edge", stats, &Map.merge(&1, stats))

      {:ok, cursor, counts}
    end
  end

  # tracked services with a public domain and a known deployment: {svc, deployment_id}
  defp public(ctx, cursor) do
    for svc <- ctx.services,
        seen = get_in(cursor, ["services", svc.id]) || %{},
        seen["public"] == true,
        is_binary(seen["deployment_id"]),
        do: {svc, seen["deployment_id"]}
  end

  # kept traces of the window with an edge id and no matched row yet, their logs fetched in OR batches
  defp kept(_ctx, nil, _w), do: {:ok, []}
  defp kept(_ctx, _own, %{mode: "off"}), do: {:ok, []}

  defp kept(ctx, {svc, dep}, w) do
    with {:ok, traces} <- kept_traces(ctx, w),
         {:ok, done} <- matched_ids(ctx, Enum.map(traces, & &1.edge_request_id), w),
         {:ok, logs} <-
           kept_logs(ctx, w, dep, Enum.reject(traces, &MapSet.member?(done, &1.edge_request_id))) do
      by_id = Map.new(traces, &{&1.edge_request_id, &1})
      {:ok, for(l <- logs, t = by_id[l["requestId"]], do: {svc, l, t})}
    end
  end

  # one `httpLogs` per deployment and batch of ≤ 50 ids
  defp kept_logs(ctx, w, dep, todo) do
    todo
    |> Enum.group_by(&(blank(&1.deployment_id) || dep))
    |> Enum.flat_map(fn {d, ts} -> for c <- Enum.chunk_every(ts, @batch), do: {d, c} end)
    |> Enum.reduce_while({:ok, []}, &kept_batch(ctx, w, &1, &2))
  end

  defp kept_batch(ctx, w, {d, chunk}, {:ok, acc}) do
    filter = Enum.map_join(chunk, " OR ", &("@requestId:" <> &1.edge_request_id))

    vars =
      window_vars(w)
      |> Map.merge(%{"deploymentId" => d, "filter" => filter, "limit" => 2 * length(chunk)})

    case logs(ctx, vars) do
      {:ok, logs} -> {:cont, {:ok, logs ++ acc}}
      {:error, _} = e -> {:halt, e}
    end
  end

  # `errors`: every 5xx of the public services' deployments; `all`: every log of the window
  defp more(_ctx, _svcs, _kept, %{mode: m}) when m in ["off", "kept"], do: {:ok, [], false}

  defp more(ctx, svcs, kept, w) do
    cap = min(w.max_per_s * max(div(w.to - w.from, 1000), 1), @max_logs)

    Enum.reduce_while(svcs, {:ok, [], false}, fn {svc, dep}, {:ok, acc, sampled} ->
      deps =
        if svc.own,
          do: Enum.uniq([dep | for({_, l, _} <- kept, d = blank(l["deploymentId"]), do: d)]),
          else: [dep]

      case fetch_more(ctx, deps, w, cap) do
        {:ok, logs, s} -> {:cont, {:ok, Enum.map(logs, &{svc, &1}) ++ acc, sampled or s}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp fetch_more(ctx, deps, w, cap) do
    Enum.reduce_while(deps, {:ok, [], false}, fn d, {:ok, acc, sampled} ->
      vars = window_vars(w) |> Map.merge(%{"deploymentId" => d, "limit" => cap})

      vars =
        if w.mode == "errors", do: Map.put(vars, "filter", "@httpStatus:>=500"), else: vars

      case logs(ctx, vars) do
        # shortcut: a full page in `all` mode is cut there (`sampled`), not spread over the window; upgrade with the
        # `httpLogs` subscription once its transport is verified (27 §3.4)
        {:ok, logs} -> {:cont, {:ok, logs ++ acc, sampled or length(logs) >= cap}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp window_vars(w),
    do: %{"afterDate" => iso(w.from), "beforeDate" => iso(w.to)}

  defp logs(ctx, vars) do
    case Client.run(ctx.conn, :http_logs, vars, ctx.copts) do
      {:ok, data, _} -> {:ok, Enum.filter(data["httpLogs"] || [], &valid_log?/1)}
      {:error, _} = e -> e
    end
  end

  defp valid_log?(%{"requestId" => id}) when is_binary(id), do: Regex.match?(@id, id)
  defp valid_log?(_), do: false

  # the kept traces of Ket's own service the extra logs belong to (their ids not already known from `kept`)
  defp match_more(_ctx, nil, _more, _kept, _w), do: {:ok, %{}}

  defp match_more(ctx, {own, _}, more, kept, w) do
    known = MapSet.new(kept, fn {_, l, _} -> l["requestId"] end)

    ids =
      for {svc, l} <- more,
          svc.id == own.id,
          not MapSet.member?(known, l["requestId"]),
          uniq: true,
          do: l["requestId"]

    case ids do
      [] -> {:ok, %{}}
      _ -> Match.match(ids, w.from - @match_slack_ms, w.to + @match_slack_ms, ctx.read)
    end
  end

  # every log once: kept matches first, then the extra logs (matched or edge-only)
  defp rows(svcs, kept, more, matches) do
    own = Enum.find_value(svcs, fn {svc, _} -> if svc.own, do: svc.id end)

    from_kept = for {svc, l, t} <- kept, do: {t.env, columns(l, t, row_ctx(t.env, svc.id))}

    from_more =
      Enum.flat_map(more, fn {svc, l} ->
        t = if svc.id == own, do: matches[l["requestId"]]

        case (t && t.env) || edge_only_env(svc) do
          nil -> []
          env -> [{env, columns(l, t, row_ctx(env, svc.id))}]
        end
      end)

    (from_kept ++ from_more) |> Enum.uniq_by(fn {_, c} -> c.edge_request_id end)
  end

  defp edge_only_env(%{own: true}), do: Store.instance_env()
  defp edge_only_env(svc), do: svc.env_id

  defp edge_only(svcs, rows) do
    counts =
      Enum.frequencies(for {_, c} <- rows, c.edge_only == 1 and c.status >= 500, do: c.service_id)

    for {svc, _} <- svcs, do: {svc, Map.get(counts, svc.id, 0)}
  end

  defp write(sink, rows) do
    rows
    |> Enum.group_by(&elem(&1, 0), &{:edge_http_log, elem(&1, 1)})
    |> Enum.reduce_while(:ok, fn {env, entries}, :ok ->
      case sink.(env, entries) do
        :ok -> {:cont, :ok}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  # --- spans --------------------------------------------------------------------------------------------------------

  defp spans(_ctx, cursor, nil, _s, _kept, _w), do: {:ok, 0, nil, cursor}
  defp spans(_ctx, cursor, _own, %{edge_spans: false}, _kept, _w), do: {:ok, 0, nil, cursor}

  defp spans(ctx, cursor, {svc, _}, _s, kept, w) do
    with {:ok, on, cursor} <- tracing(ctx, cursor, svc) do
      if on and kept != [] do
        import_listed(ctx, cursor, svc, kept, w)
      else
        {:ok, 0, on, cursor}
      end
    end
  end

  defp tracing(ctx, cursor, svc) do
    case cursor["tracing"] do
      %{"at" => at, "on" => on} when ctx.now - at < @tracing_every_ms ->
        {:ok, on, cursor}

      _ ->
        vars = %{"environmentId" => svc.environment_id}

        case Client.run(ctx.conn, :tracing_status, vars, ctx.copts) do
          {:ok, data, _} ->
            on =
              Enum.any?(
                data["tracingStatus"] || [],
                &(&1["serviceId"] == svc.id and &1["lastEdgeSpanAt"] != nil)
              )

            {:ok, on, Map.put(cursor, "tracing", %{"at" => ctx.now, "on" => on})}

          # no tracing (preview API refused): checked again next time, nothing imported
          {:error, %Error{code: :rate_limited}} = e ->
            e

          {:error, _} ->
            {:ok, false, Map.put(cursor, "tracing", %{"at" => ctx.now, "on" => false})}
        end
    end
  end

  defp import_listed(ctx, cursor, svc, kept, w) do
    vars = %{
      "environmentId" => svc.environment_id,
      "serviceId" => svc.id,
      "startDate" => iso(w.from - @match_slack_ms),
      "endDate" => iso(w.to),
      "limit" => 500
    }

    case Client.run(ctx.conn, :traces, vars, ctx.copts) do
      {:ok, data, _} -> {:ok, import_kept(ctx, svc, kept, data), true, cursor}
      {:error, %Error{code: :rate_limited}} = e -> e
      {:error, _} -> {:ok, 0, true, cursor}
    end
  end

  defp import_kept(ctx, svc, kept, data) do
    listed =
      for t <- data["traces"] || [], t["hasEdge"] == true, into: MapSet.new(), do: t["traceId"]

    kept
    |> Enum.map(fn {_, _, t} -> t end)
    |> Enum.uniq_by(& &1.trace_id)
    |> Enum.filter(&MapSet.member?(listed, &1.trace_id))
    |> Enum.take(@spans_per_run)
    |> Enum.reduce(0, fn t, acc ->
      case import_trace(ctx, svc, t, nil) do
        {:ok, k} -> acc + k
        _ -> acc
      end
    end)
  end

  @doc false
  # Railway's spans of kept trace `t` that are not Ket's own and not stored (`known` span ids, nil: read them) into
  # `otel_spans` of the trace's env: `{:ok, count}`
  def import_trace(ctx, svc, t, known) do
    vars = %{
      "environmentId" => svc.environment_id,
      "traceId" => t.trace_id,
      "maxSpans" => @max_spans
    }

    with {:ok, data, _} <- Client.run(ctx.conn, :trace, vars, ctx.copts),
         {:ok, known} <- known_spans(Map.get(ctx, :read, []), known, t) do
      rows =
        for s <- Enum.take(data["trace"] || [], @max_spans),
            s["traceId"] == t.trace_id,
            s["component"] == "edge" or s["serviceId"] != svc.id,
            is_binary(s["spanId"]),
            not MapSet.member?(known, s["spanId"]),
            do: {:otel_span, span_row(s, t)}

      with :ok <- sink_rows(ctx.sink, t.env, rows), do: {:ok, length(rows)}
    end
  end

  defp sink_rows(_sink, _env, []), do: :ok
  defp sink_rows(sink, env, rows), do: sink.(env, rows)

  defp known_spans(_ro, %MapSet{} = known, _t), do: {:ok, known}

  defp known_spans(ro, nil, t) do
    sql = """
    SELECT span_id FROM otel_spans
    WHERE env_id = {env:UUID} AND trace_id = {tid:String}
      AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    """

    params = %{
      "env" => uuid(t.env),
      "tid" => t.trace_id,
      "from" => t.ts - @match_slack_ms,
      "to" => t.ts + @match_slack_ms
    }

    with {:ok, rows} <- query(ro, sql, params), do: {:ok, MapSet.new(rows, &hd/1)}
  end

  @doc false
  # one Railway `TraceSpan` as `otel_spans` columns of kept trace `t`
  def span_row(s, t) do
    start_ns = ns(s["startedAt"])
    dur_ns = round(float(s["durationMs"]) * 1_000_000)
    edge? = s["component"] == "edge"

    resource =
      Map.merge(if(is_map(s["resourceAttributes"]), do: s["resourceAttributes"], else: %{}), %{
        "service.name" => if(edge?, do: "railway-edge", else: str(s["serviceName"])),
        "ket.platform" => "railway"
      })

    attrs =
      if(is_map(s["spanAttributes"]), do: s["spanAttributes"], else: %{})
      |> Map.merge(%{
        "railway.component" => str(s["component"]),
        "railway.service_id" => str(s["serviceId"]),
        "railway.deployment_id" => str(s["deploymentId"]),
        "railway.replica_id" => str(s["deploymentInstanceId"])
      })
      |> Map.reject(fn {_, v} -> v == "" end)
      # what `Ket.Traces.Read` shows above Ket's root
      |> Map.put("ket.source", "railway")

    %{
      service_name: resource["service.name"],
      ts: div(start_ns, 1_000_000),
      end_ts: div(start_ns + dur_ns, 1_000_000),
      start_ns: start_ns,
      duration_ns: dur_ns,
      trace_id: t.trace_id,
      span_id: s["spanId"],
      parent_span_id: str(s["parentSpanId"]),
      trace_state: "",
      flags: 1,
      name: str(s["name"]),
      kind: kind(s["kind"]),
      status_code: status(s["statusCode"]),
      status_message: cap(s["statusMessage"], @detail_max),
      scope_name: "railway",
      scope_version: "",
      resource_attrs: Jason.encode!(resource),
      attrs: Jason.encode!(attrs),
      events:
        Jason.encode!(
          for e <- List.wrap(s["events"]),
              is_map(e),
              do: %{
                "name" => str(e["name"]),
                "time_ns" => ns(e["timestamp"]),
                "attributes" => if(is_map(e["attributes"]), do: e["attributes"], else: %{}),
                "dropped" => 0
              }
        ),
      links: "[]",
      dropped: 0,
      user_id: t.user_id,
      distinct_id: "",
      session_id: @zero,
      identity_verified: 0,
      retention_days: t.retention_days
    }
  end

  # SPAN_KIND_SERVER / server / Server → 2
  defp kind(k) when is_binary(k) do
    Map.get(@kinds, k |> String.downcase() |> String.replace_prefix("span_kind_", ""), 1)
  end

  defp kind(_), do: 1

  # STATUS_CODE_ERROR / ERROR / error → 2, ok → 1, else unset
  defp status(c) when is_binary(c) do
    case c |> String.downcase() |> String.replace_prefix("status_code_", "") do
      "error" -> 2
      "ok" -> 1
      _ -> 0
    end
  end

  defp status(_), do: 0

  # --- matching -----------------------------------------------------------------------------------------------------

  @doc false
  def kept_sql do
    """
    SELECT #{Match.columns()}
    FROM request_traces
    WHERE ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
      AND edge_kind = 'railway' AND edge_request_id != ''
    ORDER BY ts LIMIT 10000
    """
  end

  @doc false
  def matched_sql do
    """
    SELECT edge_request_id FROM edge_http_logs
    WHERE ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
      AND edge_request_id IN {ids:Array(String)} AND edge_only = 0
    """
  end

  defp kept_traces(ctx, w) do
    params = %{"from" => w.from, "to" => w.to}

    with {:ok, rows} <- query(ctx.read, kept_sql(), params),
         do: {:ok, Enum.map(rows, &Match.trace/1)}
  end

  defp matched_ids(_ctx, [], _w), do: {:ok, MapSet.new()}

  # bounded to the window ± the match slack: the sort key is edge_request_id, the partitions are days
  defp matched_ids(ctx, ids, w) do
    params = %{"ids" => ids, "from" => w.from - @match_slack_ms, "to" => w.to + @match_slack_ms}

    with {:ok, rows} <- query(ctx.read, matched_sql(), params),
         do: {:ok, MapSet.new(rows, &hd/1)}
  end

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp row_ctx(env, service_id) do
    cfg =
      case EnvConfig.fetch(env) do
        {:ok, c} -> c
        _ -> EnvConfig.default()
      end

    ttl = if env == Store.instance_env(), do: Settings.compiled(nil), else: Settings.compiled(env)
    %{service_id: service_id, privacy: cfg.privacy, ttl_days: ttl.ttl_days}
  end

  @doc """
  One Railway `HttpLog` as `edge_http_logs` columns (but `env_id`): `match` is the kept trace with its edge id (its
  `request_id`, `user_id` and `retention_days`) or nil (edge-only); `ctx` has `service_id`, `privacy` (the env's,
  for `ip`) and `ttl_days` (the env's request trace TTL for edge-only rows).
  """
  @spec columns(map(), map() | nil, map()) :: map()
  def columns(log, match, ctx) do
    {ip, _geo} = Store.privacy(%{"request.ip" => log["srcIp"]}, ctx.privacy)
    m = match || %{request_id: @zero, user_id: @zero, retention_days: ctx.ttl_days}

    %{
      edge_request_id: log["requestId"],
      ts: ms(log["timestamp"]),
      edge_kind: "railway",
      request_id: m.request_id,
      user_id: m.user_id,
      service_id: str(ctx.service_id),
      deployment_id: str(log["deploymentId"]),
      replica_id: str(log["deploymentInstanceId"]),
      method: cap(log["method"], 16),
      path: log["path"] |> str() |> String.split("?", parts: 2) |> hd() |> cap(@path_max),
      host: cap(log["host"], 255),
      status: log["httpStatus"] |> int() |> max(0) |> min(65_535),
      total_ms: float(log["totalDuration"]),
      upstream_ms: float(log["upstreamRqDuration"]),
      edge_region: cap(log["edgeRegion"], 64),
      upstream_address: cap(log["upstreamAddress"], 255),
      upstream_proto: cap(log["upstreamProto"], 32),
      downstream_proto: cap(log["downstreamProto"], 32),
      upstream_errors: cap(log["upstreamErrors"], @detail_max),
      response_details: cap(log["responseDetails"], @detail_max),
      ip: ip,
      user_agent: cap(log["clientUa"], @detail_max),
      rx_bytes: max(int(log["rxBytes"]), 0),
      tx_bytes: max(int(log["txBytes"]), 0),
      edge_only: if(match, do: 0, else: 1),
      retention_days: m.retention_days
    }
  end

  # --- reads and the on-demand fetch --------------------------------------------------------------------------------

  @doc false
  # the stored columns `view/2` reads, in its order (shared with `Ket.Railway.EdgeList`)
  def select_columns, do: String.trim(@columns)

  @doc false
  def stored_sql(cond) do
    """
    SELECT #{String.trim(@columns)} FROM edge_http_logs
    WHERE env_id = {env:UUID} AND #{cond}
    ORDER BY edge_only, ts DESC LIMIT 1
    """
  end

  @doc """
  The stored edge HTTP log of `env_id` (`env_...`) by edge request id or `req_` id: `{:ok, row | nil}`.
  `opts`: `:conn`.
  """
  @spec stored(String.t(), String.t(), keyword()) :: {:ok, list() | nil} | {:error, Error.t()}
  def stored(env_id, id, opts \\ []) do
    {cond, params} =
      case Ket.ID.decode(id, "req") do
        {:ok, bin} -> {"request_id = {rid:UUID}", %{"rid" => Ecto.UUID.cast!(bin)}}
        :error -> {"edge_request_id = {eid:String}", %{"eid" => id}}
      end

    with {:ok, rows} <- query(opts, stored_sql(cond), Map.put(params, "env", uuid(env_id))),
         do: {:ok, List.first(rows)}
  end

  @doc """
  The `edge` of a kept request (`Ket.Traces.Read.row/3` output, its `spans`) in `env_id`, or nil when it did not
  come through an edge: `%{source, available, http_log, spans_imported, fetched_at}`. A stored row is returned;
  else it is fetched on demand (stored, and Railway's spans imported when the root adopted a `traceparent`).
  `opts`: `:conn`, `:mask_pii`, `:sink` (default `Ket.Krm.Ingest.append/2`), `:install` (default the instance
  connection).
  """
  @spec for_trace(String.t(), map(), [map()], keyword()) :: map() | nil
  def for_trace(env_id, %{edge_kind: "railway"} = t, spans, opts) do
    with eid when is_binary(eid) <- t.edge_request_id,
         {:ok, nil} <- stored(env_id, eid, opts) do
      on_demand(env_id, t, spans, opts)
    else
      {:ok, row} -> edge(view(row, opts), 0, nil)
      _ -> edge(nil, 0, nil)
    end
  end

  def for_trace(_env_id, _t, _spans, _opts), do: nil

  defp edge(log, spans, fetched),
    do: %{
      source: "railway",
      available: log != nil,
      http_log: log,
      spans_imported: spans,
      fetched_at: fetched,
      console_url: console_url(log)
    }

  @doc """
  "Open in Railway" (27 §11.1): the service of `log` in Railway's dashboard, in this node's project and environment
  (`RAILWAY_PROJECT_ID`, `RAILWAY_ENVIRONMENT_ID`); the project when the log names no service; nil off Railway.
  """
  @spec console_url(map() | nil) :: String.t() | nil
  def console_url(log) do
    case Env.current() do
      %{project_id: p, environment_id: e} when is_binary(p) and is_binary(e) ->
        svc = log && log[:service_id]
        path = if is_binary(svc), do: "/service/" <> URI.encode(svc), else: ""

        "https://railway.com/project/#{URI.encode(p)}#{path}?environmentId=#{URI.encode_www_form(e)}"

      _ ->
        nil
    end
  end

  defp on_demand(env_id, t, spans, opts) do
    now = System.system_time(:millisecond)
    ts = DateTime.to_unix(t.ts, :millisecond)

    with true <- is_binary(t.deployment_id),
         true <- Budget.due?({:edge_fetch, env_id, t.edge_request_id}, @miss_s),
         {:ok, i, inst} <- install(opts),
         conn = Kind.conn(inst),
         vars = %{
           "deploymentId" => t.deployment_id,
           "filter" => "@requestId:" <> t.edge_request_id,
           "anchorDate" => iso(ts),
           "beforeLimit" => 5,
           "afterLimit" => 5
         },
         {:ok, data, _} <- Client.run(conn, :http_logs, vars, timeout: @on_demand_ms),
         %{} = log <- Enum.find(data["httpLogs"] || [], &(&1["requestId"] == t.edge_request_id)) do
      match = %{
        env: env_id,
        request_id: id_bin(t.request_id, "req"),
        user_id: id_bin(t.user_id, "usr"),
        retention_days: t.retention_days,
        trace_id: t.trace_id,
        ts: ts
      }

      sink = Keyword.get(opts, :sink, &Ingest.append/2)

      own =
        Env.current()[:service_id] ||
          i.config["services"] |> List.wrap() |> List.first()

      cols = columns(log, match, row_ctx(env_id, own))
      _ = sink.(env_id, [{:edge_http_log, cols}])
      imported = import_on_demand({i, inst, conn}, own, t.root_span_id, match, spans, sink)
      edge(view(stored_row(cols), opts), imported, iso(now))
    else
      _ -> edge(nil, 0, nil)
    end
  end

  # spans when the root adopted a traceparent (the edge's, with Railway tracing on) and the install imports them
  defp import_on_demand({i, inst, conn}, own, root_id, match, spans, sink) do
    adopted? = Enum.any?(spans, &(&1.span_id == root_id and &1.parent_span_id != nil))

    if settings(i.config).edge_spans and adopted? and is_binary(own) do
      ctx = %{conn: conn, copts: [timeout: @on_demand_ms], sink: sink}
      svc = %{id: own, environment_id: inst.config["environment_id"]}
      known = MapSet.new(spans, & &1.span_id)

      case import_trace(ctx, svc, match, known) do
        {:ok, n} -> n
        _ -> 0
      end
    else
      0
    end
  end

  defp install(opts) do
    with %Integration{} = i <- Keyword.get_lazy(opts, :install, &Ket.Railway.connection/0),
         {:ok, inst} <- Integrations.resolved(i, nil) do
      {:ok, i, inst}
    else
      _ -> :none
    end
  end

  # columns just stored, as a stored row (for the answer of the fetch that stored them)
  defp stored_row(c),
    do: [
      c.ts,
      c.edge_request_id,
      Ecto.UUID.load!(c.request_id),
      c.service_id,
      c.deployment_id,
      c.replica_id,
      c.method,
      c.path,
      c.host,
      c.status,
      c.total_ms,
      c.upstream_ms,
      c.edge_region,
      c.upstream_address,
      c.upstream_proto,
      c.downstream_proto,
      c.upstream_errors,
      c.response_details,
      c.ip,
      c.user_agent,
      c.rx_bytes,
      c.tx_bytes,
      c.edge_only,
      c.edge_kind,
      "",
      "",
      ""
    ]

  @doc "A stored row as the API shows it; `mask_pii: true` leaves out the IP and masks the user agent."
  @spec view(list(), keyword()) :: map()
  def view(
        [
          ts,
          eid,
          rid,
          sid,
          dep,
          rep,
          method,
          path,
          host,
          status,
          total,
          up,
          region,
          addr,
          uproto,
          dproto,
          errs,
          details,
          ip,
          ua,
          rx,
          tx,
          edge_only,
          kind,
          cache,
          security,
          worker
        ],
        opts
      ) do
    mask? = Keyword.get(opts, :mask_pii, false)
    # a Cloudflare row keeps what has no column of its own as JSON in response_details (28 §11.2)
    cloudflare = if kind == "cloudflare", do: cloudflare(details, cache, security, worker)

    %{
      edge_request_id: eid,
      edge_kind: kind,
      request_id: req_id(rid),
      ts: ts |> int() |> DateTime.from_unix!(:millisecond),
      service_id: blank(sid),
      deployment_id: blank(dep),
      replica_id: blank(rep),
      method: method,
      path: path,
      host: blank(host),
      status: int(status),
      total_ms: num(total),
      upstream_ms: num(up),
      edge_region: blank(region),
      upstream_address: blank(addr),
      upstream_proto: blank(uproto),
      downstream_proto: blank(dproto),
      upstream_errors: blank(errs),
      response_details: if(cloudflare, do: nil, else: blank(details)),
      cloudflare: cloudflare,
      ip: if(mask?, do: nil, else: blank(ip)),
      user_agent: if(mask? and blank(ua), do: PII.mask(ua), else: blank(ua)),
      rx_bytes: int(rx),
      tx_bytes: int(tx),
      edge_only: int(edge_only) == 1
    }
  end

  defp cloudflare(details, cache, security, worker) do
    d =
      case Jason.decode(details || "") do
        {:ok, %{} = d} -> d
        _ -> %{}
      end

    %{
      zone: d["zone"],
      parent_ray_id: d["parent_ray_id"],
      cache_status: blank(cache),
      origin_status: d["origin_status"],
      ttfb_ms: d["ttfb_ms"],
      tls_protocol: d["tls_protocol"],
      security_action: blank(security),
      security_source: d["security_source"],
      security_rule: d["security_rule"],
      security_rule_id: d["security_rule_id"],
      worker_script: blank(worker),
      worker_status: d["worker_status"],
      worker_subrequest: d["worker_subrequest"] == true,
      worker_cpu_ms: ms_of(d["worker_cpu_us"]),
      worker_wall_ms: ms_of(d["worker_wall_us"])
    }
  end

  defp ms_of(us) when is_number(us), do: us / 1000
  defp ms_of(_), do: nil

  @doc """
  `railway_edge.http_log`: the edge HTTP log of `env_id` by edge request id or `req_` id; a kept request without a
  stored row is fetched on demand (`for_trace/4`). `not_found` when neither a row nor a kept request has the id.
  """
  @spec http_log(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def http_log(env_id, id, opts) do
    with {:ok, nil} <- stored(env_id, id, opts),
         {:ok, %{trace: t, spans: spans}} <- Read.get(env_id, id, opts) do
      case for_trace(env_id, t, spans, opts) do
        nil -> {:error, Error.new(:not_found, "request #{id} did not come through an edge")}
        e -> {:ok, e}
      end
    else
      {:ok, row} -> {:ok, edge(view(row, opts), 0, nil)}
      {:error, _} = e -> e
    end
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp uuid(env_id) do
    case Ket.ID.decode(to_string(env_id), "env") do
      {:ok, bin} -> Ecto.UUID.cast!(bin)
      :error -> raise ArgumentError, "not an env_ id"
    end
  end

  defp id_bin(nil, _prefix), do: @zero

  defp id_bin(id, prefix) do
    case Ket.ID.decode(id, prefix) do
      {:ok, bin} -> bin
      :error -> @zero
    end
  end

  defp req_id(rid) do
    case Ecto.UUID.dump(to_string(rid)) do
      {:ok, @zero} -> nil
      {:ok, bin} -> Ket.ID.encode("req", bin)
      :error -> nil
    end
  end

  # an RFC 3339 time (or Unix ms) as Unix ms; unparsable: now
  defp ms(v) when is_integer(v), do: v

  defp ms(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, d, _} -> DateTime.to_unix(d, :millisecond)
      _ -> System.system_time(:millisecond)
    end
  end

  defp ms(_), do: System.system_time(:millisecond)

  defp ns(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, d, _} -> DateTime.to_unix(d, :nanosecond)
      _ -> 0
    end
  end

  defp ns(v) when is_integer(v), do: v * 1_000_000
  defp ns(_), do: 0

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp str(nil), do: ""
  defp str(v) when is_binary(v), do: v
  defp str(v), do: to_string(v)

  defp cap(v, n), do: v |> str() |> String.slice(0, n)

  defp blank(nil), do: nil
  defp blank(""), do: nil
  defp blank(v), do: to_string(v)

  defp num(n) when is_number(n), do: n * 1.0
  defp num(%Decimal{} = d), do: Decimal.to_float(d)

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp num(_), do: nil

  defp float(v), do: num(v) || 0.0

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: round(n)
  defp int(%Decimal{} = d), do: d |> Decimal.round() |> Decimal.to_integer()

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp int(_), do: 0
end
