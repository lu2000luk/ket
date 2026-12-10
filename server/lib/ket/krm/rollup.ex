defmodule Ket.Krm.Rollup do
  @moduledoc """
  KRM rollups (26 §12.2, #552), queue `rollups`: `krm_samples` → `krm_rollups` at res 60 → 3600 → 86400 s.

  The cron job (every minute) re-rolls the last 10 closed minutes from raw points; every 5 minutes (minute ≡ 1) the
  previous and the current hour from the 1 m rows; every hour (minute 3) the previous and the current day from the
  1 h rows. An open bucket is rolled again until it closes, each write with a newer `version`. Points older than
  10 minutes at ingest queue a re-roll job (`dirty/4`: env, monitor and range) that rolls that range at every level.

  The aggregation runs here, not in SQL, so every backend stores the same numbers: rows are read in key order in
  pages (keyset on the sort key) and grouped per series and bucket. A bucket holds min, max, sum (Σ value × count;
  for a counter the increase, resets counted from zero, including the step from the previous bucket's last point),
  count, first, last, p95 and the `hist` sketch (`Ket.Krm.Sketch`). 1 m p95 is the exact nearest rank of the raw
  values; when the agent sent aggregated windows it is their largest p95 (`approx = 1`). An aggregated window adds
  its avg × (n − k) and p95 × k (k = 5 % of n) to the sketch. Coarser p95s come from the merged sketch (≤ 2 %
  relative error). Rollups keep each level's retention from the monitor's config.

  `opts` of `run/2` and `reroll/5`: `:conn` (default `:write` for inserts, `:read` for reads), `:database`, `:levels`
  (the cron's levels by default).
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 3,
    unique: [period: 120, fields: [:worker, :args], states: [:available, :scheduled]]

  alias Ket.Analytics.Schema
  alias Ket.Error
  alias Ket.Krm.{Ingest, Monitor, Retention, Sketch}
  alias Ket.Otel.Read

  @page 50_000
  @raw_window 10 * 60_000
  @levels [60, 3600, 86_400]
  @source %{60 => 0, 3600 => 60, 86_400 => 3600}
  @reroll_delay_s 30
  @columns ~w(env_id monitor_id res metric series_hash ts labels kind v_min v_max v_sum v_count v_first v_last v_p95
              approx hist hist_offset retention_h version)

  @doc "The `Oban.Cron` entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @doc "The resolutions rolled up (seconds)."
  def levels, do: @levels

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env, "monitor_id" => m, "from" => from, "to" => to}}),
    do: result(reroll(env, m, from, to))

  def perform(%Oban.Job{}), do: result(run(System.os_time(:millisecond)))

  defp result({:ok, _}), do: :ok
  defp result({:error, %Error{} = e}), do: {:error, e.message}

  @doc """
  The cron's work at `now` (ms): `{:ok, rows_written}`. `opts[:levels]` (default: by the minute, see the
  moduledoc) picks the levels.
  """
  @spec run(integer(), keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def run(now, opts \\ []) do
    minute = floor_to(now, 60_000)
    levels = Keyword.get_lazy(opts, :levels, fn -> due(minute) end)

    windows = %{
      60 => {minute - @raw_window, minute},
      3600 => {floor_to(minute, 3_600_000) - 3_600_000, minute},
      86_400 => {floor_to(minute, 86_400_000) - 86_400_000, minute}
    }

    stages(for(res <- @levels, res in levels, do: {res, windows[res]}), nil, opts)
  end

  defp due(minute) do
    m = div(minute, 60_000)

    [60] ++
      if(rem(m, 5) == 1, do: [3600], else: []) ++
      if(rem(m, 60) == 3, do: [86_400], else: [])
  end

  @doc """
  Re-rolls `[from, to]` (ms) of one monitor at every level (late data): `{:ok, rows_written}`.
  """
  @spec reroll(String.t(), String.t(), integer(), integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def reroll(env_id, monitor_id, from, to, opts \\ []) do
    with {:ok, env} <- Ket.ID.decode(env_id, "env"),
         {:ok, mon} <- Ket.ID.decode(monitor_id, "krm") do
      stages =
        for res <- @levels do
          ms = res * 1000
          {res, {floor_to(from, ms), floor_to(to, ms) + ms}}
        end

      stages(stages, {Ecto.UUID.load!(env), Ecto.UUID.load!(mon)}, opts)
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment or monitor id")}
    end
  end

  @doc """
  Queues a re-roll of `[from, to]` (ms) for a monitor, about 30 s later (late points, 26 §12.2). Never fails the
  caller.
  """
  @spec dirty(String.t(), String.t(), integer(), integer()) :: :ok
  def dirty(env_id, monitor_id, from, to) do
    %{"env_id" => env_id, "monitor_id" => monitor_id, "from" => from, "to" => to}
    |> new(schedule_in: @reroll_delay_s)
    |> Oban.insert()

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp stages(stages, filter, opts) do
    with {:ok, db} <- Read.database(opts) do
      ctx = %{
        db: db,
        filter: filter,
        opts: opts,
        version: System.os_time(:microsecond),
        configs: %{}
      }

      Enum.reduce_while(stages, {:ok, 0}, &stage(&1, &2, ctx))
    end
  end

  ## one level

  # source rows of [from - res, to) (the previous bucket feeds a counter's increase), buckets of [from, to)
  defp stage({res, {from, to}}, {:ok, n}, ctx) do
    st = %{res: res, ms: res * 1000, from: from, to: to, ctx: ctx, carry: [], written: 0}

    case page(st, nil) do
      {:ok, k} -> {:cont, {:ok, n + k}}
      e -> {:halt, e}
    end
  end

  defp page(st, cursor) do
    stmt = statement(@source[st.res], {st.from - st.ms, st.to}, st.ctx, cursor)

    # the last series may go on in the next page: kept for it
    with {:ok, rows} <- Read.run(st.ctx.opts, stmt),
         rows = Enum.map(rows, &row(@source[st.res], &1)),
         last? = length(rows) < @page,
         {done, carry} = split_last(st.carry ++ rows, last?),
         {:ok, n, configs} <- write(done, st) do
      st = %{st | carry: carry, written: st.written + n, ctx: %{st.ctx | configs: configs}}
      if last?, do: {:ok, st.written}, else: page(st, cursor(List.last(rows)))
    end
  end

  defp split_last(rows, true), do: {rows, []}
  defp split_last([], false), do: {[], []}

  defp split_last(rows, false) do
    last = series_key(List.last(rows))
    Enum.split_while(rows, &(series_key(&1) != last))
  end

  defp series_key(r), do: {r.env, r.monitor, r.metric, r.hash}

  defp cursor(r),
    do: %{
      "c_env" => r.env,
      "c_mon" => r.monitor,
      "c_metric" => r.metric,
      "c_hash" => r.hash,
      "c_ts" => r.ts
    }

  @doc false
  # the page statement of a source (`0` raw samples, else the rollups of that res); public for the goldens
  def statement(src, {from, to}, ctx, cursor) do
    d = Ket.Analytics.dialect()

    {table, cols, conds} =
      case src do
        0 ->
          {"krm_samples", "value, v_min, v_max, v_p95, v_count", []}

        _ ->
          {"krm_rollups",
           "v_min, v_max, v_sum, v_count, v_first, v_last, v_p95, approx, toJSONString(hist), hist_offset",
           ["res = {src:UInt32}"]}
      end

    {conds, params} =
      case ctx.filter do
        nil ->
          {conds, %{}}

        {env, mon} ->
          {["env_id = {env:UUID}", "monitor_id = {mon:UUID}" | conds],
           %{"env" => env, "mon" => mon}}
      end

    {conds, params} =
      case cursor do
        nil ->
          {conds, params}

        c ->
          seek =
            d.tuple_gt(
              ["env_id", "monitor_id", "metric", "series_hash", "ts"],
              [
                "{c_env:UUID}",
                "{c_mon:UUID}",
                "{c_metric:String}",
                "{c_hash:UInt64}",
                "fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC')"
              ]
            )

          {[seek | conds], Map.merge(params, c)}
      end

    sql = """
    SELECT toString(env_id), toString(monitor_id), metric, toString(series_hash), toUnixTimestamp64Milli(ts),
           toJSONString(labels), kind, #{cols}
    FROM #{d.final("#{ctx.db}.#{table}")}
    WHERE #{Enum.join(["ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')", "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | conds], " AND ")}
    ORDER BY env_id, monitor_id, metric, series_hash, ts
    LIMIT #{@page}
    """

    %{
      sql: sql,
      params: Map.merge(params, %{"from" => from, "to" => to, "src" => src}),
      settings: []
    }
  end

  defp row(0, [env, mon, metric, hash, ts, labels, kind, value, mn, mx, p95, count]) do
    v = num(value)

    %{
      env: env,
      monitor: mon,
      metric: metric,
      hash: int(hash),
      ts: int(ts),
      labels: labels,
      kind: kind,
      value: v,
      min: num(mn) || v,
      max: num(mx) || v,
      p95: num(p95),
      count: max(int(count) || 1, 1)
    }
  end

  defp row(_src, [
         env,
         mon,
         metric,
         hash,
         ts,
         labels,
         kind,
         mn,
         mx,
         sum,
         count,
         first,
         last,
         p95,
         approx,
         hist,
         off
       ]) do
    %{
      env: env,
      monitor: mon,
      metric: metric,
      hash: int(hash),
      ts: int(ts),
      labels: labels,
      kind: kind,
      min: num(mn),
      max: num(mx),
      sum: num(sum),
      count: int(count),
      first: num(first),
      last: num(last),
      p95: num(p95),
      approx: int(approx),
      hist: {int(off), ints(hist)}
    }
  end

  @doc false
  # analytics values as the backends return them (64-bit integers may come back as text)
  def ints(l) when is_list(l), do: Enum.map(l, &int/1)

  def ints(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, l} when is_list(l) -> Enum.map(l, &int/1)
      _ -> []
    end
  end

  def ints(_), do: []

  @doc false
  def int(n) when is_integer(n), do: n
  def int(f) when is_float(f), do: trunc(f)

  def int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
    end
  end

  def int(_), do: nil

  @doc false
  def num(n) when is_number(n), do: n * 1.0

  def num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  def num(_), do: nil

  ## buckets

  defp write([], st), do: {:ok, 0, st.ctx.configs}

  defp write(rows, st) do
    {rows, configs} =
      rows
      |> Enum.chunk_by(&series_key/1)
      |> Enum.flat_map_reduce(st.ctx.configs, fn series, configs ->
        {cfg, configs} = config(hd(series).monitor, configs)
        {buckets(series, st, cfg), configs}
      end)

    with {:ok, n} <- insert(rows, st.ctx), do: {:ok, n, configs}
  end

  # per series: buckets of [from, to); a counter's increase starts from the previous bucket's last value
  defp buckets(series, st, retention) do
    level = Retention.level(st.res)

    series
    |> Enum.chunk_by(&floor_to(&1.ts, st.ms))
    |> Enum.map_reduce(nil, fn points, prev ->
      start = floor_to(hd(points).ts, st.ms)
      last = List.last(points)
      prev_last = Map.get(last, :last, last[:value])

      if start >= st.from and start < st.to,
        do:
          {aggregate(st.res, points, prev) |> finish(hd(points), start, st, retention, level),
           prev_last},
        else: {nil, prev_last}
    end)
    |> elem(0)
    |> Enum.reject(&is_nil/1)
  end

  # 1 m from raw points
  defp aggregate(60, points, prev) do
    values = Enum.map(points, & &1.value)
    agg? = Enum.any?(points, &(&1.count > 1 or &1.p95 != nil))
    counter? = hd(points).kind == "counter"

    sum =
      if counter?,
        do: increase([prev | values]),
        else: points |> Enum.map(&(&1.value * &1.count)) |> Enum.sum()

    hist =
      points
      |> Enum.flat_map(fn p ->
        if p.count > 1 do
          k = max(1, round(0.05 * p.count))
          [{p.value, p.count - k}, {p.p95 || p.max, k}]
        else
          [{p.value, 1}]
        end
      end)
      |> Sketch.from_values()

    %{
      min: points |> Enum.map(& &1.min) |> Enum.min(),
      max: points |> Enum.map(& &1.max) |> Enum.max(),
      sum: sum,
      count: points |> Enum.map(& &1.count) |> Enum.sum(),
      first: hd(values),
      last: List.last(values),
      p95:
        if(agg?,
          do: points |> Enum.map(&(&1.p95 || &1.max)) |> Enum.max(),
          else: nearest(values, 0.95)
        ),
      approx: if(agg?, do: 1, else: 0),
      hist: hist
    }
  end

  # coarser levels from finer rollups
  defp aggregate(_res, points, _prev) do
    hist = points |> Enum.map(& &1.hist) |> Sketch.merge_all()
    lo = points |> Enum.map(& &1.min) |> Enum.min()
    hi = points |> Enum.map(& &1.max) |> Enum.max()

    %{
      min: lo,
      max: hi,
      sum: points |> Enum.map(& &1.sum) |> Enum.sum(),
      count: points |> Enum.map(& &1.count) |> Enum.sum(),
      first: hd(points).first,
      last: List.last(points).last,
      p95: Sketch.quantile(hist, 0.95, lo, hi) || hi,
      approx: 1,
      hist: hist
    }
  end

  @doc false
  # a counter's increase over consecutive values; a drop is a reset (counted from zero)
  def increase([nil | values]), do: increase(values)

  def increase(values) do
    values
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(0.0, fn [a, b], acc -> acc + if(b >= a, do: b - a, else: b) end)
  end

  @doc false
  # nearest-rank quantile of a list
  def nearest(values, q) do
    sorted = Enum.sort(values)
    Enum.at(sorted, max(ceil(q * length(sorted)) - 1, 0)) * 1.0
  end

  defp finish(agg, p, start, st, retention, level) do
    {offset, counts} = agg.hist

    [
      uuid_bin(p.env),
      uuid_bin(p.monitor),
      st.res,
      p.metric,
      p.hash,
      DateTime.from_unix!(start, :millisecond),
      Jason.decode!(p.labels),
      p.kind,
      agg.min,
      agg.max,
      agg.sum * 1.0,
      agg.count,
      agg.first,
      agg.last,
      agg.p95 * 1.0,
      agg.approx,
      counts,
      offset,
      Retention.hours(retention, p.metric, level),
      st.ctx.version
    ]
  end

  defp uuid_bin(s), do: Ecto.UUID.dump!(s)

  # the monitor's compiled retention, once per run
  defp config(mon, configs) do
    case configs do
      %{^mon => r} ->
        {r, configs}

      _ ->
        r =
          with {:ok, id} <- Ecto.UUID.dump(mon),
               %Monitor{} = m <- Ket.Repo.get(Monitor, Ket.ID.encode("krm", id)) do
            Ingest.config(m).retention
          else
            _ -> Retention.compile(nil)
          end

        {r, Map.put(configs, mon, r)}
    end
  end

  defp insert([], _ctx), do: {:ok, 0}

  defp insert(rows, ctx) do
    types = Schema.types("krm_rollups")
    conn = Keyword.get(ctx.opts, :conn, :write)

    rows
    |> Enum.chunk_every(10_000)
    |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, n} ->
      case Ket.Analytics.insert("#{ctx.db}.krm_rollups", chunk,
             columns: @columns,
             types: types,
             conn: conn
           ) do
        :ok -> {:cont, {:ok, n + length(chunk)}}
        {:error, e} -> {:halt, {:error, Error.ch_unavailable(__MODULE__, e)}}
      end
    end)
  end

  @doc false
  def floor_to(ms, step), do: ms - Integer.mod(ms, step)
end
