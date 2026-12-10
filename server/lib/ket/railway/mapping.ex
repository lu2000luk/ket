defmodule Ket.Railway.Mapping do
  @moduledoc """
  Railway measurements as KRM series (27 §7.2), pure: answers of the `metrics`, `volume_metrics` and
  `http_metrics` operations in, series out. A series is

      %{monitor: {:replica, replica_id} | {:service, service_id}, name, kind, unit, labels, acc, points: [{ts_ms, v}]}

  | Railway | Ket metric (unit, kind) |
  |---|---|
  | `CPU_USAGE` | `container.cpu.usage` (`{cpu}`, gauge) |
  | `CPU_LIMIT` | `railway.cpu.limit` (`{cpu}`, gauge) |
  | `MEMORY_USAGE_GB`, `MEMORY_LIMIT_GB` | `container.memory.usage`, `railway.memory.limit` (`By`, gauge, × 10⁹) |
  | both | `railway.memory.utilization` (`1`, gauge: usage over limit at the same timestamp, #565) |
  | `NETWORK_RX_GB`, `NETWORK_TX_GB` | `container.network.io` (`By`, counter by accumulation; `network.io.direction`) |
  | `EPHEMERAL_DISK_USAGE_GB` | `container.filesystem.usage` (`By`, gauge) |
  | `DISK_USAGE_GB` (volume) | `railway.volume.usage` (`By`) and `railway.volume.utilization` (`1`, over `sizeMB`) |
  | `BACKUP_USAGE_GB` | `railway.backup.usage` (`By`) |
  | volume `sizeMB` | `railway.volume.size` (`By`, × 10⁶) |
  | `httpMetricsGroupedByStatus` | `railway.http.requests` (`{request}`, counter by accumulation; `http.response.status_code`) |
  | `httpDurationMetrics` | `railway.http.duration` (`ms`, gauge; `quantile` 0.5, 0.9, 0.95, 0.99) |
  | edge sync (#567) | `railway.http.errors_edge_only` (`{request}`, counter by accumulation: edge-only 5xx stored) |
  | `usage` (#573) | `railway.usage` (month to date; `railway.measurement`), `railway.cost.current` (`USD`) |
  | `estimatedUsage` (#573) | `railway.cost.estimated` (`USD`), `railway.usage.estimated` (project series) |

  Every series carries `railway.project`, `railway.environment`, `railway.service` (names), `railway.service_id` and
  `railway.region`; replica series also `railway.replica_id` and `railway.deployment_id`. The service monitor gets
  the per-timestamp sum of its replicas (CPU, memory, network, limits) or the max (ephemeral disk). Without
  replica tags (the `DEPLOYMENT_ID` fallback) only the service series are made. `CPU_USAGE_2` and the agent
  measurements are not stored. `acc: true` series hold per-sample increments that the poller accumulates into a
  counter. GB is taken as 10⁹ bytes and `ts` as Unix seconds **[verify]** (27 §3.3).
  """

  @gb 1.0e9
  @mb 1.0e6

  # measurement → {metric, unit, kind, scale, service aggregation, extra labels}
  @measurements %{
    "CPU_USAGE" => {"container.cpu.usage", "{cpu}", "gauge", 1.0, :sum, %{}},
    "CPU_LIMIT" => {"railway.cpu.limit", "{cpu}", "gauge", 1.0, :sum, %{}},
    "MEMORY_USAGE_GB" => {"container.memory.usage", "By", "gauge", @gb, :sum, %{}},
    "MEMORY_LIMIT_GB" => {"railway.memory.limit", "By", "gauge", @gb, :sum, %{}},
    "NETWORK_RX_GB" =>
      {"container.network.io", "By", "counter", @gb, :sum, %{"network.io.direction" => "receive"}},
    "NETWORK_TX_GB" =>
      {"container.network.io", "By", "counter", @gb, :sum,
       %{"network.io.direction" => "transmit"}},
    "EPHEMERAL_DISK_USAGE_GB" => {"container.filesystem.usage", "By", "gauge", @gb, :max, %{}}
  }
  @quantiles [{"p50", "0.5"}, {"p90", "0.9"}, {"p95", "0.95"}, {"p99", "0.99"}]
  # usage measurement → {label, unit, USD per unit} (27 §16 idea 2). Railway's published prices **[verify]**: $20 per
  # vCPU-month, $10 per GB-month of memory, $0.05 per GB of egress, $0.15 per GB-month of volume (backups at the
  # volume rate); usage values in vCPU-minutes, GB-minutes and GB, a month as 30 days.
  @month_min 43_200
  @usage %{
    "CPU_USAGE" => {"cpu", "{cpu}.min", 20 / @month_min},
    "MEMORY_USAGE_GB" => {"memory", "GBy.min", 10 / @month_min},
    "NETWORK_TX_GB" => {"network_egress", "GBy", 0.05},
    "DISK_USAGE_GB" => {"volume", "GBy.min", 0.15 / @month_min},
    "BACKUP_USAGE_GB" => {"backup", "GBy.min", 0.15 / @month_min}
  }

  @typedoc "What a series needs to know of its service: names and the service's own region."
  @type service :: %{
          required(:id) => String.t(),
          optional(:name) => String.t() | nil,
          optional(:project) => String.t() | nil,
          optional(:environment) => String.t() | nil,
          optional(:region) => String.t() | nil,
          optional(:measurements) => [String.t()] | nil
        }

  @doc "The service-level measurements Ket stores (the `measurements` of a tracked service pick among them)."
  @spec measurements() :: [String.t()]
  def measurements, do: Map.keys(@measurements) |> Enum.sort()

  @doc """
  Series of a `metrics` answer: `results` (`[%{"measurement", "tags", "values"}]`), `services` by Railway id
  (tracked ones only; results of other services are ignored), `default_sid` for answers without a `serviceId` tag
  (a per-service query). Replica series when the results carry `deploymentInstanceId`, plus the service series.
  """
  @spec metrics([map()], %{String.t() => service()}, String.t() | nil) :: [map()]
  def metrics(results, services, default_sid \\ nil) do
    rows =
      for r <- results || [],
          spec = @measurements[r["measurement"]],
          tags = r["tags"] || %{},
          sid = tags["serviceId"] || default_sid,
          svc = services[sid],
          wanted?(svc, r["measurement"]),
          do: {spec, tags, svc, points(r["values"], elem(spec, 3))}

    replicas =
      for {{name, unit, kind, _scale, _agg, extra}, tags, svc, pts} <- rows,
          iid = present(tags["deploymentInstanceId"]),
          do: %{
            monitor: {:replica, iid},
            service_id: svc.id,
            name: name,
            kind: kind,
            unit: unit,
            acc: kind == "counter",
            labels:
              svc
              |> base(tags["region"])
              |> Map.merge(extra)
              |> put("railway.replica_id", iid)
              |> put("railway.deployment_id", tags["deploymentId"]),
            points: pts
          }

    sums =
      rows
      |> Enum.group_by(fn {{name, unit, kind, _, agg, extra}, _tags, svc, _pts} ->
        {svc.id, name, unit, kind, agg, extra}
      end)
      |> Enum.map(fn {{sid, name, unit, kind, agg, extra}, group} ->
        {_, _, svc, _} = hd(group)

        %{
          monitor: {:service, sid},
          service_id: sid,
          name: name,
          kind: kind,
          unit: unit,
          acc: kind == "counter",
          labels: svc |> base(nil) |> Map.merge(extra),
          points: combine(Enum.map(group, &elem(&1, 3)), agg)
        }
      end)

    series = replicas ++ sums
    Enum.sort_by(series ++ utilization(series), &{&1.monitor, &1.name, Enum.sort(&1.labels)})
  end

  # railway.memory.utilization: usage over limit at the same timestamp, per replica and service (#565: the shipped
  # "memory > 90 % of the limit" rule and the dashboards read one series)
  defp utilization(series) do
    limits =
      for s <- series,
          s.name == "railway.memory.limit",
          into: %{},
          do: {s.monitor, Map.new(s.points)}

    for s <- series,
        s.name == "container.memory.usage",
        lim = limits[s.monitor],
        lim != nil,
        pts = for({ts, v} <- s.points, l = lim[ts], is_number(l) and l > 0, do: {ts, v / l}),
        pts != [],
        do: %{s | name: "railway.memory.utilization", unit: "1", points: pts}
  end

  @doc "Whether any result carries a replica tag (per-replica grouping worked)."
  @spec per_replica?([map()]) :: boolean()
  def per_replica?(results),
    do: Enum.any?(results || [], &(present(get_in(&1, ["tags", "deploymentInstanceId"])) != nil))

  @doc """
  Series of a volume: `results` of `volume_metrics` (`DISK_USAGE_GB`, `BACKUP_USAGE_GB`), the volume instance
  (`%{"volumeId", "sizeMB", "volume" => %{"name"}}`), its service and `now` (ms) for the size point.
  """
  @spec volume([map()], map(), service(), integer()) :: [map()]
  def volume(results, vi, svc, now) do
    size = if is_number(vi["sizeMB"]) and vi["sizeMB"] > 0, do: vi["sizeMB"] * @mb

    labels =
      svc
      |> base(vi["region"])
      |> put("railway.volume", get_in(vi, ["volume", "name"]))
      |> put("railway.volume_id", vi["volumeId"])

    usage = measurement(results, "DISK_USAGE_GB")

    [
      series(svc.id, "railway.volume.usage", "By", labels, usage),
      series(
        svc.id,
        "railway.backup.usage",
        "By",
        labels,
        measurement(results, "BACKUP_USAGE_GB")
      )
      | size_series(svc.id, labels, usage, size, now)
    ]
    |> Enum.reject(&(&1.points == []))
  end

  defp measurement(results, name),
    do:
      combine(
        for(r <- results || [], r["measurement"] == name, do: points(r["values"], @gb)),
        :max
      )

  defp size_series(_id, _labels, _usage, nil, _now), do: []

  defp size_series(id, labels, usage, size, now) do
    [
      series(id, "railway.volume.size", "By", labels, [{now, size}]),
      series(
        id,
        "railway.volume.utilization",
        "1",
        labels,
        for({ts, v} <- usage, do: {ts, v / size})
      )
    ]
  end

  @doc "Series of an `http_metrics` answer (`httpMetricsGroupedByStatus`, `httpDurationMetrics`) of one service."
  @spec http(map(), service()) :: [map()]
  def http(data, svc) do
    labels = base(svc, nil)

    requests =
      for %{"statusCode" => code} = g <- data["httpMetricsGroupedByStatus"] || [],
          is_integer(code) do
        %{
          series(
            svc.id,
            "railway.http.requests",
            "{request}",
            Map.put(labels, "http.response.status_code", Integer.to_string(code)),
            points(g["samples"], 1.0)
          )
          | kind: "counter",
            acc: true
        }
      end

    samples = get_in(data, ["httpDurationMetrics", "samples"]) || []

    durations =
      for {field, q} <- @quantiles do
        pts = for %{"ts" => ts} = s <- samples, is_number(s[field]), do: {ms(ts), s[field] * 1.0}
        series(svc.id, "railway.http.duration", "ms", Map.put(labels, "quantile", q), pts)
      end

    Enum.reject(requests ++ durations, &(&1.points == []))
  end

  @doc """
  `railway.http.errors_edge_only` (27 §10.2): the `n` edge-only 5xx logs the edge sync stored for service `svc` at
  `ts` (ms), an increment the poller accumulates into a counter on the service monitor.
  """
  @spec edge_only(service(), integer(), non_neg_integer()) :: [map()]
  def edge_only(svc, ts, n),
    do: [
      %{
        series(svc.id, "railway.http.errors_edge_only", "{request}", base(svc, nil), [
          {ts, n * 1.0}
        ])
        | kind: "counter",
          acc: true
      }
    ]

  @doc """
  Series and a summary of one project's `usage` (month to date, grouped by service) and `estimatedUsage`
  (month-end) answers at `now` (27 §16 idea 2). Tracked services (`services` by id) get `railway.usage`
  (`railway.measurement` = cpu, memory, network_egress, volume, backup) and `railway.cost.current` (USD); the
  project's totals (`railway.cost.current`, `railway.cost.estimated`, `railway.usage.estimated`, label
  `railway.scope = project`) go on the service monitor `anchor` (Ket's own service first). The summary is what the
  install's cursor keeps for `railway_usage.get` and the `railway.cost` alert metric.
  """
  @spec usage(map(), %{String.t() => service()}, service(), integer()) :: {[map()], map()}
  def usage(data, services, anchor, now) do
    rows = usage_rows(data["usage"] || [])
    estimates = usage_estimates(data["estimatedUsage"] || [])
    current = sum(rows, & &1.usd)
    estimated = estimates |> Map.values() |> sum(&elem(&1, 3))
    project = drop_nil(%{"railway.project" => anchor[:project], "railway.scope" => "project"})

    totals =
      [series(anchor.id, "railway.cost.current", "USD", project, [{now, current}])] ++
        if(estimates == %{},
          do: [],
          else: [series(anchor.id, "railway.cost.estimated", "USD", project, [{now, estimated}])]
        ) ++
        for {_m, {label, unit, v, _usd}} <- Enum.sort(estimates),
            do:
              series(
                anchor.id,
                "railway.usage.estimated",
                unit,
                Map.put(project, "railway.measurement", label),
                [{now, v}]
              )

    summary = %{
      "current_usd" => current,
      "estimated_usd" => if(estimates == %{}, do: nil, else: estimated),
      "measurements" => by_measurement(rows, estimates),
      "services" =>
        for(
          {sid, rs} <- Enum.group_by(rows, & &1.sid),
          is_binary(sid),
          into: %{},
          do: {sid, sum(rs, & &1.usd)}
        )
    }

    {per_service(rows, services, now) ++ totals, summary}
  end

  defp usage_rows(usage) do
    for r <- usage,
        {label, unit, price} <- [@usage[r["measurement"]]],
        is_number(r["value"]),
        do: %{
          sid: get_in(r, ["tags", "serviceId"]),
          measurement: r["measurement"],
          label: label,
          unit: unit,
          value: r["value"] * 1.0,
          usd: r["value"] * price
        }
  end

  # measurement → {label, unit, estimated value, estimated USD}
  defp usage_estimates(estimated) do
    for e <- estimated,
        {label, unit, price} <- [@usage[e["measurement"]]],
        is_number(e["estimatedValue"]),
        into: %{},
        do:
          {e["measurement"],
           {label, unit, e["estimatedValue"] * 1.0, e["estimatedValue"] * price}}
  end

  # tracked services: one railway.usage series per measurement and their railway.cost.current
  defp per_service(rows, services, now) do
    for {sid, rs} <- Enum.group_by(rows, & &1.sid),
        svc = is_binary(sid) && services[sid],
        is_map(svc),
        s <-
          [series(sid, "railway.cost.current", "USD", base(svc, nil), [{now, sum(rs, & &1.usd)}])] ++
            for(
              r <- rs,
              do:
                series(
                  sid,
                  "railway.usage",
                  r.unit,
                  Map.put(base(svc, nil), "railway.measurement", r.label),
                  [
                    {now, r.value}
                  ]
                )
            ),
        do: s
  end

  defp by_measurement(rows, estimates) do
    for {m, {label, unit, _}} <- Enum.sort(@usage),
        # a tuple: a nil estimate must not drop the row (a comprehension filter)
        {cur, est} = {Enum.filter(rows, &(&1.measurement == m)), estimates[m]},
        cur != [] or est != nil,
        do: %{
          "measurement" => label,
          "unit" => unit,
          "current" => sum(cur, & &1.value),
          "current_usd" => sum(cur, & &1.usd),
          "estimated" => est && elem(est, 2),
          "estimated_usd" => est && elem(est, 3)
        }
  end

  defp sum(list, fun), do: list |> Enum.map(fun) |> Enum.sum()

  defp drop_nil(map), do: for({k, v} <- map, v != nil, into: %{}, do: {k, to_string(v)})

  @doc "A Railway `ts` as Unix milliseconds (seconds are taken as seconds, a millisecond value is kept)."
  @spec ms(integer()) :: integer()
  def ms(ts) when is_integer(ts) and ts < 100_000_000_000, do: ts * 1000
  def ms(ts) when is_integer(ts), do: ts
  def ms(ts) when is_float(ts), do: ms(trunc(ts))

  defp series(sid, name, unit, labels, points),
    do: %{
      monitor: {:service, sid},
      service_id: sid,
      name: name,
      kind: "gauge",
      unit: unit,
      acc: false,
      labels: labels,
      points: points
    }

  defp wanted?(svc, measurement) do
    case svc[:measurements] do
      [_ | _] = list -> measurement in list
      _ -> true
    end
  end

  defp points(values, scale) do
    for %{"ts" => ts, "value" => v} <- values || [], is_number(ts), is_number(v) do
      {ms(ts), v * scale}
    end
    |> Enum.sort()
  end

  # several point lists into one by timestamp
  defp combine(lists, agg) do
    lists
    |> Enum.concat()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {ts, vs} -> {ts, if(agg == :max, do: Enum.max(vs), else: Enum.sum(vs))} end)
    |> Enum.sort()
  end

  defp base(svc, region) do
    %{}
    |> put("railway.project", svc[:project])
    |> put("railway.environment", svc[:environment])
    |> put("railway.service", svc[:name])
    |> put("railway.service_id", svc.id)
    |> put("railway.region", present(region) || svc[:region])
  end

  defp put(map, _k, v) when v in [nil, ""], do: map
  defp put(map, k, v), do: Map.put(map, k, to_string(v))

  defp present(v) when v in [nil, ""], do: nil
  defp present(v), do: v
end
