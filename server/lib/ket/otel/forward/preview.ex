defmodule Ket.Otel.Forward.Preview do
  @moduledoc """
  `forward_rules.preview` (21 §5.2): what rules would do to a sample, through the functions the forwarders run
  (`Ket.Otel.Forward.Pipeline`). The sample is the newest stored items of the last minutes or a pasted OTLP/JSON
  export request, read like the receiver reads one.

  Stored items are what the environment's PII policy left, with metric attributes and structured log bodies as text;
  a `raw` rule therefore shows the scrubbed form here (a pasted request shows the real one). Ket's own telemetry and
  KRM's are not in the sample: they are never forwarded. A sample for a Ket peer also holds stored events; incidents
  are not sampled.

  For a reader who may not see PII the sample is masked before the rules run (`mask/3`), not the answer after: a
  `rename` would carry a value past a mask that goes by its key, and a filter would answer questions about it. The
  rules then see `[masked]`.
  """

  alias Ket.Compliance.PII
  alias Ket.{Error, Otel}
  alias Ket.Ingest.{Enrich, EnvConfig, Portable}
  alias Ket.Otel.{Decode, Normalize, Read, Settings}
  alias Ket.Otel.Forward.{Item, Pipeline, Rule}

  @max_items 1000
  @hour_s 3600
  @signals [
    {"traces", :traces, "resourceSpans"},
    {"logs", :logs, "resourceLogs"},
    {"metrics", :metrics, "resourceMetrics"}
  ]

  @kinds @signals
         |> Map.new(fn {name, signal, _} -> {name, signal} end)
         |> Map.put("events", :events)
  @event_columns [:country_code | Map.values(Enrich.promoted())]

  @doc "The most items a preview runs."
  def max_items, do: @max_items

  @doc """
  Runs `rules` (`Rule.parse/1` fields, in order) of the install `destination` over `sample`: `%{"otlp" => request}` or
  `%{"minutes", "limit"}` (stored items). `opts`: `:mask` (a PII policy: the sample's contents are masked with
  it and the values under `:masked_keys` hidden), `:conn`, `:database`, `:now`. `{:ok, %{items, matched, sampled_out,
  sent, unmatched, rejected, estimate}}`; `estimate` is nil for a pasted request.
  """
  @spec run(String.t(), String.t(), [map()], map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def run(env_id, destination, rules, sample, opts \\ []) do
    rules = Enum.map(rules, &Rule.compile/1)

    with {:ok, cfg} <- EnvConfig.fetch(env_id),
         {:ok, {_, dest}} <- Ket.ID.decode(destination),
         {:ok, {entries, rejected}} <- sample(sample, env_id, cfg, rules, opts) do
      entries = mask(entries, opts[:mask], opts[:masked_keys] || MapSet.new())
      route = %{policy: cfg.pii_policy, destination: dest}
      routed = entries |> Enum.map(&Pipeline.route(&1, rules, route)) |> Enum.with_index()
      sent = sent(routed)
      items = items(entries, routed, sent)

      with {:ok, estimate} <- estimate(sample, env_id, entries, sent, opts) do
        out = Enum.count(routed, &match?({{:sampled_out, _, _}, _}, &1))
        matched = Enum.count(routed, &(not match?({{:unmatched, _}, _}, &1)))

        {:ok,
         %{
           items: items,
           matched: matched,
           sampled_out: out,
           sent: length(sent),
           unmatched: length(entries) - matched,
           rejected: rejected,
           estimate: estimate
         }}
      end
    end
  end

  # [{item as sent, the sample's indexes in it}], batched like the forwarder batches a full buffer
  defp sent(routed) do
    kept = for {{:send, rule, item}, i} <- routed, do: {rule, item, i}

    kept
    |> Enum.group_by(fn {rule, item, _} -> {rule, item.signal} end)
    |> Enum.flat_map(fn {{rule, _}, group} ->
      group |> batches(rule.batch) |> Enum.flat_map(&aggregate(&1, rule))
    end)
  end

  defp batches(group, %{"max_items" => max_n, "max_bytes" => max_bytes}) do
    Enum.chunk_while(
      group,
      {[], 0, 0},
      fn {_, item, _} = x, {acc, n, bytes} ->
        size = Item.size(item)

        if n > 0 and (n == max_n or bytes + size > max_bytes),
          do: {:cont, Enum.reverse(acc), {[x], 1, size}},
          else: {:cont, {[x | acc], n + 1, bytes + size}}
      end,
      fn {acc, _, _} -> {:cont, Enum.reverse(acc), nil} end
    )
  end

  defp aggregate(batch, rule) do
    indexes = batch |> Enum.map(&elem(&1, 2)) |> List.to_tuple()

    for {item, sources} <- batch |> Enum.map(&elem(&1, 1)) |> Pipeline.aggregate(rule),
        do: {item, Enum.map(sources, &elem(indexes, &1))}
  end

  defp items(entries, routed, sent) do
    # the first source of a combined point shows it, the others point there
    after_of =
      for {item, [first | rest]} <- sent, i <- [first | rest], into: %{}, do: {i, {first, item}}

    for {entry, {route, i}} <- Enum.zip(entries, routed) do
      item = Item.new(entry, raw?(route))
      {first, result} = Map.get(after_of, i, {i, nil})

      %{
        signal: item.signal,
        service: item.service,
        name: item.name,
        time: DateTime.from_unix!(div(item.time_ns, 1000), :microsecond),
        rule: rule(route),
        dropped_by: dropped_by(route),
        before: content(item),
        after: if(result && first == i, do: content(result)),
        merged_into: if(first != i, do: first)
      }
    end
  end

  defp raw?({:unmatched, _}), do: false
  defp raw?({_, rule, _}), do: rule.raw?

  defp rule({:unmatched, _}), do: nil
  defp rule({_, rule, _}), do: rule.name

  defp dropped_by({:unmatched, step}), do: Atom.to_string(step)
  defp dropped_by({:sampled_out, _, _}), do: "sample"
  defp dropped_by({:send, _, _}), do: nil

  defp content(item) do
    base = %{"attributes" => item.attrs, "resource" => item.resource}

    own =
      case item.signal do
        "traces" ->
          %{
            "status" => Item.status(item),
            "status_message" => item.status_message,
            "duration_ms" => item.c.duration_ns / 1_000_000,
            "events" => item.events,
            "links" => item.links
          }

        "logs" ->
          %{"severity" => item.c.severity_number, "body" => item.body}

        "metrics" ->
          keys = ~w(kind unit value count sum min max bucket_bounds bucket_counts exp_scale)a
          item.c |> Map.take(keys) |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

        "events" ->
          Map.drop(item.c.json, ~w(event ts properties))
      end

    Map.merge(base, own)
  end

  # an entry's contents, also as received (`fwd`, `fwd.raw`)
  @contents ~w(attrs resource_attrs resource events links body status_message json)a

  defp mask(entries, nil, _keys), do: entries

  defp mask(entries, policy, keys) do
    hide = fn m ->
      for {k, v} <- m, into: %{}, do: {k, if(k in @contents, do: hide(v, keys, policy), else: v)}
    end

    for {kind, c} <- entries do
      fwd =
        Map.new(hide.(c[:fwd] || %{}), fn {k, v} -> {k, if(k == :raw, do: hide.(v), else: v)} end)

      {kind, c |> hide.() |> Map.put(:fwd, fwd)}
    end
  end

  # the detectors' findings and, at any depth, the values under the keys the project marks as PII
  defp hide(text, keys, policy) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, v} when is_map(v) or is_list(v) -> v |> hide(keys, policy) |> Jason.encode!()
      _ -> PII.mask(text, policy)
    end
  end

  defp hide(v, keys, policy), do: v |> flagged(keys) |> PII.mask(policy)

  defp flagged(%{} = m, keys),
    do: Map.new(m, fn {k, v} -> {k, if(k in keys, do: "[masked]", else: flagged(v, keys))} end)

  defp flagged(l, keys) when is_list(l), do: Enum.map(l, &flagged(&1, keys))
  defp flagged(v, _keys), do: v

  # --- the sample -----------------------------------------------------------------------------------------------------

  defp sample(%{"otlp" => %{} = req}, env_id, cfg, rules, _opts) do
    settings = cfg.otel |> Settings.effective() |> Map.put("max_items", @max_items)

    ctx =
      %{env_id: env_id, kind: :sk}
      |> Otel.ctx(cfg, settings, :json)
      |> Map.put(:forward, %{raw: Enum.any?(rules, & &1.raw?), via: []})

    case for {_, signal, key} <- @signals, is_map_key(req, key), do: {signal, key} do
      [] ->
        {:error,
         Error.new(
           :invalid_input,
           "sample.otlp is an OTLP/JSON export request with resourceSpans, resourceLogs or resourceMetrics",
           %{field: "sample.otlp"}
         )}

      found ->
        each(found, {[], 0}, fn {signal, key}, acc ->
          pasted(signal, Map.take(req, [key]), ctx, acc)
        end)
    end
  end

  defp sample(sample, env_id, _cfg, rules, opts) do
    # incidents (`alerts`) are not telemetry with a table of its own
    signals =
      rules |> Enum.flat_map(& &1.signals) |> Enum.uniq() |> Enum.filter(&is_map_key(@kinds, &1))

    limit = min(sample["limit"] || 200, @max_items)
    to = opts[:now] || DateTime.utc_now()

    args = %{
      from: DateTime.add(to, -(sample["minutes"] || 15) * 60, :second),
      to: to,
      limit: max(div(limit, max(length(signals), 1)), 1)
    }

    with {:ok, ed} <- env_db(env_id, opts),
         do: each(signals, {[], 0}, &stored(&1, ed, args, opts, &2))
  end

  defp env_db(env_id, opts) do
    with {:ok, env} <- Read.env_uuid(env_id),
         {:ok, db} <- Read.database(opts),
         do: {:ok, {env, db}}
  end

  defp pasted(signal, req, ctx, {entries, rejected}) do
    case Decode.decode(signal, :json, Jason.encode!(req)) do
      {:ok, msg} ->
        r = Normalize.run(signal, msg, ctx)
        {:ok, {entries ++ r.entries, rejected + r.rejected}}

      {:error, reason} ->
        {:error, Error.new(:invalid_input, "sample.otlp: #{reason}")}
    end
  end

  defp stored(signal, ed, args, opts, {entries, 0}) do
    with {:ok, rows} <- Read.run(opts, statement(Map.fetch!(@kinds, signal), ed, args)),
         do: {:ok, {entries ++ Enum.map(rows, &entry(signal, &1)), 0}}
  end

  # a reduce that stops at the first error
  defp each(list, acc, fun) do
    Enum.reduce_while(list, {:ok, acc}, fn x, {:ok, acc} ->
      case fun.(x, acc) do
        {:ok, _} = ok -> {:cont, ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # items and bytes per second at the last hour's rate, with the sample's share and sizes
  defp estimate(%{"otlp" => _}, _env_id, _entries, _sent, _opts), do: {:ok, nil}

  defp estimate(_stored, env_id, entries, sent, opts) do
    to = opts[:now] || DateTime.utc_now()
    args = %{from: DateTime.add(to, -@hour_s, :second), to: to}
    sampled = Enum.frequencies_by(entries, &(&1 |> Item.new(false) |> Map.fetch!(:signal)))

    sizes =
      Enum.group_by(sent, fn {item, _} -> item.signal end, fn {item, _} -> Item.size(item) end)

    with {:ok, ed} <- env_db(env_id, opts),
         do: each(Enum.sort(sampled, :desc), [], &received(&1, ed, args, sizes, opts, &2))
  end

  defp received({signal, n}, ed, args, sizes, opts, acc) do
    args = Map.put(args, :signal, Map.fetch!(@kinds, signal))

    with {:ok, [[count]]} <- Read.run(opts, statement(:count, ed, args)),
         do: {:ok, [rate(signal, int(count) / @hour_s, n, sizes[signal] || []) | acc]}
  end

  # `n` items of the sample left as `sizes`
  defp rate(signal, per_s, n, sizes) do
    %{
      signal: signal,
      received_per_s: Float.round(per_s, 3),
      items_per_s: Float.round(per_s / n * length(sizes), 3),
      bytes_per_s: Float.round(per_s / n * Enum.sum(sizes), 1)
    }
  end

  # --- statements -----------------------------------------------------------------------------------------------------

  @tables %{traces: "otel_spans", logs: "otel_logs", metrics: "otel_metrics", events: "events"}

  @doc """
  One read (`%{sql, params, settings}`), for `run/5` and the goldens: `:traces`, `:logs`, `:metrics` (the newest
  `limit` items in `[from, to)`), `:events` or `:count` (of `signal`).
  """
  @spec statement(atom(), {String.t(), String.t()}, map()) :: map()
  def statement(:count, {env, db}, %{signal: signal} = args) do
    stmt("SELECT count() FROM #{db}.#{@tables[signal]} WHERE #{where(signal)}", env, args)
  end

  def statement(:events, {env, db}, args) do
    sql = """
    SELECT event, toUnixTimestamp64Milli(ts), toString(uuid), anonymous_id, app_user_id, toString(session_id),
           consent, properties, user_set, source, #{Enum.join(@event_columns, ", ")}
    FROM #{db}.events
    WHERE #{where(:events)}
    ORDER BY ts DESC LIMIT {limit:UInt32}
    """

    s = stmt(sql, env, args)
    %{s | params: Map.put(s.params, "limit", args.limit)}
  end

  def statement(signal, {env, db}, args) do
    sql = """
    SELECT #{columns(signal)},
           resource_attrs, scope_name, flags, source, toString(integration_id)
    FROM #{db}.#{@tables[signal]}
    WHERE #{where(signal)}
    ORDER BY ts DESC LIMIT {limit:UInt32}
    """

    s = stmt(sql, env, args)
    %{s | params: Map.put(s.params, "limit", args.limit)}
  end

  defp stmt(sql, env, args) do
    %{
      sql: sql,
      params: %{
        "env" => env,
        "from" => DateTime.to_unix(args.from, :millisecond),
        "to" => DateTime.to_unix(args.to, :millisecond)
      },
      settings: []
    }
  end

  # Ket's own rows (request traces, product metrics, forwarding health) and KRM's never go through the rules
  defp where(signal) do
    "env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')" <>
      " AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" <>
      if(signal == :events,
        do: "",
        else: " AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'"
      )
  end

  defp columns(:traces) do
    """
    service_name, toString(start_ns), toString(duration_ns), trace_id, span_id, parent_span_id, trace_state, name,
           kind, status_code, status_message, attrs, events, links, dropped, scope_version\
    """
  end

  defp columns(:logs) do
    """
    service_name, toString(time_ns), toUnixTimestamp64Milli(observed_ts), severity_number, severity_text, body,
           event_name, trace_id, span_id, attrs, dropped\
    """
  end

  defp columns(:metrics) do
    """
    service_name, name, toString(series_hash), toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(start_ts), kind,
           unit, temporality, monotonic, mapKeys(attrs), mapValues(attrs), value, count, sum, min, max,
           bucket_bounds, bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset,
           exp_negative_counts, quantiles, quantile_values\
    """
  end

  # a stored row as the WAL entry it came from
  defp entry("events", [name, ts, uuid, anon, app, session, consent, props, set, source | columns]) do
    @event_columns
    |> Enum.map(&Atom.to_string/1)
    |> Enum.zip(columns)
    |> Map.new()
    |> Map.merge(%{
      "event" => name,
      "ts" => int(ts),
      "uuid" => uuid,
      "anonymous_id" => anon,
      "app_user_id" => app,
      "session_id" => session,
      "consent" => consent,
      "properties" => props,
      "user_set" => set
    })
    |> Portable.from_row()
    |> Item.event(source)
  end

  defp entry("traces", row) do
    [service, start, duration, trace, span, parent, state, name, kind, status, message, attrs] ++
      [events, links, dropped, version | rest] = row

    {:otel_span,
     Map.merge(tail(rest), %{
       service_name: service,
       start_ns: int(start),
       duration_ns: int(duration),
       trace_id: trace,
       span_id: span,
       parent_span_id: parent,
       trace_state: state,
       name: name,
       kind: int(kind),
       status_code: int(status),
       status_message: message,
       attrs: attrs,
       events: events,
       links: links,
       dropped: int(dropped),
       scope_version: version
     })}
  end

  defp entry("logs", row) do
    [service, time, observed, severity, text, body, event, trace, span, attrs, dropped | rest] =
      row

    {:otel_log,
     Map.merge(tail(rest), %{
       service_name: service,
       time_ns: int(time),
       observed_ts: int(observed),
       severity_number: int(severity),
       severity_text: text,
       body: body,
       event_name: event,
       trace_id: trace,
       span_id: span,
       attrs: attrs,
       dropped: int(dropped)
     })}
  end

  defp entry("metrics", row) do
    [service, name, series, ts, start, kind, unit, temporality, monotonic, keys, values] ++
      [value, count, sum, min, max, bounds, counts, scale, zero, offset, neg_offset, neg_counts] ++
      [quantiles, quantile_values | rest] = row

    {:otel_metric,
     Map.merge(tail(rest), %{
       service_name: service,
       name: name,
       series_hash: int(series),
       ts: int(ts),
       start_ts: int(start),
       kind: kind,
       unit: unit,
       temporality: int(temporality),
       monotonic: int(monotonic),
       attrs: Map.new(Enum.zip(keys, values)),
       value: float(value),
       count: int(count),
       sum: float(sum),
       min: float(min),
       max: float(max),
       bucket_bounds: Enum.map(bounds, &float/1),
       bucket_counts: Enum.map(counts, &int/1),
       exp_scale: int(scale),
       exp_zero_count: int(zero),
       exp_offset: int(offset),
       exp_negative_offset: int(neg_offset),
       exp_negative_counts: Enum.map(neg_counts, &int/1),
       quantiles: Enum.map(quantiles, &float/1),
       quantile_values: Enum.map(quantile_values, &float/1)
     })}
  end

  defp tail([resource, scope, flags, source, integration]) do
    %{
      resource_attrs: resource,
      scope_name: scope,
      flags: int(flags),
      # a row written before 0397 has none
      source: if(source in [nil, ""], do: "otlp", else: source),
      integration_id: integration && Ecto.UUID.dump!(integration)
    }
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_binary(n), do: String.to_integer(n)
  defp int(n) when is_float(n), do: trunc(n)
  defp int(nil), do: 0

  defp float(n) when is_number(n), do: n * 1.0
  defp float(_), do: 0.0
end
