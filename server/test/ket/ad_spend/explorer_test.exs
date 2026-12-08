defmodule Ket.AdSpend.ExplorerTest do
  # the attribution explorer (22 §10.5, R-41b, #541): attribution.compare (every model side by side, influenced
  # counts, conversion rates) and attribution.paths (folded repeats, the length filter, the repeat-conversion,
  # exclude-direct and unattributed toggles) on fixture journeys with hand-computed numbers, per backend
  use Ket.AnalyticsCase

  alias Ket.AdSpend.{Explorer, Settings}
  alias Ket.Query.Attribution
  alias Ket.QueryFixture, as: F

  @now ~U[2026-06-01 00:00:00Z]
  @range %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "UTC"}

  @organic %{ref: "www.google.com"}
  @winter %{src: "google", med: "cpc", cmp: "winter_sale"}
  @meta %{src: "facebook", med: "paid_social", cmp: "spring_push"}
  @email %{src: "newsletter", med: "email", cmp: "may"}

  @starts %{
    1 => "2026-04-25 10:00:00",
    2 => "2026-05-01 10:00:00",
    3 => "2026-05-01 12:00:00",
    4 => "2026-05-02 09:00:00",
    5 => "2026-05-01 11:00:00",
    6 => "2026-05-01 13:00:00",
    7 => "2026-05-02 10:00:00"
  }

  @purchase %{"name" => "Purchase", "event" => "purchase"}
  @day 86_400

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    insert_events(fx, [
      # user 1: organic search (before the range), the Winter Sale ad twice, buys for 100; next day the newsletter
      # and a repeat purchase of 50
      {"a1", 1, "$pageview", "2026-04-25 10:00:00", 1, @organic, %{}},
      {"a2", 1, "$pageview", "2026-05-01 10:00:00", 2, @winter, %{}},
      {"a3", 1, "$pageview", "2026-05-01 12:00:00", 3, @winter, %{}},
      {"a4", 1, "purchase", "2026-05-01 12:05:00", 3, @winter, %{"revenue" => 100}},
      {"a5", 1, "$pageview", "2026-05-02 09:00:00", 4, @email, %{}},
      {"a6", 1, "purchase", "2026-05-02 09:05:00", 4, @email, %{"revenue" => 50}},
      # user 2: a Meta ad, then a direct visit and a purchase of 60
      {"b1", 2, "$pageview", "2026-05-01 11:00:00", 5, @meta, %{}},
      {"b2", 2, "$pageview", "2026-05-01 13:00:00", 6, %{}, %{}},
      {"b3", 2, "purchase", "2026-05-01 13:05:00", 6, %{}, %{"revenue" => 60}},
      # user 3: a backend purchase of 25 without any session
      {"c1", 3, "purchase", "2026-05-02 11:00:00", nil, %{}, %{"revenue" => 25}},
      # user 4: the newsletter, no purchase
      {"d1", 4, "$pageview", "2026-05-02 10:00:00", 7, @email, %{}}
    ])

    %{fx: fx}
  end

  defp insert_events(fx, rows) do
    selects =
      for {id, user, event, ts, sess, a, props} <- rows do
        sid = if sess, do: v7(@starts[sess], sess), else: F.uuid(0)
        url = if sess, do: "https://example.com/", else: ""

        """
        SELECT toUUID('#{F.env()}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{F.uuid(user)}'), toUUID('#{sid}'),
          0, 1, 365, toDateTime64('#{ts}', 3, 'UTC'), '#{url}', 'example.com', '/', '#{a[:ref]}',
          '#{a[:src]}', '#{a[:med]}', '#{a[:cmp]}', '', '',
          CAST(#{F.str(fx, Jason.encode!(props))} AS JSON)
        """
      end

    F.exec!(
      fx,
      """
      INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot, consent,
        retention_days, received_at, url, host, pathname, referring_domain, utm_source, utm_medium, utm_campaign,
        utm_content, utm_term, properties)
      #{Enum.join(selects, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0, json_type_escape_dots_in_keys: 1]
    )
  end

  defp v7(ts, n) do
    ms =
      ts
      |> NaiveDateTime.from_iso8601!()
      |> DateTime.from_naive!("Etc/UTC")
      |> DateTime.to_unix(:millisecond)

    <<a::binary-8, b::binary-4>> = ms |> Integer.to_string(16) |> String.pad_leading(12, "0")
    "#{a}-#{b}-7000-8000-" <> String.pad_leading(Integer.to_string(n, 16), 12, "0")
  end

  defp env do
    %{
      settings: %Settings{
        goals: [@purchase],
        filter_test_accounts: false,
        test_account_filters: []
      },
      maps: [],
      reporting_currency: "USD",
      fx_rates: %{}
    }
  end

  defp opts(fx),
    do: [
      env_id: F.env(),
      database: fx.db,
      canon_fn: fx.canon,
      conn: fx.r,
      now: @now,
      timezone: "UTC"
    ]

  defp compare(fx, input) do
    input = Map.merge(%{date_range: @range}, input)
    result = Explorer.compare(env(), input, opts(fx))
    parity(result, {:compare, input})
    {:ok, r} = result
    r
  end

  defp paths(fx, input) do
    input = Map.merge(%{date_range: @range}, input)
    result = Explorer.paths(env(), input, opts(fx))
    parity(result, {:paths, input})
    {:ok, r} = result
    r
  end

  defp by(r), do: Map.new(r.rows, &{&1.key, &1})
  defp conv(row, model), do: row.models[model].conversions

  describe "attribution.compare" do
    test "every model side by side by channel, influenced counts and rates", %{fx: fx} do
      r = compare(fx, %{})
      assert r.goal == %{key: "purchase", name: "Purchase", kind: "event"}
      assert r.group_by == "channel" and r.lookback_days == 30 and r.exclude_direct
      by = by(r)
      assert Map.keys(by) |> Enum.sort() == ["Organic Search", "Paid Search", "Paid Social"]

      org = by["Organic Search"]
      ps = by["Paid Search"]
      soc = by["Paid Social"]

      # first purchase per user: user 1 (organic, winter, winter) and user 2 (meta; the direct visit is excluded)
      assert conv(org, "first_touch") == 1 and conv(ps, "first_touch") == 0
      assert conv(ps, "last_touch") == 1 and conv(ps, "last_non_direct") == 1
      assert_in_delta conv(org, "linear"), 1 / 3, 1.0e-9
      assert_in_delta conv(ps, "linear"), 2 / 3, 1.0e-9
      assert_in_delta conv(org, "position_based"), 0.4, 1.0e-9
      assert_in_delta conv(ps, "position_based"), 0.6, 1.0e-9
      assert_in_delta ps.models["linear"].value, 200 / 3, 1.0e-6
      for m <- Attribution.models(), do: assert(conv(soc, m) == 1)

      # influenced: any touch before the conversion, whatever the credit
      assert {org.influenced_visitors, org.influenced_conversions} == {1, 1}
      assert {ps.influenced_visitors, ps.influenced_conversions} == {1, 1}

      # visitors with a session of the value in the range: the organic visit is before it
      assert org.visitors == 0 and org.models["first_touch"].conversion_rate == nil
      assert ps.visitors == 1 and ps.models["last_touch"].conversion_rate == 1.0
      assert ps.models["last_touch"].share == 0.5

      assert r.totals.conversions == 2 and r.totals.value == 160.0
      assert r.unattributed == nil
      assert r.truncated == %{conversions: 0, touchpoints: 0}
    end

    test "repeat conversions, unattributed, direct and channel_source", %{fx: fx} do
      r = compare(fx, %{repeat_conversions: true, include_unattributed: true})
      # user 1's second purchase after the newsletter, user 3's sessionless purchase
      assert r.totals.conversions == 4 and r.totals.value == 235.0
      assert conv(by(r)["Email"], "last_touch") == 1
      assert r.unattributed.models["first_touch"].conversions == 1
      assert by(r)["Paid Search"].influenced_conversions == 2

      r = compare(fx, %{exclude_direct: false})

      assert conv(by(r)["Direct"], "last_touch") == 1 and
               conv(by(r)["Paid Social"], "last_touch") == 0

      r = compare(fx, %{group_by: "channel_source"})

      assert %{channel: "Paid Search", source: "google", label: "Paid Search / google"} =
               by(r)["Paid Search\tgoogle"]

      r = compare(fx, %{group_by: "campaign"})
      assert conv(by(r)["winter_sale"], "last_touch") == 1
    end

    test "a saved goal, a table goal with a person, and bad input", %{fx: fx} do
      table = %{
        "name" => "Orders",
        "table" => "events",
        "columns" => %{"timestamp" => "ts", "user_id" => "user_id", "value" => "retention_days"},
        "where" => [%{"column" => "event", "op" => "eq", "value" => "purchase"}]
      }

      r = compare(fx, %{goal: table})
      assert r.goal.kind == "table" and r.totals.conversions == 2
      assert conv(by(r)["Paid Social"], "first_touch") == 1

      r = compare(fx, %{goal: %{"kind" => "saved", "key" => "purchase"}})
      assert r.totals.conversions == 2

      for bad <- [%{lookback_days: 45}, %{group_by: "platform"}, %{limit: 201}] do
        assert {:error, %{code: :invalid_input}} =
                 Explorer.compare(env(), Map.merge(%{date_range: @range}, bad), opts(fx))
      end
    end
  end

  describe "attribution.paths" do
    test "folded repeats, median time to convert and share", %{fx: fx} do
      r = paths(fx, %{})
      assert r.total_conversions == 2 and r.lengths == [1, 2, 3, 4, 5]

      assert [
               %{
                 steps: ["Organic Search", "Paid Search"],
                 length: 2,
                 conversions: 1,
                 value: 100.0
               } = p1,
               %{steps: ["Paid Social"], length: 1, conversions: 1, value: 60.0} = p2
             ] = r.paths

      assert p1.median_seconds == 6 * @day + 7500 and p1.share == 0.5
      assert p2.median_seconds == 7500
    end

    test "the length filter and the toggles", %{fx: fx} do
      assert [%{steps: ["Paid Social"]}] = paths(fx, %{lengths: [1]}).paths
      assert paths(fx, %{lengths: [1]}).total_conversions == 2

      r = paths(fx, %{repeat_conversions: true, lengths: [3]})
      assert [%{steps: ["Organic Search", "Paid Search", "Email"], value: 50.0}] = r.paths
      assert r.total_conversions == 3

      r = paths(fx, %{exclude_direct: false, lengths: [2]})
      steps = r.paths |> Enum.map(& &1.steps) |> Enum.sort()
      assert steps == [["Organic Search", "Paid Search"], ["Paid Social", "Direct"]]

      r = paths(fx, %{include_unattributed: true})
      assert r.total_conversions == 3
      assert Enum.any?(r.paths, &(&1.steps == [] and &1.length == 0 and &1.value == 25.0))

      r = paths(fx, %{group_by: "source"})
      assert r.paths |> Enum.map(& &1.steps) |> Enum.sort() == [["", "google"], ["facebook"]]
    end

    test "a newline in a visitor's UTM value stays one step" do
      fx = F.setup_db()
      on_exit(fn -> F.drop(fx) end)

      insert_events(fx, [
        {"n1", 1, "$pageview", "2026-05-01 10:00:00", 2, %{src: "google", cmp: "x\ny"}, %{}},
        {"n2", 1, "purchase", "2026-05-01 10:05:00", 2, %{}, %{"revenue" => 10}}
      ])

      assert [%{steps: ["x y"], length: 1}] = paths(fx, %{group_by: "campaign"}).paths
    end

    test "5+ leaves out the unattributed path", %{fx: fx} do
      assert paths(fx, %{include_unattributed: true, lengths: [5]}).paths == []
    end

    test "a table goal without a person has no paths; bad lengths", %{fx: fx} do
      own = %{
        "name" => "Offline",
        "table" => "events",
        "columns" => %{"timestamp" => "ts", "utm_source" => "utm_source"}
      }

      assert {:error, %{code: :invalid_input}} =
               Explorer.paths(env(), %{date_range: @range, goal: own}, opts(fx))

      assert {:error, %{code: :invalid_input}} =
               Explorer.paths(env(), %{date_range: @range, lengths: [6]}, opts(fx))
    end
  end
end
