defmodule Ket.Cloudflare.CronsTest do
  # #587 (28 §19 idea 9): missed runs of Cron Triggers, pure
  use ExUnit.Case, async: true

  alias Ket.Cloudflare.Crons
  alias Oban.Cron.Expression

  @m 60_000
  # 2026-11-01 00:00 UTC, a Sunday
  @t0 1_793_491_200_000
  @cron "*/5 * * * *"
  @opts %{grace_ms: 2 * @m, sampled?: false}

  defp check(state, now, runs, changes \\ %{}) do
    runs = for ts <- runs, do: %{cron: @cron, ts: ts, full?: false}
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
    state = nil |> check(@t0, [@t0]) |> check(@t0 + 13 * @m, [], %{sampled?: true})
    assert Crons.late(state) == nil
    assert status(state, %{@opts | sampled?: true}) == "sampled"

    full = [%{cron: @cron, ts: @t0, full?: true}]
    opts = Map.merge(@opts, %{sampled?: true, now: @t0})
    state = Crons.check(nil, [@cron], full, opts)
    state = check(state, @t0 + 13 * @m, [], %{sampled?: true})
    assert status(state, %{@opts | sampled?: true}) == "missed"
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
