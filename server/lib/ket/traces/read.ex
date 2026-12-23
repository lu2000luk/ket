defmodule Ket.Traces.Read do
  @moduledoc """
  Reads behind the `request_traces.*` Ops (13 §17.2, §18, #258), on every analytics backend (the SQL is the neutral
  form `Ket.Analytics` renders per dialect; every value is a bound parameter):

    * `list/3`: the last kept requests of an env (the zero env id for env-less requests) in a time range (default
      the last 24 hours) on the sort key `(env_id, ts)`, newest first, with filters, paged by `(ts, request_id)`;
    * `get/3`: one request by `req_` or `air_` id (a UUIDv7: its own ±5 minutes, then the bloom filter), by
      32-hex trace id, by the client's `x-request-id` or by the edge's request id (in a time range, default the
      last 24 hours); then its spans from `otel_spans` (`service_name = 'ket'`, its trace id, the request's time
      span, the subtree of its root, plus the spans Railway recorded above the root: `scope_name = 'railway'`
      rows of 27 §10.3, the root's parent chain, and the spans of the Cloudflare Workers around it:
      `Ket.Traces.Workers`) and the script invocations that name the request
      (`script_invocations.request_id`: on the request path and follow-up work);
    * `vars/1`: the 13 §16.2 variables a stored summary row still knows (for `request_trace_settings.test`).

  `opts`: `:conn` (default `:read`), `:mask_pii` (true: the IP and the app's user id are left out, user agents,
  span attributes, events and status messages masked like other PII reads, OD-26).
  """
  alias Ket.Compliance.PII
  alias Ket.Error
  alias Ket.Trace.Edge
  alias Ket.Traces.{Store, Workers}

  @max_limit 200
  # (ts, request_id) below the cursor, spelled out: Doris has no row-value comparison
  @cursor_cond "(ts < fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC') OR " <>
                 "(ts = fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC') AND request_id < {c_id:UUID}))"
  # a ray id is stored as `cf-ray` sent it, with the data center: its 16 digits find it with or without one
  @ray_cond "startsWith(edge_request_id, {edge_request_id:String})"
  @day_ms 86_400_000
  @id_window_ms 300_000
  @max_spans 5_000
  @edge_lead_ms 60_000
  @zero <<0::128>>
  @client_id ~r/\A[A-Za-z0-9._:-]{1,128}\z/

  @columns """
  toString(request_id), toUnixTimestamp64Milli(ts), trace_id, root_span_id, client_request_id, type, route, method,
  op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip, country, region, city,
  asn, user_agent, toString(user_id), distinct_id, toString(key_id), toString(member_id), toString(ai_request_id),
  model, alias, provider, ai_cache, script_ids, invocation_ids, cache_hits, links, span_count, error_count,
  keep_reason, partial, node, ket_version, retention_days, source, edge_kind, edge_request_id, edge_region,
  edge_queue_us, replica_id, replica_region, deployment_id, client_traced, client_sampled
  """

  @filters [
    {:type, "type = {type:String}", "String"},
    {:route, "route = {route:String}", "String"},
    {:method, "method = {method:String}", "String"},
    {:op, "op = {op:String}", "String"},
    {:status, "status = {status:UInt16}", "UInt16"},
    {:error_code, "error_code = {error_code:String}", "String"},
    {:model, "model = {model:String}", "String"},
    {:provider, "provider = {provider:String}", "String"},
    {:keep_reason, "keep_reason = {keep_reason:String}", "String"},
    {:user_id, "user_id = {user_id:UUID}", "UUID"},
    {:key_id, "key_id = {key_id:UUID}", "UUID"},
    {:script_id, "has(script_ids, {script_id:UUID})", "UUID"},
    {:edge_kind, "edge_kind = {edge_kind:String}", "String"},
    {:edge_request_id, "edge_request_id = {edge_request_id:String}", "String"},
    {:edge_region, "edge_region = {edge_region:String}", "String"},
    {:replica_id, "replica_id = {replica_id:String}", "String"},
    {:replica_region, "replica_region = {replica_region:String}", "String"},
    {:deployment_id, "deployment_id = {deployment_id:String}", "String"}
  ]
  @prefixes %{user_id: "usr", key_id: "key", script_id: "scr"}
  @kinds %{
    0 => "unspecified",
    1 => "internal",
    2 => "server",
    3 => "client",
    4 => "producer",
    5 => "consumer"
  }

  @doc """
  Kept requests of `env_id` (`env_...`), newest first. `filters`: `from` / `to` (DateTime, default the last 24 h),
  `type`, `route`, `method`, `op`, `status`, `status_class` (2..5), `min_duration_ms`, `error_code`, `has_error`,
  `model`, `provider`, `keep_reason`, `user_id`, `key_id`, `script_id`, `link_kind`, `source`
  (`Ket.Traces.Vars.sources/0`; rows stored before the column count as `other`), the edge filters (27 §9.2)
  `edge_kind`, `edge_request_id`, `edge_region`, `min_edge_queue_ms`, `replica_id`, `replica_region`,
  `deployment_id`, `limit` (1..200, default 50), `after`. `{:ok, %{requests: [...], next}}`.
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, params} <- filter_params(filters, %{"env" => env}),
         {:ok, cursor} <- cursor(filters[:after]),
         {:ok, rows} <-
           query(
             opts,
             list_sql(conds(params, filters, cursor)),
             list_params(params, filters, cursor, limit)
           ) do
      page = rows |> Enum.take(limit) |> Enum.map(&row(&1, env_id, opts))
      next = if length(rows) > limit, do: encode_cursor(List.last(page))
      {:ok, %{requests: page, next: next}}
    end
  end

  defp conds(params, filters, cursor) do
    for(
      {k, clause, _} <- @filters,
      Map.has_key?(params, Atom.to_string(k)),
      do:
        if(k == :edge_request_id and Edge.ray(params["edge_request_id"]),
          do: @ray_cond,
          else: clause
        )
    ) ++
      extra_conds(filters) ++ if(cursor, do: [@cursor_cond], else: [])
  end

  defp list_params(params, filters, cursor, limit) do
    {from, to} = range(filters)

    params
    |> Map.merge(extra_params(filters))
    |> Map.merge(%{"from" => from, "to" => to, "limit" => limit + 1})
    |> put_cursor(cursor)
  end

  @doc false
  # the list statement for `conds` (beyond env and range), public for the dialect goldens
  def list_sql(conds) do
    """
    SELECT #{String.trim(@columns)} FROM request_traces
    WHERE #{Enum.join(["env_id = {env:UUID}", "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')", "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | conds], " AND ")}
    ORDER BY ts DESC, request_id DESC LIMIT {limit:UInt32}
    """
  end

  @doc false
  # every optional list condition, for the dialect goldens
  def all_conds do
    for({_, clause, _} <- @filters, do: clause) ++
      extra_conds(%{
        status_class: 5,
        min_duration_ms: 1,
        has_error: true,
        link_kind: "x",
        min_edge_queue_ms: 1
      }) ++
      extra_conds(%{has_error: false, source: "dashboard"}) ++
      extra_conds(%{source: "other"}) ++
      [@ray_cond, @cursor_cond]
  end

  defp extra_conds(f) do
    [
      f[:status_class] && "status >= {s_lo:UInt16} AND status < {s_hi:UInt16}",
      f[:min_duration_ms] && "duration_us >= {min_us:UInt64}",
      f[:min_edge_queue_ms] && "edge_kind != '' AND edge_queue_us >= {min_edge_us:UInt32}",
      f[:has_error] == true && "(status >= 500 OR error_count > 0 OR error_code != '')",
      f[:has_error] == false && "status < 500 AND error_count = 0 AND error_code = ''",
      f[:link_kind] && "arrayExists(l -> startsWith(l, {link_kind:String}), links)",
      # rows stored before 0262 have '' and are `other`
      f[:source] == "other" && "(source = 'other' OR source = '')",
      f[:source] not in [nil, "other"] && "source = {source:String}"
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp extra_params(f) do
    %{}
    |> put_if(f[:status_class], fn c -> %{"s_lo" => c * 100, "s_hi" => c * 100 + 100} end)
    |> put_if(f[:min_duration_ms], fn ms -> %{"min_us" => round(ms * 1000)} end)
    |> put_if(f[:min_edge_queue_ms], fn ms ->
      %{"min_edge_us" => min(round(ms * 1000), 900_000_000)}
    end)
    |> put_if(f[:link_kind], fn k -> %{"link_kind" => k <> ":"} end)
    |> put_if(if(f[:source] != "other", do: f[:source]), fn s -> %{"source" => s} end)
  end

  defp put_if(p, nil, _fun), do: p
  defp put_if(p, v, fun), do: Map.merge(p, fun.(v))

  defp filter_params(filters, base) do
    Enum.reduce_while(@filters, {:ok, base}, fn {k, _clause, type}, {:ok, acc} ->
      case Map.get(filters, k) do
        nil -> {:cont, {:ok, acc}}
        v -> param(k, type, v, acc)
      end
    end)
  end

  defp param(k, "UUID", v, acc) do
    case Ket.ID.decode(to_string(v), Map.fetch!(@prefixes, k)) do
      {:ok, bin} ->
        {:cont, {:ok, Map.put(acc, Atom.to_string(k), Ecto.UUID.cast!(bin))}}

      :error ->
        {:halt, {:error, Error.new(:invalid_input, "#{k} is not a #{@prefixes[k]}_ id")}}
    end
  end

  defp param(:edge_request_id, _type, v, acc),
    do: {:cont, {:ok, Map.put(acc, "edge_request_id", bare_ray(v))}}

  defp param(k, _type, v, acc), do: {:cont, {:ok, Map.put(acc, Atom.to_string(k), v)}}

  defp bare_ray(v) do
    case Edge.ray(v) do
      {ray, _colo} -> ray
      nil -> v
    end
  end

  defp range(filters) do
    to = ms(filters[:to]) || System.os_time(:millisecond) + 1
    from = ms(filters[:from]) || to - @day_ms
    {from, to}
  end

  defp ms(%DateTime{} = d), do: DateTime.to_unix(d, :millisecond)
  defp ms(_), do: nil

  # ---- one request ---------------------------------------------------------------------------------------------

  @doc """
  One kept request of `env_id` by `id`: a `req_` or `air_` id, a 32-hex trace id, the client's `x-request-id` or the
  edge's request id (`X-Railway-Request-Id`, 27 §9.2, or a Cloudflare ray id) (`opts` `:from` / `:to` bound the last three, default the last
  24 hours; the newest match wins). `{:ok, %{trace, spans, invocations, start_ns}}`: the summary, the spans of its
  root's subtree (oldest first), the script invocations that name the request and the unix nanoseconds the span
  offsets count from (nil without spans); `not_found` when nothing is stored.
  """
  @spec get(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, id, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, cond, params} <- lookup(id, opts),
         {:ok, rows} <- query(opts, get_sql(cond), Map.put(params, "env", env)),
         {:ok, r} <- first(rows, id),
         trace = row(r, env_id, opts),
         {:ok, {spans, t0}} <- spans(env, trace, opts),
         {:ok, invs} <- invocations(env, trace, opts) do
      {:ok, %{trace: trace, spans: spans, invocations: invs, start_ns: t0}}
    end
  end

  defp first([r | _], _id), do: {:ok, r}
  defp first([], id), do: {:error, Error.new(:not_found, "no kept request trace #{id}")}

  @doc false
  def get_sql(cond) do
    """
    SELECT #{String.trim(@columns)} FROM request_traces
    WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND #{cond}
    ORDER BY ts DESC LIMIT 1
    """
  end

  @doc false
  # the condition and parameters an id form looks up by
  def lookup(id, opts) when is_binary(id) do
    id = String.trim(id)

    case Ket.ID.decode(id) do
      {:ok, {p, <<ms::48, _::80>> = bin}} when p in ["req", "air"] ->
        {:ok, "request_id = {rid:UUID}",
         %{
           "rid" => Ecto.UUID.cast!(bin),
           "from" => ms - @id_window_ms,
           "to" => ms + @id_window_ms
         }}

      _ ->
        {from, to} = range(Map.new(Keyword.take(opts, [:from, :to])))

        cond do
          Regex.match?(~r/\A[0-9a-fA-F]{32}\z/, id) ->
            {:ok, "trace_id = {tid:String}",
             %{"tid" => String.downcase(id), "from" => from, "to" => to}}

          Edge.ray(id) ->
            {:ok,
             "(client_request_id = {cid:String} OR startsWith(edge_request_id, {eid:String}))",
             %{"cid" => id, "eid" => bare_ray(id), "from" => from, "to" => to}}

          # the client's x-request-id, or the edge's request id (27 §9.2)
          Regex.match?(@client_id, id) ->
            {:ok, "(client_request_id = {cid:String} OR edge_request_id = {eid:String})",
             %{"cid" => id, "eid" => id, "from" => from, "to" => to}}

          true ->
            {:error,
             Error.new(
               :invalid_input,
               "id must be a req_ or air_ id, a 32-hex trace id, a client request id or an edge request id (a Cloudflare ray id)"
             )}
        end
    end
  end

  def lookup(_id, _opts), do: {:error, Error.new(:invalid_input, "id is required")}

  @span_columns "span_id, parent_span_id, name, kind, status_code, status_message, start_ns, duration_ns, attrs, " <>
                  "events, links, source, service_name"

  @doc false
  # Worker spans by ray id, for the dialect goldens
  def worker_spans_sql, do: Workers.spans_sql(@span_columns)

  @doc false
  # Ket's own spans first: a Worker that starts before the root and has thousands of spans takes only the room left
  def spans_sql do
    """
    SELECT #{@span_columns}
    FROM otel_spans
    WHERE env_id = {env:UUID} AND (service_name = 'ket' OR scope_name = 'railway' OR #{Workers.source_cond()})
      AND trace_id = {tid:String}
      AND ts >= fromUnixTimestamp64Milli({s_from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({s_to:Int64}, 'UTC')
    ORDER BY CASE WHEN #{Workers.source_cond()} THEN 1 ELSE 0 END, start_ns LIMIT {max:UInt32}
    """
  end

  defp spans(env, trace, opts) do
    start = DateTime.to_unix(trace.ts, :millisecond)
    span_ms = div(trace.duration_us + trace.post_us, 1000)

    # an edge's span starts before Ket's root: by the edge queue time, and its own time at the edge; so does the
    # Worker's that sent its traceparent. A short Cloudflare window must not cut Railway's minute (27 §10.3).
    lead_ms =
      if trace.edge_kind || trace.client_traced,
        do: div(trace.edge_queue_us || 0, 1000) + max(@edge_lead_ms, Workers.window_ms()),
        else: 0

    params = %{
      "env" => env,
      "tid" => trace.trace_id,
      "s_from" => start - 1 - lead_ms,
      "s_to" => start + span_ms + 1_000,
      "max" => @max_spans
    }

    with {:ok, rows} <- query(opts, spans_sql(), params) do
      tree =
        rows
        |> with_workers(env, trace, opts)
        |> Enum.map(&span_map/1)
        |> subtree(trace.root_span_id)

      t0 = tree |> Enum.map(& &1.start_ns) |> Enum.min(fn -> nil end)
      {:ok, {tree |> offsets() |> Enum.map(&mask_span(&1, opts)), t0}}
    end
  end

  # 28 §13.5: by ray id only when no Worker span shares the trace id
  defp with_workers(rows, env, trace, opts) do
    if Enum.any?(rows, &worker_row?/1) do
      rows
    else
      params = %{"env" => env, "max" => @max_spans}
      rows ++ Workers.by_ray(trace, @span_columns, params, &query(opts, &1, &2))
    end
  end

  defp worker_row?(row), do: Workers.source?(Enum.at(row, -2))

  defp span_map([
         id,
         parent,
         name,
         kind,
         status,
         message,
         start_ns,
         dur,
         attrs,
         events,
         links | from
       ]) do
    attrs = attrs |> decode(%{}) |> recorded_by(from)

    %{
      span_id: id,
      parent_span_id: if(parent == "", do: nil, else: parent),
      name: name,
      kind: Map.get(@kinds, int(kind), "internal"),
      status: if(int(status) == 2, do: "error", else: "ok"),
      status_message: if(message == "", do: nil, else: message),
      start_ns: int(start_ns),
      duration_us: div(int(dur), 1000),
      attributes: attrs,
      events: decode(events, []),
      links:
        for(
          l <- decode(links, []),
          do: %{
            trace_id: l["trace_id"],
            span_id: l["span_id"],
            attributes: l["attributes"] || %{}
          }
        ),
      cached: attrs["ket.cached"] == true,
      phase: attrs["ket.phase"] || "pre_response",
      aggregate:
        case attrs do
          %{"ket.aggregate.count" => n} ->
            %{
              count: n,
              total_us: div(int(attrs["ket.aggregate.total_ns"]), 1000),
              max_us: div(int(attrs["ket.aggregate.max_ns"]), 1000)
            }

          _ ->
            nil
        end
    }
  end

  # a trace id can hold more than one request (a distributed trace through Ket twice): only this root's subtree, and
  # the imported spans above it (27 §10.3: the edge span is the root's parent), and every Worker span: those above the
  # root, and beside it when the Worker's trace is another one
  defp subtree(spans, root) do
    children = Enum.group_by(spans, & &1.parent_span_id)
    by_id = Map.new(spans, &{&1.span_id, &1})

    case by_id[root] do
      nil ->
        Enum.sort_by(spans, & &1.start_ns)

      r ->
        (Enum.filter(spans, &worker?/1) ++
           ancestors(r, by_id, [], 64) ++ collect([r], children, []))
        |> Enum.uniq_by(& &1.span_id)
        |> Enum.sort_by(& &1.start_ns)
    end
  end

  defp worker?(s), do: s.attributes["ket.source"] == "cloudflare"

  defp ancestors(_s, _by_id, acc, 0), do: acc

  defp ancestors(s, by_id, acc, depth) do
    case by_id[s.parent_span_id] do
      %{attributes: %{"ket.source" => s}} = p when s in ["railway", "cloudflare"] ->
        ancestors(p, by_id, [p | acc], depth - 1)

      _ ->
        acc
    end
  end

  defp collect([], _children, acc), do: acc

  defp collect([s | rest], children, acc),
    do: collect(Map.get(children, s.span_id, []) ++ rest, children, [s | acc])

  # a Worker's span is known by its row's source, not by what a sender wrote into its attributes
  defp recorded_by(attrs, [source, service]) do
    cond do
      Workers.source?(source) ->
        Map.merge(attrs, %{"ket.source" => "cloudflare", "service.name" => service})

      attrs["ket.source"] == "cloudflare" ->
        Map.delete(attrs, "ket.source")

      true ->
        attrs
    end
  end

  defp offsets([]), do: []

  defp offsets(spans) do
    t0 = spans |> Enum.map(& &1.start_ns) |> Enum.min()

    for s <- spans do
      events =
        for e <- s.events,
            do: %{
              name: e["name"],
              offset_us: div(int(e["time_ns"]) - t0, 1000),
              attributes: e["attributes"] || %{}
            }

      s
      |> Map.put(:start_us, div(s.start_ns - t0, 1000))
      |> Map.delete(:start_ns)
      |> Map.put(:events, events)
    end
  end

  @doc false
  def invocations_sql do
    """
    SELECT toString(inv_id), toString(script_id), hook, hook_class, status, toUnixTimestamp64Milli(ts), wall_us
    FROM script_invocations
    WHERE env_id = {env:UUID} AND request_id IN ({rid:String}, {aid:String})
      AND ts >= fromUnixTimestamp64Milli({i_from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({i_to:Int64}, 'UTC')
    ORDER BY ts LIMIT 100
    """
  end

  # script invocations that name the request: on its path (sync) and follow-up work after it (13 §15.4)
  defp invocations(env, trace, opts) do
    {:ok, bin} = Ket.ID.decode(trace.request_id, "req")
    start = DateTime.to_unix(trace.ts, :millisecond)

    params = %{
      "env" => env,
      "rid" => trace.request_id,
      "aid" => Ket.ID.encode("air", bin),
      "i_from" => start - 1_000,
      "i_to" => start + 3_600_000
    }

    with {:ok, rows} <- query(opts, invocations_sql(), params) do
      {:ok,
       for [inv, scr, hook, class, status, ts, wall] <- rows do
         %{
           inv_id: Ket.ID.encode("inv", Ecto.UUID.dump!(inv)),
           script_id: Ket.ID.encode("scr", Ecto.UUID.dump!(scr)),
           hook: hook,
           hook_class: to_string(class),
           status: to_string(status),
           ts: DateTime.from_unix!(int(ts), :millisecond),
           wall_us: int(wall),
           follow_up: to_string(class) != "sync"
         }
       end}
    end
  end

  # ---- rows ----------------------------------------------------------------------------------------------------

  @doc false
  def row(
        [
          rid,
          ts,
          tid,
          root,
          cid,
          type,
          route,
          method,
          op,
          listener,
          status,
          error_code,
          dur,
          ttfb,
          post,
          bytes_in,
          bytes_out,
          ip,
          country,
          region,
          city,
          asn,
          ua,
          user,
          distinct,
          key,
          member,
          air,
          model,
          alias_,
          provider,
          ai_cache,
          script_ids,
          inv_ids,
          cache_hits,
          links,
          span_count,
          error_count,
          keep_reason,
          partial,
          node,
          version,
          retention,
          source,
          edge_kind,
          edge_request_id,
          edge_region,
          edge_queue_us,
          replica_id,
          replica_region,
          deployment_id,
          client_traced,
          client_sampled
        ],
        env_id,
        opts
      ) do
    mask? = Keyword.get(opts, :mask_pii, false)

    %{
      request_id: id("req", rid),
      env_id: if(env_id == Store.instance_env(), do: nil, else: env_id),
      ts: DateTime.from_unix!(int(ts), :millisecond),
      trace_id: tid,
      root_span_id: root,
      client_request_id: blank(cid),
      type: type,
      route: route,
      method: method,
      op: blank(op),
      listener: listener,
      status: int(status),
      error_code: blank(error_code),
      duration_us: int(dur),
      ttfb_us: int(ttfb),
      post_us: int(post),
      bytes_in: int(bytes_in),
      bytes_out: int(bytes_out),
      ip: if(mask?, do: nil, else: blank(ip)),
      country: blank(country),
      region: blank(region),
      city: blank(city),
      asn: if(int(asn) == 0, do: nil, else: int(asn)),
      user_agent: if(mask?, do: mask(blank(ua)), else: blank(ua)),
      user_id: id("usr", user),
      distinct_id: if(mask?, do: nil, else: blank(distinct)),
      key_id: id("key", key),
      member_id: id("mem", member),
      ai_request_id: id("air", air),
      model: blank(model),
      alias: blank(alias_),
      provider: blank(provider),
      ai_cache: blank(ai_cache),
      script_ids: ids("scr", script_ids),
      invocation_ids: ids("inv", inv_ids),
      cache_hits: list(cache_hits),
      links: list(links),
      span_count: int(span_count),
      error_count: int(error_count),
      keep_reason: keep_reason,
      partial: int(partial) == 1,
      node: node,
      ket_version: version,
      retention_days: int(retention),
      source: if(source in [nil, ""], do: "other", else: source),
      edge_kind: blank(edge_kind),
      edge_request_id: blank(edge_request_id),
      edge_region: blank(edge_region),
      edge_queue_us: if(blank(edge_kind), do: int(edge_queue_us)),
      replica_id: blank(replica_id),
      replica_region: blank(replica_region),
      deployment_id: blank(deployment_id),
      client_traced: truthy?(client_traced),
      client_sampled: truthy?(client_sampled)
    }
  end

  @doc """
  The 13 §16.2 variables a stored summary (`row/3` output) still knows; the others (`auth.kind`, `geo.continent`,
  `response.streamed`, `scripts.hooks`, ...) are null.
  """
  @spec vars(map()) :: map()
  def vars(r) do
    dt = r.ts

    %{
      "request.id" => r.request_id,
      "request.type" => r.type,
      "request.route" => r.route,
      "request.method" => r.method,
      "request.op" => r.op || "",
      "request.source" => r.source,
      "request.listener" => r.listener,
      "request.time" => DateTime.to_unix(dt, :millisecond),
      "request.hour" => dt.hour,
      "request.weekday" => Date.day_of_week(dt),
      "request.ip" => r.ip,
      "request.user_agent" => r.user_agent,
      "request.bytes_in" => r.bytes_in,
      "response.status" => r.status,
      "response.error_code" => r.error_code || "",
      "response.duration_ms" => div(r.duration_us, 1000),
      "response.ttfb_ms" => div(r.ttfb_us, 1000),
      "response.post_ms" => div(r.post_us, 1000),
      "response.bytes_out" => r.bytes_out,
      "geo.country" => r.country,
      "geo.region" => r.region,
      "geo.city" => r.city,
      "geo.asn" => r.asn,
      "auth.key_id" => r.key_id || "",
      "auth.member_id" => r.member_id || "",
      "user.id" => r.user_id,
      "user.app_id" => r.distinct_id,
      "env.id" => r.env_id,
      "ai.model" => r.model,
      "ai.alias" => r.alias,
      "ai.provider" => r.provider,
      "ai.cache" => r.ai_cache,
      "scripts.ids" => r.script_ids,
      "scripts.count" => length(r.invocation_ids),
      "cache.hits" => r.cache_hits,
      "trace.span_count" => r.span_count,
      "trace.error_count" => r.error_count,
      "edge.kind" => r.edge_kind,
      "edge.region" => r.edge_region,
      "edge.queue_ms" => r.edge_queue_us && div(r.edge_queue_us, 1000),
      "replica.id" => r.replica_id,
      "replica.region" => r.replica_region,
      "trace.client_traced" => r[:client_traced],
      "trace.client_sampled" => r[:client_sampled]
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp mask_span(s, opts) do
    if Keyword.get(opts, :mask_pii, false),
      do: %{
        s
        | attributes: PII.mask(s.attributes),
          events: PII.mask(s.events),
          status_message: mask(s.status_message)
      },
      else: s
  end

  defp mask(nil), do: nil
  defp mask(s), do: PII.mask(s)

  # ---- helpers -------------------------------------------------------------------------------------------------

  defp env_uuid(env_id) do
    case Ket.ID.decode(to_string(env_id), "env") do
      {:ok, bin} -> {:ok, Ecto.UUID.cast!(bin)}
      :error -> {:error, Error.new(:invalid_input, "env_id is not an env_ id")}
    end
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(c) do
    with {:ok, raw} <- Base.url_decode64(c, padding: false),
         [ts, id] <- String.split(raw, ":", parts: 2),
         {ts, ""} <- Integer.parse(ts),
         {:ok, _} <- Ecto.UUID.cast(id) do
      {:ok, {ts, id}}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor of this list")}
    end
  end

  defp put_cursor(p, nil), do: p
  defp put_cursor(p, {ts, id}), do: Map.merge(p, %{"c_ts" => ts, "c_id" => id})

  defp encode_cursor(r) do
    {:ok, bin} = Ket.ID.decode(r.request_id, "req")

    Base.url_encode64("#{DateTime.to_unix(r.ts, :millisecond)}:#{Ecto.UUID.cast!(bin)}",
      padding: false
    )
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp id(_prefix, nil), do: nil

  defp id(prefix, v) do
    case uuid_bin(v) do
      nil -> nil
      @zero -> nil
      bin -> Ket.ID.encode(prefix, bin)
    end
  end

  defp ids(prefix, l), do: l |> list() |> Enum.map(&id(prefix, &1)) |> Enum.reject(&is_nil/1)

  # a UUID as the backends return it: 16 bytes (an array element) or its text form
  defp uuid_bin(<<_::128>> = b), do: b

  defp uuid_bin(s) when is_binary(s) do
    case Ecto.UUID.dump(s) do
      {:ok, b} -> b
      :error -> nil
    end
  end

  defp uuid_bin(_), do: nil

  defp decode(s, default) when is_binary(s) and s != "" do
    case Jason.decode(s) do
      {:ok, v} -> v
      _ -> default
    end
  end

  defp decode(_, default), do: default

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  defp blank(nil), do: nil
  defp blank(""), do: nil
  defp blank(s), do: to_string(s)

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

  # a 0/1 column (rows stored before it: null)
  defp truthy?(v), do: v == true or int(v) == 1
end
