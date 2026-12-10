defmodule Ket.Obs.PromQL.Eval do
  @moduledoc """
  Evaluates a parsed PromQL expression (`Ket.Obs.PromQL.Parser`) over the series the selectors read
  (`Ket.Obs.PromQL.Series`), with Prometheus's semantics (21 §5.3.4):

    * an instant selector takes each series' newest sample within the lookback delta (default 5 min) before the
      evaluation time (minus `offset`, or at `@`); a range selector the samples in `(t - range, t]`
    * `rate`, `increase` and `delta` extrapolate like Prometheus (counter resets corrected, to the range edges up to
      1.1 average intervals, never below zero for counters); `irate`/`idelta` read the last two samples
    * aggregations with `by`/`without`, vector matching one-to-one with `on`/`ignoring`, `bool`, set operators;
      many-to-one matches and duplicate result label sets are execution errors, as in Prometheus
    * values are `Ket.Obs.PromQL.Num` floats (NaN and infinities as atoms)

  `ctx`: `data` (`%{selector key => [series]}`, `key/1`), `lookback` (ms), `start`/`end` (ms, for `@ start()` and
  `@ end()`). Results are in the Prometheus API's `data` shape.
  """

  alias Ket.Error
  alias Ket.Obs.PromQL.{Num, Parser}

  @over_time ~w(avg_over_time min_over_time max_over_time sum_over_time count_over_time last_over_time
    stddev_over_time stdvar_over_time present_over_time quantile_over_time)
  @rates ~w(rate irate increase delta idelta resets changes deriv)
  @math ~w(abs ceil floor sqrt exp ln log2 log10 sgn sin cos tan asin acos atan sinh cosh tanh asinh acosh atanh
    deg rad)
  @dates ~w(minute hour day_of_week day_of_month day_of_year days_in_month month year)
  @ordered ~w(sort sort_desc topk bottomk)

  @doc "The data key of a selector node: series are read once per metric name and matchers."
  def key({:sel, s}), do: {s.name, s.matchers}
  def key({:range, sel, _}), do: key(sel)

  @doc "An instant query at `t` (ms): `{:ok, %{result_type, result}}`."
  @spec instant(term(), integer(), map()) :: {:ok, map()} | {:error, Error.t()}
  def instant(expr, t, ctx) do
    ts = ts_out(t)

    out =
      case eval(expr, t, ctx) do
        {:scalar, v} ->
          %{result_type: "scalar", result: [ts, Num.format(v)]}

        {:string, s} ->
          %{result_type: "string", result: [ts, s]}

        {:vector, vec} ->
          vec = if ordered?(expr), do: vec, else: sort_labels(vec)

          %{
            result_type: "vector",
            result: Enum.map(vec, fn {l, v} -> %{metric: l, value: [ts, Num.format(v)]} end)
          }

        {:matrix, series, _bounds} ->
          %{
            result_type: "matrix",
            result:
              series
              |> sort_labels()
              |> Enum.map(fn {l, pts} -> %{metric: l, values: Enum.map(pts, &point/1)} end)
          }
      end

    {:ok, out}
  catch
    {:promql_exec, msg} -> {:error, exec_error(msg)}
  end

  @doc "A range query from `start` to `stop` every `step` (ms): `{:ok, %{result_type: \"matrix\", result}}`."
  @spec range(term(), integer(), integer(), pos_integer(), map()) ::
          {:ok, map()} | {:error, Error.t()}
  def range(expr, start, stop, step, ctx) do
    {by_labels, order} =
      start
      |> Stream.iterate(&(&1 + step))
      |> Stream.take_while(&(&1 <= stop))
      |> Enum.reduce({%{}, []}, fn t, acc -> add_step(eval(expr, t, ctx), t, acc) end)

    result =
      order
      |> Enum.map(fn l -> {l, by_labels |> Map.fetch!(l) |> Enum.reverse()} end)
      |> sort_labels()
      |> Enum.map(fn {l, pts} -> %{metric: l, values: Enum.map(pts, &point/1)} end)

    {:ok, %{result_type: "matrix", result: result}}
  catch
    {:promql_exec, msg} -> {:error, exec_error(msg)}
  end

  defp add_step({:scalar, v}, t, acc), do: add_step({:vector, [{%{}, v}]}, t, acc)

  defp add_step({:vector, vec}, t, acc) do
    Enum.reduce(vec, acc, fn {l, v}, {m, order} ->
      case m do
        %{^l => pts} -> {Map.put(m, l, [{t, v} | pts]), order}
        _ -> {Map.put(m, l, [{t, v}]), [l | order]}
      end
    end)
  end

  defp add_step(_other, _t, _acc),
    do: throw({:promql_exec, "a range query needs a scalar or an instant vector expression"})

  defp exec_error(msg),
    do: %{Error.new(:invalid_input, "PromQL: " <> msg, %{type: "execution"}) | status: 422}

  defp ordered?({:paren, e}), do: ordered?(e)
  defp ordered?({:call, f, _}), do: f in @ordered
  defp ordered?({:agg, op, _, _, _}), do: op in @ordered
  defp ordered?(_), do: false

  defp sort_labels(list), do: Enum.sort_by(list, fn {l, _} -> Enum.sort(l) end)

  defp point({t, v}), do: [ts_out(t), Num.format(v)]

  @doc "A timestamp in ms as the API writes it: unix seconds, fractional when needed."
  def ts_out(ms) when rem(ms, 1000) == 0, do: div(ms, 1000)
  def ts_out(ms), do: ms / 1000

  # ---- evaluation ----

  defp eval({:num, n}, _t, _ctx), do: {:scalar, n}
  defp eval({:str, s}, _t, _ctx), do: {:string, s}
  defp eval({:paren, e}, t, ctx), do: eval(e, t, ctx)

  defp eval({:neg, e}, t, ctx) do
    case eval(e, t, ctx) do
      {:scalar, v} -> {:scalar, Num.neg(v)}
      {:vector, vec} -> {:vector, unique!(for {l, v} <- vec, do: {drop_name(l), Num.neg(v)})}
    end
  end

  defp eval({:sel, s} = sel, t, ctx) do
    t0 = ref(s, t, ctx)

    vec =
      for %{labels: l, samples: smp} = x <- series(sel, ctx),
          i <- [last_le(smp, t0)],
          i >= 0,
          {st, v} <- [elem(smp, i)],
          st > t0 - lookback(x, ctx),
          do: {l, v}

    {:vector, vec}
  end

  defp eval({:range, {:sel, s} = sel, r}, t, ctx) do
    t0 = ref(s, t, ctx)

    series =
      for %{labels: l, samples: smp} <- series(sel, ctx),
          pts <- [window(smp, t0 - r, t0)],
          pts != [],
          do: {l, pts}

    {:matrix, series, {t0 - r, t0}}
  end

  defp eval({:call, name, args}, t, ctx), do: call(name, args, t, ctx)

  defp eval({:agg, op, param, e, grouping}, t, ctx) do
    {:vector, vec} = eval(e, t, ctx)
    p = if param, do: eval(param, t, ctx)
    {:vector, aggregate(op, p, vec, grouping)}
  end

  defp eval({:bin, op, a, b, mods}, t, ctx),
    do: binary(op, eval(a, t, ctx), eval(b, t, ctx), mods)

  defp series(sel, ctx), do: Map.get(ctx.data, key(sel), [])

  # a series may widen the lookback for itself (a KRM rollup bucket, `:lookback`); others keep the query's
  defp lookback(series, ctx), do: max(ctx.lookback, Map.get(series, :lookback, 0))

  defp ref(s, t, ctx) do
    base =
      case s.at do
        nil -> t
        :start -> ctx.start
        :end -> ctx.end
        ms -> ms
      end

    base - s.offset
  end

  # the index of the last sample at or before `hi` (-1: none)
  defp last_le(smp, hi), do: bsearch(smp, hi, 0, tuple_size(smp) - 1, -1)

  defp bsearch(_smp, _hi, lo, top, best) when lo > top, do: best

  defp bsearch(smp, hi, lo, top, best) do
    mid = div(lo + top, 2)

    if elem(elem(smp, mid), 0) <= hi,
      do: bsearch(smp, hi, mid + 1, top, mid),
      else: bsearch(smp, hi, lo, mid - 1, best)
  end

  # the samples in (lo, hi]
  defp window(smp, lo, hi) do
    first = last_le(smp, lo) + 1
    last = last_le(smp, hi)
    if last >= first, do: for(i <- first..last//1, do: elem(smp, i)), else: []
  end

  # ---- functions ----

  defp call(f, [m], t, ctx) when f in @rates do
    {:matrix, series, {lo, hi}} = eval(m, t, ctx)

    {:vector,
     unique!(
       for {l, pts} <- series,
           v <- [rate_fun(f, pts, lo, hi)],
           v != :none,
           do: {drop_name(l), v}
     )}
  end

  defp call("quantile_over_time", [q, m], t, ctx) do
    {:scalar, phi} = eval(q, t, ctx)
    over_time("quantile_over_time", eval(m, t, ctx), phi)
  end

  defp call("absent_over_time", [m], t, ctx) do
    {:matrix, series, _} = eval(m, t, ctx)
    {:vector, if(series == [], do: [{absent_labels(m), 1.0}], else: [])}
  end

  defp call(f, [m], t, ctx) when f in @over_time, do: over_time(f, eval(m, t, ctx), nil)

  defp call(f, [v], t, ctx) when f in @math do
    {:vector, vec} = eval(v, t, ctx)
    {:vector, unique!(for {l, x} <- vec, do: {drop_name(l), Num.fun(f, x)})}
  end

  defp call(f, args, t, ctx) when f in @dates do
    {:vector, vec} =
      case args do
        [] -> {:vector, [{%{}, t / 1000}]}
        [v] -> eval(v, t, ctx)
      end

    {:vector, unique!(for {l, x} <- vec, do: {drop_name(l), date_fun(f, x)})}
  end

  defp call("timestamp", [v], t, ctx) do
    case unparen(v) do
      {:sel, s} = sel ->
        t0 = ref(s, t, ctx)

        {:vector,
         unique!(
           for %{labels: l, samples: smp} = x <- series(sel, ctx),
               i <- [last_le(smp, t0)],
               i >= 0,
               {st, _} <- [elem(smp, i)],
               st > t0 - lookback(x, ctx),
               do: {drop_name(l), st / 1000}
         )}

      _ ->
        {:vector, vec} = eval(v, t, ctx)
        {:vector, unique!(for {l, _} <- vec, do: {drop_name(l), t / 1000})}
    end
  end

  defp call(f, [v], t, ctx) when f in ["sort", "sort_desc"] do
    {:vector, vec} = eval(v, t, ctx)
    sorted = Enum.sort_by(vec, fn {_l, x} -> Num.sort_key(x) end)
    {:vector, if(f == "sort", do: sorted, else: desc(vec))}
  end

  defp call("absent", [v], t, ctx) do
    {:vector, vec} = eval(v, t, ctx)
    {:vector, if(vec == [], do: [{absent_labels(v), 1.0}], else: [])}
  end

  defp call("round", [v | to], t, ctx) do
    {:vector, vec} = eval(v, t, ctx)

    nearest =
      case to do
        [] -> 1.0
        [n] -> elem(eval(n, t, ctx), 1)
      end

    {:vector, unique!(for {l, x} <- vec, do: {drop_name(l), round_to(x, nearest)})}
  end

  defp call("clamp", [v, lo, hi], t, ctx) do
    {:vector, vec} = eval(v, t, ctx)
    {:scalar, lo} = eval(lo, t, ctx)
    {:scalar, hi} = eval(hi, t, ctx)

    if Num.cmp("<", hi, lo),
      do: {:vector, []},
      else: {:vector, unique!(for {l, x} <- vec, do: {drop_name(l), clamp(x, lo, hi)})}
  end

  defp call(f, [v, bound], t, ctx) when f in ["clamp_min", "clamp_max"] do
    {:vector, vec} = eval(v, t, ctx)
    {:scalar, b} = eval(bound, t, ctx)
    fun = if f == "clamp_min", do: &Num.max_v(&1, b), else: &Num.min_v(&1, b)
    {:vector, unique!(for {l, x} <- vec, do: {drop_name(l), if(x == :nan, do: x, else: fun.(x))})}
  end

  defp call("histogram_quantile", [q, v], t, ctx) do
    {:scalar, phi} = eval(q, t, ctx)
    {:vector, vec} = eval(v, t, ctx)
    {:vector, histogram_quantile(phi, vec)}
  end

  defp call("label_join", [v, dst | rest], t, ctx) do
    {:vector, vec} = eval(v, t, ctx)
    {:string, dst} = eval(dst, t, ctx)
    [sep | srcs] = Enum.map(rest, &elem(eval(&1, t, ctx), 1))
    check_label(dst)

    {:vector,
     unique!(
       for {l, x} <- vec do
         {put_label(l, dst, Enum.map_join(srcs, sep, &Map.get(l, &1, ""))), x}
       end
     )}
  end

  defp call("label_replace", [v | strs], t, ctx) do
    {:vector, vec} = eval(v, t, ctx)
    [dst, repl, src, re] = Enum.map(strs, &elem(eval(&1, t, ctx), 1))
    check_label(dst)

    regex =
      try do
        Parser.regex!(re)
      catch
        {:promql, msg} -> throw({:promql_exec, msg})
      end

    {:vector, unique!(for {l, x} <- vec, do: {replace(l, dst, repl, src, regex), x})}
  end

  defp call("vector", [s], t, ctx) do
    {:scalar, v} = eval(s, t, ctx)
    {:vector, [{%{}, v}]}
  end

  defp call("scalar", [v], t, ctx) do
    case eval(v, t, ctx) do
      {:vector, [{_l, x}]} -> {:scalar, x}
      _ -> {:scalar, :nan}
    end
  end

  defp call("time", [], t, _ctx), do: {:scalar, t / 1000}
  defp call("pi", [], _t, _ctx), do: {:scalar, :math.pi()}

  defp unparen({:paren, e}), do: unparen(e)
  defp unparen(e), do: e

  defp desc(vec) do
    {nans, rest} = Enum.split_with(vec, fn {_l, x} -> x == :nan end)
    Enum.sort_by(rest, fn {_l, x} -> Num.sort_key(x) end, :desc) ++ nans
  end

  # the labels `absent()` answers with: the selector's equality matchers
  defp absent_labels(arg) do
    case unparen(arg) do
      {:sel, s} -> equality_labels(s)
      {:range, {:sel, s}, _} -> equality_labels(s)
      _ -> %{}
    end
  end

  defp equality_labels(s) do
    s.matchers
    |> Enum.filter(fn {l, op, _} -> op == "=" and l != "__name__" end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 2))
    |> Enum.flat_map(fn
      {l, [v]} -> [{l, v}]
      _ -> []
    end)
    |> Map.new()
  end

  defp round_to(x, _n) when x in [:nan, :inf, :ninf], do: x

  defp round_to(x, n) do
    inv = Num.calc("/", 1.0, n)
    if is_float(inv), do: Float.floor(x * inv + 0.5) / inv, else: :nan
  end

  defp clamp(:nan, _lo, _hi), do: :nan
  defp clamp(x, lo, hi), do: x |> Num.min_v(hi) |> Num.max_v(lo)

  defp date_fun(_f, x) when x in [:nan, :inf, :ninf], do: :nan

  defp date_fun(f, x) do
    dt = DateTime.from_unix!(trunc(x))
    d = DateTime.to_date(dt)

    value =
      case f do
        "minute" -> dt.minute
        "hour" -> dt.hour
        "day_of_week" -> rem(Date.day_of_week(d), 7)
        "day_of_month" -> dt.day
        "day_of_year" -> Date.day_of_year(d)
        "days_in_month" -> Date.days_in_month(d)
        "month" -> dt.month
        "year" -> dt.year
      end

    value * 1.0
  rescue
    ArgumentError -> :nan
  end

  defp check_label(l) do
    unless l =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/,
      do: throw({:promql_exec, "invalid label name #{inspect(l)}"})
  end

  defp put_label(l, dst, ""), do: Map.delete(l, dst)
  defp put_label(l, dst, v), do: Map.put(l, dst, v)

  defp replace(l, dst, repl, src, regex) do
    case Regex.run(regex, Map.get(l, src, "")) do
      nil ->
        l

      [whole | groups] ->
        one = List.first(groups) || ""

        value =
          repl
          |> String.replace(["${1}", "$1"], one)
          |> String.replace(["${0}", "$0"], whole)

        put_label(l, dst, value)
    end
  end

  # ---- range functions ----

  defp rate_fun(f, pts, lo, hi) when f in ["rate", "increase", "delta"],
    do: extrapolated(pts, lo, hi, f != "delta", f == "rate")

  defp rate_fun(f, pts, _lo, _hi) when f in ["irate", "idelta"] do
    case Enum.take(pts, -2) do
      [{t1, v1}, {t2, v2}] when is_float(v1) and is_float(v2) and t2 > t1 ->
        cond do
          f == "idelta" -> v2 - v1
          v2 < v1 -> v2 / ((t2 - t1) / 1000)
          true -> (v2 - v1) / ((t2 - t1) / 1000)
        end

      [_, _] ->
        :nan

      _ ->
        :none
    end
  end

  defp rate_fun("resets", pts, _lo, _hi), do: count_pairs(pts, fn a, b -> Num.cmp("<", b, a) end)

  defp rate_fun("changes", pts, _lo, _hi),
    do: count_pairs(pts, fn a, b -> Num.cmp("!=", a, b) end)

  defp rate_fun("deriv", [_], _lo, _hi), do: :none
  defp rate_fun("deriv", pts, _lo, _hi), do: if(finite?(pts), do: slope(pts), else: :nan)

  defp count_pairs(pts, fun) do
    pts
    |> Enum.map(&elem(&1, 1))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.count(fn [a, b] -> fun.(a, b) end)
    |> Kernel.*(1.0)
  end

  defp finite?(pts), do: Enum.all?(pts, fn {_t, v} -> is_float(v) end)

  defp slope([{t0, _} | _] = pts) do
    n = length(pts)
    xs = Enum.map(pts, fn {t, _} -> (t - t0) / 1000 end)
    ys = Enum.map(pts, &elem(&1, 1))
    sx = Enum.sum(xs)
    sy = Enum.sum(ys)
    sxy = xs |> Enum.zip(ys) |> Enum.map(fn {x, y} -> x * y end) |> Enum.sum()
    sx2 = xs |> Enum.map(&(&1 * &1)) |> Enum.sum()
    var = sx2 - sx * sx / n
    if var == 0, do: :nan, else: (sxy - sx * sy / n) / var
  end

  # Prometheus's extrapolatedRate
  defp extrapolated(pts, _lo, _hi, _counter?, _rate?) when length(pts) < 2, do: :none

  defp extrapolated(pts, lo, hi, counter?, rate?) do
    if finite?(pts),
      do: extrapolate(pts, lo, hi, counter?, rate?),
      else: :nan
  end

  defp extrapolate(pts, lo, hi, counter?, rate?) do
    {t1, v1} = hd(pts)
    {tn, vn} = List.last(pts)
    n = length(pts)
    result = vn - v1 + if(counter?, do: resets_total(pts), else: 0.0)
    sampled = (tn - t1) / 1000
    avg = sampled / (n - 1)
    threshold = avg * 1.1
    to_start = (t1 - lo) / 1000
    to_end = (hi - tn) / 1000
    to_start = if to_start >= threshold, do: avg / 2, else: to_start

    to_start =
      if counter? and result > 0 and v1 >= 0,
        do: min(to_start, sampled * (v1 / result)),
        else: to_start

    to_end = if to_end >= threshold, do: avg / 2, else: to_end
    factor = (sampled + to_start + to_end) / sampled
    factor = if rate?, do: factor / ((hi - lo) / 1000), else: factor
    result * factor
  end

  defp resets_total(pts) do
    pts
    |> Enum.map(&elem(&1, 1))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(0.0, fn [a, b], acc -> if b < a, do: acc + a, else: acc end)
  end

  defp over_time(f, {:matrix, series, _}, phi) do
    keep_name? = f == "last_over_time"

    {:vector,
     unique!(
       for {l, pts} <- series do
         vs = Enum.map(pts, &elem(&1, 1))
         {if(keep_name?, do: l, else: drop_name(l)), over(f, vs, phi)}
       end
     )}
  end

  defp over("avg_over_time", vs, _), do: Num.calc("/", sum(vs), length(vs) * 1.0)
  defp over("min_over_time", vs, _), do: Enum.reduce(vs, &Num.min_v/2)
  defp over("max_over_time", vs, _), do: Enum.reduce(vs, &Num.max_v/2)
  defp over("sum_over_time", vs, _), do: sum(vs)
  defp over("count_over_time", vs, _), do: length(vs) * 1.0
  defp over("last_over_time", vs, _), do: List.last(vs)
  defp over("present_over_time", _vs, _), do: 1.0
  defp over("stddev_over_time", vs, _), do: stddev(vs)
  defp over("stdvar_over_time", vs, _), do: stdvar(vs)
  defp over("quantile_over_time", vs, phi), do: quantile(phi, vs)

  defp sum(vs), do: Enum.reduce(vs, 0.0, &Num.calc("+", &2, &1))

  defp stdvar(vs) do
    if Enum.all?(vs, &is_float/1) do
      n = length(vs)
      mean = Enum.sum(vs) / n
      Enum.reduce(vs, 0.0, fn v, acc -> acc + (v - mean) * (v - mean) end) / n
    else
      :nan
    end
  end

  defp stddev(vs) do
    case stdvar(vs) do
      :nan -> :nan
      v -> :math.sqrt(v)
    end
  end

  # Prometheus's quantile: linear interpolation between the closest ranks
  defp quantile(:nan, _vs), do: :nan
  defp quantile(_phi, []), do: :nan

  defp quantile(phi, vs) do
    cond do
      Num.cmp("<", phi, 0.0) ->
        :ninf

      Num.cmp(">", phi, 1.0) ->
        :inf

      true ->
        sorted = vs |> Enum.sort_by(&Num.sort_key/1) |> List.to_tuple()
        n = tuple_size(sorted)
        rank = phi * (n - 1)
        lower = max(0, trunc(Float.floor(rank)))
        upper = min(n - 1, lower + 1)
        weight = rank - Float.floor(rank)
        a = elem(sorted, lower)
        b = elem(sorted, upper)
        Num.calc("+", Num.calc("*", a, 1 - weight), Num.calc("*", b, weight))
    end
  end

  # ---- aggregations ----

  defp aggregate(op, param, vec, grouping) do
    groups = group(vec, &group_key(&1, grouping))

    case op do
      "topk" -> top(groups, param, :desc)
      "bottomk" -> top(groups, param, :asc)
      "count_values" -> count_values(groups, param)
      _ -> for {k, items} <- groups, do: {k, agg(op, Enum.map(items, &elem(&1, 1)), param)}
    end
  end

  defp group_key(_l, nil), do: %{}
  defp group_key(l, {:by, ls}), do: Map.take(l, ls)
  defp group_key(l, {:without, ls}), do: Map.drop(l, ["__name__" | ls])

  defp group(items, key_fun) do
    {m, order} =
      Enum.reduce(items, {%{}, []}, fn {l, _} = item, {m, order} ->
        k = key_fun.(l)

        case m do
          %{^k => list} -> {Map.put(m, k, [item | list]), order}
          _ -> {Map.put(m, k, [item]), [k | order]}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&{&1, Enum.reverse(Map.fetch!(m, &1))})
  end

  defp agg("sum", vs, _), do: sum(vs)
  defp agg("avg", vs, _), do: Num.calc("/", sum(vs), length(vs) * 1.0)
  defp agg("min", vs, _), do: Enum.reduce(vs, &Num.min_v/2)
  defp agg("max", vs, _), do: Enum.reduce(vs, &Num.max_v/2)
  defp agg("count", vs, _), do: length(vs) * 1.0
  defp agg("group", _vs, _), do: 1.0
  defp agg("stddev", vs, _), do: stddev(vs)
  defp agg("stdvar", vs, _), do: stdvar(vs)
  defp agg("quantile", vs, {:scalar, phi}), do: quantile(phi, vs)

  defp top(groups, {:scalar, k}, dir) do
    k = if is_float(k), do: trunc(k), else: 0

    Enum.flat_map(groups, fn {_key, items} -> Enum.take(by_dir(items, dir), max(k, 0)) end)
  end

  defp by_dir(items, :desc), do: desc(items)
  defp by_dir(items, _asc), do: Enum.sort_by(items, fn {_l, x} -> Num.sort_key(x) end)

  defp count_values(groups, {:string, label}) do
    check_label(label)

    Enum.flat_map(groups, fn {key, items} ->
      items
      |> Enum.map(fn {_l, x} -> Num.format(x) end)
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.map(fn {v, n} -> {Map.put(key, label, v), n * 1.0} end)
    end)
  end

  # ---- histogram_quantile (classic buckets) ----

  defp histogram_quantile(phi, vec) do
    vec
    |> Enum.filter(fn {l, _} -> Map.has_key?(l, "le") end)
    |> group(&Map.drop(&1, ["__name__", "le"]))
    |> Enum.map(fn {key, items} ->
      buckets = for {l, c} <- items, do: {Num.parse(l["le"]), c}
      {key, bucket_quantile(phi, buckets)}
    end)
  end

  defp bucket_quantile(:nan, _buckets), do: :nan

  defp bucket_quantile(phi, buckets) do
    cond do
      Num.cmp("<", phi, 0.0) -> :ninf
      Num.cmp(">", phi, 1.0) -> :inf
      true -> interpolate(phi, monotonic(buckets))
    end
  end

  # sorted by bound, equal bounds merged, counts made non-decreasing
  defp monotonic(buckets) do
    buckets
    |> Enum.reject(fn {ub, c} -> ub == :nan or not is_float(c) end)
    |> Enum.sort_by(fn {ub, _} -> Num.sort_key(ub) end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{ub, _} | _] = same -> {ub, same |> Enum.map(&elem(&1, 1)) |> Enum.sum()} end)
    |> Enum.map_reduce(0.0, fn {ub, c}, hi -> {{ub, max(c, hi)}, max(c, hi)} end)
    |> elem(0)
  end

  defp interpolate(phi, buckets) do
    n = length(buckets)

    with true <- n >= 2 and elem(List.last(buckets), 0) == :inf,
         total when total > 0 <- elem(List.last(buckets), 1) do
      rank = phi * total
      b = Enum.find_index(buckets, fn {_ub, c} -> c >= rank end)
      {ub, c} = Enum.at(buckets, b)

      cond do
        b == n - 1 -> buckets |> Enum.at(n - 2) |> elem(0)
        b == 0 and (ub == :ninf or ub <= 0) -> ub
        true -> within(buckets, b, ub, c, rank)
      end
    else
      _ -> :nan
    end
  end

  defp within(buckets, b, ub, c, rank) do
    {start, prev} = if b == 0, do: {0.0, 0.0}, else: Enum.at(buckets, b - 1)
    count = c - prev

    if is_float(start) and count > 0,
      do: start + (ub - start) * ((rank - prev) / count),
      else: ub
  end

  # ---- binary operators ----

  defp binary(op, {:scalar, a}, {:scalar, b}, _mods) do
    if op in Parser.comparisons(),
      do: {:scalar, bool(Num.cmp(op, a, b))},
      else: {:scalar, Num.calc(op, a, b)}
  end

  defp binary(op, {:vector, vec}, {:scalar, s}, mods),
    do: {:vector, vec_scalar(op, vec, s, false, mods.bool)}

  defp binary(op, {:scalar, s}, {:vector, vec}, mods),
    do: {:vector, vec_scalar(op, vec, s, true, mods.bool)}

  defp binary(op, {:vector, l}, {:vector, r}, mods) when op in ["and", "or", "unless"] do
    key = match_key(mods.match)
    rkeys = MapSet.new(r, fn {rl, _} -> key.(rl) end)

    {:vector,
     case op do
       "and" -> Enum.filter(l, fn {ll, _} -> MapSet.member?(rkeys, key.(ll)) end)
       "unless" -> Enum.reject(l, fn {ll, _} -> MapSet.member?(rkeys, key.(ll)) end)
       "or" -> or_vectors(l, r, key)
     end}
  end

  defp binary(op, {:vector, l}, {:vector, r}, mods), do: {:vector, vec_vec(op, l, r, mods)}

  defp or_vectors(l, r, key) do
    lkeys = MapSet.new(l, fn {ll, _} -> key.(ll) end)
    l ++ Enum.reject(r, fn {rl, _} -> MapSet.member?(lkeys, key.(rl)) end)
  end

  defp bool(true), do: 1.0
  defp bool(false), do: 0.0

  defp vec_scalar(op, vec, s, swap?, bool?) do
    comparison? = op in Parser.comparisons()

    unique!(
      for {l, v} <- vec,
          {lv, rv} <- [if(swap?, do: {s, v}, else: {v, s})],
          out <- [scalar_elem(op, l, v, lv, rv, comparison?, bool?)],
          out != nil,
          do: out
    )
  end

  defp scalar_elem(op, l, v, lv, rv, true, bool?) do
    keep = Num.cmp(op, lv, rv)

    cond do
      bool? -> {drop_name(l), bool(keep)}
      keep -> {l, v}
      true -> nil
    end
  end

  defp scalar_elem(op, l, _v, lv, rv, false, _bool?), do: {drop_name(l), Num.calc(op, lv, rv)}

  defp vec_vec(op, l, r, mods) do
    key = match_key(mods.match)
    comparison? = op in Parser.comparisons()
    drop? = not comparison? or mods.bool
    rmap = unique_side(r, key, "right")
    unique_side(Enum.filter(l, fn {ll, _} -> Map.has_key?(rmap, key.(ll)) end), key, "left")

    unique!(
      for {ll, lv} <- l,
          {:ok, {_rl, rv}} <- [Map.fetch(rmap, key.(ll))],
          out <- [pair(op, lv, rv, comparison?, mods.bool)],
          out != nil,
          do: {result_labels(ll, mods.match, drop?), out}
    )
  end

  defp pair(op, lv, rv, true, bool?) do
    keep = Num.cmp(op, lv, rv)

    cond do
      bool? -> bool(keep)
      keep -> lv
      true -> nil
    end
  end

  defp pair(op, lv, rv, false, _bool?), do: Num.calc(op, lv, rv)

  defp unique_side(vec, key, side) do
    Enum.reduce(vec, %{}, fn {l, _} = item, acc ->
      k = key.(l)

      if Map.has_key?(acc, k),
        do:
          throw(
            {:promql_exec,
             "found duplicate series for the match group #{inspect(k)} on the #{side} hand-side of the " <>
               "operation; many-to-one matching (group_left/group_right) is not supported"}
          ),
        else: Map.put(acc, k, item)
    end)
  end

  defp match_key(nil), do: &Map.delete(&1, "__name__")
  defp match_key({:on, ls}), do: &Map.take(&1, ls)
  defp match_key({:ignoring, ls}), do: &Map.drop(&1, ["__name__" | ls])

  defp result_labels(l, match, drop?) do
    l = if drop?, do: drop_name(l), else: l

    case match do
      {:on, ls} -> Map.take(l, ls)
      {:ignoring, ls} -> Map.drop(l, ls)
      nil -> l
    end
  end

  defp drop_name(l), do: Map.delete(l, "__name__")

  defp unique!(vec) do
    if length(Enum.uniq_by(vec, &elem(&1, 0))) != length(vec),
      do: throw({:promql_exec, "vector cannot contain metrics with the same labelset"})

    vec
  end
end
