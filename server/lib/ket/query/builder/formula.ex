defmodule Ket.Query.Builder.Formula do
  @moduledoc """
  The formula helper of the visual query builder (15 §7.2): computed columns over one whitelist of functions that
  print on every analytics backend (the ClickHouse names KetQL writes, which the DuckDB shim and the Doris rewrite
  read).

  A formula is written with the builder's names (`year(timestamp)`, `extract(properties.url, 'id=(\\d+)')`) and
  plain column paths; printed, functions take their KetQL names and a property is read as the type its position
  needs (a number under arithmetic and `round`, text under `lower`, a time under `toDate`). Reading KetQL back
  strips those wrappers and maps the names back, so a formula round-trips.
  """
  alias Ket.Query.Builder.{Expr, Refs}

  # builder name => {KetQL name, min arity, max arity, argument kinds (the last repeats)}
  @fns %{
    "if" => {"if", 3, 3, [:plain, :inherit, :inherit]},
    "coalesce" => {"coalesce", 1, 10, [:inherit]},
    "round" => {"round", 1, 2, [:num, :num]},
    "floor" => {"floor", 1, 1, [:num]},
    "ceil" => {"ceil", 1, 1, [:num]},
    "abs" => {"abs", 1, 1, [:num]},
    "lower" => {"lower", 1, 1, [:text]},
    "upper" => {"upper", 1, 1, [:text]},
    "trim" => {"trimBoth", 1, 1, [:text]},
    "concat" => {"concat", 2, 10, [:text]},
    "substring" => {"substring", 2, 3, [:text, :num]},
    "length" => {"lengthUTF8", 1, 1, [:text]},
    "toDate" => {"toDate", 1, 2, [:date, :plain]},
    "year" => {"toYear", 1, 2, [:date, :plain]},
    "month" => {"toMonth", 1, 2, [:date, :plain]},
    "day" => {"toDayOfMonth", 1, 2, [:date, :plain]},
    "weekday" => {"toDayOfWeek", 1, 1, [:date]},
    "hour" => {"toHour", 1, 2, [:date, :plain]},
    "dateDiff" => {"dateDiff", 3, 3, [:plain, :date]},
    "extract" => {"regexpExtract", 2, 2, [:text, :plain]}
  }
  @ketql Map.new(@fns, fn {b, {k, _, _, _}} -> {k, b} end)
  @arith ~w(+ - * /  %)
  @cmp ~w(= != < <= > >=)
  @date_units ~w(second minute hour day week month quarter year)

  @doc "The builder's formula functions, by name: `%{name => {min_arity, max_arity}}`."
  def functions, do: Map.new(@fns, fn {b, {_, lo, hi, _}} -> {b, {lo, hi}} end)

  @doc """
  Checks a formula's AST (builder names) against the whitelist and resolves its columns in `ctx`; returns
  `:ok` or `{:error, message, position}`.
  """
  @spec check(Expr.ast(), map) :: :ok | {:error, String.t(), non_neg_integer}
  def check(ast, ctx) do
    walk(ast, ctx)
    :ok
  catch
    {:unfit, msg, p} -> {:error, msg, p}
  end

  defp walk({t, _, _}, _ctx) when t in [:num, :str, :bool], do: :ok
  defp walk({:null, _}, _ctx), do: :ok

  defp walk({:col, p, names}, ctx) do
    case Refs.from_path(names, ctx) do
      nil -> Expr.unfit("unknown column #{Enum.join(names, ".")}", p)
      r -> resolved(r, ctx, p)
    end
  end

  defp walk({:call, p, name, args}, ctx) do
    case @fns[name] do
      {_, lo, hi, _} when length(args) >= lo and length(args) <= hi ->
        if name == "dateDiff", do: unit!(hd(args))
        Enum.each(args, &walk(&1, ctx))

      {_, lo, hi, _} ->
        Expr.unfit("#{name} takes #{arity(lo, hi)}", p)

      nil ->
        Expr.unfit("#{name} is not a formula function", p)
    end
  end

  defp walk({:bin, p, op, l, r}, ctx) do
    if op not in @arith and op not in @cmp and op not in ["AND", "OR"],
      do: Expr.unfit("Uses #{op}", p)

    walk(l, ctx)
    walk(r, ctx)
  end

  defp walk({t, _, e}, ctx) when t in [:not, :neg], do: walk(e, ctx)

  defp walk(other, _ctx),
    do: Expr.unfit("Uses an expression a formula cannot hold", Expr.pos(other))

  defp resolved(r, ctx, p) do
    case Refs.parse(Refs.to_string(r, ctx), ctx) do
      {:ok, _} -> :ok
      {:error, msg} -> Expr.unfit(msg, p)
    end
  end

  defp unit!({:str, _, u}) when u in @date_units, do: :ok

  defp unit!(e),
    do: Expr.unfit("dateDiff's first argument is a unit ('day', 'hour', …)", Expr.pos(e))

  defp arity(n, n), do: "#{n} argument#{if n > 1, do: "s"}"
  defp arity(lo, hi), do: "#{lo} to #{hi} arguments"

  @doc "The KetQL AST of a checked formula AST: KetQL function names, properties read as their position needs."
  @spec to_ketql(Expr.ast(), map) :: Expr.ast()
  def to_ketql(ast, ctx), do: k(ast, :plain, ctx)

  defp k({:col, p, names}, kind, ctx) do
    cond do
      # a bare property in a formula reads as text (a JSON value has no one type)
      Refs.prop?(Refs.from_path(names, ctx)) ->
        Refs.wrap({:col, p, names}, if(kind == :plain, do: :text, else: kind))

      ctx[:q] && length(names) == 1 ->
        {:col, p, [ctx.q | names]}

      true ->
        {:col, p, names}
    end
  end

  defp k({:call, p, name, args}, kind, ctx) do
    {kname, _, _, kinds} = @fns[name]

    args =
      args |> Enum.with_index() |> Enum.map(fn {a, i} -> k(a, arg_kind(kinds, i, kind), ctx) end)

    args = if name == "extract", do: args ++ [{:num, 0, "1"}], else: args
    {:call, p, kname, args}
  end

  defp k({:bin, p, op, l, r}, _kind, ctx) when op in @arith,
    do: {:bin, p, op, k(l, :num, ctx), k(r, :num, ctx)}

  defp k({:bin, p, op, l, r}, _kind, ctx) when op in @cmp do
    side = if numeric?(l) or numeric?(r), do: :num, else: :text
    {:bin, p, op, k(l, side, ctx), k(r, side, ctx)}
  end

  defp k({:bin, p, op, l, r}, _kind, ctx), do: {:bin, p, op, k(l, :plain, ctx), k(r, :plain, ctx)}
  defp k({:not, p, e}, _kind, ctx), do: {:not, p, k(e, :plain, ctx)}
  defp k({:neg, p, e}, _kind, ctx), do: {:neg, p, k(e, :num, ctx)}
  defp k(other, _kind, _ctx), do: other

  defp arg_kind(kinds, i, inherit) do
    case Enum.at(kinds, i, List.last(kinds)) do
      :inherit -> inherit
      kind -> kind
    end
  end

  defp numeric?({:num, _, _}), do: true
  defp numeric?({:neg, _, {:num, _, _}}), do: true
  defp numeric?({:bin, _, op, _, _}) when op in @arith, do: true
  defp numeric?(_), do: false

  @doc """
  The builder AST of a KetQL formula expression (wrappers stripped, names mapped back); throws
  `{:unfit, message, position}` for a function outside the whitelist.
  """
  @spec from_ketql(Expr.ast(), String.t()) :: Expr.ast()
  def from_ketql(ast, source) do
    case Refs.unwrap(ast) do
      {names, _kind} when elem(ast, 0) != :col ->
        if prop_path?(names), do: {:col, Expr.pos(ast), names}, else: back(ast, source)

      _ ->
        back(ast, source)
    end
  end

  defp back({:call, p, "regexpExtract", [s, re, {:num, _, "1"}]}, src),
    do: {:call, p, "extract", [from_ketql(s, src), from_ketql(re, src)]}

  defp back({:call, p, name, args}, src) do
    case @ketql[name] do
      nil -> Expr.unfit("#{name} has no formula function", p)
      "extract" -> Expr.unfit("regexpExtract has no formula form with these arguments", p)
      b -> {:call, p, b, Enum.map(args, &from_ketql(&1, src))}
    end
  end

  defp back({:bin, p, op, l, r}, src), do: {:bin, p, op, from_ketql(l, src), from_ketql(r, src)}
  defp back({t, p, e}, src) when t in [:not, :neg], do: {t, p, from_ketql(e, src)}
  defp back({:col, p, [src, c]}, src), do: {:col, p, [c]}
  defp back(other, _src), do: other

  defp prop_path?(names), do: Refs.prop?(Refs.from_path(names, %{source: nil}))
end
