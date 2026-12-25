defmodule Ket.Krm.StorageTest do
  # #552 (26 §12, 11 §8): krm_samples, krm_series and krm_rollups on every shared-suite backend (ClickHouse, DuckDB;
  # Doris through its DDL and statement goldens). Ingest entries go through the batcher's encoding (Ket.Ingest.Rows);
  # Ket.Krm.Rollup rolls them up at 1 m, 1 h and 1 d and re-rolls late data, matching a reference computed here; TTLs
  # expire per row; Ket.Krm.Read routes by step and draws gaps.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Analytics.Janitor
  alias Ket.Ingest.Rows
  alias Ket.Krm.{Ingest, IngestState, Monitor, Read, Rollup}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy

  @min 60_000
  @hour 3_600_000

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    IngestState.reset()
    {:ok, bin} = Ket.ID.decode(env.id, "env")

    m = %Monitor{
      id: Ket.ID.encode("krm", <<System.unique_integer([:positive])::128>>),
      env_id: env.id,
      name: "web-1"
    }

    now = System.os_time(:millisecond)
    # the previous whole hour and the current one so far
    base = now - Integer.mod(now, @hour) - @hour

    %{
      fx: fx,
      env: env,
      uuid: Ecto.UUID.cast!(bin),
      m: m,
      now: now,
      base: base,
      opts: [conn: fx.w, database: fx.db]
    }
  end

  defp def_(c, name, kind, labels \\ %{}) do
    [h] = Ket.Wire.krm_series_hashes([{name, Enum.to_list(Map.put(labels, "monitor", c.m.name))}])
    %{name: name, kind: kind, unit: "", labels: labels, hash: h}
  end

  defp write!(c, items, patch \\ fn e -> e end) do
    {entries, _} = Ingest.samples(c.m, items, c.now)

    for {table, es} <- entries |> Enum.map(patch) |> Enum.group_by(&Rows.table/1) do
      {_n, data} = Rows.encode(table, c.env.id, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end
  end

  defp q(c, sql, params \\ %{}) do
    {:ok, %{rows: rows}} = Ket.Analytics.query({sql, Map.put(params, "e", c.uuid)}, conn: c.fx.w)
    rows
  end

  defp final(c, t), do: Ket.Analytics.dialect().final("#{c.fx.db}.#{t}")

  # a gauge every 10 s over two hours with a hole at minute 30, a counter with a reset, a gap point in the hole
  defp fixture!(c) do
    :rand.seed(:exsss, {1, 2, 3})
    cpu = def_(c, "system.cpu.utilization", "gauge", %{"cpu" => "total"})
    net = def_(c, "system.network.io", "counter")
    hole = c.base + 30 * @min

    gauge =
      for ts <- c.base..(c.base + 2 * @hour - 1)//10_000,
          ts < hole or ts >= hole + @min,
          do: {ts, Float.round(:math.exp(:rand.normal(1.0, 0.8)), 4)}

    counter =
      for {ts, i} <- Enum.with_index(c.base..(c.base + 2 * @hour - 1)//30_000),
          do: {ts, if(i < 100, do: 1000.0 + 7 * i, else: 3.0 * (i - 99))}

    ts_in = fn {ts, _} -> ts <= c.now end
    gauge = Enum.filter(gauge, ts_in)
    counter = Enum.filter(counter, ts_in)

    items =
      for({ts, v} <- gauge, do: {cpu, {ts, v, nil, nil, nil, nil}}) ++
        for({ts, v} <- counter, do: {net, {ts, v, nil, nil, nil, nil}}) ++
        [{def_(c, Ingest.gap_metric(), "gauge"), {hole + 5_000, 1, nil, nil, nil, nil}}]

    write!(c, items)
    %{cpu: cpu, net: net, gauge: gauge, counter: counter, hole: hole}
  end

  defp by(points, step),
    do: Enum.group_by(points, fn {ts, _} -> ts - Integer.mod(ts, step) end, &elem(&1, 1))

  defp rollups(c, res, metric) do
    q(
      c,
      """
      SELECT toUnixTimestamp64Milli(ts), v_min, v_max, v_sum, v_count, v_first, v_last, v_p95, approx
      FROM #{final(c, "krm_rollups")}
      WHERE env_id = {e:UUID} AND res = {res:UInt32} AND metric = {m:String} ORDER BY ts
      """,
      %{"res" => res, "m" => metric}
    )
    |> Enum.map(fn [ts | rest] -> [Rollup.int(ts) | Enum.map(rest, &Rollup.num/1)] end)
  end

  defp close?(a, b, tol \\ 1.0e-9), do: abs(a - b) <= tol * max(abs(b), 1.0)

  test "the three tables round-trip; rollups match the reference, late data re-rolls every level",
       c do
    fx = fixture!(c)
    {:ok, n} = Rollup.reroll(c.env.id, c.m.id, c.base, c.now, c.opts)
    assert n > 0

    samples =
      q(
        c,
        "SELECT metric, kind, value, v_count, retention_h FROM #{final(c, "krm_samples")} WHERE env_id = {e:UUID} ORDER BY metric, ts"
      )

    assert length(samples) == length(fx.gauge) + length(fx.counter) + 1

    assert ["system.cpu.utilization", "gauge", _, 1, 72] =
             Enum.find(samples, &(hd(&1) == "system.cpu.utilization"))

    series =
      q(
        c,
        "SELECT metric, kind, retention_h FROM #{final(c, "krm_series")} WHERE env_id = {e:UUID} ORDER BY metric"
      )

    assert series == [
             ["krm.buffer.gap", "gauge", 43_800],
             ["system.cpu.utilization", "gauge", 43_800],
             ["system.network.io", "counter", 43_800]
           ]

    parity(series, :series)

    # 1 m: exact min, max, sum, count, first, last and nearest-rank p95
    ref = by(fx.gauge, @min)
    got = rollups(c, 60, "system.cpu.utilization")
    assert length(got) == map_size(ref)

    for [ts, mn, mx, sum, n, first, last, p95, approx] <- got do
      vs = ref[ts]

      assert {mn, mx, n, first, last, approx} ==
               {Enum.min(vs), Enum.max(vs), length(vs), hd(vs), List.last(vs), 0.0}

      assert close?(sum, Enum.sum(vs))
      assert p95 == Rollup.nearest(vs, 0.95)
    end

    # 1 h: sums of the minutes, p95 from the merged sketch within 2 % of the exact one
    for [ts, mn, mx, sum, n, _f, _l, p95, 1.0] <- rollups(c, 3600, "system.cpu.utilization") do
      vs = by(fx.gauge, @hour)[ts]
      assert {mn, mx, n} == {Enum.min(vs), Enum.max(vs), length(vs)}
      assert close?(sum, Enum.sum(vs))
      assert abs(p95 - Rollup.nearest(vs, 0.95)) / Rollup.nearest(vs, 0.95) <= 0.02
    end

    # counters: the increase per bucket, resets counted from zero, across bucket edges
    increase = fx.counter |> Enum.map(&elem(&1, 1)) |> Rollup.increase()

    for res <- [60, 3600, 86_400] do
      total = rollups(c, res, "system.network.io") |> Enum.map(&Enum.at(&1, 3)) |> Enum.sum()
      assert close?(total, increase), "res #{res}"
    end

    # each backend's fixture ends at its own wall clock: only the whole hour compares
    whole = for [ts | rest] <- got, ts < c.base + @hour, do: [ts - c.base | rest]
    parity(whole, :rollup_1m)

    # a late point in an old minute: one re-roll fixes 1 m, 1 h and 1 d
    late = c.base + 5 * @min + 1234
    write!(c, [{fx.cpu, {late, 1000.0, nil, nil, nil, nil}}])
    {:ok, _} = Rollup.reroll(c.env.id, c.m.id, late, late, c.opts)

    minute = late - Integer.mod(late, @min)

    assert [[^minute, _, 1000.0, _, n1 | _]] =
             Enum.filter(rollups(c, 60, "system.cpu.utilization"), &(hd(&1) == minute))

    assert n1 == length(by(fx.gauge, @min)[minute]) + 1
    assert [[_, _, 1000.0, _, nh | _] | _] = rollups(c, 3600, "system.cpu.utilization")
    assert nh == length(by(fx.gauge, @hour)[c.base]) + 1

    assert Enum.any?(rollups(c, 86_400, "system.cpu.utilization"), fn [_, _, mx | _] ->
             mx == 1000.0
           end)
  end

  test "aggregated windows: p95 is the window's (approx), the sketch weights the window", c do
    cpu = def_(c, "system.cpu.utilization", "gauge")
    ts = c.base + 7 * @min

    write!(c, [
      {cpu, {ts, 512.5, 500.0, 530.0, 10, 529.0}},
      {cpu, {ts + 10_000, 600.0, nil, nil, nil, nil}}
    ])

    {:ok, _} = Rollup.reroll(c.env.id, c.m.id, ts, ts + 10_000, c.opts)

    assert [[^ts, 500.0, 600.0, sum, 11.0, 512.5, 600.0, 600.0, 1.0]] =
             rollups(c, 60, "system.cpu.utilization")

    assert close?(sum, 5725.0)

    # the hour's p95 comes from the sketch: avg × 9, p95 × 1 of the window and the plain point
    assert [[_, 500.0, 600.0, _, 11.0, _, _, p95, 1.0]] =
             rollups(c, 3600, "system.cpu.utilization")

    assert abs(p95 - 600.0) / 600.0 <= 0.02
  end

  test "TTL per row: retention_h decides, not the table", c do
    cpu = def_(c, "system.cpu.utilization", "gauge")
    old = c.now - 3 * @hour

    write!(c, [{cpu, {old, 1.0, nil, nil, nil, nil}}], fn {k, col} ->
      {k, %{col | retention_h: 1}}
    end)

    write!(c, [{cpu, {old + 1, 2.0, nil, nil, nil, nil}}], fn {k, col} ->
      {k, %{col | retention_h: 5}}
    end)

    case c.backend do
      :clickhouse -> F.exec!(c.fx, "OPTIMIZE TABLE #{c.fx.db}.krm_samples FINAL")
      _ -> {:ok, _} = Janitor.run(DateTime.utc_now(), conn: c.fx.w)
    end

    assert q(c, "SELECT value FROM #{final(c, "krm_samples")} WHERE env_id = {e:UUID}") == [[2.0]]
  end

  test "Read: routing by step, aggregations and gap points", c do
    fx = fixture!(c)
    {:ok, _} = Rollup.reroll(c.env.id, c.m.id, c.base, c.now, c.opts)
    q = %{metric: "system.cpu.utilization", from: c.base, to: c.base + @hour, now: c.now}

    {:ok, raw} = Read.query(c.env.id, Map.merge(q, %{step: 10, agg: "avg"}), c.opts)
    assert raw.segments == [%{res: 0, from: c.base, to: c.base + @hour}]
    assert [%{labels: %{"cpu" => "total"}, points: points, monitor_id: mid}] = raw.series
    assert mid == c.m.id
    assert [c.base, elem(hd(fx.gauge), 1)] == hd(points)
    assert [fx.hole, nil] in points

    {:ok, m1} = Read.query(c.env.id, Map.merge(q, %{step: 60, agg: "p95"}), c.opts)
    assert [%{res: 60}] = m1.segments
    [%{points: pts}] = m1.series
    ref = by(fx.gauge, @min)
    for [ts, v] <- pts, v != nil, do: assert(v == Rollup.nearest(ref[ts], 0.95))
    assert [fx.hole, nil] in pts
    assert length(pts) == 60

    {:ok, h1} = Read.query(c.env.id, Map.merge(q, %{step: 3600, agg: "max"}), c.opts)
    assert [%{points: [[ts, mx]]}] = h1.series
    assert {ts, mx} == {c.base, Enum.max(by(fx.gauge, @hour)[c.base])}

    {:ok, inc} =
      Read.query(
        c.env.id,
        %{q | metric: "system.network.io"} |> Map.merge(%{step: 3600, agg: "increase"}),
        c.opts
      )

    assert [%{points: [[_, v]]}] = inc.series
    first_hour = for {ts, x} <- fx.counter, ts < c.base + @hour, do: x
    assert close?(v, Rollup.increase(first_hour))

    parity(Enum.map(pts, fn [ts, v] -> [ts - c.base, v] end), :read_p95)
    assert {:error, %{code: :invalid_input}} = Read.query(c.env.id, %{q | metric: ""}, c.opts)

    # a read that reaches the row cap is an error, never a silently cut series list
    assert {:error, %{code: :invalid_input}} =
             Read.query(c.env.id, Map.merge(q, %{step: 10, agg: "avg"}), [max_rows: 1] ++ c.opts)
  end
end
