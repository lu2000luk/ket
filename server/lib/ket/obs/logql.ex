defmodule Ket.Obs.LogQL do
  @moduledoc """
  LogQL over the env's log streams (21 §5.3.3): `query/4` (log and metric queries, range and instant),
  `labels/3`, `label_values/4`, `series/4` and `stats/4`. The Loki API (`KetWeb.Obs.Loki`) and Op `obs.logql`
  answer from them.

  A log query reads exactly `limit` lines when the store answers all of its stages, else up to 50 000 of the
  newest (oldest, `forward`) lines and runs the rest of the pipeline here, with a warning when lines were left
  unread. A counting metric whose stages the store answers counts there per bucket; any other metric reads its
  lines (at most 50 000, else `invalid_input` asking to narrow the query) and evaluates here.

  `opts` as `Ket.Obs.TraceQL`: `:conn`, `:database`, `:mask_pii`, `:masked_keys`, `:timeout`.
  """

  alias Ket.Error
  alias Ket.Obs.LogQL.{Compile, Metrics, Parser, Pipeline, Streams}
  alias Ket.Obs.TraceQL

  @max_scan 50_000
  @max_bucket_rows 200_000
  @counting ~w(count_over_time rate bytes_over_time bytes_rate)

  @doc """
  Runs `query`. `params`: `mode` (`:range` or `:instant`), `window` (`%{from, to}`, range), `time` (instant),
  `step_ms`, `limit` (lines, default 100), `direction` (`:backward` default, `:forward`), `max_series`,
  `max_points`, `max_range_days` (the longest `[range]` selector). Answers `{:ok, %{result_type: "streams",
  streams, warnings}}` (`streams`: `[%{labels, values:
  [{ns, line}]}]`) or `{:ok, %{result_type: "matrix" | "vector", series, warnings}}` (`series`: `[%{labels,
  points: [{ms, value}]}]`).
  """
  @spec query(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def query(env_id, query, params, opts \\ []) do
    masked = TraceQL.masked(opts)

    with {:ok, ast} <- Parser.parse(query),
         :ok <- Compile.check_masked(Compile.labels_used(ast), Streams.masked_labels(masked)),
         {:ok, ed} <- TraceQL.ed(env_id, opts) do
      run_query(ast, ed, params, Map.new(opts) |> Map.put(:masked, masked))
    end
  end

  defp run_query({:log, _}, _ed, %{mode: :instant}, _o),
    do:
      {:error,
       Error.new(:invalid_input, "LogQL: a log query is not an instant query: use query_range")}

  defp run_query({:log, log}, ed, params, o) do
    if Enum.any?(log.stages, &match?({:unwrap, _, _}, &1)),
      do: {:error, Error.new(:invalid_input, "LogQL: | unwrap belongs in a metric query")},
      else: logs(log, ed, params, o)
  end

  defp run_query({:metric, m}, ed, params, o), do: metric(m, ed, params, o)

  # ---- log queries ----

  defp logs(log, ed, params, o) do
    plan = Compile.plan(log)
    limit = params[:limit] || 100
    dir = params[:direction] || :backward
    scan = if plan.complete, do: limit, else: @max_scan

    with {:ok, rows} <-
           run(o, Compile.statement(:lines, ed, {plan, params.window, dir, scan + 1})) do
      entries =
        rows
        |> Enum.take(scan)
        |> Enum.map(&Streams.entry(plan.source, &1, o.masked))
        |> Pipeline.run(plan.rest)
        |> Enum.take(limit)

      warnings =
        if not plan.complete and length(rows) > scan and length(entries) < limit,
          do: [scan_warning(scan, dir)],
          else: []

      {:ok, %{result_type: "streams", streams: streams(entries), warnings: warnings}}
    end
  end

  defp scan_warning(scan, dir) do
    which = if dir == :forward, do: "oldest", else: "newest"

    "Ket read the #{scan} #{which} lines of the range: narrow the selector or the range to see older matches"
  end

  defp streams(entries) do
    entries
    |> Enum.group_by(& &1.labels)
    |> Enum.map(fn {labels, es} ->
      %{labels: labels, values: Enum.map(es, &{ns(&1), &1.line})}
    end)
    |> Enum.sort_by(& &1.labels)
  end

  defp ns(%{ns: 0, ts: ts}), do: ts * 1_000_000
  defp ns(%{ns: ns}), do: ns

  # ---- metric queries ----

  defp metric(m, ed, params, o) do
    with {:ok, times} <- times(params),
         {:ok, points} <- metric_points(Metrics.range_node(m), m, ed, times, params, o) do
      series = Metrics.eval(m, points, times)
      series_out(series, params)
    end
  end

  defp series_out(series, params) do
    max = params[:max_series] || 500

    if map_size(series) > max do
      {:error,
       Error.new(
         :invalid_input,
         "LogQL: the query has more than #{max} series: aggregate it with sum by (…)"
       )}
    else
      out =
        series
        |> Enum.map(fn {labels, samples} -> %{labels: labels, points: samples} end)
        |> Enum.sort_by(& &1.labels)

      type = if params[:mode] == :instant, do: "vector", else: "matrix"
      {:ok, %{result_type: type, series: out, warnings: []}}
    end
  end

  # `vector(1) + vector(1)` (Grafana's health check) reads nothing
  defp metric_points(nil, _m, _ed, _times, _params, _o), do: {:ok, %{}}

  defp metric_points({:range, fun, log, range_ms, _param, _g}, m, ed, times, params, o) do
    qfrom = hd(times) - range_ms
    max_ms = params[:max_range_days] && params[:max_range_days] * 86_400_000

    # the request window is checked by the Op; the selector's [range] widens the scan by up to as much again
    if max_ms && range_ms > max_ms,
      do:
        {:error,
         Error.new(
           :invalid_input,
           "LogQL: the range selector is longer than #{params[:max_range_days]} days"
         )},
      else: points(m, fun, Compile.plan(log), ed, {qfrom, List.last(times), range_ms, params}, o)
  end

  defp times(%{mode: :instant} = params) do
    {:ok, [DateTime.to_unix(params[:time] || DateTime.utc_now(), :millisecond)]}
  end

  defp times(%{window: %{from: from, to: to}} = params) do
    a = DateTime.to_unix(from, :millisecond)
    b = DateTime.to_unix(to, :millisecond)
    step = params[:step_ms] || max(div(b - a, 250) |> div(1000) |> Kernel.*(1000), 1000)
    max_points = params[:max_points] || 11_000

    if div(b - a, step) + 1 > max_points,
      do:
        {:error,
         Error.new(
           :invalid_input,
           "exceeded maximum resolution of #{max_points} points per timeseries: raise the step"
         )},
      else: {:ok, Enum.to_list(a..b//step)}
  end

  defp points(m, fun, plan, ed, {qfrom, qto, range_ms, params}, o) do
    unwrapped? = Enum.any?(plan.rest, &match?({:unwrap, _, _}, &1))
    bytes_ok? = fun not in ~w(bytes_over_time bytes_rate) or Streams.line_sql(plan.source) != nil

    if plan.complete and fun in @counting and not unwrapped? and bytes_ok?,
      do: bucket_points(m, plan, ed, {qfrom, qto, range_ms, params}, o),
      else: raw_points(plan, ed, qfrom, qto, o)
  end

  # counts on the store: buckets of gcd(step, range) tile every window `(t - range, t]` exactly
  defp bucket_points(m, plan, ed, {qfrom, qto, range_ms, params}, o) do
    step = if params[:mode] == :instant, do: range_ms, else: params[:step_ms] || range_ms
    g = Integer.gcd(step, range_ms)
    group = direct_by(m) || :stream

    if div(qto - qfrom, g) > @max_bucket_rows do
      {:error,
       Error.new(
         :invalid_input,
         "LogQL: the step and range make too many buckets: raise the step"
       )}
    else
      stmt = Compile.statement(:buckets, ed, {plan, qfrom, qto, g, group, @max_bucket_rows})

      with {:ok, rows} <- run(o, stmt), :ok <- cap(rows, @max_bucket_rows) do
        {:ok, rows |> Enum.map(&bucket_point(&1, plan, group, qfrom, g, o)) |> by_labels()}
      end
    end
  end

  defp bucket_point(row, plan, group, qfrom, g, o) do
    [b | rest] = row
    {gs, [n, nb]} = Enum.split(rest, length(rest) - 2)

    labels =
      case group do
        :stream ->
          Streams.labels(plan.source, gs, o.masked)

        ls ->
          ls
          |> Enum.zip(gs)
          |> Enum.reject(fn {_l, v} -> v in ["", nil] end)
          |> Map.new(fn {l, v} -> {l, to_string(v)} end)
      end

    {labels, {qfrom + to_int(b) * g, to_int(n), to_int(nb), nil}}
  end

  defp raw_points(plan, ed, qfrom, qto, o) do
    with {:ok, rows} <- run(o, Compile.statement(:samples, ed, {plan, qfrom, qto, @max_scan})),
         :ok <- cap(rows, @max_scan) do
      entries =
        rows
        |> Enum.map(&Streams.entry(plan.source, &1, o.masked))
        |> Pipeline.run(plan.rest)

      if Enum.any?(entries, &Map.has_key?(&1.labels, "__error__")) do
        {:error,
         Error.new(
           :invalid_input,
           ~s(LogQL: a parser or unwrap failed on some lines: add | __error__="" to drop them)
         )}
      else
        {:ok,
         entries
         |> Enum.map(&{&1.labels, {&1.ts, 1, chars(&1.line), &1.value}})
         |> by_labels()}
      end
    end
  end

  defp by_labels(pairs) do
    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {labels, ps} -> {labels, Enum.sort_by(ps, &elem(&1, 0))} end)
  end

  defp cap(rows, max) when length(rows) > max,
    do:
      {:error,
       Error.new(
         :invalid_input,
         "LogQL: the query reads more than #{max} rows: narrow the selector, add line filters before the parser stages or shorten the range"
       )}

  defp cap(_rows, _max), do: :ok

  # bytes are UTF-8 characters, as the store's lengthUTF8 counts them
  defp chars(line), do: line |> String.to_charlist() |> length()

  # the labels a counting query can group by on the store: the `by` of the aggregation right around it
  defp direct_by({:agg, op, {:by, ls}, _p, {:range, _, _, _, _, _}})
       when op not in ["topk", "bottomk"],
       do: ls

  defp direct_by({:agg, _op, _g, _p, inner}), do: direct_by(inner)
  defp direct_by({:bin, _op, {:num, _}, b, _}), do: direct_by(b)
  defp direct_by({:bin, _op, a, _b, _}), do: direct_by(a)
  defp direct_by(_expr), do: nil

  # ---- labels, values, series, stats ----

  @doc "Label names in `window` (`query`: a selector narrowing to one source). `{:ok, [name]}`."
  @spec labels(String.t(), map(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def labels(env_id, params, opts \\ []) do
    with {:ok, source} <- selector_source(params[:query]),
         {:ok, ed} <- TraceQL.ed(env_id, opts) do
      if source == :logs,
        do: log_labels(ed, params.window, opts),
        else: {:ok, Enum.sort(Streams.base_labels(source))}
    end
  end

  defp log_labels(ed, window, opts) do
    Enum.reduce_while(
      ["resource_attrs", "attrs"],
      {:ok, Streams.base_labels(:logs) ++ ["__ket__"]},
      fn col, {:ok, acc} ->
        case run(opts, Compile.statement(:attr_keys, ed, {col, window})) do
          {:ok, rows} ->
            {:cont, {:ok, acc ++ Enum.map(rows, &Pipeline.sanitize(to_string(hd(&1))))}}

          err ->
            {:halt, err}
        end
      end
    )
    |> case do
      {:ok, names} -> {:ok, names |> Enum.uniq() |> Enum.sort()}
      err -> err
    end
  end

  defp selector_source(nil), do: {:ok, :logs}
  defp selector_source(""), do: {:ok, :logs}

  defp selector_source(q) do
    with {:ok, log} <- Parser.parse_selector(q), do: {:ok, log.source}
  end

  @doc "The values of `label` in `window`, optionally narrowed by a selector `query`. `{:ok, [value]}`."
  @spec label_values(String.t(), String.t(), map(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def label_values(env_id, label, params, opts \\ []) do
    masked = opts |> TraceQL.masked() |> Streams.masked_labels()

    cond do
      not Parser.label?(label) ->
        {:error, Error.new(:invalid_input, "invalid label name")}

      label == "__ket__" ->
        {:ok, ["events", "requests"]}

      MapSet.member?(masked, label) ->
        {:ok, []}

      true ->
        with {:ok, log} <- selector(params[:query]),
             :ok <- Compile.check_masked(Compile.labels_used(log), masked),
             {:ok, ed} <- TraceQL.ed(env_id, opts),
             {:ok, rows} <-
               run(
                 opts,
                 Compile.statement(:label_values, ed, {Compile.plan(log), label, params.window})
               ),
             do: {:ok, Enum.map(rows, &to_string(hd(&1)))}
    end
  end

  defp selector(q) when q in [nil, ""], do: {:ok, %{source: :logs, matchers: [], stages: []}}
  defp selector(q), do: Parser.parse_selector(q)

  @doc "The distinct label sets of the streams matching any of `selectors` in `window`. `{:ok, [labels]}`."
  @spec series(String.t(), [String.t()], map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def series(env_id, selectors, window, opts \\ []) do
    masked = TraceQL.masked(opts)

    with {:ok, ed} <- TraceQL.ed(env_id, opts),
         {:ok, sets} <-
           Enum.reduce_while(
             selectors,
             {:ok, []},
             &add_series(&1, &2, {ed, window, masked, opts})
           ) do
      {:ok, sets |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp add_series(q, {:ok, acc}, {ed, window, masked, opts}) do
    case one_series(q, ed, window, masked, opts) do
      {:ok, sets} -> {:cont, {:ok, acc ++ sets}}
      err -> {:halt, err}
    end
  end

  defp one_series(q, ed, window, masked, opts) do
    with {:ok, log} <- Parser.parse_selector(q),
         :ok <- Compile.check_masked(Compile.labels_used(log), Streams.masked_labels(masked)),
         plan = Compile.plan(log),
         {:ok, rows} <- run(opts, Compile.statement(:series, ed, {plan, window, 1000})) do
      {:ok, Enum.map(rows, &Streams.labels(plan.source, &1, masked))}
    end
  end

  @doc "Index stats of a selector in `window`: `{:ok, %{streams, chunks, entries, bytes}}`."
  @spec stats(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def stats(env_id, query, window, opts \\ []) do
    with {:ok, log} <- Parser.parse_selector(query),
         {:ok, ed} <- TraceQL.ed(env_id, opts),
         plan = Compile.plan(%{log | stages: []}),
         {:ok, [[n, nb]]} <- run(opts, Compile.statement(:stats, ed, {plan, window})),
         {:ok, sets} <- series(env_id, [query], window, opts) do
      streams = length(sets)
      {:ok, %{streams: streams, chunks: streams, entries: to_int(n), bytes: to_int(nb)}}
    end
  end

  @doc false
  # runs `fun` with every statement recorded instead of run (goldens; rows come back empty): the statements, or
  # the error `fun` answered
  def recorded(fun) do
    Process.put(:ket_logql_statements, [])
    result = fun.()
    stmts = :ket_logql_statements |> Process.delete() |> Enum.reverse()
    if match?({:error, _}, result), do: result, else: stmts
  end

  defp run(opts, stmt) do
    case Process.get(:ket_logql_statements) do
      nil ->
        TraceQL.run(
          if(is_map(opts), do: Map.to_list(Map.drop(opts, [:masked])), else: opts),
          stmt
        )

      acc ->
        Process.put(:ket_logql_statements, [stmt | acc]) && {:ok, []}
    end
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(s) when is_binary(s), do: String.to_integer(s)
  defp to_int(_), do: 0
end
