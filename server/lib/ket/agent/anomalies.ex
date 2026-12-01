defmodule Ket.Agent.Anomalies do
  @moduledoc """
  Anomaly detection on key metrics (07 §8.2, OD-69). `scan/2` checks one environment: one ClickHouse query per
  metric family returns, per metric, the value of the window being checked (k = 0) and of the same window 1..6 weeks
  earlier (same hour-of-week for hourly families, same day-of-week for daily ones); `score/2` turns that into
  `med`, `mad`, `z` and the relative change, and `anomaly?/2` applies the conservative gates (`|z| ≥ 5`,
  relative change ≥ 0.3, `max(x, med) ≥ 50`). For each anomaly a second query splits the change by
  `country_code`, `os`, `client_id` and `app_version` (`release` for crashes); the top 3 contributors go into the
  facts, and `Ket.Agent.Findings.record/3` stores the finding.

  Families: `event_volume` (hourly volume of the top 50 events by 30-day volume, `event_hourly`), `dau` (daily),
  `crash` (hourly occurrences per issue), `new_issues` (hourly new crash issues, app DB), `ai_cost` (hourly spend
  per model alias, in cents) and `ai_errors` (hourly failed requests per alias), `script_errors` (hourly failed
  invocations per deployment) and `srm` (running experiments whose latest analysis fails the sample-ratio check).

  As built (Milestone F, #115): the median and MAD are computed in Elixir over the 7 values per metric the query
  returns (≤ 50 × 7 rows per family), not with CH quantile functions; the AI error and script error families score
  failure counts (the volume floor needs counts), the rate goes into the facts; daily windows are UTC days, scanned
  by the run at 06:07 project time. Flag variant contributors are not computed yet. A metric needs at least 4
  non-empty baseline weeks (except `new_issues`), so young environments and new series do not flood the inbox.

  Options: `conn` (default `:batch`), `database` (default from `KET_CH_URL`), `now`, `families` (default the
  hourly ones, plus `dau` with `daily: true`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Agent.Findings
  alias Ket.Crashes.Issue
  alias Ket.Experiments.{Experiment, Result}
  alias Ket.Repo

  @week 604_800
  @hour 3600
  @day 86_400
  @hourly [:event_volume, :crash, :new_issues, :ai_cost, :ai_errors, :script_errors, :srm]
  @daily [:dau]
  @zero "00000000-0000-0000-0000-000000000000"

  @doc "The hourly families (scanned every run) and the daily ones (scanned at 06:07 project time)."
  def families, do: %{hourly: @hourly, daily: @daily}

  @min_weeks 4

  @doc "The CH database (`KET_CH_URL` path; `ket` when the URL names none)."
  def database do
    case Application.get_env(:ket, :boot, [])
         |> Keyword.get(:ch_url)
         |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  # -- scoring (pure) -------------------------------------------------------------------------------------------------

  @doc """
  Scores `x` against the `baseline` values (07 §8.2): `med`, `mad`, the floored `mad' = max(mad, 0.05·med, 3)`,
  `z = (x − med) / (1.4826·mad')` and `rel = |x − med| / max(med, 1)`.
  """
  @spec score(number(), [number()]) :: map()
  def score(x, baseline) do
    med = median(baseline)
    mad = baseline |> Enum.map(&abs(&1 - med)) |> median()
    floored = Enum.max([mad, 0.05 * med, 3])

    %{
      observed: x * 1.0,
      baseline: med * 1.0,
      mad: mad * 1.0,
      z: (x - med) / (1.4826 * floored),
      rel: abs(x - med) / max(med, 1)
    }
  end

  @doc "True when a score passes every gate: `|z| ≥ z_min`, `rel ≥ 0.3`, `max(x, med) ≥ 50`."
  @spec anomaly?(map(), number()) :: boolean()
  def anomaly?(s, z_min),
    do: abs(s.z) >= z_min and s.rel >= 0.3 and max(s.observed, s.baseline) >= 50

  @doc "The severity of an anomaly: `critical` at twice the z threshold and a doubling, `warning` at 1.4×."
  @spec severity(map(), number()) :: :info | :warning | :critical
  def severity(s, z_min) do
    cond do
      abs(s.z) >= 2 * z_min and s.rel >= 1.0 -> :critical
      abs(s.z) >= 1.4 * z_min -> :warning
      true -> :info
    end
  end

  @doc "The median of a non-empty list (0 for an empty one)."
  @spec median([number()]) :: number()
  def median([]), do: 0

  def median(list) do
    sorted = Enum.sort(list)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2
  end

  # -- scan -----------------------------------------------------------------------------------------------------------

  @doc """
  Scans environment `env` (a `%Ket.Tenancy.Environment{}`): `{:ok, [Finding]}` (the recorded findings, new or
  updated) or `{:error, reason}` when ClickHouse fails. See the moduledoc for the options.
  """
  @spec scan(map(), keyword()) :: {:ok, list()} | {:error, term()}
  def scan(env, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()

    families =
      opts[:families] || if(opts[:daily], do: @hourly ++ @daily, else: @hourly)

    ctx = %{
      env: env,
      env_uuid: uuid(env.id),
      conn: opts[:conn] || :batch,
      db: opts[:database] || database(),
      now: now
    }

    Enum.reduce_while(families, {:ok, []}, fn family, {:ok, acc} ->
      case family(family, ctx) do
        {:ok, found} -> {:cont, {:ok, acc ++ found}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp family(:srm, ctx), do: {:ok, srm(ctx)}

  defp family(family, ctx) do
    width = if family in @daily, do: @day, else: @hour
    w_end = window_end(ctx.now, width)
    z_min = Findings.z_threshold(ctx.env.id, family)

    with {:ok, series} <- series(family, ctx, w_end, width) do
      found =
        for {metric, [x | base] = values} <- series,
            established?(family, base),
            s = score(x, base),
            anomaly?(s, z_min) do
          contributors = contributors(family, metric, s, ctx, w_end, width)
          record(family, metric, values, s, z_min, contributors, ctx, {w_end, width})
        end

      {:ok, Enum.reject(found, &is_nil/1)}
    end
  end

  # 07 §8.2: the baseline is 6 weeks of history; a series with fewer than @min_weeks non-empty weeks (a young env,
  # a new event, model or issue) has a median of 0 and would score any volume as critical. New crashes are
  # new_issues' job, whose zero weeks are real zeros.
  defp established?(:new_issues, _base), do: true
  defp established?(_family, base), do: Enum.count(base, &(&1 != 0)) >= @min_weeks

  # the last complete window: the current hour (or UTC day) is still filling
  defp window_end(now, @hour), do: div(DateTime.to_unix(now), @hour) * @hour
  defp window_end(now, @day), do: div(DateTime.to_unix(now), @day) * @day

  defp record(family, metric, values, s, z_min, contributors, ctx, {w_end, width}) do
    [_ | history] = values

    facts = %{
      "family" => Atom.to_string(family),
      "metric" => metric_view(family, metric),
      "observed" => s.observed,
      "baseline" => s.baseline,
      "mad" => s.mad,
      "z" => Float.round(s.z, 2),
      "relative_change" => Float.round((s.observed - s.baseline) / max(s.baseline, 1), 3),
      "history" => history,
      "baseline_method" =>
        "median of the same #{if width == @day, do: "day-of-week", else: "hour-of-week"} over the previous 6 weeks",
      "z_threshold" => z_min,
      "contributors" => contributors
    }

    case Findings.record(ctx.env, %{
           family: family,
           metric: metric_view(family, metric),
           window_start: DateTime.from_unix!((w_end - width) * 1_000_000, :microsecond),
           window_end: DateTime.from_unix!(w_end * 1_000_000, :microsecond),
           observed: s.observed,
           baseline: s.baseline,
           score: s.z,
           severity: severity(s, z_min),
           facts: facts
         }) do
      {:ok, f} -> f
      _ -> nil
    end
  end

  # -- per-family series: %{metric_key => [k0, k1..k6]} ---------------------------------------------------------------

  defp series(:new_issues, ctx, w_end, width) do
    from_s = w_end - 6 * @week - width

    times =
      Repo.all(
        from(i in Issue,
          where:
            i.env_id == ^ctx.env.id and i.inserted_at >= ^DateTime.from_unix!(from_s) and
              i.inserted_at < ^DateTime.from_unix!(w_end),
          select: i.inserted_at
        )
      )

    counts =
      Enum.reduce(times, %{}, fn t, acc ->
        d = w_end - DateTime.to_unix(t) - 1
        if rem(d, @week) < width, do: Map.update(acc, div(d, @week), 1, &(&1 + 1)), else: acc
      end)

    {:ok, %{"all" => Enum.map(0..6, &Map.get(counts, &1, 0))}}
  end

  defp series(family, ctx, w_end, width) do
    spec = spec(family, ctx.db)

    sql = """
    SELECT m, k, v FROM (
      SELECT #{spec.metric} AS m,
        intDiv({end:UInt32} - toUnixTimestamp(#{spec.ts}) - 1, {period:UInt32}) AS k,
        #{spec.value} AS v
      FROM #{ctx.db}.#{spec.table}
      WHERE env_id = {env:UUID}
        AND #{spec.ts} >= toDateTime({from:UInt32}, 'UTC') AND #{spec.ts} < toDateTime({end:UInt32}, 'UTC')
        AND ({end:UInt32} - toUnixTimestamp(#{spec.ts}) - 1) % {period:UInt32} < {width:UInt32}
        #{spec.where}
      GROUP BY m, k
    )
    LIMIT 200000
    """

    params = %{
      "env" => ctx.env_uuid,
      "end" => w_end,
      "from" => w_end - 6 * @week - width,
      "period" => @week,
      "width" => width
    }

    with {:ok, %{rows: rows}} <-
           Ket.Analytics.query({sql, params}, conn: ctx.conn, settings: [readonly: 2]) do
      by_metric =
        Enum.reduce(rows, %{}, fn [m, k, v], acc ->
          Map.update(acc, m, %{k => num(v)}, &Map.put(&1, k, num(v)))
        end)

      {:ok, Map.new(by_metric, fn {m, ks} -> {m, Enum.map(0..6, &Map.get(ks, &1, 0))} end)}
    end
  end

  defp spec(:event_volume, db),
    do: %{
      table: "event_hourly",
      ts: "hour",
      metric: "event",
      value: "sum(count)",
      where: """
      AND event IN (SELECT event FROM #{db}.event_hourly WHERE env_id = {env:UUID}
        AND hour >= toDateTime({end:UInt32}, 'UTC') - INTERVAL 30 DAY
        GROUP BY event ORDER BY sum(count) DESC LIMIT 50)
      """
    }

  defp spec(:dau, _db),
    do: %{
      table: "events",
      ts: "ts",
      metric: "'all'",
      value: "uniq(user_id)",
      where: "AND is_bot = 0"
    }

  defp spec(:crash, _db),
    do: %{
      table: "crash_occurrences",
      ts: "ts",
      metric: "toString(issue_id)",
      value: "count()",
      where: ""
    }

  defp spec(:ai_cost, _db),
    do: %{
      table: "ai_requests",
      ts: "ts",
      metric: "if(model_alias = '', resolved_model, model_alias)",
      value: "intDiv(sum(cost_micros), 10000)",
      where: ""
    }

  defp spec(:ai_errors, db), do: %{spec(:ai_cost, db) | value: "countIf(status != 'ok')"}

  defp spec(:script_errors, _db),
    do: %{
      table: "script_invocations",
      ts: "ts",
      metric: "toString(assumeNotNull(deployment_id))",
      value: "countIf(status IN ('error', 'timeout', 'killed', 'effect_rejected'))",
      where: "AND deployment_id IS NOT NULL"
    }

  defp metric_view(:event_volume, m), do: %{"event" => m}
  defp metric_view(:dau, _m), do: %{"metric" => "dau"}
  defp metric_view(:new_issues, _m), do: %{"metric" => "new_issues"}
  defp metric_view(:crash, m), do: %{"issue_id" => ket_id("iss", m)}
  defp metric_view(f, m) when f in [:ai_cost, :ai_errors], do: %{"model_alias" => m}
  defp metric_view(:script_errors, m), do: %{"deployment_id" => ket_id("dpl", m)}

  # -- contributors ---------------------------------------------------------------------------------------------------

  @dims "[('country', CAST(country_code AS String)), ('os', CAST(os AS String)), ('client', toString(client_id))"

  defp contributors(family, metric, s, ctx, w_end, width)
       when family in [:event_volume, :dau, :crash] do
    {table, filter, value, extra} =
      case family do
        :event_volume ->
          {"events", "AND event = {m:String} AND is_bot = 0", "count()",
           ", ('app_version', CAST(app_version AS String))]"}

        :dau ->
          {"events", "AND is_bot = 0", "uniq(user_id)",
           ", ('app_version', CAST(app_version AS String))]"}

        :crash ->
          {"crash_occurrences", "AND issue_id = toUUID({m:String})", "count()",
           ", ('release', CAST(release AS String))]"}
      end

    sql = """
    SELECT tupleElement(d, 1) AS dim, tupleElement(d, 2) AS val,
      intDiv({end:UInt32} - toUnixTimestamp(ts) - 1, {period:UInt32}) AS k, #{value} AS v
    FROM #{ctx.db}.#{table}
    ARRAY JOIN #{@dims}#{extra} AS d
    WHERE env_id = {env:UUID}
      AND ts >= toDateTime({from:UInt32}, 'UTC') AND ts < toDateTime({end:UInt32}, 'UTC')
      AND ({end:UInt32} - toUnixTimestamp(ts) - 1) % {period:UInt32} < {width:UInt32}
      #{filter}
    GROUP BY dim, val, k
    LIMIT 100000
    """

    params = %{
      "env" => ctx.env_uuid,
      "m" => metric,
      "end" => w_end,
      "from" => w_end - 6 * @week - width,
      "period" => @week,
      "width" => width
    }

    case Ket.Analytics.query({sql, params}, conn: ctx.conn, settings: [readonly: 2]) do
      {:ok, %{rows: rows}} -> rank(rows, s.observed - s.baseline)
      _ -> []
    end
  end

  defp contributors(_family, _metric, _s, _ctx, _w_end, _width), do: []

  @doc false
  # rows `[dim, value, k, v]` → the top 3 values by their share of `total` (the metric's change), same sign only
  def rank(rows, total) do
    rows
    |> Enum.reject(fn [_dim, val, _k, _v] -> val in ["", @zero] end)
    |> Enum.group_by(fn [dim, val, _, _] -> {dim, val} end, fn [_, _, k, v] -> {k, num(v)} end)
    |> Enum.map(fn {{dim, val}, kv} ->
      ks = Map.new(kv)
      cur = Map.get(ks, 0, 0)
      base = median(Enum.map(1..6, &Map.get(ks, &1, 0)))
      share = if total == 0, do: 0.0, else: (cur - base) / total

      %{
        "dimension" => dim,
        "value" => val,
        "observed" => cur,
        "baseline" => base,
        "share" => share
      }
    end)
    |> Enum.filter(&(&1["share"] > 0))
    |> Enum.sort_by(& &1["share"], :desc)
    |> Enum.take(3)
    |> Enum.map(&Map.update!(&1, "share", fn x -> Float.round(x * 1.0, 3) end))
  end

  # -- SRM ------------------------------------------------------------------------------------------------------------

  defp srm(ctx) do
    running =
      Repo.all(from(e in Experiment, where: e.env_id == ^ctx.env.id and e.status == :running))

    for e <- running,
        %Result{result: %{"srm" => %{"ok" => false} = srm}} = r <- [latest(e.id)],
        f = srm_finding(ctx, e, r, srm),
        do: f
  end

  defp latest(experiment_id),
    do:
      Repo.one(
        from(r in Result,
          where: r.experiment_id == ^experiment_id,
          order_by: [desc: r.computed_at],
          limit: 1
        )
      )

  defp srm_finding(ctx, e, r, srm) do
    p = num(srm["p"] || 0)
    w_end = r.window_end || r.computed_at

    facts = %{
      "family" => "srm",
      "metric" => %{"experiment" => e.key},
      "experiment_id" => e.id,
      "p" => p,
      "alpha" => 0.001,
      "units" => srm["units"] || %{},
      "computed_at" => DateTime.to_iso8601(r.computed_at)
    }

    case Findings.record(ctx.env, %{
           family: :srm,
           metric: %{"experiment" => e.key},
           window_start: DateTime.add(w_end, -@hour, :second),
           window_end: w_end,
           observed: p * 1.0,
           baseline: 0.001,
           score: min(-:math.log10(max(p, 1.0e-300)), 300.0),
           severity: :critical,
           facts: facts
         }) do
      {:ok, f} -> f
      _ -> nil
    end
  end

  # -- helpers --------------------------------------------------------------------------------------------------------

  defp uuid(id) do
    {:ok, raw} = Ket.ID.decode(id, "env")
    Ecto.UUID.load!(raw)
  end

  defp ket_id(prefix, uuid_string) do
    case Ecto.UUID.dump(uuid_string) do
      {:ok, raw} -> Ket.ID.encode(prefix, raw)
      :error -> uuid_string
    end
  end

  defp num(v) when is_number(v), do: v
  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(_), do: 0
end
