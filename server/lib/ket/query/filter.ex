defmodule Ket.Query.Filter do
  @moduledoc """
  Filters (02 §10.2): `check/2` validates and normalizes one, `sql/3` compiles it to a predicate over `events`.
  Values are always bound params; property names go through `Ket.Query.Prop`.

  Negative operators (`neq`, `nin`, `not_contains`, `is_not_set`) are the negation of the positive one, so
  events (or users) that lack the property match them. Positive predicates never yield NULL.
  """
  alias Ket.Error
  alias Ket.Query.{Ctx, Groups, Params, Platforms, Prop}

  @negated %{"neq" => "eq", "nin" => "in", "not_contains" => "contains", "is_not_set" => "is_set"}
  @numeric ~w(gt gte lt lte)

  @doc "The user-property subquery (`u`, `sx` for users with the key set), also used by breakdowns."
  @spec user_prop_sql(Ctx.t(), Params.t(), String.t(), String.t(), String.t()) ::
          {String.t(), Params.t()}
  def user_prop_sql(ctx, params, key, ua \\ "u", sa \\ "sx") do
    {k, params} = Params.bind(params, key, "String")

    sql = """
    SELECT #{ctx.canon_fn}(user_id) AS #{ua},
           #{Prop.latest(Prop.typed_value())} AS #{sa},
           #{Prop.latest("is_deleted")} AS del, #{Prop.latest("value_type")} AS vt
    FROM #{ctx.database}.user_properties
    WHERE env_id = {env:UUID} AND key = #{k}
    GROUP BY #{ua} HAVING del = 0 AND vt != 'null'
    """

    {sql, params}
  end

  # ---- validation ----

  @spec check(struct, map) :: {:ok, struct} | {:error, Error.t()}
  def check(%{scope: "cohort"} = f, _limits) do
    with :ok <- ensure(f.op in ~w(in nin), "cohort filters take op in or nin", f),
         {:ok, uuid} <- cohort_uuid(f.value) do
      {:ok, %{f | prop: nil, value: uuid}}
    end
  end

  def check(%{prop: prop} = f, limits) do
    with :ok <- ensure(is_binary(prop) and prop != "", "filter needs a prop", f),
         {:ok, _ref} <- Groups.resolve(f),
         {:ok, value} <- value(f.op, f.value, limits) do
      {:ok, %{f | value: value}}
    end
  end

  defp cohort_uuid("coh_" <> _ = id) do
    case Ket.ID.decode(id, "coh") do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> {:error, Error.new(:invalid_input, "invalid cohort id")}
    end
  end

  defp cohort_uuid(v) when is_binary(v) do
    case Ecto.UUID.cast(v) do
      {:ok, u} -> {:ok, u}
      :error -> {:error, Error.new(:invalid_input, "invalid cohort id")}
    end
  end

  defp cohort_uuid(_), do: {:error, Error.new(:invalid_input, "cohort filter needs a cohort id")}

  defp ensure(true, _, _), do: :ok

  defp ensure(false, msg, f),
    do: {:error, Error.new(:invalid_input, msg, %{scope: f.scope, op: f.op})}

  defp value(op, _, _) when op in ~w(is_set is_not_set), do: {:ok, nil}

  defp value(op, v, limits) when op in ~w(eq neq) do
    if scalar?(v, limits), do: {:ok, v}, else: bad("#{op} takes a string, number or boolean")
  end

  defp value(op, v, limits) when op in ~w(in nin) do
    if is_list(v) and v != [] and length(v) <= limits.max_list_values and
         Enum.all?(v, &scalar?(&1, limits)),
       do: {:ok, v},
       else: bad("#{op} takes a list of 1..#{limits.max_list_values} scalars")
  end

  defp value(op, v, limits) when op in ~w(contains not_contains) do
    if is_binary(v) and v != "" and byte_size(v) <= limits.max_value_bytes,
      do: {:ok, v},
      else: bad("#{op} takes a non-empty string")
  end

  defp value("regex", v, limits) do
    if is_binary(v) and v != "" and byte_size(v) <= limits.max_regex_bytes,
      do: {:ok, v},
      else: bad("regex takes a pattern of at most #{limits.max_regex_bytes} bytes")
  end

  defp value(op, v, _) when op in @numeric, do: number(v)

  defp value("between", [lo, hi], _) do
    with {:ok, a} <- number(lo),
         {:ok, b} <- number(hi),
         true <- a <= b do
      {:ok, [a, b]}
    else
      _ -> bad("between takes [low, high] numbers with low <= high")
    end
  end

  defp value("between", _, _), do: bad("between takes [low, high] numbers")

  defp value(op, v, _) when op in ~w(before after) do
    with true <- is_binary(v),
         {:ok, ms} <- instant_ms(v) do
      {:ok, ms}
    else
      _ -> bad("#{op} takes an ISO 8601 date or datetime")
    end
  end

  # a JSON integer past the Float64 range is a bignum; `v * 1.0` would raise
  @max_float 1.7_976_931_348_623_157e308

  defp scalar?(v, limits),
    do:
      (is_number(v) and abs(v) <= @max_float) or is_boolean(v) or
        (is_binary(v) and byte_size(v) <= limits.max_value_bytes)

  defp number(v) when is_number(v) and abs(v) <= @max_float, do: {:ok, v * 1.0}

  defp number(v) when is_binary(v) do
    case Float.parse(v) do
      {n, ""} -> {:ok, n}
      _ -> bad("expected a number")
    end
  end

  defp number(_), do: bad("expected a number")

  defp instant_ms(v) do
    case datetime_ms(v) do
      :error -> date_ms(v)
      ok -> ok
    end
  end

  defp datetime_ms(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      _ -> :error
    end
  end

  defp date_ms(v) do
    case Date.from_iso8601(v) do
      {:ok, d} -> {:ok, d |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix(:millisecond)}
      _ -> :error
    end
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  # ---- compilation ----

  @doc "The `event = …` predicate of a series event as a list; `$any` (every event, 15 §3.1) has none."
  @spec event_preds(String.t(), Params.t()) :: {[String.t()], Params.t()}
  def event_preds("$any", params), do: {[], params}

  def event_preds(event, params) do
    {e, params} = Params.bind(params, event, "String")
    {["event = #{e}"], params}
  end

  @doc "Predicate over `events` columns for one checked filter."
  @spec sql(struct, Ctx.t(), Params.t()) :: {String.t(), Params.t()}
  def sql(%{scope: "cohort"} = f, ctx, params) do
    {c, params} = Params.bind(params, f.value, "UUID")
    neg = if f.op == "nin", do: "NOT ", else: ""

    sub =
      "SELECT user_id FROM #{Ket.Analytics.dialect().final("#{ctx.database}.cohort_members")} " <>
        "WHERE env_id = {env:UUID} AND cohort_id = #{c} AND is_deleted = 0"

    {"#{ctx.canon_fn}(user_id) #{neg}IN (#{sub})", params}
  end

  def sql(%{scope: "user"} = f, ctx, params) do
    {op, neg} = positive(f.op)

    # `$os_name` / `$os_type`: any of the user's platforms (`user_platforms`), not a stored property
    {sub, params} =
      if f.prop in Platforms.props(),
        do: Platforms.filter_sql(ctx, params, f.prop),
        else: user_prop_sql(ctx, params, f.prop)

    {pred, params} = pos(op, {"sx", "1", Prop.numeric("sx")}, f.value, params)

    in_sql =
      "#{ctx.canon_fn}(user_id) #{if neg, do: "NOT ", else: ""}IN (SELECT u FROM (#{sub}) WHERE #{pred})"

    {in_sql, params}
  end

  def sql(%{scope: "group", group_type: t} = f, ctx, params) when is_binary(t) do
    {op, neg} = positive(f.op)
    i = Groups.index!(ctx, t)
    {sub, params} = Groups.prop_sql(ctx, params, i, f.prop)
    {pred, params} = pos(op, {"sx", "1", Prop.numeric("sx")}, f.value, params)

    {"group_#{i} #{if neg, do: "NOT ", else: ""}IN (SELECT g FROM (#{sub}) WHERE #{pred})",
     params}
  end

  def sql(f, _ctx, params) do
    {:ok, ref} = Prop.resolve(f.scope, f.prop)
    {op, neg} = positive(f.op)
    {pred, params} = pos(op, Prop.exprs(ref), f.value, params)
    {if(neg, do: "NOT (#{pred})", else: "(#{pred})"), params}
  end

  @doc """
  The value predicate of a checked filter over a caller's `{string, present, numeric}` expressions (the KetQL
  `{filters}` subqueries): `{sql, negated?, params}`, where `negated?` asks the caller to negate the membership.
  """
  @spec value_pred(struct, {String.t(), String.t(), String.t()}, Params.t()) ::
          {String.t(), boolean, Params.t()}
  def value_pred(f, exprs, params) do
    {op, neg} = positive(f.op)
    {pred, params} = pos(op, exprs, f.value, params)
    {pred, neg, params}
  end

  defp positive(op), do: if(p = @negated[op], do: {p, true}, else: {op, false})

  defp pos("is_set", {_, present, _}, _, params), do: {present, params}

  defp pos("eq", {_, _, nx}, v, params) when is_number(v) do
    {p, params} = Params.bind(params, v * 1.0, "Float64")
    {"ifNull(#{nx} = #{p}, 0)", params}
  end

  defp pos("eq", {sx, _, _}, v, params) do
    {p, params} = Params.bind(params, to_s(v), "String")
    {"#{sx} = #{p}", params}
  end

  defp pos("in", {sx, _, _}, vs, params) do
    {p, params} = Params.bind(params, Enum.map(vs, &to_s/1), "Array(String)")
    {"has(#{p}, #{sx})", params}
  end

  defp pos("contains", {sx, _, _}, v, params) do
    {p, params} = Params.bind(params, v, "String")
    {"positionCaseInsensitiveUTF8(#{sx}, #{p}) > 0", params}
  end

  defp pos("regex", {sx, _, _}, v, params) do
    {p, params} = Params.bind(params, v, "String")
    {"match(#{sx}, #{p})", params}
  end

  defp pos(op, {_, _, nx}, v, params) when op in @numeric do
    {p, params} = Params.bind(params, v, "Float64")
    cmp = %{"gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="}[op]
    {"ifNull(#{nx} #{cmp} #{p}, 0)", params}
  end

  defp pos("between", {_, _, nx}, [lo, hi], params) do
    {a, params} = Params.bind(params, lo, "Float64")
    {b, params} = Params.bind(params, hi, "Float64")
    {"ifNull(#{nx} >= #{a} AND #{nx} <= #{b}, 0)", params}
  end

  defp pos(op, {sx, _, _}, ms, params) when op in ~w(before after) do
    {p, params} = Params.bind(params, ms, "Int64")
    cmp = if op == "before", do: "<", else: ">="
    dt = "toUnixTimestamp64Milli(parseDateTime64BestEffortOrNull(#{sx}, 3, 'UTC'))"
    {"ifNull(#{dt} #{cmp} #{p}, 0)", params}
  end

  defp to_s(v) when is_binary(v), do: v
  defp to_s(v) when is_boolean(v), do: to_string(v)
  defp to_s(v) when is_integer(v), do: Integer.to_string(v)

  defp to_s(v) when is_float(v),
    do: if(v == Float.round(v), do: Integer.to_string(trunc(v)), else: Float.to_string(v))
end
