defmodule Ket.Cloudflare.Mapping do
  @moduledoc """
  Cloudflare's analytics rows as KRM series (28 §15.2), pure. A series is
  `%{name, kind, unit, labels, points: [{ts_ms, value}]}`.

  | Cloudflare | Ket metric (unit, kind) | Labels |
  |---|---|---|
  | `sum.requests` | `cloudflare.worker.requests` (`{request}`, counter) | `cloudflare.status` |
  | `sum.errors`, `sum.subrequests` | `cloudflare.worker.errors`, `.subrequests` (`{request}`, counter) | |
  | `quantiles.cpuTimeP50/P99`, `wallTimeP50/P99` | `cloudflare.worker.cpu_time`, `.wall_time` (`us`, gauge) | `quantile` |
  | zone `count` | `cloudflare.zone.requests` (`{request}`, counter) | `http.response.status_class` |
  | stored firewall events | `cloudflare.security.events` (`{event}`, counter) | `cloudflare.action`, `cloudflare.source` |

  Worker series carry `cloudflare.account` and `cloudflare.script`, zone series `cloudflare.account` and
  `cloudflare.zone`.

  **Counters that can change backwards.** Cloudflare reports counts per minute and corrects the newest minutes for a
  while, KRM counters are running totals. So every series keeps `[base, first, increments, seen]`: the total before
  minute `first`, the increments of the minutes that may still change, and the last minute with a row. `advance/4`
  puts a re-read window in their place and returns the points whose total changed: they replace the stored ones (the
  same monitor, metric, series and timestamp), so a late minute is corrected, never added twice. A new series starts
  with a 0 one minute earlier, so its first minute counts, and a known series gets a point for quiet minutes too, so
  "no traffic" reads as 0. A series without rows for two days ends.
  """

  @minute 60_000
  @idle_ms 2 * 86_400_000
  @ratio_minutes 15
  @latency [
    {"cpuTimeP50", "cloudflare.worker.cpu_time", "0.5"},
    {"cpuTimeP99", "cloudflare.worker.cpu_time", "0.99"},
    {"wallTimeP50", "cloudflare.worker.wall_time", "0.5"},
    {"wallTimeP99", "cloudflare.worker.wall_time", "0.99"}
  ]

  @type series :: %{
          name: String.t(),
          kind: String.t(),
          unit: String.t(),
          labels: map(),
          points: [{integer(), number()}]
        }
  @type window :: {non_neg_integer(), non_neg_integer()}

  @doc "How many minutes of increments a live series keeps: the error ratio's window, longer than any re-read."
  def keep, do: @ratio_minutes

  @doc """
  The series of one worker from its rows of `window` (ms, end exclusive). `step`: ms per row (a minute live, an hour in
  a backfill), `keep`: steps that stay correctable. Returns `{series, acc}`; `acc` is the worker's counter state.
  """
  @spec worker(
          map() | nil,
          map(),
          window(),
          {[map()], [map()]},
          {pos_integer(), non_neg_integer()}
        ) ::
          {[series()], map()}
  def worker(acc, worker, window, {counts, latency}, {step, keep}) do
    labels = %{"cloudflare.account" => worker.account, "cloudflare.script" => worker.script}

    by =
      group(counts, step, fn row ->
        sum = row["sum"] || %{}
        status = to_string(get_in(row, ["dimensions", "status"]) || "unknown")

        [
          {"requests|" <> status, sum["requests"]},
          {"errors", sum["errors"]},
          {"subrequests", sum["subrequests"]}
        ]
      end)

    {series, acc, changed} = counters(acc, by, window, {step, keep}, &worker_series(&1, labels))
    {series ++ gauges(latency, changed, labels, step), acc}
  end

  defp worker_series("requests|" <> status, labels),
    do: request("cloudflare.worker.requests", Map.put(labels, "cloudflare.status", status))

  defp worker_series(key, labels), do: request("cloudflare.worker." <> key, labels)

  defp request(name, labels),
    do: %{name: name, kind: "counter", unit: "{request}", labels: labels}

  @doc "The request series of a zone per status class, as `worker/5`."
  @spec zone(map() | nil, map(), window(), [map()]) :: {[series()], map()}
  def zone(acc, zone, window, rows) do
    by =
      group(rows, @minute, fn row ->
        [{status_class(get_in(row, ["dimensions", "edgeResponseStatus"])), row["count"]}]
      end)

    {series, acc, _} =
      counters(acc, by, window, {@minute, keep()}, fn class ->
        labels = Map.put(zone_labels(zone), "http.response.status_class", class)
        request("cloudflare.zone.requests", labels)
      end)

    {series, acc}
  end

  @doc """
  The security event series of a zone per action and source, from stored firewall events
  (`Ket.Cloudflare.Events.security/3` rows `%{minute, action, source, count}`), as `worker/5`.
  """
  @spec security(map() | nil, map(), window(), [map()]) :: {[series()], map()}
  def security(acc, zone, window, rows) do
    by =
      Enum.reduce(rows, %{}, fn r, by ->
        add(by, "#{r.action}|#{r.source}", r.minute, r.count)
      end)

    {series, acc, _} =
      counters(acc, by, window, {@minute, keep()}, fn key ->
        [action, source] = String.split(key, "|", parts: 2)

        %{
          name: "cloudflare.security.events",
          kind: "counter",
          unit: "{event}",
          labels:
            Map.merge(zone_labels(zone), %{
              "cloudflare.action" => action,
              "cloudflare.source" => source
            })
        }
      end)

    {series, acc}
  end

  defp zone_labels(zone),
    do: %{"cloudflare.account" => zone.account, "cloudflare.zone" => zone.name}

  defp status_class(s) when is_integer(s) and s in 100..599, do: "#{div(s, 100)}xx"
  defp status_class(_), do: "other"

  @doc """
  Errors over requests of a worker in the last #{@ratio_minutes} minutes before minute `to` (from its counter state);
  nil without requests.
  """
  @spec error_ratio(map() | nil, non_neg_integer()) :: float() | nil
  def error_ratio(acc, to) do
    recent = fn prefix ->
      for {key, [_base, first, incs, _seen]} <- acc || %{},
          String.starts_with?(key, prefix),
          {n, i} <- Enum.with_index(incs, first),
          i >= to - @ratio_minutes,
          reduce: 0,
          do: (sum -> sum + n)
    end

    case recent.("requests|") do
      0 -> nil
      requests -> recent.("errors") / requests
    end
  end

  # --- counters -----------------------------------------------------------------------------------------------------

  # rows → %{series key => %{step index => count}}
  defp group(rows, step, keys) do
    for row <- rows, i = at(row, step), {key, n} <- keys.(row), reduce: %{} do
      by -> add(by, key, i, count(n))
    end
  end

  defp add(by, key, i, n),
    do: Map.update(by, key, %{i => n}, &Map.update(&1, i, n, fn old -> old + n end))

  defp count(n) when is_number(n) and n > 0, do: round(n)
  defp count(_), do: 0

  defp at(row, step) do
    d = row["dimensions"] || %{}

    case DateTime.from_iso8601(to_string(d["datetimeMinute"] || d["datetimeHour"])) do
      {:ok, t, _} -> t |> DateTime.to_unix(:millisecond) |> div(step)
      _ -> nil
    end
  end

  defp counters(acc, by, {from, to}, {step, keep}, series) do
    acc = acc || %{}
    # an hour that a live series cuts short still has its row at the hour's start
    window = {div(from, step), div(to + step - 1, step)}
    keys = Enum.uniq(Map.keys(acc) ++ Map.keys(by)) |> Enum.sort()

    moved =
      for key <- keys,
          m = advance(acc[key], window, by[key] || %{}, {keep, div(@idle_ms, step)}),
          do: {key, m}

    out =
      for {key, {start, points, _}} <- moved, start != nil or points != [] do
        at0 = if start, do: [{start * step - @minute, 0}], else: []
        points = at0 ++ for({i, total, _} <- points, do: {i * step, total})
        Map.put(series.(key), :points, points)
      end

    changed = for {_, {_, points, _}} <- moved, {i, _, true} <- points, into: MapSet.new(), do: i
    {out, Map.new(moved, fn {key, {_, _, state}} -> {key, state} end), changed}
  end

  @doc """
  Puts the counts `fresh` (`%{index => count}`; an index without one is 0) of window `{from, to}` (indexes, end
  exclusive) into a counter state. `keep`: how many indexes before `to` stay correctable, `idle`: how many without a
  row end the series. `{first index of a new or earlier start | nil, [{index, total, count changed?}], state}`, or nil
  when there is no series (yet, or any more).
  """
  @spec advance(list() | nil, window(), map(), {non_neg_integer(), pos_integer()}) ::
          {integer() | nil, [{integer(), integer(), boolean()}], list()} | nil
  def advance(state, {from, to}, fresh, {keep, idle}) do
    fresh = Map.filter(fresh, fn {i, _} -> i >= from and i < to end)
    seen = fresh |> Map.keys() |> Enum.max(fn -> nil end)

    cond do
      state == nil and seen == nil ->
        nil

      state == nil ->
        first = fresh |> Map.keys() |> Enum.min()
        put([0, first, [], seen], first, {from, to}, fresh, {true, keep})

      to - max(List.last(state), seen || 0) > idle ->
        nil

      true ->
        [_, start, _, _] = state = resume(state, from, seen)
        first = fresh |> Map.keys() |> Enum.min(fn -> start end) |> min(start)
        put(state, first, {from, to}, fresh, {first < start, keep})
    end
  end

  # minutes nobody read (Ket was down for longer than the catch-up): the total goes on after them
  defp resume([base, start, incs, last], from, seen) do
    last = max(last, seen || last)

    if from > start + length(incs),
      do: [base + Enum.sum(incs), from, [], last],
      else: [base, start, incs, last]
  end

  defp put([base, start, incs, seen], first, {from, to}, fresh, {new?, keep}) do
    old = incs |> Enum.with_index(start) |> Map.new(fn {n, i} -> {i, n} end)
    stop = max(to, start + length(incs))

    now =
      for i <- first..(stop - 1)//1 do
        {i, if(i >= from and i < to, do: Map.get(fresh, i, 0), else: Map.get(old, i, 0))}
      end

    {points, _} =
      Enum.flat_map_reduce(now, {base, base}, fn {i, n}, {total, before} ->
        total = total + n
        before = before + Map.get(old, i, 0)
        moved? = old[i] != n
        {if(moved? or total != before, do: [{i, total, moved?}], else: []), {total, before}}
      end)

    {folded, kept} = Enum.split_while(now, fn {i, _} -> i < to - keep end)
    sum = Enum.reduce(folded, base, fn {_, n}, acc -> acc + n end)
    state = [sum, first + length(folded), Enum.map(kept, &elem(&1, 1)), seen]
    {if(new?, do: first), points, state}
  end

  # quantiles are read again with every window: only the minutes whose requests moved are written again
  defp gauges(rows, changed, labels, step) do
    for {field, name, quantile} <- @latency,
        points =
          for(
            row <- rows,
            i = at(row, step),
            MapSet.member?(changed, i),
            v = get_in(row, ["quantiles", field]),
            is_number(v),
            do: {i * step, v}
          ),
        points != [] do
      %{
        name: name,
        kind: "gauge",
        unit: "us",
        labels: Map.put(labels, "quantile", quantile),
        points: Enum.sort(points)
      }
    end
  end
end
