defmodule Ket.AdSpend.Store do
  @moduledoc """
  The analytics side of ad spend (22 §23.1): the `ad_spend` table on ClickHouse, DuckDB and Doris through
  `Ket.Analytics`. A write gives all its rows one new `version` (replacing same-key rows, which reads see with
  `FINAL`), then deletes the source's older-version rows of what it replaces: the whole window of a sync
  (`{:window, from, to}`, so rows a platform no longer reports for a restated day go), the dates the rows hold
  (`:dates`, uploads and `replace_dates`), or nothing (`:add`). Rows are written before the old ones are deleted,
  so a read never sees a gap. `config :ket, Ket.AdSpend, conn: c` points reads and writes at a test connection.
  """
  alias Ket.AdSpend.Rows
  alias Ket.Error

  @table "ad_spend"
  @columns ~w(env_id source_id date campaign_id ad_group_id ad_id platform account_id campaign_name ad_group_name
    utm_source utm_medium utm_campaign utm_content utm_term currency spend_micros spend_reporting_micros
    impressions clicks platform_conversions platform_conversion_value_micros
    platform_conversion_value_reporting_micros imported_at version)
  @types [
    "UUID",
    "UUID",
    "Date",
    "String",
    "String",
    "String",
    "LowCardinality(String)",
    "String",
    "String",
    "String",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "String",
    "String",
    "String",
    "LowCardinality(String)",
    "Int64",
    "Int64",
    "UInt64",
    "UInt64",
    "Float64",
    "Int64",
    "Int64",
    "DateTime64(3, 'UTC')",
    "UInt64"
  ]
  @fields ~w(campaign_id ad_group_id ad_id platform account_id campaign_name ad_group_name utm_source utm_medium
    utm_campaign utm_content utm_term currency spend_micros spend_reporting_micros impressions clicks
    platform_conversions platform_conversion_value_micros platform_conversion_value_reporting_micros)a

  @doc "The table name."
  def table, do: @table

  @doc """
  Writes `rows` (`Ket.AdSpend.Rows` shape) of source `source_id` in `env_id`; `replace` is `{:window, from, to}`,
  `:dates` or `:add`. `{:ok, written}` or `{:error, %Ket.Error{}}`.
  """
  @spec write(String.t(), String.t(), [Rows.row()], term()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def write(env_id, source_id, rows, replace) do
    version = System.os_time(:microsecond)
    now = DateTime.utc_now()
    env = bin(env_id, "env")
    src = bin(source_id, "ads")

    data =
      for r <- rows,
          do: [env, src, r.date] ++ Enum.map(@fields, &Map.fetch!(r, &1)) ++ [now, version]

    with :ok <- insert(data) |> undo_partial(env_id, source_id, version),
         :ok <- replace(env_id, source_id, rows, replace, version),
         do: {:ok, length(rows)}
  end

  # a failed chunk leaves earlier chunks of this version written: remove them so nothing of the run stays
  defp undo_partial(:ok, _env_id, _source_id, _version), do: :ok

  defp undo_partial(error, env_id, source_id, version) do
    _ =
      Ket.Analytics.delete(
        @table,
        {"env_id = {env:UUID} AND source_id = {src:UUID} AND version = {v:UInt64}",
         %{"env" => uuid(env_id, "env"), "src" => uuid(source_id, "ads"), "v" => version}},
        conn: conn(:write)
      )

    error
  end

  defp insert([]), do: :ok

  defp insert(data) do
    data
    |> Enum.chunk_every(10_000)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      case Ket.Analytics.insert(@table, chunk,
             columns: @columns,
             types: @types,
             conn: conn(:write)
           ) do
        :ok -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, Error.ch_unavailable(__MODULE__, e)}}
      end
    end)
  end

  defp replace(_env, _src, _rows, :add, _version), do: :ok
  defp replace(_env, _src, [], :dates, _version), do: :ok

  defp replace(env_id, source_id, rows, :dates, version) do
    ranges = rows |> Enum.map(& &1.date) |> Enum.uniq() |> Enum.sort(Date) |> ranges()

    {cond, params} =
      ranges
      |> Enum.with_index()
      |> Enum.reduce({[], %{}}, fn {{f, t}, i}, {c, p} ->
        {["(date >= {f#{i}:Date} AND date <= {t#{i}:Date})" | c],
         Map.merge(p, %{"f#{i}" => f, "t#{i}" => t})}
      end)

    delete_older(env_id, source_id, "(" <> Enum.join(cond, " OR ") <> ")", params, version)
  end

  defp replace(env_id, source_id, _rows, {:window, from, to}, version),
    do:
      delete_older(
        env_id,
        source_id,
        "date >= {from:Date} AND date <= {to:Date}",
        %{"from" => from, "to" => to},
        version
      )

  defp delete_older(env_id, source_id, cond, params, version) do
    where =
      "env_id = {env:UUID} AND source_id = {src:UUID} AND version < {v:UInt64} AND " <> cond

    params =
      Map.merge(params, %{
        "env" => uuid(env_id, "env"),
        "src" => uuid(source_id, "ads"),
        "v" => version
      })

    case Ket.Analytics.delete(@table, {where, params}, conn: conn(:write)) do
      :ok -> :ok
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  # contiguous runs of sorted dates
  defp ranges([d | rest]) do
    rest
    |> Enum.reduce([{d, d}], fn x, [{f, t} | acc] ->
      if Date.diff(x, t) == 1, do: [{f, x} | acc], else: [{x, x}, {f, t} | acc]
    end)
    |> Enum.reverse()
  end

  @doc "Deletes the rows of `source_id` from `from` to `to` (inclusive)."
  @spec delete_range(String.t(), String.t(), Date.t(), Date.t()) :: :ok | {:error, Error.t()}
  def delete_range(env_id, source_id, from, to) do
    where =
      "env_id = {env:UUID} AND source_id = {src:UUID} AND date >= {from:Date} AND date <= {to:Date}"

    params = %{
      "env" => uuid(env_id, "env"),
      "src" => uuid(source_id, "ads"),
      "from" => from,
      "to" => to
    }

    case Ket.Analytics.delete(@table, {where, params}, conn: conn(:write)) do
      :ok -> :ok
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  @doc "Every current row of a source (for the FX recompute): `Ket.AdSpend.Rows` shape."
  @spec rows(String.t(), String.t()) :: {:ok, [Rows.row()]} | {:error, Error.t()}
  def rows(env_id, source_id) do
    cols = Enum.map_join(@fields, ", ", &Atom.to_string/1)

    sql =
      "SELECT date, #{cols} FROM #{final()} WHERE env_id = {env:UUID} AND source_id = {src:UUID} " <>
        "ORDER BY date, campaign_id, ad_group_id, ad_id"

    params = %{"env" => uuid(env_id, "env"), "src" => uuid(source_id, "ads")}

    with {:ok, %{rows: rows}} <- query({sql, params}) do
      {:ok,
       for [date | vals] <- rows do
         @fields |> Enum.zip(vals) |> Map.new() |> Map.put(:date, to_date(date)) |> numbers()
       end}
    end
  end

  # backends return sums and LARGEINT columns as floats or decimals in places: integers again, conversions float
  defp numbers(r) do
    Map.new(r, fn
      {:platform_conversions, v} -> {:platform_conversions, num(v) * 1.0}
      {k, v} when is_number(v) or is_struct(v, Decimal) -> {k, trunc(num(v))}
      kv -> kv
    end)
  end

  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(v) when is_binary(v), do: v |> Float.parse() |> elem(0)
  defp num(v), do: v

  @dims %{
    "platform" => {["platform"], ["platform"]},
    "source" => {["toString(source_id) AS source_id"], ["source_id"]},
    "campaign" => {["campaign_id", "max(campaign_name) AS campaign_name"], ["campaign_id"]},
    "ad_group" => {["ad_group_id", "max(ad_group_name) AS ad_group_name"], ["ad_group_id"]},
    "ad" => {["ad_id"], ["ad_id"]},
    "date" => {["date"], ["date"]}
  }

  @doc "The group-by dimensions `query/2` takes."
  def dims, do: ~w(platform source campaign ad_group ad date)

  @doc """
  Spend aggregates of `env_id` from `from` to `to` by `group_by` (`dims/0`), optionally only `sources` (ids):
  `{:ok, [map]}` with spend and conversion value in the reporting currency (major units and micros), impressions,
  clicks and platform conversions. At most 10 000 groups.
  """
  @spec query(String.t(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def query(env_id, q) do
    group = Enum.filter(dims(), &(&1 in (q[:group_by] || [])))

    {sel, keys} =
      Enum.reduce(group, {[], []}, fn d, {s, k} ->
        {s ++ elem(@dims[d], 0), k ++ elem(@dims[d], 1)}
      end)

    sources = q[:sources] || []

    src =
      if sources == [],
        do: "",
        else:
          " AND (" <>
            Enum.map_join(Enum.with_index(sources), " OR ", fn {_, i} ->
              "source_id = {s#{i}:UUID}"
            end) <> ")"

    metrics = [
      "sum(spend_reporting_micros) AS spend_reporting_micros",
      "sum(impressions) AS impressions",
      "sum(clicks) AS clicks",
      "sum(platform_conversions) AS platform_conversions",
      "sum(platform_conversion_value_reporting_micros) AS platform_conversion_value_reporting_micros"
    ]

    by =
      if keys == [],
        do: "",
        else: " GROUP BY #{Enum.join(keys, ", ")} ORDER BY #{Enum.join(keys, ", ")}"

    sql =
      "SELECT #{Enum.join(sel ++ metrics, ", ")} FROM #{final()} WHERE env_id = {env:UUID} " <>
        "AND date >= {from:Date} AND date <= {to:Date}" <> src <> by <> " LIMIT 10000"

    params =
      sources
      |> Enum.with_index()
      |> Map.new(fn {s, i} -> {"s#{i}", uuid(s, "ads")} end)
      |> Map.merge(%{"env" => uuid(env_id, "env"), "from" => q.from, "to" => q.to})

    with {:ok, %{columns: cols, rows: rows}} <- query({sql, params}) do
      {:ok, Enum.map(rows, &render(Enum.zip(cols, &1)))}
    end
  end

  defp render(pairs) do
    m = Map.new(pairs, fn {c, v} -> {c, value(c, v)} end)

    Map.merge(m, %{
      "spend" => m["spend_reporting_micros"] / 1_000_000,
      "platform_conversion_value" => m["platform_conversion_value_reporting_micros"] / 1_000_000
    })
  end

  defp value("date", v), do: v |> to_date() |> Date.to_iso8601()
  defp value("source_id", v), do: Ket.ID.encode("ads", Ecto.UUID.dump!(to_string(v)))
  defp value("platform_conversions", v), do: num(v) * 1.0
  defp value(_c, v) when is_number(v) or is_struct(v, Decimal), do: trunc(num(v))
  defp value(_c, v), do: v

  defp to_date(%Date{} = d), do: d
  defp to_date(%NaiveDateTime{} = d), do: NaiveDateTime.to_date(d)
  defp to_date(%DateTime{} = d), do: DateTime.to_date(d)
  defp to_date(s) when is_binary(s), do: s |> String.slice(0, 10) |> Date.from_iso8601!()

  defp query(stmt) do
    case Ket.Analytics.query(stmt, conn: conn(:read)) do
      {:ok, res} -> {:ok, res}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp final, do: Ket.Analytics.dialect().final(@table)

  defp conn(default), do: Application.get_env(:ket, Ket.AdSpend, [])[:conn] || default

  defp bin(id, prefix) do
    {:ok, b} = Ket.ID.decode(id, prefix)
    b
  end

  defp uuid(id, prefix), do: id |> bin(prefix) |> Ecto.UUID.cast!()
end
