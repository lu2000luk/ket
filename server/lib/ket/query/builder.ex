defmodule Ket.Query.Builder do
  @moduledoc """
  The visual query builder's state (15 §7.2): a no-code query over one `ket_sql` view, printed as canonical
  KetQL (`build/1`) and read back from KetQL (`unbuild/1`, `Ket.Query.Builder.Unbuild`). The KetQL runs through
  `sql.query` like any editor query, so the builder adds no access path and runs on every analytics backend.

      %{"source" => "events",
        "joins" => [%{"relation" => "events.user"}],
        "columns" => [%{"ref" => "events.timestamp"}, %{"formula" => "round(properties.amount / 100, 2)", "as" => "Amount"}],
        "filters" => %{"all" => [%{"ref" => "events.event", "op" => "eq", "value" => "purchase"},
                                 %{"ref" => "events.timestamp", "op" => "in_last", "value" => %{"n" => 30, "unit" => "day"}}]},
        "summarize" => %{"measures" => [%{"fn" => "count"}, %{"fn" => "uniq", "ref" => "events.user_id", "as" => "Buyers"}],
                         "group_by" => [%{"ref" => "user.properties.country"}],
                         "bucket" => %{"ref" => "events.timestamp", "unit" => "day", "tz" => "Europe/Rome"},
                         "having" => [%{"ref" => "Buyers", "op" => "gt", "value" => 10}]},
        "sort" => [%{"ref" => "Buyers", "dir" => "desc"}], "limit" => 100, "viz" => %{"type" => "bar"}}

  Refs are `Ket.Query.Builder.Refs`; relations `Ket.Query.Builder.Relations`; formulas
  `Ket.Query.Builder.Formula`. Without `summarize` the query lists `columns` (`*` when there are none); with it,
  the output is the bucket, the group keys and the measures, each named (`as`, else a default: the unit, the key's
  last segment, `count`, `<fn>_<column>`; a repeat gets `_2`), and `columns` keep only the formula columns a group
  key names.

  `cast/1` validates and canonicalizes (nested groups of one kind flattened, one-item groups unwrapped, refs and
  formulas in one spelling); `build/1` prints the canonical KetQL, one clause per line:
  `build(unbuild(build(s)))` is `build(s)` byte for byte.
  """
  alias Ket.Error
  alias Ket.Query.Builder.{Expr, Formula, Refs, Relations, Unbuild}
  alias Ket.Query.{Ctx, KetQL}

  @types %{
    "text" =>
      ~w(eq neq contains not_contains starts_with ends_with regex in nin is_set is_not_set),
    "number" => ~w(eq neq gt gte lt lte between in nin is_set is_not_set),
    "datetime" => ~w(in_last between before after on this in_range is_set is_not_set),
    "boolean" => ~w(is_true is_false is_set is_not_set),
    "array" => ~w(has has_any is_set is_not_set),
    "id" => ~w(eq neq in nin is_set is_not_set),
    "user" => ~w(in_cohort not_in_cohort)
  }
  @ops @types |> Map.values() |> List.flatten() |> Enum.uniq() |> Kernel.++(["dashboard_filters"])
  @no_value ~w(is_set is_not_set is_true is_false in_range dashboard_filters)
  @text_ops ~w(contains not_contains starts_with ends_with regex)
  @measures ~w(count count_if uniq sum avg min max median p75 p90 p95 p99)
  @quantiles %{
    "median" => "0.5",
    "p75" => "0.75",
    "p90" => "0.9",
    "p95" => "0.95",
    "p99" => "0.99"
  }
  @units ~w(minute hour day week month year)
  @this_units ~w(day week month year)
  @bucket_fns %{
    "minute" => "toStartOfMinute",
    "hour" => "toStartOfHour",
    "day" => "toStartOfDay",
    "week" => "toStartOfWeek",
    "month" => "toStartOfMonth",
    "year" => "toStartOfYear"
  }
  @having_ops %{
    "eq" => "=",
    "neq" => "!=",
    "gt" => ">",
    "gte" => ">=",
    "lt" => "<",
    "lte" => "<="
  }
  @cmp_ops %{"eq" => "=", "neq" => "!=", "gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="}
  @datetime ~r/\A\d{4}-\d{2}-\d{2}(?:[ T]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?)?\z/
  @date ~r/\A\d{4}-\d{2}-\d{2}\z/
  @name ~r/\A[^\x00-\x1f`\\]{1,64}\z/u
  @max %{
    joins: 8,
    columns: 50,
    conditions: 100,
    depth: 3,
    measures: 20,
    group_by: 10,
    having: 20,
    sort: 10,
    values: 1000,
    limit: 10_000,
    formula: 2000,
    text: 1000
  }

  @doc "Operators by property or column type (15 §7.2); `dashboard_filters` (the `{filters}` variable) takes no ref."
  def operators, do: @types

  @doc "Measure functions."
  def measures, do: @measures

  @doc "Limits on a state's size."
  def limits, do: @max

  @doc "The relations offered on `source` (`Ket.Query.Builder.Relations.list/1`)."
  defdelegate relations(source), to: Relations, as: :list

  @doc "Validates and canonicalizes a state (string or atom keys); `{:error, %Ket.Error{}}` names the failing path."
  @spec cast(term) :: {:ok, map} | {:error, Error.t()}
  def cast(state) do
    s = state |> Jason.encode!() |> Jason.decode!()
    {:ok, do_cast(s)}
  rescue
    _ in [Jason.EncodeError, Protocol.UndefinedError] ->
      {:error, Error.new(:invalid_input, "state is JSON")}
  catch
    {:bad, path, msg} -> {:error, Error.new(:invalid_input, "#{path}: #{msg}", %{path: path})}
  end

  @doc "The canonical KetQL of a state."
  @spec build(term) :: {:ok, String.t()} | {:error, Error.t()}
  def build(state), do: with({:ok, s} <- cast(state), do: {:ok, print(s)})

  @doc """
  The state of a KetQL query when every part of it fits the model: `{:ok, state}`, or `{:error, reasons}` with
  `[%{message, position, line, column}]` (the first part that does not fit).
  """
  @spec unbuild(term) :: {:ok, map} | {:error, [map]}
  defdelegate unbuild(src), to: Unbuild, as: :run

  # ---- cast ----

  defp do_cast(s) when is_map(s) do
    source = s["source"]

    if source not in KetQL.views(),
      do: bad!("source", "is one of #{Enum.join(KetQL.views(), ", ")}")

    {joins, aggs} = cast_joins(list!(s["joins"], "joins", :joins), source)
    ctx = %{source: source, aggs: aggs}

    columns =
      s["columns"] |> list!("columns", :columns) |> each("columns", &cast_column(&1, ctx, &2))

    names = for %{"formula" => _, "as" => n} <- columns, into: MapSet.new(), do: n
    ctx = Map.put(ctx, :names, names)
    filters = cast_filters(s["filters"], ctx, "filters")
    summarize = cast_summarize(s["summarize"], ctx)
    columns = if summarize, do: Enum.filter(columns, &Map.has_key?(&1, "formula")), else: columns

    state =
      compact(%{
        "source" => source,
        "joins" => joins,
        "columns" => columns,
        "filters" => filters,
        "summarize" => summarize,
        "limit" => cast_limit(s["limit"]),
        "viz" => cast_viz(s["viz"])
      })

    outputs = outputs(state, ctx)
    state = check_outputs(state, outputs, ctx)

    sort =
      s["sort"] |> list!("sort", :sort) |> each("sort", &cast_sort(&1, state, outputs, ctx, &2))

    compact(Map.put(state, "sort", sort))
  end

  defp do_cast(_), do: bad!("state", "is an object")

  defp bad!(path, msg), do: throw({:bad, path, msg})

  defp list!(nil, _path, _key), do: []

  defp list!(l, path, key) when is_list(l) do
    if length(l) > @max[key], do: bad!(path, "has at most #{@max[key]} items")
    l
  end

  defp list!(_, path, _), do: bad!(path, "is a list")

  defp each(list, path, fun) do
    list
    |> Enum.with_index()
    |> Enum.map(fn {x, i} -> fun.(obj!(x, "#{path}.#{i}"), "#{path}.#{i}") end)
  end

  defp obj!(x, _path) when is_map(x), do: x
  defp obj!(_, path), do: bad!(path, "is an object")

  defp compact(map) do
    map |> Enum.reject(fn {_, v} -> v in [nil, [], %{}] end) |> Map.new()
  end

  # ---- joins ----

  defp cast_joins(joins, source) do
    {list, aggs} =
      joins
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {j, i}, aggs ->
        path = "joins.#{i}"
        j = obj!(j, path)

        case Relations.fetch(source, j["relation"]) do
          {:ok, %{kind: "sugar"} = r} -> {sugar_join(r, j, path), aggs}
          {:ok, r} -> agg_join(r, j, path, aggs)
          :error -> bad!(path <> ".relation", "is one of #{relation_ids(source)}")
        end
      end)

    {Enum.uniq(list), aggs}
  end

  defp relation_ids(source) do
    case Relations.list(source) do
      [] -> "(none on #{source})"
      rs -> Enum.map_join(rs, ", ", & &1.id)
    end
  end

  defp sugar_join(%{name: "group"} = r, j, path) do
    t = j["type"]

    if not (is_binary(t) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, t)),
      do: bad!(path <> ".type", "names a group type")

    %{"relation" => r.id, "type" => t}
  end

  defp sugar_join(r, _j, _path), do: %{"relation" => r.id}

  defp agg_join(r, j, path, aggs) do
    as = cast_as(j["as"], path <> ".as")
    alias_name = as || "their_" <> r.name

    if not Regex.match?(~r/\A[a-z_][a-z0-9_]{0,62}\z/, alias_name) or
         Map.has_key?(aggs, alias_name),
       do: bad!(path <> ".as", "is a unique lower-case name")

    sub = %{source: r.to, aggs: %{}, names: MapSet.new()}
    ms = j["measures"] || [%{"fn" => "count"}]

    ms =
      ms
      |> list!(path <> ".measures", :measures)
      |> each(path <> ".measures", &cast_measure(&1, sub, &2))

    if ms == [], do: bad!(path <> ".measures", "has at least one measure")
    within = cast_within(j["within"], path <> ".within")
    names = ms |> Enum.map(&{:measure, &1}) |> aliases(sub)
    join = compact(%{"relation" => r.id, "as" => as, "measures" => ms, "within" => within})
    {join, Map.put(aggs, alias_name, names)}
  end

  defp cast_within(nil, _), do: nil
  defp cast_within(w, path), do: cast_last(w, path)

  defp cast_last(%{"n" => n, "unit" => u}, _path)
       when is_integer(n) and n in 1..100_000 and u in @units,
       do: %{"n" => n, "unit" => u}

  defp cast_last(_, path), do: bad!(path, "is {n: 1..100000, unit: #{Enum.join(@units, "|")}}")

  # ---- columns ----

  defp cast_column(%{"formula" => f} = c, ctx, path) do
    if not (is_binary(f) and byte_size(f) in 1..@max.formula//1),
      do: bad!(path <> ".formula", "is at most #{@max.formula} bytes")

    as = cast_as(c["as"], path <> ".as") || bad!(path <> ".as", "names the formula column")

    ast =
      case Expr.parse_string(f) do
        {:ok, ast} -> ast
        {:error, msg, _} -> bad!(path <> ".formula", msg)
      end

    with {:error, msg, _} <- Formula.check(ast, ctx), do: bad!(path <> ".formula", msg)
    type = c["type"]

    if type != nil and not (is_binary(type) and byte_size(type) in 1..64),
      do: bad!(path <> ".type", "is a type name")

    compact(%{"formula" => Expr.print(ast), "as" => as, "type" => type})
  end

  defp cast_column(c, ctx, path) do
    r = value_ref!(c["ref"], ctx, path <> ".ref")
    compact(%{"ref" => Refs.to_string(r, ctx), "as" => cast_as(c["as"], path <> ".as")})
  end

  defp cast_as(nil, _), do: nil

  defp cast_as(a, path) do
    if is_binary(a) and Regex.match?(@name, a),
      do: a,
      else: bad!(path, "is a name of 1 to 64 characters without backticks or backslashes")
  end

  defp ref!(ref, ctx, path) do
    case Refs.parse(ref, ctx) do
      {:ok, {:agg, a, c} = r} ->
        if c in ctx.aggs[a], do: r, else: bad!(path, "#{a} has no column #{c}")

      {:ok, r} ->
        r

      {:error, msg} ->
        bad!(path, msg)
    end
  end

  # a column, property or relation column (no `user`, no output name)
  defp value_ref!(ref, ctx, path) do
    case ref!(ref, ctx, path) do
      :user -> bad!(path, "user is only for in_cohort and not_in_cohort")
      {:name, n} -> bad!(path, "unknown column #{n}")
      r -> r
    end
  end

  # ---- filters ----

  defp cast_filters(nil, _ctx, _path), do: nil

  defp cast_filters(f, ctx, path) do
    case cast_group(f, ctx, 1, path) do
      nil ->
        nil

      g ->
        if leaves(g) > @max.conditions,
          do: bad!(path, "has at most #{@max.conditions} conditions")

        g
    end
  end

  defp leaves(%{"all" => xs}), do: xs |> Enum.map(&leaves/1) |> Enum.sum()
  defp leaves(%{"any" => xs}), do: xs |> Enum.map(&leaves/1) |> Enum.sum()
  defp leaves(_), do: 1

  defp group?(x), do: is_map(x) and (Map.has_key?(x, "all") or Map.has_key?(x, "any"))

  defp cast_group(g, ctx, depth, path) do
    if not group?(g) or map_size(g) != 1, do: bad!(path, "is {all: [...]} or {any: [...]}")
    if depth > @max.depth, do: bad!(path, "nests at most #{@max.depth} groups deep")
    [{kind, items}] = Map.to_list(g)
    items = list!(items, "#{path}.#{kind}", :conditions)

    items =
      items
      |> Enum.with_index()
      |> Enum.flat_map(fn {it, i} -> group_item(it, kind, ctx, depth, "#{path}.#{kind}.#{i}") end)

    shape(kind, items, depth)
  end

  defp group_item(it, kind, ctx, depth, path) do
    if group?(it) do
      case cast_group(it, ctx, depth + 1, path) do
        nil -> []
        %{^kind => xs} -> xs
        sub -> [sub]
      end
    else
      [cast_cond(obj!(it, path), ctx, path)]
    end
  end

  # empty groups go; a one-item group is its item; the top level is a group, `all` when it holds one condition
  defp shape(_kind, [], _depth), do: nil
  defp shape(_kind, [one], depth) when depth > 1, do: one

  defp shape(_kind, [one], 1) do
    if group?(one), do: one, else: %{"all" => [one]}
  end

  defp shape(kind, items, _depth), do: %{kind => items}

  defp cast_cond(%{"op" => "dashboard_filters"}, _ctx, _path), do: %{"op" => "dashboard_filters"}

  defp cast_cond(c, ctx, path) do
    op = c["op"]
    if op not in @ops, do: bad!(path <> ".op", "is one of #{Enum.join(@ops, ", ")}")

    r = ref!(c["ref"], ctx, path <> ".ref")
    check_ref_for(op, r, path)
    type = cast_type(c["type"], op, path)
    value = cast_value(op, c["value"], path <> ".value")
    tz = if op in ["this", "on"], do: cast_tz(c["tz"], path <> ".tz")

    compact(%{
      "ref" => Refs.to_string(r, ctx),
      "op" => op,
      "value" => value,
      "type" => type,
      "tz" => tz
    })
  end

  defp check_ref_for(op, r, path) do
    cohort? = op in ["in_cohort", "not_in_cohort"]

    cond do
      cohort? and r != :user ->
        bad!(path <> ".ref", "#{op} takes ref user")

      not cohort? and r == :user ->
        bad!(path <> ".ref", "user is only for in_cohort and not_in_cohort")

      match?({:name, _}, r) ->
        bad!(path <> ".ref", "unknown column #{elem(r, 1)}")

      op in ["has", "has_any"] and Refs.prop?(r) ->
        bad!(path <> ".op", "#{op} reads array columns")

      true ->
        :ok
    end
  end

  defp cast_type(nil, _op, _path), do: nil

  defp cast_type(t, op, path) do
    case @types[t] do
      nil -> bad!(path <> ".type", "is one of #{@types |> Map.keys() |> Enum.join(", ")}")
      ops -> if op in ops, do: t, else: bad!(path <> ".op", "#{op} does not apply to #{t}")
    end
  end

  defp cast_tz(nil, _), do: nil

  defp cast_tz(tz, path) do
    case Ctx.timezone(tz) do
      :ok -> tz
      _ -> bad!(path, "is a time zone name")
    end
  end

  defp cast_value(op, _v, _path) when op in @no_value, do: nil
  defp cast_value(op, v, path) when op in ["eq", "neq", "has"], do: scalar!(v, path)
  defp cast_value(op, v, path) when op in ["gt", "gte", "lt", "lte"], do: number!(v, path)
  defp cast_value(op, v, path) when op in @text_ops, do: text!(v, path)
  defp cast_value(op, v, path) when op in ["in", "nin", "has_any"], do: values!(v, path)
  defp cast_value(op, v, path) when op in ["before", "after"], do: datetime!(v, path)
  defp cast_value("in_last", v, path), do: cast_last(v, path)
  defp cast_value("this", v, _path) when v in @this_units, do: v
  defp cast_value("this", _v, path), do: bad!(path, "is one of #{Enum.join(@this_units, ", ")}")

  defp cast_value("on", v, path),
    do: if(date?(v), do: v, else: bad!(path, "is a date YYYY-MM-DD"))

  defp cast_value(op, v, path) when op in ["in_cohort", "not_in_cohort"], do: cohort!(v, path)
  defp cast_value("between", v, path), do: between!(v, path)

  defp scalar!(v, path) when is_binary(v), do: text!(v, path)
  defp scalar!(v, path), do: number!(v, path)

  defp number!(v, _path) when is_number(v), do: v
  defp number!(_, path), do: bad!(path, "is a number")

  defp text!(v, _path) when is_binary(v) and byte_size(v) in 1..@max.text//1, do: v
  defp text!(_, path), do: bad!(path, "is a string of 1 to #{@max.text} bytes")

  defp values!([first | _] = vs, path) when length(vs) <= @max.values do
    kind = if is_binary(first), do: &is_binary/1, else: &is_number/1
    if not Enum.all?(vs, kind), do: bad!(path, "holds only strings or only numbers")
    vs |> Enum.with_index() |> Enum.map(fn {v, i} -> scalar!(v, "#{path}.#{i}") end)
  end

  defp values!(_, path), do: bad!(path, "is a list of 1 to #{@max.values} values")

  defp datetime!(v, path) do
    if is_binary(v) and Regex.match?(@datetime, v),
      do: String.replace(v, "T", " "),
      else: bad!(path, "is a date or a date and time (YYYY-MM-DD hh:mm:ss, UTC)")
  end

  defp date?(v), do: is_binary(v) and Regex.match?(@date, v)

  defp cohort!(v, _path) when is_binary(v) and byte_size(v) in 1..200, do: v
  defp cohort!(_, path), do: bad!(path, "is a cohort id or name")

  defp between!([a, b], _path) when is_number(a) and is_number(b), do: [a, b]

  defp between!([a, b], path) when is_binary(a) and is_binary(b),
    do: [datetime!(a, path <> ".0"), datetime!(b, path <> ".1")]

  defp between!(_, path), do: bad!(path, "is [low, high]: two numbers or two dates")

  # ---- summarize ----

  defp cast_summarize(nil, _ctx), do: nil

  defp cast_summarize(s, ctx) when is_map(s) do
    measures =
      s["measures"]
      |> list!("summarize.measures", :measures)
      |> each("summarize.measures", &cast_measure(&1, ctx, &2))

    group_by =
      s["group_by"]
      |> list!("summarize.group_by", :group_by)
      |> each("summarize.group_by", &cast_group_by(&1, ctx, &2))

    bucket = cast_bucket(s["bucket"], ctx)

    having =
      s["having"]
      |> list!("summarize.having", :having)
      |> each("summarize.having", &cast_having/2)

    if measures == [] and group_by == [] and bucket == nil do
      if having != [], do: bad!("summarize.having", "needs a measure")
      nil
    else
      compact(%{
        "measures" => measures,
        "group_by" => group_by,
        "bucket" => bucket,
        "having" => having
      })
    end
  end

  defp cast_summarize(_, _), do: bad!("summarize", "is an object")

  defp cast_measure(m, ctx, path) do
    fun = m["fn"]
    if fun not in @measures, do: bad!(path <> ".fn", "is one of #{Enum.join(@measures, ", ")}")
    as = cast_as(m["as"], path <> ".as")

    case fun do
      "count" ->
        compact(%{"fn" => fun, "as" => as})

      "count_if" ->
        where = obj!(m["where"], path <> ".where")
        where = if group?(where), do: where, else: %{"all" => [where]}

        w =
          cast_filters(where, ctx, path <> ".where") ||
            bad!(path <> ".where", "holds a condition")

        compact(%{"fn" => fun, "where" => w, "as" => as})

      _ ->
        r = value_ref!(m["ref"], ctx, path <> ".ref")
        compact(%{"fn" => fun, "ref" => Refs.to_string(r, ctx), "as" => as})
    end
  end

  defp cast_group_by(g, ctx, path) do
    r =
      case ref!(g["ref"], ctx, path <> ".ref") do
        :user ->
          bad!(path <> ".ref", "group by a column")

        {:name, n} = r ->
          if n in ctx.names, do: r, else: bad!(path <> ".ref", "unknown column #{n}")

        r ->
          r
      end

    compact(%{"ref" => Refs.to_string(r, ctx), "as" => cast_as(g["as"], path <> ".as")})
  end

  defp cast_bucket(nil, _ctx), do: nil

  defp cast_bucket(b, ctx) when is_map(b) do
    r = value_ref!(b["ref"], ctx, "summarize.bucket.ref")

    if elem(r, 0) not in [:col, :agg, :session],
      do: bad!("summarize.bucket.ref", "is a time column")

    unit = b["unit"]

    if unit not in @units,
      do: bad!("summarize.bucket.unit", "is one of #{Enum.join(@units, ", ")}")

    tz = if unit != "minute", do: cast_tz(b["tz"], "summarize.bucket.tz")

    compact(%{
      "ref" => Refs.to_string(r, ctx),
      "unit" => unit,
      "tz" => tz,
      "as" => cast_as(b["as"], "summarize.bucket.as")
    })
  end

  defp cast_bucket(_, _), do: bad!("summarize.bucket", "is an object")

  defp cast_having(h, path) do
    op = h["op"]

    value =
      cond do
        op == "between" -> between_numbers!(h["value"], path <> ".value")
        Map.has_key?(@having_ops, op) -> number!(h["value"], path <> ".value")
        true -> bad!(path <> ".op", "is one of eq, neq, gt, gte, lt, lte, between")
      end

    if not is_binary(h["ref"]), do: bad!(path <> ".ref", "names a measure")
    %{"ref" => h["ref"], "op" => op, "value" => value}
  end

  defp between_numbers!([a, b], _) when is_number(a) and is_number(b), do: [a, b]
  defp between_numbers!(_, path), do: bad!(path, "is [low, high]")

  defp cast_limit(nil), do: nil
  defp cast_limit(n) when is_integer(n) and n in 1..@max.limit//1, do: n
  defp cast_limit(_), do: bad!("limit", "is 1 to #{@max.limit}")

  defp cast_viz(nil), do: nil
  defp cast_viz(v) when is_map(v) and map_size(v) <= 50, do: v
  defp cast_viz(_), do: bad!("viz", "is an object")

  # ---- outputs ----

  # [{kind, item, name}] of the select list: bucket, group keys, measures (summarized), or the named columns
  defp outputs(%{"summarize" => s}, ctx) do
    slots =
      Enum.map(List.wrap(s["bucket"]), &{:bucket, &1}) ++
        Enum.map(s["group_by"] || [], &{:group, &1}) ++
        Enum.map(s["measures"] || [], &{:measure, &1})

    Enum.zip(slots, aliases(slots, ctx)) |> Enum.map(fn {{k, i}, n} -> {k, i, n} end)
  end

  defp outputs(state, _ctx),
    do: for(%{"as" => n} = c <- state["columns"] || [], do: {:column, c, n})

  @doc false
  # the names of a select list, in order: `as`, else the default base made unique
  def aliases(slots, ctx) do
    {names, _} =
      Enum.map_reduce(slots, MapSet.new(), fn slot, taken ->
        n = slot_as(slot) || unique(base(slot, ctx), taken)
        if MapSet.member?(taken, n), do: bad!("summarize", "output name #{n} is used twice")
        {n, MapSet.put(taken, n)}
      end)

    names
  end

  defp slot_as({_, item}), do: item["as"]

  @doc false
  def unique(base, taken), do: unique(base, taken, 1)

  defp unique(base, taken, 1),
    do: if(MapSet.member?(taken, base), do: unique(base, taken, 2), else: base)

  defp unique(base, taken, n) do
    c = "#{base}_#{n}"
    if MapSet.member?(taken, c), do: unique(base, taken, n + 1), else: c
  end

  @doc false
  # the default name of a bucket, group key or measure
  def base({:bucket, b}, _ctx), do: b["unit"]
  def base({:group, g}, ctx), do: g["ref"] |> parse_ok(ctx) |> Refs.base_name()
  def base({:measure, %{"fn" => f}}, _ctx) when f in ["count", "count_if"], do: f

  def base({:measure, m}, ctx),
    do: m["fn"] <> "_" <> (m["ref"] |> parse_ok(ctx) |> Refs.base_name())

  # printing a summary or a join, plain columns are qualified (`events.event`): a ClickHouse output name would
  # otherwise shadow a column of the same name in WHERE and GROUP BY
  defp parse_ok(ref, ctx) do
    {:ok, r} = Refs.parse(ref, ctx)

    case {r, ctx[:q]} do
      {{:col, c}, q} when is_binary(q) -> {:qcol, q, c}
      _ -> r
    end
  end

  defp check_outputs(%{"summarize" => s} = state, outputs, _ctx) do
    measures = for {:measure, _, n} <- outputs, do: n

    for {h, i} <- Enum.with_index(s["having"] || []),
        h["ref"] not in measures,
        do: bad!("summarize.having.#{i}.ref", "names a measure (#{Enum.join(measures, ", ")})")

    state
  end

  defp check_outputs(state, _outputs, _ctx), do: state

  defp cast_sort(o, state, outputs, ctx, path) do
    dir = o["dir"] || "asc"
    if dir not in ["asc", "desc"], do: bad!(path <> ".dir", "is asc or desc")

    %{
      "ref" => sort_ref(ref!(o["ref"], ctx, path <> ".ref"), state, outputs, ctx, path <> ".ref"),
      "dir" => dir
    }
  end

  defp sort_ref({:name, n}, _state, outputs, _ctx, path) do
    if Enum.any?(outputs, &match?({_, _, ^n}, &1)), do: n, else: bad!(path, "unknown output #{n}")
  end

  defp sort_ref(:user, _state, _outputs, _ctx, path), do: bad!(path, "sort by a column")

  defp sort_ref(r, state, outputs, ctx, path) do
    s = Refs.to_string(r, ctx)

    if state["summarize"] && not Enum.any?(outputs, &key_ref?(&1, s)),
      do: bad!(path, "sorts by an output of the summary")

    s
  end

  defp key_ref?({k, %{"ref" => r}, _}, s) when k in [:bucket, :group], do: r == s
  defp key_ref?(_, _), do: false

  # ---- print ----

  @doc false
  def print(s) do
    ctx = context(s)
    outputs = outputs(s, ctx)

    [
      "SELECT " <> select_list(s, outputs, ctx),
      "FROM " <> Expr.ident(s["source"]),
      Enum.map(s["joins"] || [], &join_text(&1, s["source"])),
      if(s["filters"], do: "WHERE " <> group_text(s["filters"], ctx)),
      group_by_text(s, outputs, ctx),
      having_text(s, outputs, ctx),
      sort_text(s, outputs, ctx),
      if(s["limit"], do: "LIMIT #{s["limit"]}")
    ]
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp context(s) do
    aggs =
      for j <- s["joins"] || [], Map.has_key?(j, "measures"), into: %{} do
        {:ok, r} = Relations.fetch(s["source"], j["relation"])
        sub = %{source: r.to, aggs: %{}}

        {j["as"] || "their_" <> r.name,
         j["measures"] |> Enum.map(&{:measure, &1}) |> aliases(sub)}
      end

    formulas = for %{"formula" => f, "as" => n} <- s["columns"] || [], into: %{}, do: {n, f}
    q = if s["summarize"] || aggs != %{}, do: s["source"]

    %{
      source: s["source"],
      aggs: aggs,
      names: MapSet.new(Map.keys(formulas)),
      formulas: formulas,
      q: q
    }
  end

  defp select_list(%{"summarize" => _}, outputs, ctx),
    do:
      Enum.map_join(outputs, ", ", fn {k, item, n} ->
        slot_text(k, item, ctx) <> " AS " <> Expr.ident(n)
      end)

  defp select_list(s, _outputs, ctx) do
    case s["columns"] || [] do
      [] -> "*"
      cols -> Enum.map_join(cols, ", ", &column_text(&1, ctx))
    end
  end

  defp column_text(%{"formula" => f, "as" => n}, ctx),
    do: Expr.print(formula_ast(f, ctx)) <> " AS " <> Expr.ident(n)

  defp column_text(%{"ref" => r} = c, ctx) do
    text = Expr.print(Refs.expr(parse_ok(r, ctx), :plain))
    if c["as"], do: text <> " AS " <> Expr.ident(c["as"]), else: text
  end

  defp formula_ast(f, ctx) do
    {:ok, ast} = Expr.parse_string(f)
    Formula.to_ketql(ast, ctx)
  end

  defp slot_text(:bucket, b, ctx), do: Expr.print(bucket_ast(b, ctx))
  defp slot_text(:group, g, ctx), do: Expr.print(key_ast(g["ref"], ctx))
  defp slot_text(:measure, m, ctx), do: measure_text(m, ctx)

  defp key_ast(ref, ctx) do
    case parse_ok(ref, ctx) do
      {:name, n} -> formula_ast(ctx.formulas[n], ctx)
      r -> Refs.expr(r, :text)
    end
  end

  @doc false
  def bucket_ast(b, ctx) do
    col = Refs.expr(parse_ok(b["ref"], ctx), :plain)
    week = if b["unit"] == "week", do: [{:num, 0, "1"}], else: []
    tz = if b["tz"], do: [{:str, 0, b["tz"]}], else: []
    Expr.call(@bucket_fns[b["unit"]], [col | week ++ tz])
  end

  @doc false
  def measure_text(%{"fn" => "count"}, _ctx), do: "count()"

  def measure_text(%{"fn" => "count_if", "where" => w}, ctx),
    do: "countIf(" <> group_text(w, ctx) <> ")"

  def measure_text(%{"fn" => f, "ref" => ref}, ctx) do
    r = parse_ok(ref, ctx)

    ast =
      case f do
        "uniq" ->
          Expr.call("uniqExact", [Refs.expr(r, :text)])

        q when is_map_key(@quantiles, q) ->
          {:pcall, 0, "quantile", [{:num, 0, @quantiles[q]}], [Refs.expr(r, :num)]}

        _ ->
          Expr.call(f, [Refs.expr(r, :num)])
      end

    Expr.print(ast)
  end

  defp join_text(%{"measures" => ms} = j, source) do
    {:ok, r} = Relations.fetch(source, j["relation"])
    sub = %{source: r.to, aggs: %{}}
    names = ms |> Enum.map(&{:measure, &1}) |> aliases(sub)

    # Nullable: a row with no match reads NULL on ClickHouse too (its LEFT JOIN default is 0), as on DuckDB and Doris
    items =
      Enum.zip_with(ms, names, fn m, n ->
        "toNullable(" <> measure_text(m, sub) <> ") AS " <> Expr.ident(n)
      end)

    where =
      if j["within"],
        do: " WHERE " <> Expr.print(last_ast({:col, 0, ["timestamp"]}, j["within"])),
        else: ""

    "LEFT JOIN (SELECT #{Expr.ident(r.key)}, #{Enum.join(items, ", ")} FROM #{Expr.ident(r.to)}#{where} " <>
      "GROUP BY #{Expr.ident(r.key)}) AS #{Expr.ident(j["as"] || "their_" <> r.name)} USING (#{Expr.ident(r.key)})"
  end

  defp join_text(_sugar, _source), do: []

  @doc false
  def group_text(%{"all" => items}, ctx), do: Enum.map_join(items, " AND ", &item_text(&1, ctx))
  def group_text(%{"any" => items}, ctx), do: Enum.map_join(items, " OR ", &item_text(&1, ctx))

  defp item_text(it, ctx) do
    if group?(it), do: "(" <> group_text(it, ctx) <> ")", else: Expr.print(cond_ast(it, ctx))
  end

  @doc false
  def cond_ast(%{"op" => "dashboard_filters"}, _ctx), do: {:var, 0, "filters"}

  def cond_ast(%{"op" => "in_cohort", "value" => v}, _ctx),
    do: Expr.call("inCohort", [{:str, 0, v}])

  def cond_ast(%{"op" => "not_in_cohort", "value" => v}, _ctx),
    do: {:not, 0, Expr.call("inCohort", [{:str, 0, v}])}

  def cond_ast(%{"ref" => ref, "op" => op} = c, ctx),
    do: cond_ast(op, parse_ok(ref, ctx), c["value"], c)

  defp cond_ast(op, r, v, _c) when op in ["eq", "neq"],
    do: {:bin, 0, @cmp_ops[op], Refs.expr(r, kind(v)), Expr.value(v)}

  defp cond_ast(op, r, v, _c) when op in ["gt", "gte", "lt", "lte"],
    do: {:bin, 0, @cmp_ops[op], Refs.expr(r, :num), Expr.value(v)}

  defp cond_ast("before", r, v, _c), do: {:bin, 0, "<", Refs.expr(r, :date), {:str, 0, v}}
  defp cond_ast("after", r, v, _c), do: {:bin, 0, ">", Refs.expr(r, :date), {:str, 0, v}}

  defp cond_ast("between", r, [a, b], _c) do
    k = if is_number(a), do: :num, else: :date
    {:between, 0, Refs.expr(r, k), Expr.value(a), Expr.value(b)}
  end

  defp cond_ast(op, r, vs, _c) when op in ["in", "nin"],
    do: {:in, 0, Refs.expr(r, kind(hd(vs))), Enum.map(vs, &Expr.value/1), op == "nin"}

  defp cond_ast("contains", r, v, _c), do: {:bin, 0, ">", position(r, v), {:num, 0, "0"}}
  defp cond_ast("not_contains", r, v, _c), do: {:bin, 0, "=", position(r, v), {:num, 0, "0"}}

  defp cond_ast("starts_with", r, v, _c),
    do: Expr.call("startsWith", [Refs.expr(r, :text), {:str, 0, v}])

  defp cond_ast("ends_with", r, v, _c),
    do: Expr.call("endsWith", [Refs.expr(r, :text), {:str, 0, v}])

  defp cond_ast("regex", r, v, _c), do: Expr.call("match", [Refs.expr(r, :text), {:str, 0, v}])
  defp cond_ast("is_set", r, _v, _c), do: {:null?, 0, Refs.expr(r, :plain), true}
  defp cond_ast("is_not_set", r, _v, _c), do: {:null?, 0, Refs.expr(r, :plain), false}
  defp cond_ast("in_last", r, v, _c), do: last_ast(Refs.expr(r, :date), v)

  defp cond_ast("this", r, unit, c) do
    f = @bucket_fns[unit]
    extra = if(unit == "week", do: [{:num, 0, "1"}], else: []) ++ tz_arg(c)
    {:bin, 0, "=", Expr.call(f, [Refs.expr(r, :date) | extra]), Expr.call(f, [now() | extra])}
  end

  defp cond_ast("on", r, d, c),
    do: {:bin, 0, "=", Expr.call("toDate", [Refs.expr(r, :date) | tz_arg(c)]), {:str, 0, d}}

  defp cond_ast("in_range", r, _v, _c),
    do: {:between, 0, Refs.expr(r, :date), {:var, 0, "date_from"}, {:var, 0, "date_to"}}

  defp cond_ast(op, r, _v, _c) when op in ["is_true", "is_false"] do
    if Refs.prop?(r),
      do:
        {:bin, 0, "=", Refs.expr(r, :text),
         {:str, 0, if(op == "is_true", do: "true", else: "false")}},
      else:
        {:bin, 0, "=", Expr.call("toUInt8", [Refs.expr(r, :plain)]),
         {:num, 0, if(op == "is_true", do: "1", else: "0")}}
  end

  defp cond_ast("has", r, v, _c), do: Expr.call("has", [Refs.expr(r, :plain), Expr.value(v)])

  defp cond_ast("has_any", r, vs, _c),
    do: Expr.call("hasAny", [Refs.expr(r, :plain), {:array, 0, Enum.map(vs, &Expr.value/1)}])

  defp kind(v) when is_binary(v), do: :text
  defp kind(_), do: :num

  defp position(r, v),
    do: Expr.call("positionCaseInsensitiveUTF8", [Refs.expr(r, :text), {:str, 0, v}])

  defp tz_arg(c), do: if(c["tz"], do: [{:str, 0, c["tz"]}], else: [])
  defp now, do: Expr.call("now64", [])

  @doc false
  def last_ast(col, %{"n" => n, "unit" => u}),
    do:
      {:bin, 0, ">=", col,
       {:bin, 0, "-", now(), {:interval, 0, Integer.to_string(n), String.upcase(u)}}}

  defp group_by_text(%{"summarize" => _}, outputs, ctx) do
    keys = for {k, item, _} <- outputs, k in [:bucket, :group], do: slot_text(k, item, ctx)
    if keys != [], do: "GROUP BY " <> Enum.join(keys, ", ")
  end

  defp group_by_text(_, _, _), do: nil

  defp having_text(%{"summarize" => %{"having" => [_ | _] = hs}}, outputs, ctx) do
    by_name = for {:measure, m, n} <- outputs, into: %{}, do: {n, m}

    "HAVING " <>
      Enum.map_join(hs, " AND ", fn h ->
        having_cond(h["op"], measure_text(by_name[h["ref"]], ctx), h["value"])
      end)
  end

  defp having_text(_, _, _), do: nil

  defp having_cond("between", lhs, [a, b]),
    do: lhs <> " BETWEEN " <> Expr.print(Expr.value(a)) <> " AND " <> Expr.print(Expr.value(b))

  defp having_cond(op, lhs, v),
    do: lhs <> " " <> @having_ops[op] <> " " <> Expr.print(Expr.value(v))

  defp sort_text(%{"sort" => [_ | _] = sort} = s, outputs, ctx) do
    "ORDER BY " <>
      Enum.map_join(sort, ", ", fn o ->
        sort_key(o["ref"], s, outputs, ctx) <> if(o["dir"] == "desc", do: " DESC", else: " ASC")
      end)
  end

  defp sort_text(_, _, _), do: nil

  defp sort_key(ref, s, outputs, ctx) do
    case parse_ok(ref, ctx) do
      {:name, n} ->
        Expr.ident(n)

      r ->
        case s["summarize"] && Enum.find(outputs, &key_ref?(&1, ref)) do
          {_, _, n} -> Expr.ident(n)
          _ -> Expr.print(Refs.expr(r, :text))
        end
    end
  end
end
