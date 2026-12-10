defmodule Ket.Krm.SelfReport do
  @moduledoc """
  Ket's internals under the node's self-monitor (26 §10.3): written straight into the KRM tables (`Ket.Krm.Ingest`
  `samples/3` and the `krm` WAL record kind), no round trip through the socket. `Ket.Krm.Local` runs it every 10 s
  on each node whose self-monitor is enabled, with or without the KRM binary.

  | Group | Metrics |
  |---|---|
  | BEAM | `beam.scheduler.utilization` (`scheduler`, `type` normal/cpu/io) and `.total`, `beam.run_queue` (`type`), `beam.reductions`, `beam.memory` (`type`), `beam.processes`, `beam.ports`, `beam.atoms` and their `.limit`, `beam.gc`, `beam.io` (`direction`), `beam.ets.tables`, `beam.ets.memory` (`table`, top 20), `beam.message_queue.max` (`process`: the registered name or a hash of the pid) |
  | Ket | every family of Ket's Prometheus endpoint (`Ket.Telemetry.all/0`, the #125 source, so both agree) under its dotted name (`ket.ingest.wal.bytes`, `ket.oban.queue.depth`, `ket.http.requests.total`, `ket.scripts.hook_cache.total`, ...); a histogram as `<name>.p95` of the last window and the `<name>.count` counter; plus `ket.roles.up` (`role`) and `ket.oban.queue.oldest_age` (`queue`, seconds) |
  | App DB | `ket.app_db.*` (`adapter`): Postgres connections and `.max`, transactions, rollbacks, deadlocks, cache hit ratio, size, replication lag on a replica; SQLite file and WAL size; the Ecto pool queue time p95 is `ket.repo.*.queue.duration.ms.p95` from the Ket group |
  | Analytics | `Ket.Analytics.health/1` (`ket.analytics.*`, label `backend`) |
  | workerd | `ket.workerd.processes` and `ket.workerd.inflight` (`pool`, `state`), `ket.scripts.process.restarts.total`, `ket.scripts.breakers.open` (from the Ket group) |

  Per-process RSS and CPU of `beam.smp`, `workerd` and `ket-symbolizer` come from KRM's own process watches.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Krm.{Ingest, Monitor}

  @top 20

  @typedoc "`{name, kind, unit, labels, value}`"
  @type point :: {String.t(), String.t(), String.t(), %{String.t() => String.t()}, number()}

  @doc "The first state of `collect/2` (it keeps scheduler wall times and histogram buckets between windows)."
  @spec init() :: map()
  def init, do: %{sched: nil, hist: %{}}

  @doc """
  Collects every group: `{points, state}`. `opts[:analytics]` goes to `Ket.Analytics.health/1`; `opts[:app_db]`
  false skips the app DB queries.
  """
  @spec collect(map(), keyword()) :: {[point()], map()}
  def collect(prev, opts \\ []) do
    {sched, sched_state} = schedulers(prev.sched)
    {ket, hist} = telemetry(prev.hist)

    points =
      beam() ++
        sched ++
        ket ++
        roles() ++
        if(Keyword.get(opts, :app_db, true), do: oban_age() ++ app_db(), else: []) ++
        analytics(opts[:analytics] || [])

    {points, %{sched: sched_state, hist: hist}}
  end

  @doc """
  Collects and writes one report for monitor `m`, re-read first: `{:ok, state, monitor}` (the fresh row) or
  `{:error, Ket.Error}` (the monitor was deleted or disabled, as for an agent request; WAL pressure).
  """
  @spec report(Monitor.t(), map(), keyword()) ::
          {:ok, map(), Monitor.t()} | {:error, Ket.Error.t()}
  def report(%Monitor{id: id}, prev, opts \\ []) do
    with {:ok, m} <- Ket.Krm.agent_monitor(%{monitor_id: id}) do
      {points, state} = collect(prev, opts)

      with :ok <- write(m, points) do
        {:ok, m} = Ket.Krm.contact(m)
        {:ok, state, m}
      end
    end
  end

  @doc "Writes `points` as samples of `m` at `now` (ms) through the KRM write path."
  @spec write(Monitor.t(), [point()], integer()) :: :ok | {:error, Ket.Error.t()}
  def write(%Monitor{} = m, points, now \\ System.os_time(:millisecond)) do
    hashes =
      Ket.Wire.krm_series_hashes(
        for {name, _, _, labels, _} <- points,
            do: {name, labels |> Map.put("monitor", m.name) |> Enum.to_list()}
      )

    items =
      for {{name, kind, unit, labels, value}, hash} <- Enum.zip(points, hashes),
          do:
            {%{name: name, kind: kind, unit: unit, labels: labels, hash: hash},
             {now, value, nil, nil, nil, nil}}

    {entries, _stats} = Ingest.samples(m, items, now)
    Ingest.append(m.env_id, entries)
  end

  ## BEAM

  defp beam do
    mem = :erlang.memory()
    {{:input, input}, {:output, output}} = :erlang.statistics(:io)
    {gcs, _words, _} = :erlang.statistics(:garbage_collection)
    {reductions, _} = :erlang.statistics(:reductions)
    {normal, [dirty_cpu, dirty_io]} = Enum.split(:erlang.statistics(:run_queue_lengths_all), -2)

    counts =
      for {name, unit, count, limit} <- [
            {"processes", "process", :process_count, :process_limit},
            {"ports", "port", :port_count, :port_limit},
            {"atoms", "atom", :atom_count, :atom_limit}
          ],
          {suffix, what} <- [{"", count}, {".limit", limit}],
          do: gauge("beam.#{name}#{suffix}", "{#{unit}}", %{}, :erlang.system_info(what))

    [
      gauge("beam.run_queue", "{task}", %{"type" => "normal"}, Enum.sum(normal)),
      gauge("beam.run_queue", "{task}", %{"type" => "dirty_cpu"}, dirty_cpu),
      gauge("beam.run_queue", "{task}", %{"type" => "dirty_io"}, dirty_io),
      counter("beam.reductions", "{reduction}", %{}, reductions),
      counter("beam.gc", "{collection}", %{}, gcs),
      counter("beam.io", "By", %{"direction" => "in"}, input),
      counter("beam.io", "By", %{"direction" => "out"}, output),
      gauge("beam.ets.tables", "{table}", %{}, length(:ets.all()))
    ] ++
      for(
        type <- [:total, :processes, :binary, :ets, :atom, :code, :system],
        do: gauge("beam.memory", "By", %{"type" => to_string(type)}, mem[type])
      ) ++ counts ++ ets_top() ++ max_queue()
  end

  defp ets_top do
    words = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.flat_map(fn t ->
      case {:ets.info(t, :name), :ets.info(t, :memory)} do
        {name, n} when is_atom(name) and is_integer(n) -> [{to_string(name), n * words}]
        _ -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {name, sizes} -> {name, Enum.sum(sizes)} end)
    |> Enum.sort_by(fn {name, bytes} -> {-bytes, name} end)
    |> Enum.take(@top)
    |> Enum.map(fn {name, bytes} -> gauge("beam.ets.memory", "By", %{"table" => name}, bytes) end)
  end

  defp max_queue do
    {pid, len} =
      Enum.reduce(Process.list(), {nil, -1}, fn p, {_, best} = acc ->
        case Process.info(p, :message_queue_len) do
          {:message_queue_len, n} when n > best -> {p, n}
          _ -> acc
        end
      end)

    if pid,
      do: [gauge("beam.message_queue.max", "{message}", %{"process" => who(pid)}, len)],
      else: []
  end

  # a registered name, else a hash: pids are not stable series labels
  defp who(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) and name != [] -> inspect(name)
      _ -> "pid:" <> Integer.to_string(:erlang.phash2(pid), 16)
    end
  end

  # scheduler wall time (the flag is on while `Ket.Krm.Local` lives): busy share per scheduler since the last window
  defp schedulers(prev) do
    case :erlang.statistics(:scheduler_wall_time_all) do
      :undefined ->
        {[], nil}

      now ->
        now = Enum.sort(now)
        {utilization(prev, now), now}
    end
  end

  defp utilization(nil, _now), do: []

  defp utilization(prev, now) do
    normal = :erlang.system_info(:schedulers)
    dirty_cpu = :erlang.system_info(:dirty_cpu_schedulers)

    per =
      for {{id, a0, t0}, {id, a1, t1}} <- Enum.zip(prev, now), t1 > t0 do
        type =
          cond do
            id <= normal -> "normal"
            id <= normal + dirty_cpu -> "cpu"
            true -> "io"
          end

        {id, type, (a1 - a0) / (t1 - t0), a1 - a0, t1 - t0}
      end

    {active, total} =
      Enum.reduce(per, {0, 0}, fn
        {_, "normal", _, a, t}, {sa, st} -> {sa + a, st + t}
        _, acc -> acc
      end)

    for(
      {id, type, u, _, _} <- per,
      do:
        gauge(
          "beam.scheduler.utilization",
          "1",
          %{"scheduler" => to_string(id), "type" => type},
          u
        )
    ) ++
      if total > 0,
        do: [gauge("beam.scheduler.utilization.total", "1", %{}, active / total)],
        else: []
  end

  ## Ket (Peep, the #125 source)

  defp telemetry(prev) do
    Enum.reduce(Ket.Telemetry.all(), {[], %{}}, fn {name, type, series}, acc ->
      Enum.reduce(series, acc, fn {tags, value}, {points, hist} ->
        family(type, name, labels(tags), value, prev, points, hist)
      end)
    end)
  end

  defp family(:histogram, name, labels, buckets, prev, points, hist) when is_map(buckets) do
    key = {name, labels}
    delta = delta(buckets, Map.get(prev, key, %{}))
    count = buckets |> Map.delete(:sum) |> Map.values() |> Enum.sum()
    p95 = p95(delta)

    points = [counter("#{name}.count", "{observation}", labels, count) | points]
    points = if p95, do: [gauge("#{name}.p95", unit(name), labels, p95) | points], else: points
    {points, Map.put(hist, key, buckets)}
  end

  defp family(type, name, labels, value, _prev, points, hist) when is_number(value) do
    kind = if type == :counter, do: "counter", else: "gauge"
    {[{name, kind, unit(name), labels, value} | points], hist}
  end

  defp family(_type, _name, _labels, _value, _prev, points, hist), do: {points, hist}

  defp labels(tags) do
    for {k, v} <- tags, v != nil, into: %{}, do: {to_string(k), to_string(v)}
  end

  defp unit(name) do
    cond do
      String.ends_with?(name, ".ms") -> "ms"
      String.ends_with?(name, ".bytes") -> "By"
      true -> ""
    end
  end

  defp delta(now, prev) do
    for {k, n} <- now, k != :sum, into: %{}, do: {k, n - Map.get(prev, k, 0)}
  end

  @doc false
  # the 95th percentile upper bound of Peep buckets (`"1.5" => count`, `:infinity`), nil without observations
  def p95(buckets) do
    finite =
      for {k, n} <- buckets, is_binary(k), n > 0 do
        {bound, _} = Float.parse(k)
        {bound, n}
      end
      |> Enum.sort()

    total = Enum.sum(Enum.map(finite, &elem(&1, 1))) + max(Map.get(buckets, :infinity, 0), 0)

    if total > 0, do: bound_at(finite, 0.95 * total)
  end

  # the first bound whose cumulative count reaches target; past the last finite bucket, the last bound
  defp bound_at(finite, target) do
    Enum.reduce_while(finite, 0, fn {bound, n}, seen ->
      if seen + n >= target, do: {:halt, {:found, bound}}, else: {:cont, seen + n}
    end)
    |> case do
      {:found, bound} -> bound
      _ -> finite |> List.last() |> then(&(&1 && elem(&1, 0)))
    end
  end

  defp roles do
    for role <- Keyword.get(Application.get_env(:ket, :boot, []), :roles) || [],
        do:
          gauge(
            "ket.roles.up",
            "1",
            %{"role" => to_string(role)},
            if(node() in Ket.Cluster.members(role), do: 1, else: 0)
          )
  end

  defp oban_age do
    now = DateTime.utc_now()

    for {queue, oldest} <-
          Ket.Repo.all(
            from(j in Oban.Job,
              where: j.state == "available",
              group_by: j.queue,
              select: {j.queue, min(j.scheduled_at)}
            )
          ),
        oldest != nil,
        do:
          gauge(
            "ket.oban.queue.oldest_age",
            "s",
            %{"queue" => queue},
            max(DateTime.diff(now, oldest, :millisecond), 0) / 1000
          )
  rescue
    _ -> []
  end

  ## app DB

  @pg """
  SELECT d.numbackends, current_setting('max_connections')::int, d.xact_commit, d.xact_rollback, d.deadlocks,
         d.blks_hit, d.blks_read, pg_database_size(current_database()),
         CASE WHEN pg_is_in_recovery()
              THEN EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp())::float8 END
  FROM pg_stat_database d WHERE d.datname = current_database()
  """

  defp app_db do
    case Ket.Repo.dialect() do
      :postgres -> postgres()
      :sqlite -> sqlite()
    end
  rescue
    _ -> []
  end

  defp postgres do
    l = %{"adapter" => "postgres"}

    case Ket.Repo.query(@pg, []) do
      {:ok, %{rows: [[conns, max, commits, rollbacks, deadlocks, hit, read, size, lag]]}} ->
        [
          gauge("ket.app_db.connections", "{connection}", l, conns),
          gauge("ket.app_db.connections.max", "{connection}", l, max),
          counter("ket.app_db.transactions", "{transaction}", l, commits),
          counter("ket.app_db.rollbacks", "{transaction}", l, rollbacks),
          counter("ket.app_db.deadlocks", "{deadlock}", l, deadlocks),
          gauge("ket.app_db.size", "By", l, size)
        ] ++
          if(hit + read > 0,
            do: [gauge("ket.app_db.cache_hit_ratio", "1", l, hit / (hit + read))],
            else: []
          ) ++
          if(is_number(lag), do: [gauge("ket.app_db.replication_lag", "s", l, lag)], else: [])

      _ ->
        []
    end
  end

  # the database file of a file or embedded-replica libSQL app DB; a remote one has none
  # sobelow_skip ["Traversal.FileModule"]
  defp sqlite do
    l = %{"adapter" => "sqlite"}

    %{rows: rows} = Ket.Repo.query!("PRAGMA database_list")

    case Enum.find_value(rows, fn
           [_seq, "main", file | _] -> file
           _ -> nil
         end) do
      path when is_binary(path) and path != "" ->
        files = [{"ket.app_db.size", path}, {"ket.app_db.wal.size", path <> "-wal"}]

        for {name, file} <- files,
            {:ok, %{size: n}} <- [File.stat(file)],
            do: gauge(name, "By", l, n)

      _ ->
        []
    end
  end

  ## analytics

  defp analytics(opts) do
    backend = to_string(Ket.Analytics.name())

    for {name, labels, value} <- Ket.Analytics.health(opts),
        is_number(value),
        do: gauge(name, unit(name), Map.put(labels, "backend", backend), value)
  rescue
    _ -> []
  end

  defp gauge(name, unit, labels, value), do: {name, "gauge", unit, labels, value}
  defp counter(name, unit, labels, value), do: {name, "counter", unit, labels, value}
end
