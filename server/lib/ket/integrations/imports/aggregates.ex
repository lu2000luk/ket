defmodule Ket.Integrations.Imports.Aggregates do
  @moduledoc """
  The table `imported_aggregates` (12 §9.3): counts and averages another tool keeps, per metric, bucket and
  dimensions, on ClickHouse, DuckDB and Doris through `Ket.Analytics`. No row names a user.

    * A row's key is (env, install, metric, `dims`, bucket start); `dims` is JSON with sorted keys, so writing the same
      bucket again replaces its value (`version` = the write's time).
    * `query/4` reads whole buckets and returns, per metric and group, the value over the range and optionally per
      interval. How values add up is fixed per metric (`metrics/0`): counts are summed, averages averaged over
      buckets, ratios are one sum over another. Buckets are UTC, as the tools keep them.

  A row is `%{metric, at, seconds, dims, value}`. `write/2` takes the web metrics of tools without raw events (Plausible,
  Matomo without its Visits Log), written the same way by every source, so `Ket.Insights` reads them all alike:

    * `visitors`, `visits`, `pageviews`, `bounces`, `duration_s` (the summed visit length) and `events` (goals), per
      hour: `at` is the UTC instant of the hour;
    * the same with `_day` (`visitors_day`, ...) per day of the site's own calendar: `at` is that date at 00:00 UTC.
      Hours and days need their own names: `bucket_seconds` is not part of the table's key.

  `dims` has at most one dimension: `page`, `hostname`, `goal`, `entry_page`, `exit_page`, `source`, `channel`,
  `utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `utm_term`, `device`, `browser`, `os`, `country`
  (ISO 3166-1 alpha-2), `region`, `city` (both with `within`: the country), empty for the totals. A rate is stored as
  its parts (`bounces`, `duration_s`), so any range adds up.

  shortcut: a value a source stops reporting for a re-read bucket stays (numbers of a past hour only grow); delete
  the window's older versions as `Ket.AdSpend.Store` does if a source starts to take values back.

  `config :ket, #{inspect(__MODULE__)}, conn: c, database: db` points reads and writes at a test connection.
  """
  alias Ket.Error
  alias Ket.Integrations.Imports

  @table "imported_aggregates"
  @columns ~w(env_id integration_id source metric bucket_start bucket_seconds dims value version)
  @types [
    "UUID",
    "String",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "DateTime64(3, 'UTC')",
    "UInt32",
    "String",
    "Float64",
    "UInt64"
  ]
  @max_rows 50_000

  # metric => {how values add up, unit, what it is}
  @stored %{
    "cap.challenges" => {:sum, "count", "Cap challenges attempted (solved and failed)"},
    "cap.verified" => {:sum, "count", "Cap challenges solved"},
    "cap.failed" => {:sum, "count", "Cap challenges failed"},
    "cap.rate_limited" => {:sum, "count", "requests Cap rate-limited"},
    "cap.country" => {:sum, "count", "Cap challenges per country"},
    "cap.avg_latency" => {:avg, "ms", "average time to solve a Cap challenge"},
    "uptime.up" => {:avg, "ratio", "share of Uptime Kuma checks that were up"},
    "uptime.ping" => {:avg, "ms", "average Uptime Kuma response time"}
  }
  @ratios %{
    "cap.solve_rate" => {"cap.verified", "cap.challenges", "share of Cap challenges solved"},
    "cap.failed_ratio" => {"cap.failed", "cap.challenges", "share of Cap challenges failed"}
  }
  @metrics Enum.sort(Map.keys(@stored) ++ Map.keys(@ratios))
  @dims ~w(site_key country monitor)
  @groups ["integration" | @dims]
  @intervals ~w(hour day week month)

  @doc "Every metric `query/4` answers, sorted."
  @spec metrics() :: [String.t()]
  def metrics, do: @metrics

  @doc "The unit of `metric`: `count`, `ratio` or `ms`."
  @spec unit(String.t()) :: String.t()
  def unit(m) when is_map_key(@ratios, m), do: "ratio"
  def unit(m), do: elem(@stored[m], 1)

  @doc "One line per metric: `key (unit): what it is`."
  @spec describe() :: String.t()
  def describe do
    Enum.map_join(@metrics, "; ", fn m ->
      text = if r = @ratios[m], do: elem(r, 2), else: elem(@stored[m], 2)
      "#{m} (#{unit(m)}): #{text}"
    end)
  end

  @doc "The dimensions rows are grouped and filtered by."
  @spec groups() :: [String.t()]
  def groups, do: @groups

  @doc "The interval names of `query/4`."
  @spec intervals() :: [String.t()]
  def intervals, do: @intervals

  @type row :: %{
          metric: String.t(),
          at: DateTime.t(),
          seconds: pos_integer(),
          dims: %{optional(String.t()) => String.t()},
          value: number()
        }

  # --- writing ------------------------------------------------------------------------------------------------------

  @doc "Writes `rows` into the environment of `inst`; values of the same metric, bucket and dims are added up first."
  @spec write(Ket.Integrations.Kind.install(), [row()]) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def write(inst, rows) do
    rows =
      rows
      |> Enum.group_by(&{&1.metric, &1.at, &1.seconds, &1.dims}, & &1.value)
      |> Enum.map(fn {{metric, at, seconds, dims}, values} ->
        %{metric: metric, at: at, seconds: seconds, dims: dims, value: Enum.sum(values)}
      end)

    with {:ok, env_id} <- Imports.env_id(inst),
         :ok <- write(inst, env_id, rows),
         do: {:ok, length(rows)}
  end

  @doc """
  Writes `rows` (`%{metric, at: DateTime, seconds, dims, value}`) of `inst` into `env_id`. With `replace: {from, to}`
  the install's older rows of the same metrics and dimensions that start in the half-open range go afterwards (hourly
  buckets that daily ones take the place of). `:ok` or `{:error, message}`.
  """
  @spec write(Ket.Integrations.Kind.install(), String.t(), [map()], keyword()) ::
          :ok | {:error, String.t()}
  def write(inst, env_id, rows, opts \\ [])
  def write(_inst, _env_id, [], _opts), do: :ok

  def write(inst, env_id, rows, opts) do
    version = System.os_time(:microsecond)
    {:ok, env} = Ket.ID.decode(env_id, "env")

    data =
      for r <- rows,
          do: [
            env,
            inst.id,
            "import:" <> inst.kind,
            r.metric,
            r.at,
            r.seconds,
            dims(r.dims),
            r.value * 1.0,
            version
          ]

    with :ok <- insert(data),
         do: replace(inst, uuid(env_id), rows, opts[:replace], version)
  end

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
        {:error, e} -> {:halt, failed(e)}
      end
    end)
  end

  defp replace(_inst, _env, _rows, nil, _version), do: :ok

  defp replace(inst, env, rows, {from, to}, version) do
    where =
      "env_id = {env:UUID} AND integration_id = {int:String} AND metric IN {metrics:Array(String)} " <>
        "AND dims IN {dims:Array(String)} AND version < {v:UInt64} " <>
        "AND bucket_start >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') " <>
        "AND bucket_start < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"

    params = %{
      "env" => env,
      "int" => inst.id,
      "metrics" => rows |> Enum.map(& &1.metric) |> Enum.uniq(),
      "dims" => rows |> Enum.map(&dims(&1.dims)) |> Enum.uniq(),
      # a ClickHouse mutation cannot read back a DateTime64 parameter
      "from" => DateTime.to_unix(from, :millisecond),
      "to" => DateTime.to_unix(to, :millisecond),
      "v" => version
    }

    case Ket.Analytics.delete(@table, {where, params}, conn: conn(:write)) do
      :ok -> :ok
      {:error, e} -> failed(e)
    end
  end

  defp failed(e), do: {:error, Error.ch_unavailable(__MODULE__, e).message}

  # sorted keys: the same dimensions are always the same text
  defp dims(d), do: d |> Enum.sort() |> Jason.OrderedObject.new() |> Jason.encode!()

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc """
  The values of `metrics` in `env_id` for the buckets that touch `[from, to)` (the bucket `from` falls in counts
  whole). `opts`: `interval` (points per `hour`, `day`, `week` or `month`; none by default), `group_by` (of
  `groups/0`), `filters` (`%{group => value or [values]}`; `integration` takes install ids).

  `{:ok, [%{metric, labels, value, points: [{ms, value}]}]}`, the largest groups first; a ratio or average without
  data has no entry. `invalid_input` past #{@max_rows} stored points.
  """
  @spec query(String.t(), [String.t()], {DateTime.t(), DateTime.t()}, keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def query(env_id, metrics, range, opts \\ []) do
    db = config(:database) || Ket.Analytics.database()
    %{sql: sql, params: params} = statement({uuid(env_id), db}, metrics, range, opts)

    case Ket.Analytics.query({sql, params}, conn: conn(:read)) do
      {:ok, %{rows: rows}} when length(rows) > @max_rows ->
        {:error,
         Error.new(
           :invalid_input,
           "more than #{@max_rows} points: shorten the range, use a larger interval or drop a group_by"
         )}

      {:ok, %{rows: rows}} ->
        {:ok, series(rows, metrics, opts[:group_by] || [])}

      {:error, e} ->
        {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  @doc "The statement of `query/4`: one row per stored metric, bucket and group with its sum and row count."
  @spec statement({String.t(), String.t()}, [String.t()], {DateTime.t(), DateTime.t()}, keyword()) ::
          %{sql: String.t(), params: map(), settings: list()}
  def statement({env, db}, metrics, {from, to}, opts) do
    d = Ket.Analytics.dialect()
    stored = metrics |> Enum.flat_map(&parts/1) |> Enum.uniq()
    interval = opts[:interval]
    t = if interval, do: d.time_ms(d.time_bucket(interval, "bucket_start")), else: "0"
    groups = for {g, i} <- Enum.with_index(opts[:group_by] || []), do: {"g#{i}", column(d, g)}

    {conds, params} =
      (opts[:filters] || %{})
      |> Enum.sort()
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{g, v}, i}, acc ->
        {"#{column(d, g)} IN {f#{i}:Array(String)}", Map.put(acc, "f#{i}", List.wrap(v))}
      end)

    names = Enum.map(groups, &elem(&1, 0))

    # the bucket `from` falls in counts whole: "the last hour" at 14:20 is 13:00 to now, not an empty range
    hour = %{from | minute: 0, second: 0, microsecond: {0, 3}}

    sql = """
    SELECT metric, #{Enum.join(["#{t} AS t" | Enum.map(groups, fn {a, c} -> "#{c} AS #{a}" end)], ", ")},
      sum(value) AS total, count(*) AS n
    FROM #{d.final("#{db}.#{@table}")}
    WHERE #{Enum.join(["env_id = {env:UUID}", "metric IN {metrics:Array(String)}", "(bucket_start >= {hour:DateTime64(3)} OR (bucket_seconds >= 86400 AND bucket_start >= {day:DateTime64(3)}))", "bucket_start < {to:DateTime64(3)}" | conds], " AND ")}
    GROUP BY #{Enum.join(["metric", "t" | names], ", ")}
    ORDER BY #{Enum.join(["metric", "t" | names], ", ")}
    LIMIT #{@max_rows + 1}
    """

    %{
      sql: sql,
      settings: [],
      params:
        Map.merge(params, %{
          "env" => env,
          "metrics" => stored,
          "hour" => hour,
          "day" => %{hour | hour: 0},
          "to" => to,
          "tz" => "UTC"
        })
    }
  end

  defp parts(m) when is_map_key(@ratios, m), do: @ratios[m] |> Tuple.to_list() |> Enum.take(2)
  defp parts(m), do: [m]

  defp column(_d, "integration"), do: "integration_id"
  defp column(d, g) when g in @dims, do: d.json_text("dims", [g])

  # [metric, t, g0.., sum, n] rows as one entry per asked metric and group
  defp series(rows, metrics, group_by) do
    cells =
      Map.new(rows, fn [metric, t | rest] ->
        {gs, [total, n]} = Enum.split(rest, length(group_by))
        {{metric, Enum.map(gs, &(&1 || "")), ms(t)}, {num(total), num(n)}}
      end)

    keys = cells |> Map.keys() |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))

    for m <- metrics,
        {gs, ts} <- keys,
        ts = ts |> Enum.uniq() |> Enum.sort(),
        value = value(m, Enum.map(ts, &cell(cells, m, gs, &1))),
        value != nil do
      %{
        metric: m,
        labels: group_by |> Enum.zip(gs) |> Map.new(),
        value: value,
        points: for(t <- ts, v = value(m, [cell(cells, m, gs, t)]), v != nil, do: {t, v})
      }
    end
    |> Enum.sort_by(&{Enum.find_index(metrics, fn m -> m == &1.metric end), -&1.value, &1.labels})
  end

  # what `m` needs of one bucket: {numerator, denominator}, or nil without data
  defp cell(cells, m, gs, t) do
    case @ratios[m] do
      {a, b, _} ->
        {total, _} = Map.get(cells, {b, gs, t}, {0.0, 0})
        {part, _} = Map.get(cells, {a, gs, t}, {0.0, 0})
        if total > 0, do: {part, total}

      nil ->
        cells[{m, gs, t}]
    end
  end

  defp value(m, cells) do
    case Enum.reject(cells, &is_nil/1) do
      [] -> nil
      cs -> fold(m, Enum.sum(Enum.map(cs, &elem(&1, 0))), Enum.sum(Enum.map(cs, &elem(&1, 1))))
    end
  end

  defp fold(m, sum, n) do
    if is_map_key(@ratios, m) or elem(@stored[m], 0) == :avg, do: sum / n, else: sum * 1.0
  end

  defp ms(t), do: trunc(num(t))

  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(v) when is_binary(v), do: v |> Float.parse() |> elem(0)
  defp num(v), do: v

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    {:ok, uuid} = Ecto.UUID.load(bin)
    uuid
  end

  defp conn(default), do: config(:conn) || default
  defp config(key), do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key)
end
