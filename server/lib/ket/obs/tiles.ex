defmodule Ket.Obs.Tiles do
  @moduledoc """
  Answers the dashboard's observability tiles (21 §7, #410; config schema `Ket.Insights.ObsTiles`): one call per
  tile under the dashboard's range, for Op `obs.tile`.

  Sources: `source` `"local"` reads Ket's own tables, a source name asks that federated source (21 §4.4), `"all"`
  (default) both. Aggregates (`trace_stats`, `log_volume`) are exact on local data (`Ket.Otel.Stats`) and computed
  from a search sample on federated sources (at most 2000 traces or 5000 log records per source; such groups
  carry `sampled: true`); lists and metrics go through `Ket.Obs.Federation`, merged and masked like `obs.query`.
  TraceQL (`trace_stats`, `trace_list`), PromQL (`metric`), LogQL (`log_volume`, `log_stream`) and `metric` `queries`
  (series queries of any of the three) run on Ket's own data only; with
  `source: "all"` the federated sources are listed as `skipped`. `web_vitals` reads Ket's SDK spans only.

  `${param}` placeholders in the config's strings are filled from `params.vars` (the dashboard's params); a filter
  left empty is dropped, and so is a matcher whose placeholder value is left empty. Query-language text is filled by
  `Ket.Obs.Tiles.Text` (Grafana's variable syntax). KRM tiles (`metric` with
  `signal: "krm"`, `node_status`, `top_processes`; 26 §16.2) read Ket's KRM tables (`Ket.Obs.Tiles.Krm`).
  """
  use Boundary,
    top_level?: true,
    deps: [Ket.Error, Ket.Krm, Ket.Live, Ket.Obs, Ket.Obs.Federation, Ket.Obs.Query, Ket.Otel]

  alias Ket.Error
  alias Ket.Obs.{Federation, LogQL, PromQL, Query, TraceQL}
  alias Ket.Obs.Tiles.Krm, as: KrmTiles
  alias Ket.Obs.Tiles.Text
  alias Ket.Otel.{Read, Stats}

  @trace_sample 2000
  @log_sample 5000
  @steps [10, 30, 60, 300, 600, 1800, 3600, 10_800, 21_600, 43_200, 86_400]
  @max_buckets 500
  @local_only "runs on Ket's own data only"
  @local %{"source" => "local"}

  @doc """
  Runs tile `type` with checked `config` over `params` (`from_ms`, `to_ms`, optional `step_s`, `vars`) for env
  target `target`: `{:ok, %{"type", "result", "sources", "partial", "step_s"}}`. `opts`: `:mask` (PII policy),
  `:read_opts` (as `Ket.Obs.Federation.query/3`), `:query_opts` (TraceQL/PromQL options: `mask_pii`,
  `masked_keys`, `timeout`), `:limits` (`max_series`, `max_points`, `max_range_days`), `:timeout_ms`.
  """
  @spec run(map(), String.t(), map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(target, type, config, params, opts \\ []) do
    span_s = max(div(params.to_ms - params.from_ms, 1000), 1)
    step = step(params[:step_s], span_s)
    w = %{from_ms: params.from_ms, to_ms: params.to_ms, step_s: step}
    c = fill(config, params[:vars] || %{}, w)

    with {:ok, result, statuses} <- tile(type, c, w, target, opts) do
      {:ok,
       %{
         "type" => type,
         "result" => result,
         "sources" => statuses,
         "partial" =>
           Enum.any?(statuses, &(&1["status"] in ["error", "timeout"] or &1["partial"])),
         "step_s" => step
       }}
    end
  end

  @doc "The bucket size (s) of a range of `span_s` seconds: `asked`, or a round step of ~ 120 buckets, ≤ 500 buckets."
  @spec step(pos_integer() | nil, pos_integer()) :: pos_integer()
  def step(asked, span_s) do
    floor = max(ceil_div(span_s, @max_buckets), 1)

    case asked do
      n when is_integer(n) and n > 0 -> max(n, floor)
      _ -> Enum.find(@steps, List.last(@steps), &(&1 >= span_s / 120)) |> max(floor)
    end
  end

  @doc "What query `text` of `lang` answers once `vars` fill it, or why Ket cannot run it (`Ket.Obs.Tiles.Text.check/3`)."
  @spec check(String.t(), String.t(), map()) ::
          {:ok, :series | :logs | :traces} | {:error, Error.t()}
  defdelegate check(lang, text, vars), to: Text

  @doc "Query `text` of `lang` with `vars` filled in (`Ket.Obs.Tiles.Text.fill/4`), its built-ins left alone."
  @spec fill_text(String.t(), String.t(), map()) :: String.t()
  def fill_text(lang, text, vars), do: Text.fill(lang, text, vars)

  # ---- tiles ----

  defp tile("trace_stats", %{"traceql" => q} = c, w, target, opts),
    do: series_tile(target, c, [%{"lang" => "traceql", "query" => q}], w, opts)

  defp tile("log_volume", %{"logql" => q} = c, w, target, opts),
    do: series_tile(target, c, [%{"lang" => "logql", "query" => q}], w, opts)

  defp tile("metric", %{"queries" => [_ | _] = qs} = c, w, target, opts),
    do: series_tile(target, c, qs, w, opts)

  defp tile("log_stream", %{"logql" => q} = c, w, target, opts) do
    with :ok <- local_only(c) do
      timed_local(target, c, fn -> logql_logs(target, q, logql_params(c, w, opts), opts) end)
    end
  end

  defp tile("trace_stats", c, w, target, opts) do
    breakdown = c["breakdown"] || "none"

    local = fn ->
      filters =
        Map.merge(window(w), %{
          service: c["service"],
          name: c["span_name"],
          errors: if(c["status"] == "error", do: true),
          min_duration_ms: c["min_duration_ms"],
          max_duration_ms: c["max_duration_ms"],
          step_ms: w.step_s * 1000,
          breakdown: Map.get(%{"service" => :service, "span_name" => :name}, breakdown)
        })

      with {:ok, r} <- Stats.red(target.env_id, filters, opts[:read_opts] || []) do
        groups =
          Enum.map(r.groups, &group(&1.key, &1.points, "local", false, breakdown))

        {:ok, %{groups: groups, totals: [{r.totals, false}]}, r.totals.count}
      end
    end

    remote = fn ->
      query = %{
        "service" => c["service"],
        "span_name" => c["span_name"],
        "status" => c["status"],
        "min_duration_ms" => c["min_duration_ms"],
        "max_duration_ms" => c["max_duration_ms"],
        "limit" => @trace_sample
      }

      {"trace_search", query, &red_sample(&1, w, breakdown)}
    end

    with {:ok, parts, statuses} <- aggregate(target, c, w, local, remote, opts) do
      groups = Enum.flat_map(parts, & &1.groups)

      {:ok,
       %{
         "groups" => groups,
         "totals" => totals(Enum.flat_map(parts, & &1.totals)),
         "breakdown" => breakdown
       }, statuses}
    end
  end

  defp tile("trace_list", %{"traceql" => q} = c, w, target, opts) do
    with :ok <- local_only(c) do
      params = %{window: window(w), limit: c["limit"] || 20}

      timed_local(target, c, fn -> traceql_search(target, q, params, opts) end)
    end
  end

  defp tile("trace_list", c, w, target, opts) do
    query =
      Map.merge(range(w), %{
        "service" => c["service"],
        "span_name" => c["span_name"],
        "status" => c["status"],
        "min_duration_ms" => c["min_duration_ms"],
        "max_duration_ms" => c["max_duration_ms"],
        "limit" => c["limit"] || 20,
        "order" => c["order"] || "latest"
      })

    federated(target, c, "trace_search", query, opts)
  end

  defp tile("log_volume", c, w, target, opts) do
    breakdown = c["breakdown"] || "severity"

    local = fn ->
      filters =
        Map.merge(window(w), %{
          severity: c["min_severity"],
          service: c["service"],
          q: c["contains"],
          step_ms: w.step_s * 1000,
          breakdown: Map.get(%{"severity" => :severity, "service" => :service}, breakdown)
        })

      with {:ok, r} <- Stats.log_volume(target.env_id, filters, opts[:read_opts] || []) do
        {:ok, %{groups: Enum.map(r.groups, &group(&1.key, &1.points, "local", false, breakdown))},
         r.total}
      end
    end

    remote = fn ->
      query = %{
        "services" => List.wrap(c["service"]),
        "min_severity" => c["min_severity"],
        "contains" => c["contains"],
        "limit" => @log_sample
      }

      {"log_search", query, &volume_sample(&1, w, breakdown)}
    end

    with {:ok, parts, statuses} <- aggregate(target, c, w, local, remote, opts) do
      {:ok, %{"groups" => Enum.flat_map(parts, & &1.groups), "breakdown" => breakdown}, statuses}
    end
  end

  defp tile("log_stream", c, w, target, opts) do
    query =
      Map.merge(range(w), %{
        "services" => List.wrap(c["service"]),
        "min_severity" => c["min_severity"],
        "contains" => c["contains"],
        "limit" => c["limit"] || 50,
        "direction" => "backward"
      })

    federated(target, c, "log_search", query, opts)
  end

  # KRM node metrics, monitors and processes (26 §16.2): Ket's own tables only
  defp tile("metric", %{"signal" => "krm"} = c, w, target, opts),
    do: timed_local(target, @local, fn -> KrmTiles.metric(target.env_id, c, w, ro(opts)) end)

  defp tile("node_status", c, _w, target, _opts),
    do: timed_local(target, @local, fn -> KrmTiles.node_status(target.env_id, c) end)

  defp tile("top_processes", c, w, target, opts),
    do:
      timed_local(target, @local, fn ->
        KrmTiles.top_processes(target.env_id, c, w, ro(opts))
      end)

  defp tile("metric", %{"promql" => q} = c, w, target, opts),
    do: series_tile(target, c, [%{"lang" => "promql", "query" => q}], w, opts)

  defp tile("metric", c, w, target, opts) do
    query =
      Map.merge(range(w), %{
        "name" => c["name"],
        "matchers" => c["matchers"],
        "aggregation" => c["aggregation"],
        "by" => c["by"],
        "step_s" => min(w.step_s, 86_400)
      })

    federated(target, c, "metric_range", query, opts)
  end

  defp tile("web_vitals", c, w, target, opts) do
    filters =
      Map.merge(window(w), %{page: c["page"], device: c["device"], country: c["country"]})

    timed_local(target, %{"source" => "local"}, fn ->
      with {:ok, vitals} <- Stats.web_vitals(target.env_id, filters, opts[:read_opts] || []) do
        {:ok, %{"vitals" => Enum.map(vitals, &stringify/1)},
         Enum.sum(Enum.map(vitals, & &1.count))}
      end
    end)
  end

  defp tile(type, _c, _w, _target, _opts),
    do: {:error, Error.new(:invalid_input, "unknown observability tile #{inspect(type)}")}

  # the query-language tiles, on Ket's own data: the series of every query in one chart, named by its legend
  defp series_tile(target, c, queries, w, opts) do
    with :ok <- local_only(c) do
      timed_local(target, c, fn -> all_results(target, c, queries, w, opts) end)
    end
  end

  defp all_results(target, c, queries, w, opts) do
    with {:ok, results} <- all_series(target, queries, w, opts) do
      r = one_result(results, queries, c["legend"])
      {:ok, r, length(r["series"])}
    end
  end

  defp one_result(results, queries, legend) do
    series =
      for {r, q} <- Enum.zip(results, queries),
          s <- r["series"],
          do: named(s, Text.legend(q["legend"] || legend, s["labels"]))

    results
    |> Enum.reduce(&Map.merge(&2, &1, fn _k, a, b -> both(a, b) end))
    |> Map.put("series", series)
  end

  defp named(s, nil), do: s
  defp named(s, legend), do: Map.put(s, "legend", legend)

  defp both(a, b) when is_list(a), do: a ++ b
  defp both(a, b), do: a or b

  defp all_series(target, queries, w, opts) do
    queries
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {%{"lang" => lang, "query" => q}, n}, {:ok, acc} ->
      case series(lang, target, q, w, opts) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        {:error, e} when length(queries) == 1 -> {:halt, {:error, e}}
        {:error, e} -> {:halt, {:error, %{e | message: "query #{n}: #{e.message}"}}}
      end
    end)
    |> case do
      {:ok, rs} -> {:ok, Enum.reverse(rs)}
      err -> err
    end
  end

  defp series("traceql", target, q, w, opts) do
    params = Map.merge(limits(opts), %{window: window(w), step_ms: w.step_s * 1000})

    with {:ok, res} <- TraceQL.metrics(target.env_id, q, params, opts[:query_opts] || []),
         do:
           {:ok,
            %{"series" => Enum.map(res.series, &points_series/1), "truncated" => res.truncated}}
  end

  defp series("logql", target, q, w, opts) do
    case LogQL.query(target.env_id, q, logql_params(%{}, w, opts), opts[:query_opts] || []) do
      {:ok, %{series: series} = res} ->
        {:ok, %{"series" => Enum.map(series, &points_series/1), "warnings" => res.warnings}}

      {:ok, _streams} ->
        {:error,
         Error.new(
           :invalid_input,
           "LogQL: this query answers log lines, not numbers: count them, as in count_over_time(... [$__auto]), or show them in a log_stream tile"
         )}

      err ->
        err
    end
  end

  defp series("promql", target, q, w, opts) do
    params =
      Map.merge(limits(opts), %{start: w.from_ms, end: w.to_ms, step: w.step_s * 1000})

    with {:ok, res} <- PromQL.query_range(target.env_id, q, params, opts[:query_opts] || []),
         do:
           {:ok, %{"series" => Enum.map(res.result, &prom_series/1), "warnings" => res.warnings}}
  end

  defp limits(opts),
    do: %{
      max_series: opts[:limits][:max_series] || 500,
      max_points: opts[:limits][:max_points] || 11_000
    }

  defp logql_params(c, w, opts) do
    Map.merge(limits(opts), %{
      mode: :range,
      window: window(w),
      step_ms: w.step_s * 1000,
      limit: c["limit"] || 50,
      direction: :backward,
      max_range_days: opts[:limits][:max_range_days] || 30
    })
  end

  defp logql_logs(target, q, params, opts) do
    case LogQL.query(target.env_id, q, params, opts[:query_opts] || []) do
      {:ok, %{streams: streams}} ->
        logs =
          for(
            %{labels: labels, values: values} <- streams,
            {ns, line} <- values,
            do: log(Map.new(labels), ns, line)
          )
          |> Enum.sort_by(& &1["time_ns"], :desc)

        {:ok, %{"logs" => logs}, length(logs)}

      {:ok, _series} ->
        {:error,
         Error.new(
           :invalid_input,
           "LogQL: this query answers numbers, not log lines: show it in a log_volume tile"
         )}

      err ->
        err
    end
  end

  defp log(labels, ns, line),
    do: %{
      "time_ns" => ns,
      "body" => line,
      "severity_number" => 0,
      "severity_text" => labels["level"] || labels["severity_text"] || "",
      "service" => labels["service_name"] || "",
      "attributes" => labels,
      "source" => "local",
      "sources" => ["local"]
    }

  defp points_series(s),
    do: %{"labels" => Map.new(s.labels), "points" => Enum.map(s.points, &Tuple.to_list/1)}

  defp traceql_search(target, q, params, opts) do
    with {:ok, res} <- TraceQL.search(target.env_id, q, params, opts[:query_opts] || []) do
      traces = Enum.map(res.traces, &traceql_trace/1)
      {:ok, %{"traces" => traces}, length(traces)}
    end
  end

  # ---- sources ----

  # a list or metric tile: one federated query over the picked sources (local included)
  defp federated(target, c, shape, query, opts) do
    with {:ok, q} <- Query.new(shape, compact(query)),
         {:ok, r} <-
           Federation.query(target, q,
             sources: sources(c["source"]),
             timeout_ms: opts[:timeout_ms],
             mask: opts[:mask],
             read_opts: opts[:read_opts] || []
           ) do
      {:ok, r["result"], r["sources"]}
    end
  end

  defp sources(nil), do: "all"
  defp sources("all"), do: "all"
  defp sources(name), do: [name]

  # an aggregate tile: local exactly (`local.()`), the federated sources from a search sample (`remote.()`)
  defp aggregate(target, c, w, local, remote, opts) do
    source = c["source"] || "all"

    with {:ok, mine, mine_status} <- maybe_local(source, local),
         {:ok, theirs, statuses} <- maybe_remote(source, target, {w, remote}, opts) do
      {:ok, mine ++ theirs, mine_status ++ statuses}
    end
  end

  defp maybe_local(source, local) when source in ["all", "local"] do
    {us, out} = :timer.tc(local)
    took = div(us, 1000)

    case out do
      {:ok, part, items} ->
        {:ok, [part], [local_status("ok", nil, took, items)]}

      {:error, %Error{} = e} when source == "all" ->
        {:ok, [], [local_status("error", e.message, took, 0)]}

      {:error, _} = err ->
        err
    end
  end

  defp maybe_local(_source, _local), do: {:ok, [], []}

  defp maybe_remote("local", _target, _remote, _opts), do: {:ok, [], []}

  defp maybe_remote(source, target, {w, remote}, opts) do
    names = if source == "all", do: remote_names(target), else: [source]

    if names == [] do
      {:ok, [], []}
    else
      {shape, query, sample} = remote.()

      with {:ok, q} <- Query.new(shape, compact(Map.merge(query, range(w)))),
           {:ok, r} <-
             Federation.query(target, q,
               sources: names,
               timeout_ms: opts[:timeout_ms],
               mask: opts[:mask],
               read_opts: opts[:read_opts] || []
             ) do
        {:ok, [sample.(r["result"])], r["sources"]}
      end
    end
  end

  defp remote_names(target),
    do:
      for(
        %{name: n} = s <- Federation.sources(target),
        n != "local",
        Federation.default?(s),
        do: n
      )

  defp local_only(%{"source" => s}) when s not in [nil, "all", "local"],
    do:
      {:error,
       Error.new(
         :invalid_input,
         "a TraceQL, PromQL or LogQL tile #{@local_only}: source is local or all"
       )}

  defp local_only(_c), do: :ok

  # a query-language tile: Ket's own data; the federated sources of `all` are listed as skipped
  defp timed_local(target, c, fun) do
    {us, out} = :timer.tc(fun)

    with {:ok, result, items} <- out do
      {:ok, result, [local_status("ok", nil, div(us, 1000), items) | skipped_remotes(target, c)]}
    end
  end

  defp skipped_remotes(_target, %{"source" => s}) when s not in [nil, "all"], do: []
  defp skipped_remotes(target, _c), do: for(n <- remote_names(target), do: skipped(n))

  defp skipped(name),
    do: %{
      "name" => name,
      "type" => "integration",
      "kind" => nil,
      "status" => "skipped",
      "error" => "the query language #{@local_only}",
      "partial" => false,
      "took_ms" => 0,
      "items" => 0
    }

  defp local_status(status, error, took, items),
    do: %{
      "name" => "local",
      "type" => "local",
      "kind" => "ket",
      "status" => status,
      "error" => error,
      "partial" => false,
      "took_ms" => took,
      "items" => items
    }

  # ---- samples ----

  # RED per bucket of the traces a federated search returned, per source and breakdown key
  defp red_sample(%{"traces" => traces}, w, breakdown) do
    groups =
      traces
      |> Enum.group_by(&{&1["source"], key(&1, breakdown)})
      |> Enum.map(fn {{source, k}, ts} ->
        points =
          ts
          |> Enum.group_by(&bucket(&1["start_ms"], w))
          |> Enum.map(fn {b, xs} -> [b | red_point(xs)] end)
          |> Enum.sort()

        group(k, points, source, true, breakdown)
      end)

    totals =
      traces
      |> Enum.group_by(& &1["source"])
      |> Enum.map(fn {_, xs} ->
        [n, err, p50, p95, p99] = red_point(xs)
        {%{count: n, errors: err, p50: p50, p95: p95, p99: p99}, true}
      end)

    %{groups: groups, totals: totals}
  end

  defp red_sample(_result, _w, _breakdown), do: %{groups: [], totals: []}

  defp red_point(traces) do
    ds = traces |> Enum.map(&(&1["duration_ms"] || 0)) |> Enum.sort()
    errors = Enum.count(traces, &((&1["error_count"] || 0) > 0))
    [length(traces), errors, pct(ds, 0.5), pct(ds, 0.95), pct(ds, 0.99)]
  end

  # nearest-rank percentile of a sorted list
  defp pct([], _q), do: nil
  defp pct(ds, q), do: Enum.at(ds, max(ceil(q * length(ds)) - 1, 0)) * 1.0

  defp key(t, "service"), do: t["root_service"] || ""
  defp key(t, "span_name"), do: t["root_name"] || ""
  defp key(t, "source"), do: t["source"]
  defp key(_t, _none), do: ""

  # log counts per bucket of the records a federated search returned
  defp volume_sample(%{"logs" => logs}, w, breakdown) do
    groups =
      logs
      |> Enum.group_by(&{&1["source"], log_key(&1, breakdown)})
      |> Enum.map(fn {{source, k}, xs} ->
        points =
          xs
          |> Enum.frequencies_by(&bucket(div(&1["time_ns"] || 0, 1_000_000), w))
          |> Enum.map(fn {b, n} -> [b, n] end)
          |> Enum.sort()

        group(k, points, source, true, breakdown)
      end)

    %{groups: groups}
  end

  defp volume_sample(_result, _w, _breakdown), do: %{groups: []}

  defp log_key(l, "severity"), do: Read.severity(l["severity_number"] || 0, l["severity_text"])
  defp log_key(l, "service"), do: l["service"] || ""
  defp log_key(l, "source"), do: l["source"]
  defp log_key(_l, _none), do: ""

  defp bucket(nil, w), do: w.from_ms
  defp bucket(ms, w), do: div(ms - w.from_ms, w.step_s * 1000) * w.step_s * 1000 + w.from_ms

  # a breakdown by source keys each source's one group by its name
  defp group(k, points, source, sampled, breakdown),
    do: %{
      "key" => if(breakdown == "source", do: source, else: k),
      "source" => source,
      "sampled" => sampled,
      "points" => points
    }

  # the headline of all sources: counts added, percentiles weighted by each source's count
  defp totals(parts) do
    n = Enum.sum(for {t, _} <- parts, do: t.count)
    err = Enum.sum(for {t, _} <- parts, do: t.errors)

    %{
      "count" => n,
      "errors" => err,
      "p50" => weighted(parts, :p50),
      "p95" => weighted(parts, :p95),
      "p99" => weighted(parts, :p99),
      "sampled" => Enum.any?(parts, &elem(&1, 1))
    }
  end

  defp weighted(parts, k) do
    xs = for {t, _} <- parts, t.count > 0, t[k] != nil, do: {t[k], t.count}
    w = xs |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    if w > 0, do: Enum.sum(Enum.map(xs, fn {v, c} -> v * c end)) / w
  end

  # ---- helpers ----

  defp traceql_trace(t),
    do: %{
      "trace_id" => t.trace_id,
      "root_service" => t.root_service,
      "root_name" => t.root_name,
      "start_ms" => div(t.start_ns, 1_000_000),
      "duration_ms" => t.duration_ms,
      "span_count" => t.span_count,
      "source" => "local",
      "sources" => ["local"]
    }

  defp prom_series(%{metric: labels, values: values}),
    do: %{
      "labels" => labels,
      "points" => Enum.map(values, fn [t, v] -> [round(t * 1000), prom_num(v)] end)
    }

  defp prom_num(v) when is_number(v), do: v * 1.0

  defp prom_num(v) when is_binary(v) do
    case Float.parse(v) do
      {f, ""} -> f
      _ -> nil
    end
  end

  defp prom_num(_v), do: nil

  defp ro(opts), do: Keyword.take(opts[:read_opts] || [], [:conn, :database])

  defp window(w),
    do: %{
      from: DateTime.from_unix!(w.from_ms, :millisecond),
      to: DateTime.from_unix!(w.to_ms, :millisecond)
    }

  defp range(w), do: %{"from_ms" => w.from_ms, "to_ms" => w.to_ms}

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp compact(m), do: Map.reject(m, fn {_, v} -> v in [nil, "", []] end)

  # `${name}` from the dashboard params in every string of the config; an emptied filter is dropped
  @doc false
  def fill(config, vars, w \\ nil) do
    config
    |> Map.new(fn
      {"matchers", ms} when is_list(ms) ->
        {"matchers", fill_matchers(ms, vars)}

      {lang, q} when lang in ~w(traceql promql logql) and is_binary(q) ->
        {lang, Text.fill(lang, q, vars, w)}

      {"legend", l} when is_binary(l) ->
        {"legend", Text.fill("legend", l, vars, w)}

      {"queries", qs} when is_list(qs) ->
        {"queries",
         Enum.map(qs, fn %{"lang" => lang} = q ->
           q
           |> Map.update!("query", &Text.fill(lang, &1, vars, w))
           |> Map.update("legend", nil, &(&1 && Text.fill("legend", &1, vars, w)))
         end)}

      {k, v} ->
        {k, fill_value(v, vars)}
    end)
    |> Map.reject(fn {_, v} -> is_binary(v) and String.trim(v) == "" end)
  end

  # a matcher whose `${param}` value is left empty is dropped (an unset variable matches everything)
  defp fill_matchers(ms, vars) do
    for m <- ms, filled = fill_matcher(m, vars), filled != nil, do: filled
  end

  defp fill_matcher([l, op, v], vars) when is_binary(v) do
    case fill_value(v, vars) do
      "" -> if String.contains?(v, "${"), do: nil, else: [l, op, ""]
      filled -> [l, op, filled]
    end
  end

  defp fill_matcher(m, vars), do: fill_value(m, vars)

  defp fill_value(s, vars) when is_binary(s),
    do:
      Regex.replace(~r/\$\{(\w+)\}/, s, fn _m, k ->
        case Map.fetch(vars, k) do
          {:ok, v} when is_binary(v) or is_number(v) or is_boolean(v) ->
            to_string(v)

          # an unset param empties its placeholder (a filter left empty is dropped)
          _ ->
            ""
        end
      end)

  defp fill_value(l, vars) when is_list(l), do: Enum.map(l, &fill_value(&1, vars))
  defp fill_value(v, _vars), do: v

  defp ceil_div(a, b), do: div(a + b - 1, b)
end
