defmodule Ket.Cloudflare.CronsTest do
  # #587 (28 §19 idea 9): missed runs of Cron Triggers, pure
  use ExUnit.Case, async: true

  alias Ket.Cloudflare.Crons
  alias Oban.Cron.Expression

  @m 60_000
  # 2026-11-01 00:00 UTC, a Sunday
  @t0 1_793_491_200_000
  @cron "*/5 * * * *"
  @opts %{grace_ms: 2 * @m, whole: ["cloudflare"]}

  defp check(state, now, runs, changes \\ %{}) do
    runs = for ts <- runs, do: %{cron: @cron, ts: ts, source: "cloudflare"}
    Crons.check(state, [@cron], runs, @opts |> Map.put(:now, now) |> Map.merge(changes))
  end

  defp status(state, opts \\ @opts), do: hd(Crons.view([@cron], state, opts))["status"]

  test "a run that does not come is missed, a later one clears it" do
    state = check(nil, @t0, [])
    assert status(state) == "waiting" and Crons.late(state) == nil

    # the first run Ket sees says nothing about the runs before it
    state = check(state, @t0 + 5 * @m, [@t0 + 5 * @m])
    assert status(state) == "ok"

    # within its minute and the grace nothing is late yet; a caller gives the runs since `from/3`
    state = check(state, @t0 + 12 * @m, [@t0 + 5 * @m])
    assert status(state) == "ok"
    state = check(state, @t0 + 13 * @m, [])
    assert status(state) == "missed"
    assert Crons.late(state) == {@cron, @t0 + 10 * @m}

    state = check(state, @t0 + 18 * @m, [@t0 + 15 * @m])
    assert status(state) == "ok" and Crons.late(state) == nil
    assert [%{"missed" => [missed]}] = Crons.view([@cron], state, @opts)
    assert missed == @t0 + 10 * @m
  end

  test "sampled runs prove nothing, unless a path that has them all brings them" do
    tail = %{@opts | whole: ["cloudflare:tail"]}
    state = nil |> check(@t0, [@t0]) |> check(@t0 + 13 * @m, [], tail)
    assert Crons.late(state) == nil
    assert status(state, tail) == "sampled"

    run = [%{cron: @cron, ts: @t0, source: "cloudflare:tail"}]
    state = nil |> check(@t0, [@t0]) |> Crons.check([@cron], run, Map.put(tail, :now, @t0))
    assert state |> check(@t0 + 13 * @m, [], tail) |> status(tail) == "missed"

    # the Tail Worker's destination samples now
    none = %{@opts | whole: []}
    missed = check(state, @t0 + 13 * @m, [], tail)
    sampled = check(missed, @t0 + 14 * @m, [], none)
    assert status(sampled, none) == "sampled" and Crons.late(sampled) == nil
  end

  test "a missed run of a monthly trigger stays until a run comes, also a late one" do
    cron = "0 0 1 * *"
    check = &Crons.check(&1, [cron], &3, Map.put(@opts, :now, &2))
    run = &%{cron: cron, ts: &1, source: "cloudflare"}

    seen = check.(nil, @t0 - 5 * @m, [run.(@t0 - 31 * 1440 * @m)])
    missed = check.(seen, @t0 + 5 * @m, [])
    assert Crons.late(missed) == {cron, @t0}

    # it is still looked for
    assert Crons.from([missed], @t0 + 30 * @m, @opts.grace_ms) <= @t0
    assert missed |> check.(@t0 + 30 * @m, [run.(@t0 + 900)]) |> Crons.late() == nil

    days = check.(missed, @t0 + 9 * 1440 * @m, [])
    assert Crons.late(days) == {cron, @t0}
    assert Crons.from([days], @t0 + 9 * 1440 * @m, @opts.grace_ms) > @t0 + 8 * 1440 * @m
  end

  test "after a pause of Ket the time it did not look is not judged" do
    state = nil |> check(@t0, [@t0]) |> check(@t0 + 180 * @m, [])
    assert [%{"missed" => [_, _, _]}] = Crons.view([@cron], state, @opts)
  end

  test "Cloudflare counts weekdays from Sunday = 1; what Oban cannot walk is not checked" do
    next = fn cron ->
      {:ok, expr} = Crons.parse(cron)
      at = Expression.next_at(expr, DateTime.from_unix!(@t0 + 1, :millisecond))
      Date.day_of_week(at)
    end

    # Oban's own count: 7 = Sunday
    assert next.("0 12 * * 1") == 7
    assert next.("0 12 * * 2-3") == 1
    assert next.("0 12 * * fri") == 5

    for bad <- ["0 0 L * *", "0 0 * * 6L", "0 0 15W * *", "0 0 1 * 2", "nope"],
        do: assert(Crons.parse(bad) == :error)

    assert [%{"status" => "unsupported"}] = Crons.view(["0 0 L * *"], %{}, @opts)
  end
end
