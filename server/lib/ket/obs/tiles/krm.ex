defmodule Ket.Obs.Tiles.Krm do
  @moduledoc """
  The KRM tiles of a dashboard (26 §16.2, #558) for `Ket.Obs.Tiles`: node metrics (`metric` with `signal: "krm"`),
  `node_status` and `top_processes`, read from Ket's KRM tables and monitors. Live dashboards stream the same
  shapes (`live_metrics.stream`); these answers are what a tile shows first and what a non-live dashboard shows.

  A series' labels carry `monitor` (the `krm_` id). Matcher values and `monitor` configs take `a|b` alternatives
  of `krm_` ids (what a `$monitor` variable fills in); `node_status` also takes monitor names.
  """

  alias Ket.Error
  alias Ket.Krm.Read
  alias Ket.Live.{Agg, Spec}

  @cpu "process.cpu.utilization"
  @memory "process.memory.usage"
  @latest_ms 300_000
  @max_monitors 5000

  @doc "A node metric tile: `{:ok, %{\"series\" => …}, items}`."
  @spec metric(String.t(), map(), map(), keyword()) ::
          {:ok, map(), non_neg_integer()} | {:error, Error.t()}
  def metric(env_id, c, w, ro \\ []) do
    agg = c["aggregation"] || "avg"

    with {:ok, matchers} <- Spec.matchers(c["matchers"] || []),
         {:ok, r} <-
           Read.query(
             env_id,
             %{
               metric: c["name"],
               from: w.from_ms,
               to: w.to_ms,
               step: w.step_s,
               agg: agg
             },
             ro
           ) do
      series =
        r.series
        |> Enum.map(&%{labels: Map.put(&1.labels, "monitor", &1.monitor_id), points: &1.points})
        |> Enum.filter(&Spec.matches?(matchers, &1.labels))
        |> Agg.group_series(c["by"] || [], agg)
        |> Enum.map(&%{"labels" => &1.labels, "points" => &1.points})

      {:ok, %{"series" => series}, length(series)}
    end
  end

  @doc "The env's monitors with state and last seen, filtered by `monitor`, `state` and `label`."
  @spec node_status(String.t(), map()) :: {:ok, map(), non_neg_integer()} | {:error, Error.t()}
  def node_status(env_id, c) do
    with {:ok, monitors} <- monitors(env_id, c, nil, []) do
      rows = for m <- monitors, picked?(m, c["monitor"]), do: monitor_row(Ket.Krm.status(m))
      {:ok, %{"monitors" => rows}, length(rows)}
    end
  end

  defp monitors(env_id, c, cursor, acc) do
    opts = [limit: 200, after: cursor, state: c["state"], label: c["label"]]

    case Ket.Krm.list_monitors([env_id], opts) do
      {:ok, {rows, next}} when next != nil and length(acc) < @max_monitors ->
        monitors(env_id, c, next, acc ++ rows)

      {:ok, {rows, _next}} ->
        {:ok, acc ++ rows}

      err ->
        err
    end
  end

  defp picked?(_m, nil), do: true
  defp picked?(m, want), do: m.id in alternatives(want) or m.name in alternatives(want)

  defp alternatives(s), do: String.split(s, "|", trim: true)

  defp monitor_row(%{monitor: m, update_available: update?}),
    do: %{
      "id" => m.id,
      "name" => m.name,
      "state" => m.state,
      "state_reason" => m.state_reason,
      "last_seen_at" => m.last_seen_at && DateTime.to_iso8601(m.last_seen_at),
      "hostname" => m.hostname,
      "os" => m.os,
      "arch" => m.arch,
      "agent_version" => m.agent_version,
      "update_available" => update?,
      "labels" => m.labels || %{},
      "self" => m.self
    }

  @doc """
  The busiest processes: the latest `process.cpu.utilization` and `process.memory.usage` per monitor and pid of the
  last 5 minutes of the range, sorted by `by` (`cpu`), at most `limit` (10).
  """
  @spec top_processes(String.t(), map(), map(), keyword()) ::
          {:ok, map(), non_neg_integer()} | {:error, Error.t()}
  def top_processes(env_id, c, w, ro \\ []) do
    from = max(w.from_ms, w.to_ms - @latest_ms)

    with {:ok, cpu} <- latest(env_id, @cpu, {from, w.to_ms}, c["monitor"], ro),
         {:ok, mem} <- latest(env_id, @memory, {from, w.to_ms}, c["monitor"], ro) do
      key = if c["by"] == "memory", do: "memory", else: "cpu"

      rows =
        Map.merge(
          Map.new(cpu, fn {k, row} -> {k, Map.put(row, "cpu", row["value"])} end),
          Map.new(mem, fn {k, row} -> {k, Map.put(row, "memory", row["value"])} end),
          fn _k, a, b -> Map.put(a, "memory", b["memory"]) end
        )
        |> Map.values()
        |> Enum.map(
          &(&1
            |> Map.delete("value")
            |> Map.put_new("cpu", nil)
            |> Map.put_new("memory", nil))
        )
        |> Enum.sort_by(&(&1[key] || -1), :desc)
        |> Enum.take(c["limit"] || 10)

      {:ok, %{"processes" => rows}, length(rows)}
    end
  end

  defp latest(env_id, metric, {from, to}, monitor, ro) do
    # 30 s buckets read raw samples (rollups start at 60 s), so the newest point is in
    q = %{metric: metric, from: from, to: to, step: 30, agg: "last"}

    with {:ok, r} <- Read.query(env_id, q, ro) do
      {:ok,
       for s <- r.series,
           monitor == nil or s.monitor_id in alternatives(monitor),
           v = last_value(s.points),
           v != nil,
           into: %{} do
         pid = s.labels["process.pid"] || ""

         {{s.monitor_id, pid},
          %{
            "monitor" => s.monitor_id,
            "pid" => pid,
            "name" => s.labels["process.name"] || "",
            "value" => v
          }}
       end}
    end
  end

  defp last_value(points),
    do: points |> Enum.reverse() |> Enum.find_value(fn [_ts, v] -> v end)
end
