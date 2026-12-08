defmodule Ket.Obs.TraceQL.Eval do
  @moduledoc """
  The exact TraceQL answer over the rows of `Ket.Obs.TraceQL.Compile` (21 §5.3.2): spanset `&&` / `||`, the
  structural operators over each trace's parent links, and the pipeline (`| { … }`, `count()` and the field
  aggregates compared to a value, `select()`, `by()`); and the series of a metrics query.

  A spanset is `%{ids: [span_id] (start order), attrs: [{name, value}], select: [field_ref]}`; a span `%{id,
  parent, name, service, start_ns, duration_ns, status, kind, flags, values}` (`flags` and `values` are tuples
  indexed like the plan's filters and fields).
  """

  alias Ket.Obs.TraceQL.Compile

  @statuses %{0 => "unset", 1 => "ok", 2 => "error"}
  @kinds %{
    0 => "unspecified",
    1 => "internal",
    2 => "server",
    3 => "client",
    4 => "producer",
    5 => "consumer"
  }
  @max_depth 10_000

  @doc """
  The spansets of each trace in `rows` (the `:spans` statement), as `[{trace_id, [spanset], %{span_id => span}}]`
  in the order of `tids`; traces with no spanset are left out.
  """
  @spec search(Compile.plan(), [list()], [String.t()]) :: [{String.t(), [map()], map()}]
  def search(plan, rows, tids) do
    nf = length(plan.conds)
    nv = length(plan.fields)
    by_trace = Enum.group_by(rows, &hd/1, &span(&1, nf, nv))

    for tid <- tids,
        spans = Map.get(by_trace, tid, []),
        spans != [],
        index = Map.new(spans, &{&1.id, &1}),
        ctx = %{spans: spans, index: index},
        (sets = run(plan.query, ctx)) != [] do
      {tid, sets, index}
    end
  end

  defp span([_tid, id, parent, name, service, start, dur, status, kind | rest], nf, nv) do
    {flags, values} = Enum.split(rest, nf)

    %{
      id: id,
      parent: parent,
      name: name,
      service: service,
      start_ns: int(start),
      duration_ns: int(dur),
      status: Map.get(@statuses, int(status), "unset"),
      kind: Map.get(@kinds, int(kind), "unspecified"),
      flags: flags |> Enum.map(&truthy?/1) |> List.to_tuple(),
      values: values |> Enum.take(nv) |> List.to_tuple()
    }
  end

  defp truthy?(v), do: v in [true, 1, "1", "true"]

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(s) when is_binary(s), do: String.to_integer(s)
  defp int(_), do: 0

  # ---- spansets ----

  defp run(q, ctx) do
    base = eval(q.expr, ctx)

    sets =
      if MapSet.size(base) == 0,
        do: [],
        else: [%{ids: ordered(base, ctx), attrs: [], select: []}]

    Enum.reduce(q.stages, sets, &stage(&1, &2, ctx))
  end

  defp ordered(set, ctx), do: for(s <- ctx.spans, MapSet.member?(set, s.id), do: s.id)

  defp eval({:filter, i}, ctx),
    do: MapSet.new(for s <- ctx.spans, elem(s.flags, i), do: s.id)

  defp eval({:and, a, b}, ctx) do
    {sa, sb} = {eval(a, ctx), eval(b, ctx)}

    if MapSet.size(sa) > 0 and MapSet.size(sb) > 0,
      do: MapSet.union(sa, sb),
      else: MapSet.new()
  end

  defp eval({:or, a, b}, ctx), do: MapSet.union(eval(a, ctx), eval(b, ctx))

  defp eval({:sub, q}, ctx) do
    q |> run(ctx) |> Enum.flat_map(& &1.ids) |> MapSet.new()
  end

  defp eval({:struct, op, a, b}, ctx) do
    sa = eval(a, ctx)
    sb = eval(b, ctx)
    if MapSet.size(sa) == 0, do: MapSet.new(), else: related(op, sa, sb, ctx)
  end

  defp related(:child, sa, sb, ctx),
    do: MapSet.filter(sb, &MapSet.member?(sa, parent(&1, ctx)))

  defp related(:descendant, sa, sb, ctx),
    do: MapSet.filter(sb, fn b -> Enum.any?(ancestors(b, ctx), &MapSet.member?(sa, &1)) end)

  defp related(:parent, sa, sb, ctx) do
    parents = MapSet.new(sa, &parent(&1, ctx))
    MapSet.intersection(sb, parents)
  end

  defp related(:ancestor, sa, sb, ctx) do
    all = sa |> Enum.flat_map(&ancestors(&1, ctx)) |> MapSet.new()
    MapSet.intersection(sb, all)
  end

  defp related(:sibling, sa, sb, ctx) do
    by_parent = Enum.frequencies_by(sa, &parent(&1, ctx))

    MapSet.filter(sb, fn b ->
      p = parent(b, ctx)
      own = if MapSet.member?(sa, b), do: 1, else: 0
      p not in [nil, ""] and Map.get(by_parent, p, 0) - own > 0
    end)
  end

  defp parent(id, ctx) do
    case ctx.index do
      %{^id => %{parent: p}} -> p
      _ -> nil
    end
  end

  # the ancestors present in the read, nearest first; a cycle or a missing parent ends the walk
  defp ancestors(id, ctx), do: walk(parent(id, ctx), ctx, MapSet.new([id]), [], 0)

  defp walk(p, ctx, seen, acc, depth) do
    if p in [nil, ""] or MapSet.member?(seen, p) or depth > @max_depth or
         not Map.has_key?(ctx.index, p),
       do: Enum.reverse(acc),
       else: walk(parent(p, ctx), ctx, MapSet.put(seen, p), [p | acc], depth + 1)
  end

  # ---- pipeline ----

  defp stage({:filter, i}, sets, ctx) do
    for set <- sets,
        ids = Enum.filter(set.ids, &elem(ctx.index[&1].flags, i)),
        ids != [],
        do: %{set | ids: ids}
  end

  defp stage({:agg, fun, ref, op, {_t, target}}, sets, ctx) do
    for set <- sets,
        v = aggregate(fun, ref, set.ids, ctx),
        v != nil and compare(v, op, target),
        do: %{set | attrs: set.attrs ++ [{agg_name(fun, ref), v}]}
  end

  defp stage({:select, refs}, sets, _ctx),
    do: Enum.map(sets, &%{&1 | select: Enum.uniq(&1.select ++ refs)})

  defp stage({:by, refs}, sets, ctx) do
    for set <- sets,
        {key, ids} <-
          set.ids
          |> Enum.group_by(fn id -> Enum.map(refs, &value(ctx.index[id], &1)) end)
          |> Enum.sort_by(fn {_key, ids} -> ids |> hd() |> then(&ctx.index[&1].start_ns) end) do
      labels = Enum.zip_with(refs, key, fn {_, f}, v -> {"by(#{Compile.field_name(f)})", v} end)
      %{set | ids: ids, attrs: set.attrs ++ labels}
    end
  end

  defp aggregate(:count, _ref, ids, _ctx), do: length(ids)

  defp aggregate(fun, ref, ids, ctx) do
    case ids |> Enum.map(&number(ctx.index[&1], ref)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      ns -> fold(fun, ns)
    end
  end

  defp fold(:avg, ns), do: Enum.sum(ns) / length(ns)
  defp fold(:min, ns), do: Enum.min(ns)
  defp fold(:max, ns), do: Enum.max(ns)
  defp fold(:sum, ns), do: Enum.sum(ns)

  defp compare(v, "=", t), do: v == t
  defp compare(v, "!=", t), do: v != t
  defp compare(v, ">", t), do: v > t
  defp compare(v, ">=", t), do: v >= t
  defp compare(v, "<", t), do: v < t
  defp compare(v, "<=", t), do: v <= t

  defp agg_name(:count, nil), do: "count()"
  defp agg_name(fun, {_, f}), do: "#{fun}(#{Compile.field_name(f)})"

  @doc "A span's value of a field reference `{index, field}`: intrinsics from the span, the rest from its text."
  @spec value(map(), {non_neg_integer(), term()}) :: term()
  def value(span, {_i, {:intrinsic, :name}}), do: span.name
  def value(span, {_i, {:intrinsic, :service}}), do: span.service
  def value(span, {_i, {:intrinsic, :status}}), do: span.status
  def value(span, {_i, {:intrinsic, :kind}}), do: span.kind
  def value(span, {_i, {:intrinsic, :duration}}), do: span.duration_ns
  def value(span, {_i, {:intrinsic, :span_id}}), do: span.id
  def value(span, {_i, {:intrinsic, :parent_id}}), do: span.parent
  def value(span, {i, {:intrinsic, :trace_duration}}), do: number(span, {i, :text})
  def value(span, {i, _f}), do: typed(elem(span.values, i))

  defp number(span, {_i, {:intrinsic, :duration}}), do: span.duration_ns

  defp number(span, {i, _f}) do
    case Float.parse(to_string(elem(span.values, i))) do
      {n, _} -> n
      :error -> nil
    end
  end

  @doc "Attribute text typed back: integers, floats and booleans as such, anything else a string."
  @spec typed(term()) :: term()
  def typed(v) when is_binary(v) do
    cond do
      v in ["true", "false"] -> v == "true"
      Regex.match?(~r/\A-?\d{1,18}\z/, v) -> String.to_integer(v)
      Regex.match?(~r/\A-?\d+\.\d+(e[+-]?\d+)?\z/i, v) -> String.to_float(v)
      true -> v
    end
  end

  def typed(v), do: v

  # ---- metrics ----

  @doc """
  The series of a metrics query from its `:metrics` rows: `[%{labels: [{name, value}], points: [{ms, value}]}]`,
  at most `max_series` (more are dropped, `truncated: true`). Durations come out in seconds, as Tempo answers.
  """
  @spec series(Compile.plan(), [list()], pos_integer(), pos_integer()) :: %{
          series: [map()],
          truncated: boolean()
        }
  def series(plan, rows, step_ms, max_series) do
    m = plan.query.metrics
    nb = length(m.by)

    all =
      rows
      |> Enum.flat_map(&points(m, &1, nb, step_ms))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {labels, pts} -> %{labels: labels, points: Enum.sort(pts)} end)
      |> Enum.sort_by(& &1.labels)

    %{series: Enum.take(all, max_series), truncated: length(all) > max_series}
  end

  defp points(m, [b | rest], nb, step_ms) do
    {groups, rest} = Enum.split(rest, nb)

    by =
      Enum.zip_with(m.by, groups, fn {_, f}, g -> {Compile.field_name(f), label(f, g)} end)

    case {m.fun, rest} do
      {:rate, [n]} ->
        [{by, {int(b), n / (step_ms / 1000)}}]

      {:count_over_time, [n]} ->
        [{by, {int(b), n * 1.0}}]

      {:histogram_over_time, [h, n]} ->
        [{by ++ [{"__bucket", :math.pow(2, int(h) + 1) / 1.0e9}], {int(b), n * 1.0}}]

      {:quantile_over_time, [qs]} ->
        for {q, v} <- Enum.zip(m.quantiles, List.wrap(qs)),
            do: {by ++ [{"p", q}], {int(b), unit(m, v)}}

      {_agg, [v]} when not is_nil(v) ->
        [{by, {int(b), unit(m, v)}}]

      _ ->
        []
    end
  end

  defp unit(%{field: {_, {:intrinsic, d}}}, v) when d in [:duration, :trace_duration],
    do: to_float(v) / 1.0e9

  defp unit(_m, v), do: to_float(v)

  defp to_float(v) when is_number(v), do: v * 1.0

  defp to_float(v) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp to_float(_), do: 0.0

  defp label({:intrinsic, :status}, g), do: Map.get(@statuses, int(g), to_string(g))
  defp label({:intrinsic, :kind}, g), do: Map.get(@kinds, int(g), to_string(g))
  defp label(_f, g), do: to_string(g)
end
