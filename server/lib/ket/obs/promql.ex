defmodule Ket.Obs.PromQL do
  @moduledoc """
  PromQL over the env's OpenTelemetry metrics (21 §5.3.4): `query/4` (instant), `query_range/4`, `series/4`,
  `labels/4`, `label_values/5`, `metadata/4` and `read/3` (remote read). The Prometheus API (`KetWeb.Obs`) and Op
  `obs.promql` answer from them.

  A query parses (`Ket.Obs.PromQL.Parser`), then each distinct selector is read once over the union of the windows
  it is evaluated in: the metric catalog and attribute keys of the window, then the selector's points
  (`Ket.Obs.PromQL.Compile`, the same statements on ClickHouse, DuckDB and Doris), expanded into Prometheus series
  (`Ket.Obs.PromQL.Series`), and the expression is evaluated exactly in Elixir (`Ket.Obs.PromQL.Eval`).

  One request reads at most 1 000 000 rows over all its selectors (and remote-read queries) and has at most
  50 distinct selectors; `params.max_range_ms` (the Op passes `max_metrics_range_days`) also bounds
  how far `offset`, `@` and range selectors reach beyond the query range.

  `opts`: `:conn` and `:database` (as `Ket.Otel.Read`), `:mask_pii` (true: identity attributes read `[masked]` and
  a matcher on one is `forbidden`), `:masked_keys` (more attribute keys to mask), `:timeout` (ms, per statement).
  Results with more than `max_series` series keep the first ones (by labels) and say so in `warnings`.

  KRM series (26 §15.4, #555) are a second source read by `Ket.Obs.PromQL.Krm` for every selector, endpoint and
  remote read (`job="krm"`, `monitor` and `instance` labels, resolution routing by the query step); a query may mix
  both sources. Product metrics (#406) keep their optional history in `otel_metrics` (scope `ket.product`), so
  they are series here as they land.
  """

  alias Ecto.UUID
  alias Ket.Error
  alias Ket.Obs.PromQL.{Compile, Eval, Krm, Parser, Series}
  alias Ket.Obs.TraceQL
  alias Ket.Otel.Read

  @lookback 300_000
  @max_rows 1_000_000
  @max_selectors 50
  @max_list 10_000

  @doc "The default lookback delta of instant selectors (ms)."
  def lookback, do: @lookback

  @doc """
  An instant query at `params.time` (unix ms): `{:ok, %{result_type, result, warnings}}` in the Prometheus API's
  `data` shape. `params`: `time`, `lookback` (ms), `max_series`.
  """
  @spec query(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def query(env_id, q, params, opts \\ []) do
    t = params.time
    ctx = %{lookback: params[:lookback] || @lookback, start: t, end: t, step: 0}

    with {:ok, ast} <- Parser.parse(q),
         {:ok, windows} <- windows(ast, {t, t}, ctx, params),
         {:ok, ed} <- ed(env_id, opts),
         {:ok, data, lb} <- load(windows, ed, ctx, opts),
         {:ok, res} <- Eval.instant(ast, t, %{ctx | lookback: lb} |> Map.put(:data, data)) do
      {:ok, limit(res, params[:max_series])}
    end
  end

  @doc """
  A range query (`params`: `start`, `end` and `step`, ms; `lookback`, `max_series`, `max_points`): `{:ok,
  %{result_type: "matrix", result, warnings}}`.
  """
  @spec query_range(String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def query_range(env_id, q, params, opts \\ []) do
    %{start: start, end: stop, step: step} = params
    ctx = %{lookback: params[:lookback] || @lookback, start: start, end: stop, step: step}

    with {:ok, ast} <- Parser.parse(q),
         :ok <- range_type(ast),
         :ok <- resolution(start, stop, step, params[:max_points] || 11_000),
         {:ok, windows} <- windows(ast, {start, stop}, ctx, params),
         {:ok, ed} <- ed(env_id, opts),
         {:ok, data, lb} <- load(windows, ed, ctx, opts),
         {:ok, res} <-
           Eval.range(ast, start, stop, step, %{ctx | lookback: lb} |> Map.put(:data, data)) do
      {:ok, limit(res, params[:max_series])}
    end
  end

  defp range_type(ast) do
    if Parser.result_type(ast) in [:scalar, :vector],
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "PromQL: a range query needs a scalar or an instant vector expression"
         )}
  end

  defp resolution(start, stop, step, max_points) do
    cond do
      step <= 0 ->
        {:error,
         Error.new(
           :invalid_input,
           "zero or negative query resolution step widths are not accepted"
         )}

      stop < start ->
        {:error, Error.new(:invalid_input, "end timestamp must not be before start time")}

      div(stop - start, step) + 1 > max_points ->
        {:error,
         Error.new(
           :invalid_input,
           "exceeded maximum resolution of #{max_points} points per timeseries. Try decreasing the query " <>
             "resolution (?step=XX)"
         )}

      true ->
        :ok
    end
  end

  defp limit(%{result_type: t, result: result} = res, max)
       when t in ["vector", "matrix"] and is_integer(max) do
    if length(result) > max,
      do:
        Map.merge(res, %{
          result: Enum.take(result, max),
          warnings: [
            "the result has #{length(result)} series; only the first #{max} are returned"
          ]
        }),
      else: Map.put(res, :warnings, [])
  end

  defp limit(res, _max), do: Map.put(res, :warnings, [])

  # ---- reading the selectors ----

  # the window each distinct selector of `ast` is read over: %{Eval.key => %{from, to}}, within the limits
  defp windows(ast, {start, stop}, ctx, params) do
    windows =
      ast
      |> Parser.selectors()
      |> Enum.map(&selector_window(&1, start, stop, ctx.lookback))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {key, ws} ->
        {key,
         %{
           from: ws |> Enum.map(& &1.from) |> Enum.min(),
           to: ws |> Enum.map(& &1.to) |> Enum.max()
         }}
      end)

    max_ms = params[:max_range_ms]

    cond do
      map_size(windows) > @max_selectors ->
        {:error, too_many("distinct selectors", @max_selectors)}

      # offset, @ and range selectors may reach beyond the query range by at most max_range_ms more
      is_integer(max_ms) and windows != %{} and
          span(union(windows)) - (stop - start) > max_ms ->
        {:error,
         Error.new(
           :invalid_input,
           "PromQL: offset, @ and range selectors reach more than #{div(max_ms, 86_400_000)} days " <>
             "beyond the query range"
         )}

      true ->
        {:ok, windows}
    end
  end

  defp union(windows) do
    %{
      from: windows |> Map.values() |> Enum.map(& &1.from) |> Enum.min(),
      to: windows |> Map.values() |> Enum.map(& &1.to) |> Enum.max()
    }
  end

  defp span(%{from: from, to: to}), do: to - from

  # the series of every selector over its window: {:ok, %{Eval.key => [series]}, lookback} (KRM rollups widen
  # the lookback to their bucket)
  defp load(windows, ed, ctx, opts) do
    if windows == %{} do
      {:ok, %{}, ctx.lookback}
    else
      all = union(windows)

      sels =
        Map.new(windows, fn {{name, matchers} = key, _} ->
          {key, %{name: name, matchers: matchers}}
        end)

      with {:ok, plans} <- plans(sels, ed, all, opts),
           {:ok, loaded, _left} <- with_budget(plans, &load_one(&1, ed, windows, opts, &2)),
           {:ok, krm, _lb} <- Krm.load(sels, windows, ed, ctx.step, opts) do
        # KRM series carry their own widened lookback; OTel series keep ctx.lookback
        {:ok, Map.merge(Map.new(loaded), krm, &both/3), ctx.lookback}
      end
    end
  end

  defp both(_key, otel, krm), do: otel ++ krm

  defp load_one({key, plan}, ed, windows, opts, left) do
    with {:ok, series, used} <- points(plan, ed, windows[key], opts, left),
         do: {:ok, {key, series}, used}
  end

  # `fun.(item, rows_left)` over `items` while it answers {:ok, v, rows_used}, sharing one @max_rows budget:
  # {:ok, [v], rows_left} or the first error
  defp with_budget(items, fun) do
    Enum.reduce_while(items, {:ok, [], @max_rows}, fn x, {:ok, acc, left} ->
      case fun.(x, left) do
        {:ok, v, used} -> {:cont, {:ok, [v | acc], left - used}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, l, left} -> {:ok, Enum.reverse(l), left}
      error -> error
    end
  end

  # `fun` over `items` while it answers {:ok, v}: {:ok, [v]} or the first error
  defp all_ok(items, fun) do
    items
    |> Enum.reduce_while([], fn x, acc ->
      case fun.(x) do
        {:ok, v} -> {:cont, [v | acc]}
        error -> {:halt, error}
      end
    end)
    |> case do
      l when is_list(l) -> {:ok, Enum.reverse(l)}
      error -> error
    end
  end

  defp selector_window(node, start, stop, lookback) do
    {s, span} =
      case node do
        {:sel, s} -> {s, lookback}
        {:range, {:sel, s}, r} -> {s, r}
      end

    {a, b} =
      case s.at do
        nil -> {start, stop}
        :start -> {start, start}
        :end -> {stop, stop}
        ms -> {ms, ms}
      end

    {Eval.key(node), %{from: a - s.offset - span, to: b - s.offset}}
  end

  # the plan of each selector: the catalog of the window, then the attribute keys of the names they select
  defp plans(sels, ed, window, opts) do
    with {:ok, catalog} <- run(opts, Compile.statement(:catalog, ed, window)) do
      families = Compile.families(catalog)
      masked = masked(opts)

      with {:ok, first} <- plan_all(sels, families, [], MapSet.new()),
           {:ok, keys} <- keys(first, sels, ed, window, opts) do
        plan_all(sels, families, keys, masked)
      end
    end
  end

  defp plan_all(sels, families, keys, masked) do
    Enum.reduce_while(sels, {:ok, %{}}, fn {key, sel}, {:ok, acc} ->
      case Compile.plan(sel, families, keys, masked: masked) do
        {:ok, plan} -> {:cont, {:ok, Map.put(acc, key, plan)}}
        error -> {:halt, error}
      end
    end)
  end

  # attribute keys are only needed for matchers on attribute labels
  defp keys(plans, sels, ed, window, opts) do
    names = plans |> Map.values() |> Enum.flat_map(& &1.names) |> Enum.uniq()

    needed? =
      Enum.any?(sels, fn {_k, sel} ->
        Enum.any?(sel.matchers, fn {l, _, _} -> l not in ["__name__", "job", "le", "quantile"] end)
      end)

    if needed? and names != [] do
      with {:ok, rows} <- run(opts, Compile.statement(:keys, ed, {names, window})),
           do: {:ok, Enum.map(rows, &hd/1)}
    else
      {:ok, []}
    end
  end

  # the series of `plan` in `window` and the rows they took, refusing more than `left` rows
  defp points(%{names: []}, _ed, _window, _opts, _left), do: {:ok, [], 0}

  defp points(plan, ed, window, opts, left) do
    with {:ok, rows} <- run(opts, Compile.statement(:samples, ed, {plan, window, left + 1})) do
      n = length(rows)

      if n > left,
        do: {:error, too_many("samples", @max_rows)},
        else: {:ok, Series.expand(rows, plan.parts, plan.matchers, masked: masked(opts)), n}
    end
  end

  defp too_many(what, n),
    do: %{
      Error.new(
        :invalid_input,
        "PromQL: the query reads more than #{n} #{what}: narrow the selectors or the range",
        %{type: "execution"}
      )
      | status: 422
    }

  # ---- series, labels, label values, metadata ----

  @doc """
  The label sets of the series `matches` (selector strings) select with a point in `window` (`%{from, to}`, unix
  ms): `{:ok, [labels]}` (at most 10 000, sorted).
  """
  @spec series(String.t(), [String.t()], map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def series(env_id, matches, window, opts \\ []) do
    with {:ok, sels} <- parse_matches(matches),
         {:ok, ed} <- ed(env_id, opts),
         {:ok, plans} <- plans(sels, ed, window, opts),
         {:ok, found} <- all_ok(plans, fn {_key, plan} -> newest(plan, ed, window, opts) end),
         {:ok, krm} <- Krm.series(sels, ed, window, @max_list, opts) do
      labels =
        found
        |> List.flatten()
        |> Enum.map(& &1.labels)
        |> Enum.concat(krm)
        |> MapSet.new()
        |> Enum.sort_by(&Enum.sort/1)

      {:ok, Enum.take(labels, @max_list)}
    end
  end

  defp newest(%{names: []}, _ed, _window, _opts), do: {:ok, []}

  defp newest(plan, ed, window, opts) do
    with {:ok, rows} <- run(opts, Compile.statement(:series, ed, {plan, window, @max_list + 1})) do
      if length(rows) > @max_list,
        do: {:error, too_many("series", @max_list)},
        else: {:ok, Series.expand(rows, plan.parts, plan.matchers, masked: masked(opts))}
    end
  end

  defp parse_matches(matches) do
    matches
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn m, {:ok, acc} ->
      case Parser.selector(m) do
        {:ok, {:sel, s}} -> {:cont, {:ok, Map.put(acc, {s.name, s.matchers}, s)}}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Label names in `window`: of the series `matches` select, or with none every name (`__name__`, `job`, the
  attribute labels, `le` and `quantile` where histograms and summaries exist). `{:ok, [name]}` sorted.
  """
  @spec labels(String.t(), [String.t()], map(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def labels(env_id, [], window, opts) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, catalog} <- run(opts, Compile.statement(:catalog, ed, window)),
         {:ok, keys} <- all_keys(catalog, ed, window, opts),
         {:ok, krm} <- Krm.label_names(ed, window, opts) do
      kinds = Enum.map(catalog, &Enum.at(&1, 1))

      extra =
        Enum.filter(
          [{"le", "histogram"}, {"le", "exp_histogram"}, {"quantile", "summary"}],
          &(elem(&1, 1) in kinds)
        )

      names =
        if(catalog == [], do: [], else: ["__name__", "job"]) ++
          Enum.map(keys, &Compile.label_name/1) ++ Enum.map(extra, &elem(&1, 0)) ++ krm

      {:ok, names |> Enum.uniq() |> Enum.sort()}
    end
  end

  def labels(env_id, matches, window, opts) do
    with {:ok, series} <- series(env_id, matches, window, opts) do
      {:ok, series |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp all_keys([], _ed, _window, _opts), do: {:ok, []}

  defp all_keys(catalog, ed, window, opts) do
    names = Enum.map(catalog, &hd/1)

    with {:ok, rows} <- run(opts, Compile.statement(:keys, ed, {names, window})),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  @doc """
  The values of `label` in `window`, of the series `matches` select (every metric with none): `{:ok, [value]}`
  sorted. A masked attribute lists nothing.
  """
  @spec label_values(String.t(), String.t(), [String.t()], map(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def label_values(env_id, "__name__", [], window, opts) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, catalog} <- run(opts, Compile.statement(:catalog, ed, window)),
         {:ok, krm} <- Krm.families(ed, window, opts) do
      {:ok,
       (Compile.families(catalog) ++ krm) |> Enum.map(& &1.prom) |> Enum.uniq() |> Enum.sort()}
    end
  end

  def label_values(env_id, label, matches, window, opts) do
    matches = if matches == [], do: [~s({__name__=~".+"})], else: matches

    with {:ok, series} <- series(env_id, matches, window, opts) do
      {:ok,
       series
       |> Enum.map(&Map.get(&1, label))
       |> Enum.reject(&(&1 in [nil, "", "[masked]"]))
       |> Enum.uniq()
       |> Enum.sort()}
    end
  end

  @doc "The Prometheus families of the env's OTel metrics in `window` by OTel name (`Compile.families/1`)."
  @spec names(String.t(), map(), keyword()) ::
          {:ok, %{String.t() => [map()]}} | {:error, Error.t()}
  def names(env_id, window, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, catalog} <- run(opts, Compile.statement(:catalog, ed, window)),
         do: {:ok, catalog |> Compile.families() |> Enum.group_by(& &1.otel)}
  end

  @doc """
  Metric metadata in `window` by family name (`%{name => [%{type, help, unit}]}`), optionally one `metric`, at
  most `limit` families. KRM metrics' HELP comes from the agent's catalog.
  """
  @spec metadata(String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def metadata(env_id, metric, window, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, catalog} <- run(opts, Compile.statement(:catalog, ed, window)),
         {:ok, krm} <- Krm.families(ed, window, opts) do
      meta =
        (Compile.families(catalog) ++ krm)
        |> Enum.filter(&(&1.part in [:value, :bucket, :quantile]))
        |> Enum.map(fn f ->
          {family_name(f), %{type: f.type, help: Map.get(f, :help, ""), unit: f.unit}}
        end)
        |> Enum.filter(fn {name, _} -> metric in [nil, ""] or name == metric end)
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.take(opts[:limit] || @max_list)
        |> Map.new(fn {name, m} -> {name, [m]} end)

      {:ok, meta}
    end
  end

  defp family_name(%{part: :bucket, prom: p}), do: String.replace_suffix(p, "_bucket", "")
  defp family_name(%{prom: p}), do: p

  # ---- remote read ----

  @doc """
  Remote read: for each query (`%{start_ms, end_ms, matchers: [{name, op, value}]}`) the matching series with
  their samples in `[start_ms, end_ms]`: `{:ok, [[%{labels: [{name, value}] sorted, samples: [{t_ms, value}]}]]}`.
  More than `opts[:max_series]` series in one query is `invalid_input`.
  """
  @spec read(String.t(), [map()], keyword()) :: {:ok, [[map()]]} | {:error, Error.t()}
  def read(env_id, queries, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, results, _left} <- with_budget(queries, &read_one(&1, ed, opts, &2)),
         do: {:ok, results}
  end

  defp read_one(q, ed, opts, left) do
    window = %{from: q.start_ms - 1, to: q.end_ms}
    sel = %{name: nil, matchers: q.matchers}
    max = opts[:max_series] || @max_list

    with :ok <- read_matchers(q.matchers),
         {:ok, %{sel: plan}} <- plans(%{sel: sel}, ed, window, opts),
         {:ok, otel, used} <- points(plan, ed, window, opts, left),
         {:ok, %{sel: krm}, _lb} <- Krm.load(%{sel: sel}, %{sel: window}, ed, 0, opts) do
      series = otel ++ krm

      if length(series) > max,
        do: {:error, too_many("series", max)},
        else: {:ok, series |> Enum.map(&read_series/1) |> Enum.sort_by(& &1.labels), used}
    end
  end

  defp read_series(s), do: %{labels: Enum.sort(s.labels), samples: Tuple.to_list(s.samples)}

  # as Prometheus's storage: at least one matcher must select something specific
  defp read_matchers(matchers) do
    if Enum.any?(matchers, fn {_l, op, v} -> op in ["=", "=~"] and v not in ["", ".*"] end),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "a remote read query needs a non-empty = or =~ matcher")}
  end

  # ---- plumbing ----

  defp masked(opts) do
    if opts[:mask_pii],
      do:
        MapSet.union(
          MapSet.new(TraceQL.identity_keys()),
          Keyword.get(opts, :masked_keys, MapSet.new())
        ),
      else: MapSet.new()
  end

  defp ed(env_id, opts) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"),
         {:ok, uuid} <- UUID.load(bin),
         {:ok, db} <- Read.database(opts) do
      {:ok, {uuid, db}}
    else
      {:error, %Error{} = e} -> {:error, e}
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  @doc false
  # one statement with the caller's conn and timeout (also `Ket.Obs.PromQL.Krm`'s)
  def run(opts, %{sql: sql, params: params}) do
    query_opts =
      [conn: Keyword.get(opts, :conn, :read)] ++
        if(opts[:timeout], do: [timeout: opts[:timeout]], else: [])

    case Ket.Analytics.query({sql, params}, query_opts) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end
end
