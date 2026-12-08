defmodule Ket.Query.AttributionCreditsTest do
  # 22 §10.5 (#540): the `{model_credit_fn}` of every model (`Ket.Query.Attribution.credits_sql/4`) over literal
  # touch lists with n = 0, 1, 2, 3 and 10 touches, run on each backend against the formulas (credits of a
  # conversion sum to 1 within 1e-9), the per-user caps on a user with 600 touchpoints, and the statements' SQL
  # goldens on ClickHouse, DuckDB and Doris (Doris is proven by its golden only).
  use Ket.AnalyticsCase

  alias Ket.Query.Attribution
  alias Ket.QueryFixture, as: F
  alias Ket.Test.Golden

  @base "toDateTime64('2026-05-10 00:00:00', 3, 'UTC')"
  @lookback 30

  # conversion => its touches (age in hours before the conversion, channel), oldest first; c0's only touch is
  # outside the 30-day lookback
  @cases %{
    "c0" => [{24 * 40, "Paid"}],
    "c1" => [{5, "Paid"}],
    "c2" => [{30, "Email"}, {2, "Paid"}],
    "c3" => [{100, "Paid"}, {50, "Email"}, {1, "Direct"}],
    "c10" => for(i <- 10..1//-1, do: {i * 17, if(rem(i, 3) == 0, do: "Direct", else: "Paid")})
  }

  setup_all do
    %{conn: F.read_conn()}
  end

  defp d, do: Ket.Analytics.dialect()

  defp conv_sql(cases) do
    Enum.map_join(Map.keys(cases), "\n  UNION ALL\n  ", fn c ->
      "SELECT '#{c}' AS cid, '#{c}' AS u, #{@base} AS ts"
    end)
  end

  defp touches_sql(cases) do
    rows =
      for {c, touches} <- cases, {{age, chan}, i} <- Enum.with_index(touches) do
        "SELECT '#{c}' AS u, addHours(#{@base}, -#{age}) AS st, '#{chan}' AS chan, '#{c}:#{i}' AS tv"
      end

    Enum.join(rows, "\n  UNION ALL\n  ")
  end

  defp credits(half_life) do
    inner =
      Attribution.credits_sql(conv_sql(@cases), touches_sql(@cases), Attribution.models(), %{
        lookback: @lookback,
        half_life: half_life
      })

    "SELECT cid, model, mtouch, credit FROM (#{inner}) ORDER BY cid, model, mtouch"
  end

  defp run(conn, sql) do
    {:ok, %{rows: rows}} = Ket.Analytics.query({sql, %{}}, conn: conn)
    rows
  end

  # the formulas of 22 §10.5: %{{cid, model, touch} => credit}
  defp expected(half_life) do
    for {c, touches} <- @cases,
        m <- Attribution.models(),
        {t, cr} <- credited(c, touches, m, half_life),
        reduce: %{} do
      acc -> Map.update(acc, {c, m, t}, cr, &(&1 + cr))
    end
  end

  # the touches inside the lookback as {touch value, age, channel}; none credits Direct
  defp credited(c, touches, m, half_life) do
    within =
      for {{age, chan}, i} <- Enum.with_index(touches),
          age <= @lookback * 24,
          do: {"#{c}:#{i}", age, chan}

    if within == [], do: [{"Direct", 1.0}], else: model(m, within, half_life)
  end

  defp model("first_touch", [{t, _, _} | _], _h), do: [{t, 1.0}]
  defp model("last_touch", ts, _h), do: [{elem(List.last(ts), 0), 1.0}]

  defp model("last_non_direct", ts, _h) do
    case ts |> Enum.reject(&(elem(&1, 2) == "Direct")) |> List.last() do
      nil -> [{"Direct", 1.0}]
      {t, _, _} -> [{t, 1.0}]
    end
  end

  defp model("linear", ts, _h), do: Enum.map(ts, &{elem(&1, 0), 1 / length(ts)})

  defp model("time_decay", ts, h) do
    w = Enum.map(ts, fn {t, age, _} -> {t, :math.pow(2, -(age / 24) / h)} end)
    sum = Enum.sum_by(w, &elem(&1, 1))
    Enum.map(w, fn {t, x} -> {t, x / sum} end)
  end

  defp model("position_based", [{t, _, _}], _h), do: [{t, 1.0}]
  defp model("position_based", [{a, _, _}, {b, _, _}], _h), do: [{a, 0.5}, {b, 0.5}]

  defp model("position_based", ts, _h) do
    n = length(ts)

    ts
    |> Enum.with_index()
    |> Enum.map(fn {{t, _, _}, i} -> {t, if(i in [0, n - 1], do: 0.4, else: 0.2 / (n - 2))} end)
  end

  for h <- [7, 1] do
    test "every model's credits match the formulas, half-life #{h}", %{conn: conn} do
      h = unquote(h)
      rows = run(conn, credits(h))
      got = Map.new(rows, fn [c, m, t, cr] -> {{c, m, t}, cr} end)
      want = expected(h)

      assert length(rows) == map_size(got)
      assert Map.keys(got) |> Enum.sort() == Map.keys(want) |> Enum.sort()
      for {k, v} <- want, do: assert_in_delta(got[k], v, 1.0e-9, inspect(k))

      # each of the 5 conversions has credits under all 6 models, summing to 1
      sums = Enum.group_by(rows, &{hd(&1), Enum.at(&1, 1)}, &List.last/1)
      assert map_size(sums) == 5 * 6
      for {k, credits} <- sums, do: assert_in_delta(Enum.sum(credits), 1.0, 1.0e-9, inspect(k))

      parity(rows, {:credits, h})
    end
  end

  test "the caps keep the newest 500 touchpoints and conversions of a user", %{conn: conn} do
    big = "SELECT x FROM (SELECT #{d().unnest("range(1, 601)")} AS x)"

    conv =
      "SELECT concat('k', toString(x)) AS cid, 'big' AS u, addSeconds(#{@base}, x) AS ts " <>
        "FROM (#{big}) WHERE x <= 503"

    touches =
      "SELECT 'big' AS u, addMinutes(#{@base}, -x) AS st, 'Paid' AS chan, concat('t', toString(x)) AS tv " <>
        "FROM (#{big})"

    inner =
      Attribution.credits_sql(conv, touches, ["linear"], %{lookback: @lookback, half_life: 7})

    rows =
      run(conn, """
      SELECT uniqExact(cid) AS convs, sum(credit) AS credit, uniqExact(mtouch) AS touches,
             max(toInt64(substring(mtouch, 2))) AS oldest, min(toInt64(substring(cid, 2))) AS first_conv
      FROM (#{inner})
      """)

    assert [[500, credit, 500, 500, 4]] = rows
    assert_in_delta credit, 500.0, 1.0e-6

    assert [[3, 100]] = run(conn, Attribution.caps_sql(conv, touches, "u"))
  end

  test "SQL goldens on every dialect" do
    for h <- [7, 1] do
      Golden.check!("attribution_credits", {:credits, h}, fn -> stmt(credits(h)) end)
    end

    Golden.check!("attribution_credits", :caps, fn ->
      stmt(Attribution.caps_sql(conv_sql(@cases), touches_sql(@cases), "u"))
    end)
  end

  defp stmt(sql), do: [%{sql: sql, params: %{}, settings: []}]
end
