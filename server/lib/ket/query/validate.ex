defmodule Ket.Query.Validate do
  @moduledoc """
  Semantic checks the schema cannot express, plus the limits of 02 §10.5: date range, series, breakdowns,
  filters, buckets and result rows. Returns the AST with defaults filled and the checked filters, and a `prep`
  map the compilers share:

      %{timezone, timezone_source, project_timezone, now, interval, range: {from_spec, to_spec}, from: DateTime,
        to: DateTime, buckets, formula, test_filters}

  `from`/`to` are estimates (within a day) of the resolved range; ClickHouse resolves the exact bounds.
  """
  alias Ket.Error

  alias Ket.Query.{
    Ast,
    Correlation,
    Ctx,
    Filter,
    Formula,
    Funnels,
    Groups,
    Lifecycle,
    Paths,
    Prop,
    Range,
    Retention,
    Stickiness,
    TimeHeatmap,
    Trends
  }

  @prop_maths ~w(sum avg min max median p75 p90 p95 p99)
  @per_user ~w(per_user_avg per_user_min per_user_max per_user_median per_user_p90 per_user_p95 per_user_p99)
  @compare_kinds ~w(trends funnel stickiness lifecycle)
  @rolling ~w(dau wau mau)
  @minute_max_secs 25 * 3600

  @spec run(Ast.t(), Ctx.t()) :: {:ok, Ast.t(), map} | {:error, Error.t()}
  def run(%Ast{} = ast, %Ctx{limits: limits} = ctx) do
    interval = ast.interval || "day"
    {tz, tz_source} = timezone(ast, ctx)

    with :ok <- Ctx.timezone(tz),
         :ok <- Groups.check(ast, ctx),
         {:ok, ast} <- kind(ast),
         {:ok, range, from, to} <- range(ast.date_range, interval, ctx, limits),
         {:ok, series} <- series(ast.series, ast, interval, limits),
         {:ok, filters} <- filters(ast.filters || [], limits),
         {:ok, source} <- filters(source_filters(ast.source, ctx.primary_source), limits),
         filters = filters ++ source,
         {:ok, test_filters} <- filters(ctx.test_account_filters, limits),
         {:ok, breakdown} <- breakdown(ast.breakdown, limits),
         {:ok, formula} <- formula(ast.formula, length(series)),
         {:ok, compare_to} <- compare_to(ast),
         :ok <- sampling(ast.sampling, series),
         buckets = Range.bucket_count(from, to, interval),
         {:ok, funnel} <- kind(ast, series, buckets, breakdown, limits) do
      ast = %{
        ast
        | interval: interval,
          series: series,
          filters: filters,
          breakdown: breakdown,
          funnel: funnel,
          exclude_bots: ast.exclude_bots != false,
          exclude_test_accounts: ast.exclude_test_accounts != false
      }

      with {:ok, ast} <- options(ast, ctx, from, to) do
        {:ok, ast,
         %{
           timezone: tz,
           timezone_source: tz_source,
           project_timezone: ctx.timezone,
           now: ctx.now,
           interval: interval,
           range: range,
           from: from,
           to: to,
           buckets: buckets,
           formula: formula,
           compare_to: compare_to,
           test_filters: test_filters
         }}
      end
    end
  end

  @doc """
  The filters that keep one collector's events (12 §9.4, `events.source`): `sdk` and `import:<kind>` on the column,
  an integration id on `$import_integration`; nil or `all` keep every event. The query's own `source` wins over the
  env's primary source. Also `Ket.Query.Web`.
  """
  @spec source_filters(String.t() | nil, String.t() | nil) :: [Ast.Filter.t()]
  def source_filters(source, primary) do
    case source || primary do
      nil ->
        []

      "all" ->
        []

      "int_" <> _ = id ->
        [%Ast.Filter{scope: "event", prop: "$import_integration", op: "eq", value: id}]

      source ->
        [%Ast.Filter{scope: "event", prop: "$source", op: "eq", value: source}]
    end
  end

  # the zone the query runs in and where it came from (`viewer`, `project`, `zone`: a fixed IANA name)
  defp timezone(%{kind: "time_heatmap"} = ast, ctx), do: TimeHeatmap.timezone(ast, ctx.timezone)
  defp timezone(%{date_range: %{timezone: tz}}, _ctx) when is_binary(tz), do: {tz, "zone"}
  defp timezone(_ast, ctx), do: {ctx.timezone, "project"}

  # per-kind options checked against the resolved range
  defp options(%{kind: "time_heatmap"} = ast, ctx, from, to),
    do: TimeHeatmap.validate(ast, ctx, from, to)

  defp options(ast, _ctx, _from, _to), do: {:ok, ast}

  defp kind(%{kind: "paths"} = ast), do: Paths.validate(ast)
  defp kind(%{series: nil}), do: bad("series is required")
  defp kind(%{kind: "retention"} = ast), do: Retention.validate(ast)
  defp kind(%{kind: "funnel_correlation"} = ast), do: Correlation.validate(ast)
  defp kind(%{kind: "stickiness"} = ast), do: Stickiness.validate(ast)
  defp kind(%{kind: "lifecycle"} = ast), do: Lifecycle.validate(ast)
  defp kind(%{kind: "trends"} = ast), do: Trends.validate(ast)
  defp kind(ast), do: {:ok, ast}

  @doc false
  # also used by `Ket.Query.Web`
  def range(dr, interval, ctx, limits) do
    with {:ok, f} <- parse_side(dr.from, "from"),
         {:ok, t} <- parse_side(dr.to, "to") do
      from = Range.approx(f, :from, ctx.now)
      to = Range.approx(t, :to, ctx.now)
      span = DateTime.diff(to, from, :second)

      cond do
        span <= 0 ->
          bad("date_range.from must be before date_range.to")

        # DST and the one-day estimate error give the limit some slack
        span > (limits.max_range_days + 1) * 86_400 ->
          bad("date range over #{limits.max_range_days} days", %{
            max_range_days: limits.max_range_days
          })

        interval == "minute" and span > @minute_max_secs ->
          bad("interval minute is limited to ranges of at most 24 hours")

        true ->
          {:ok, {f, t}, from, to}
      end
    end
  end

  defp parse_side(s, name) do
    case Range.parse(s) do
      {:ok, spec} -> {:ok, spec}
      :error -> bad("invalid date_range.#{name}", %{value: String.slice(s, 0, 64)})
    end
  end

  defp series(series, _ast, interval, limits) do
    if length(series) > limits.max_series do
      bad("more than #{limits.max_series} series", %{max_series: limits.max_series})
    else
      series
      |> Enum.with_index()
      |> map_while_ok(&indexed_series(&1, interval, limits))
    end
  end

  defp indexed_series({s, i}, interval, limits) do
    case one_series(s, interval, limits) do
      {:error, e} -> {:error, %{e | details: Map.put(e.details, :series, i)}}
      ok -> ok
    end
  end

  # `{:ok, mapped}` or the first error
  defp map_while_ok(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, [y | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  defp one_series(s, interval, limits) do
    math = s.math || "total"

    with :ok <- math_prop(math, s.prop),
         :ok <-
           if(math in @rolling and interval != "day",
             do: bad("math #{math} needs interval day"),
             else: :ok
           ),
         {:ok, filters} <- filters(s.filters || [], limits) do
      {:ok, %{s | math: math, filters: filters}}
    end
  end

  defp math_prop(math, prop) when math in @prop_maths do
    with true <- is_binary(prop) and prop != "",
         {:ok, {kind, _}} when kind in [:column, :json] <- Prop.resolve("event", prop) do
      :ok
    else
      _ -> bad("math #{math} needs a numeric event property in prop")
    end
  end

  defp math_prop(math, prop) when math in @per_user and prop not in [nil, ""],
    do: math_prop("sum", prop)

  defp math_prop(math, prop) do
    if prop in [nil, ""], do: :ok, else: bad("math #{math} takes no prop")
  end

  @doc false
  def filters(filters, limits) do
    if length(filters) > limits.max_filters do
      bad("more than #{limits.max_filters} filters", %{max_filters: limits.max_filters})
    else
      map_while_ok(filters, &Filter.check(&1, limits))
    end
  end

  defp breakdown(nil, _), do: {:ok, nil}

  defp breakdown(b, limits) do
    limit = b.limit || limits.default_breakdown

    with {:ok, _} <- Groups.resolve(b),
         true <- limit in 1..limits.max_breakdown//1 do
      {:ok, %{b | limit: limit}}
    else
      false ->
        bad("breakdown limit must be 1..#{limits.max_breakdown}", %{
          max_breakdown: limits.max_breakdown
        })

      error ->
        error
    end
  end

  defp formula(nil, _), do: {:ok, nil}

  defp formula(src, n_series) do
    with {:ok, f} <- Formula.parse(src) |> map_formula_error(),
         true <- Enum.all?(Formula.vars(f), &(letter_index(&1) < n_series)) do
      {:ok, f}
    else
      false -> bad("formula refers to a series that does not exist")
      error -> error
    end
  end

  defp map_formula_error({:error, msg}), do: bad("invalid formula: #{msg}")
  defp map_formula_error(ok), do: ok

  @doc "Series index of a formula letter (`A` = 0)."
  def letter_index(<<c>>), do: c - ?A

  # `compare_to: "-1y"`: the previous period is the range shifted back by that much
  defp compare_to(%{compare_to: nil}), do: {:ok, nil}

  defp compare_to(%{compare_to: s, kind: k}) do
    case Range.parse(s) do
      {:ok, {:rel, n, unit}} when n > 0 and k in @compare_kinds -> {:ok, {n, unit}}
      {:ok, {:rel, n, _}} when n > 0 -> bad("#{k} takes no compare_to")
      _ -> bad("compare_to takes a relative amount like -1y, -4w, -1M or -7d")
    end
  end

  defp sampling(nil, _), do: :ok

  defp sampling(_, series) do
    if Enum.all?(series, &(&1.math in ~w(total sum))),
      do: :ok,
      else: bad("sampling is only supported for math total and sum")
  end

  # per-kind checks; returns the kind's normalized options
  defp kind(%{kind: k} = ast, series, buckets, breakdown, limits)
       when k in ~w(funnel funnel_correlation) do
    with {:ok, f} <- Funnels.check(ast, series, limits),
         :ok <-
           if(f.viz == "trends", do: bucket_limit(buckets, 1, breakdown, limits), else: :ok) do
      {:ok, f}
    end
  end

  # paths around a funnel take the funnel's options
  defp kind(%{kind: "paths", paths: %{funnel_step: k}} = ast, series, _, _, limits)
       when is_integer(k),
       do: Funnels.check(ast, series, limits)

  defp kind(%{kind: "paths"}, _series, _buckets, _breakdown, _limits), do: {:ok, nil}

  defp kind(_ast, series, buckets, breakdown, limits) do
    with :ok <- bucket_limit(buckets, length(series), breakdown, limits), do: {:ok, nil}
  end

  defp bucket_limit(buckets, n_series, breakdown, limits) do
    groups = if breakdown, do: breakdown.limit + 1, else: 1
    rows = buckets * n_series * groups

    cond do
      buckets > limits.max_buckets ->
        bad("range and interval give #{buckets} buckets, the limit is #{limits.max_buckets}", %{
          max_buckets: limits.max_buckets
        })

      rows > limits.max_result_rows ->
        bad("query would return up to #{rows} rows, the limit is #{limits.max_result_rows}", %{
          max_result_rows: limits.max_result_rows
        })

      true ->
        :ok
    end
  end

  defp bad(msg, details \\ %{}), do: {:error, Error.new(:invalid_input, msg, details)}
end
