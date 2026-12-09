defmodule Ket.Krm.SketchTest do
  # #552 (26 §12.2, §12.3): the `hist` sketch (p95 within 2 %, merge), the rollup's counter increase and nearest-rank
  # p95, and resolution routing by step and retention.
  use ExUnit.Case, async: true

  alias Ket.Krm.{Read, Retention, Rollup, Sketch}

  defp exact(values, q), do: Rollup.nearest(values, q)

  # the bucket's representative is within α of every value in it (a value on a bucket edge: exactly α)
  defp rel(a, b), do: abs(a - b) / abs(b) - 1.0e-12

  setup do
    :rand.seed(:exsss, {5, 5, 2})
    :ok
  end

  test "p95 from the sketch is within 2 % of the exact one over skewed data" do
    for gen <- [
          fn -> :math.exp(:rand.normal(3.0, 1.5)) end,
          fn -> :rand.uniform() * 100 end,
          fn -> 1.0e6 + :rand.uniform(1000) end,
          fn -> :rand.uniform(4) * 0.25 end
        ] do
      values = for _ <- 1..20_000, do: gen.()
      s = Sketch.from_values(values)
      assert Sketch.count(s) == 20_000

      for q <- [0.5, 0.95, 0.99] do
        assert rel(Sketch.quantile(s, q), exact(values, q)) <= 0.02
      end
    end
  end

  test "merging sketches equals the sketch of every value; weights count" do
    a = for _ <- 1..5000, do: :math.exp(:rand.normal(2.0, 1.0))
    b = for _ <- 1..5000, do: :math.exp(:rand.normal(4.0, 0.5))

    merged = Sketch.merge(Sketch.from_values(a), Sketch.from_values(b))
    assert merged == Sketch.from_values(a ++ b)

    assert Sketch.merge_all([Sketch.from_values(a), Sketch.from_values(b), Sketch.new()]) ==
             merged

    assert rel(Sketch.quantile(merged, 0.95), exact(a ++ b, 0.95)) <= 0.02

    assert Sketch.from_values([{10.0, 3}, {20.0, 1}]) ==
             Sketch.from_values([10.0, 10.0, 10.0, 20.0])

    # values ≤ 0 count in bucket 0; quantiles clamp to [lo, hi]
    s = Sketch.from_values([0, -1, 5.0])
    assert Sketch.count(s) == 3
    assert Sketch.quantile(s, 1.0, -1, 5.0) <= 5.0
    assert Sketch.quantile(Sketch.new(), 0.95) == nil
  end

  test "a range wider than 128 buckets collapses its lowest buckets and keeps the high quantiles" do
    values = for i <- 1..10_000, do: :math.pow(1.001, i)
    s = Sketch.from_values(values)
    assert length(elem(s, 1)) == 128
    assert rel(Sketch.quantile(s, 0.95), exact(values, 0.95)) <= 0.02
  end

  test "counter increase counts resets from zero; nearest rank" do
    assert Rollup.increase([nil, 10.0, 15.0, 3.0, 8.0]) == 13.0
    assert Rollup.increase([5.0]) == 0.0
    assert Rollup.nearest(Enum.to_list(1..20), 0.95) == 19.0
    assert Rollup.nearest([7], 0.95) == 7.0
  end

  test "routing: the coarsest res ≤ step, stitched to coarser levels past retention" do
    r = Retention.compile(nil)
    now = 1_800_000_000_000
    h = 3_600_000
    day = 24 * h
    raw = now - Retention.hours(r, "m", "raw") * h
    m1 = now - Retention.hours(r, "m", "1m") * h
    h1 = now - Retention.hours(r, "m", "1h") * h

    assert Read.segments(now - h, now, 10, {now, r, "m"}) == [{0, now - h, now}]
    assert Read.segments(now - h, now, 60, {now, r, "m"}) == [{60, now - h, now}]
    assert Read.segments(now - h, now, 300, {now, r, "m"}) == [{60, now - h, now}]

    assert Read.segments(now - 10 * day, now, 10, {now, r, "m"}) == [
             {0, raw, now},
             {60, now - 10 * day, raw}
           ]

    assert Read.segments(now - 2000 * day, now, 60, {now, r, "m"}) ==
             [{60, m1, now}, {3600, h1, m1}, {86_400, now - 2000 * day, h1}]

    assert Read.segments(now - 900 * day, now - 800 * day, 3600, {now, r, "m"}) ==
             [{86_400, now - 900 * day, now - 800 * day}]

    assert Read.segments(now - 5 * day, now, 86_400, {now, r, "m"}) == [
             {86_400, now - 5 * day, now}
           ]
  end
end
