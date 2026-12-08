defmodule Ket.AdSpend.Goals do
  @moduledoc """
  Report goals (22 §10.4, R-41b): 1-10 per `ad_spend.report`, each a column pair (conversions, cost per
  conversion). A goal is `%{key, name, kind, revenue?, customer?, ...}`:

    * `event`: `event` with insight `filters`, counting `total` conversions or `unique` users (the first conversion
      per user in the range); its value is the numeric `value_property` (default `revenue` on the revenue goal) in
      `currency` or the currency in `currency_property`, converted with the env's FX table;
    * `saved`: one of the env's default goals by `key` (the ad spend settings);
    * `table`: rows of a SQL-exposed analytics table with `columns` (`timestamp` required; `user_id` or
      `distinct_id`; `utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `utm_term`, `value`, `currency`)
      and `where` (`[{column, op, value}]`, ops eq, neq, gt, gte, lt, lte, in, nin). Rows with a person are
      attributed through the person's touchpoints, rows without one through their own UTM columns.

  At most one goal has `revenue: true` (ROAS) and one `customer: true` (cost per customer, counted `unique`).

  As built (#423): an event goal's condition is a list of insight filters (Ket compiles those to every backend;
  KEX has no SQL compiler), and a table goal's `where` is structured comparisons, not free SQL, so a goal cannot
  reach outside its env. The `revenue` table as a value source is left to the revenue goal's own value column.
  """
  alias Ket.Analytics.Schema

  @max 10
  @key ~r/\A[a-z0-9_]{1,40}\z/
  @prop ~r/\A\$?[A-Za-z_][A-Za-z0-9_]{0,99}\z/
  @ident ~r/\A[a-z_][a-z0-9_]{0,62}\z/
  @currency ~r/\A[A-Z]{3}\z/
  @columns ~w(timestamp user_id distinct_id utm_source utm_medium utm_campaign utm_content utm_term value currency)
  @ops ~w(eq neq gt gte lt lte in nin)

  @doc "The most goals a report takes."
  def max, do: @max

  @doc "The column-map keys of a table goal."
  def columns, do: @columns

  @doc """
  Validates and normalizes a goal list (maps with string or atom keys). `opts`: `allow_saved` (default true),
  `min` (default 0). `{:ok, [goal]}` (atom keys) or `{:error, message}`.
  """
  @spec cast(term, keyword) :: {:ok, [map]} | {:error, String.t()}
  def cast(goals, opts \\ [])

  def cast(goals, opts) when is_list(goals) do
    min = Keyword.get(opts, :min, 0)

    with :ok <- check(length(goals) in min..@max, "#{min}..#{@max} goals"),
         {:ok, list} <- each(goals, Keyword.get(opts, :allow_saved, true)),
         :ok <- check(uniq?(list), "goal keys must be unique"),
         :ok <- check(Enum.count(list, & &1.revenue) <= 1, "at most one goal has revenue: true"),
         :ok <- check(Enum.count(list, & &1.customer) <= 1, "at most one goal has customer: true") do
      {:ok, list}
    end
  end

  def cast(_, _), do: {:error, "goals must be a list"}

  defp uniq?(list), do: length(Enum.uniq_by(list, & &1.key)) == length(list)

  defp each(goals, saved?) do
    goals
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {g, i}, {:ok, acc} ->
      case one(stringify(g), i, saved?) do
        {:ok, goal} -> {:cont, {:ok, acc ++ [goal]}}
        {:error, msg} -> {:halt, {:error, "goal #{i}: #{msg}"}}
      end
    end)
  end

  defp stringify(%_{} = s), do: s |> Map.from_struct() |> stringify()

  defp stringify(m) when is_map(m),
    do:
      Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp one(g, i, saved?) when is_map(g) do
    base = base(g, i)
    %{key: key, kind: kind} = base

    with :ok <- check(is_binary(key) and key =~ @key, "key is a-z, 0-9 and _ (at most 40)"),
         :ok <-
           check(
             is_binary(base.name) and String.length(base.name) in 1..100,
             "name is 1..100 characters"
           ),
         :ok <- check(kind in ~w(event saved table), "kind is event, saved or table"),
         :ok <- check(kind != "saved" or saved?, "a default goal cannot be a saved goal") do
      kind_fields(kind, g, base)
    end
  end

  defp one(_, _, _), do: {:error, "must be an object"}

  defp base(g, i) do
    name = g["name"] || g["event"] || g["key"] || g["table"]
    key = g["key"] || derive_key(name, i)

    %{
      key: key,
      name: name || key,
      kind: g["kind"] || if(g["table"], do: "table", else: "event"),
      revenue: g["revenue"] == true,
      customer: g["customer"] == true
    }
  end

  defp derive_key(nil, i), do: "goal_#{i}"

  defp derive_key(name, i) do
    k =
      name
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")
      |> String.slice(0, 40)

    if k == "", do: "goal_#{i}", else: k
  end

  defp kind_fields("saved", _g, base), do: {:ok, base}

  defp kind_fields("event", g, base) do
    value = g["value_property"] || if(base.revenue, do: "revenue")

    with :ok <-
           check(
             is_binary(g["event"]) and String.length(g["event"]) in 1..200,
             "event is required"
           ),
         :ok <- filters(g["filters"]),
         :ok <- check(g["count"] in [nil, "total", "unique"], "count is total or unique"),
         :ok <- prop(value, "value_property"),
         :ok <- prop(g["currency_property"], "currency_property"),
         :ok <- currency(g["currency"]) do
      {:ok,
       Map.merge(base, %{
         event: g["event"],
         filters: g["filters"] || [],
         count: count(g, base),
         value_property: value,
         currency_property: g["currency_property"],
         currency: g["currency"]
       })}
    end
  end

  defp kind_fields("table", g, base) do
    cols = g["columns"] || %{}
    where = g["where"] || []

    with :ok <-
           check(
             is_binary(g["table"]) and g["table"] =~ @ident,
             "table is an analytics table name"
           ),
         :ok <-
           check(is_map(cols) and is_binary(cols["timestamp"]), "columns.timestamp is required"),
         :ok <-
           check(
             Enum.all?(Map.keys(cols), &(&1 in @columns)),
             "columns are #{Enum.join(@columns, ", ")}"
           ),
         :ok <-
           check(
             Enum.all?(Map.values(cols), &(is_binary(&1) and &1 =~ @ident)),
             "columns name table columns"
           ),
         :ok <-
           check(
             is_nil(cols["user_id"]) or is_nil(cols["distinct_id"]),
             "map user_id or distinct_id, not both"
           ),
         :ok <- check(is_list(where) and length(where) <= 10, "where has at most 10 conditions"),
         :ok <- check(Enum.all?(where, &where?/1), "where conditions are {column, op, value}"),
         :ok <- currency(g["currency"]) do
      {:ok,
       Map.merge(base, %{
         table: g["table"],
         columns: cols,
         where: where,
         count: count(g, base),
         currency: g["currency"]
       })}
    end
  end

  defp count(_g, %{customer: true}), do: "unique"
  defp count(g, _), do: g["count"] || "total"

  defp where?(%{"column" => c, "op" => op} = w) when is_binary(c) do
    c =~ @ident and op in @ops and where_value?(op, w["value"])
  end

  defp where?(_), do: false

  defp where_value?(op, v) when op in ~w(in nin), do: is_list(v) and length(v) in 1..100
  defp where_value?(op, v) when op in ~w(gt gte lt lte), do: is_number(v)
  defp where_value?(_, v), do: is_binary(v) or is_number(v) or is_boolean(v)

  defp filters(nil), do: :ok

  defp filters(f),
    do:
      check(
        is_list(f) and length(f) <= 20 and Enum.all?(f, &is_map/1),
        "filters are insight filters (at most 20)"
      )

  defp prop(nil, _), do: :ok
  defp prop(p, name), do: check(is_binary(p) and p =~ @prop, "#{name} is not a property name")

  defp currency(nil), do: :ok

  defp currency(c),
    do: check(is_binary(c) and c =~ @currency, "currency is an ISO 4217 code such as USD")

  defp check(true, _), do: :ok
  defp check(_, msg), do: {:error, msg}

  @doc "A goal as stored in the settings (string keys, no empty fields)."
  def dump(goal),
    do:
      goal
      |> Map.reject(fn {k, v} -> is_nil(v) or (k in [:revenue, :customer] and v == false) end)
      |> stringify()

  @doc """
  Replaces `saved` goals with the env's default goal of that key (keeping the saved goal's own `name`, `revenue` and
  `customer` when given). `{:ok, goals}` or `{:error, message}`.
  """
  def resolve(goals, defaults) do
    by_key = Map.new(defaults, &{&1.key, &1})

    Enum.reduce_while(goals, {:ok, []}, fn
      %{kind: "saved", key: k} = g, {:ok, acc} ->
        case by_key[k] do
          nil ->
            {:halt, {:error, "no default goal #{inspect(k)} (ad_spend_settings goals)"}}

          d ->
            d = %{d | revenue: g.revenue or d.revenue, customer: g.customer or d.customer}
            {:cont, {:ok, acc ++ [d]}}
        end

      g, {:ok, acc} ->
        {:cont, {:ok, acc ++ [g]}}
    end)
  end

  @doc """
  Checks a table goal against the analytics schema: a SQL-exposed table with `env_id`, every mapped column present,
  the timestamp a DateTime and `user_id` a UUID. `:ok` or `{:error, message}`.
  """
  def check_table(%{kind: "table"} = g) do
    spec = Schema.table(g.table)
    cols = if spec, do: Map.new(spec.columns, &{&1.name, &1.type}), else: %{}

    with :ok <-
           check(
             spec != nil and spec.sql_exposed == true,
             "#{g.table} is not a SQL-exposed analytics table"
           ),
         :ok <- check(Map.has_key?(cols, "env_id"), "#{g.table} has no env_id column"),
         :ok <- known(g, cols),
         :ok <-
           check(
             String.starts_with?(cols[g.columns["timestamp"]], "DateTime"),
             "the timestamp column is not a DateTime"
           ) do
      check(
        is_nil(g.columns["user_id"]) or cols[g.columns["user_id"]] =~ "UUID",
        "the user_id column is not a UUID (map a distinct_id column instead)"
      )
    end
  end

  def check_table(_), do: :ok

  defp known(g, cols) do
    names = Map.values(g.columns) ++ Enum.map(g.where, & &1["column"])

    case Enum.find(names, &(not Map.has_key?(cols, &1))) do
      nil -> :ok
      c -> {:error, "#{g.table} has no column #{c}"}
    end
  end

  @doc "The compile form of `Ket.Query.AdSpend` for goal `idx` (filters already cast to `Ast.Filter`)."
  def compile(%{kind: "event"} = g, idx, filters),
    do: %{
      idx: idx,
      kind: :event,
      event: g.event,
      filters: filters,
      unique: g.count == "unique",
      value_property: g.value_property,
      currency_property: g.currency_property,
      currency: g.currency
    }

  def compile(%{kind: "table"} = g, idx, _filters) do
    c = g.columns

    %{
      idx: idx,
      kind: :table,
      table: g.table,
      ts: c["timestamp"],
      user: c["user_id"] || c["distinct_id"],
      user_kind: if(c["user_id"], do: :user_id, else: :distinct_id),
      utm: %{
        source: c["utm_source"],
        medium: c["utm_medium"],
        campaign: c["utm_campaign"],
        content: c["utm_content"],
        term: c["utm_term"]
      },
      value: c["value"] || nil,
      currency_column: c["currency"],
      currency: g.currency,
      where: Enum.map(g.where, &%{column: &1["column"], op: &1["op"], value: &1["value"]}),
      unique: g.count == "unique"
    }
  end
end
