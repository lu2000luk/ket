defmodule Ket.AdSpend.ReportTest do
  # ad_spend.report (22 §10.1-§10.4, R-41b, #423) on a fresh analytics database per backend: spend joined with the
  # attribution of fixture journeys (every number hand-computed) per model, each mapping rule, event, saved and
  # table goals (with and without a person), every group_by and split_by, the test-account filter and compare.
  use Ket.AnalyticsCase

  alias Ket.AdSpend.{Mapping, Report, Settings}
  alias Ket.QueryFixture, as: F

  @now ~U[2026-06-01 00:00:00Z]
  @range %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "UTC"}

  @src1 "0196f1a2-0000-7000-8000-000000000001"
  @src2 "0196f1a2-0000-7000-8000-000000000002"

  @organic %{ref: "www.google.com"}
  @winter %{src: "google", med: "cpc", cmp: "winter_sale", cnt: "a1", trm: "g1"}
  @meta %{src: "facebook", med: "paid_social", cmp: "spring_push"}
  @email %{src: "newsletter", med: "email", cmp: "may"}
  @brand %{src: "google", med: "cpc", cmp: "Brand Exact"}

  # session n's UUIDv7 time
  @starts %{
    1 => "2026-04-25 10:00:00",
    2 => "2026-05-01 10:00:00",
    3 => "2026-05-01 11:00:00",
    4 => "2026-05-01 13:00:00",
    5 => "2026-05-02 09:00:00",
    6 => "2026-05-02 10:00:00"
  }

  @purchase %{"name" => "Purchase", "event" => "purchase", "revenue" => true}
  @signup %{"name" => "Signup", "event" => "signup", "customer" => true}
  @test_filter %{"scope" => "event", "prop" => "env_tag", "op" => "eq", "value" => "qa"}

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    insert_events(fx, [
      # user 1: organic search (before the range, inside the lookback), then the Winter Sale ad (by name, ad group
      # and ad ids in utm_term/utm_content, gclid): signs up and buys for 100
      {"a1", 1, "$pageview", "2026-04-25 10:00:00", 1, @organic, %{}},
      {"a2", 1, "$pageview", "2026-05-01 10:00:00", 2, @winter, %{"$gclid" => "g-1"}},
      {"a3", 1, "signup", "2026-05-01 10:02:00", 2, @winter, %{}},
      {"a4", 1, "purchase", "2026-05-01 10:05:00", 2, @winter, %{"revenue" => 100}},
      # user 2: a Meta ad matched by utm_id, signs up; then a direct visit and buys for 60
      {"b1", 2, "$pageview", "2026-05-01 11:00:00", 3, @meta, %{"$utm_id" => "222"}},
      {"b2", 2, "signup", "2026-05-01 11:02:00", 3, @meta, %{}},
      {"b3", 2, "$pageview", "2026-05-01 13:00:00", 4, %{}, %{}},
      {"b4", 2, "purchase", "2026-05-01 13:05:00", 4, %{}, %{"revenue" => 60}},
      # user 3: a test account from the newsletter buys for 40
      {"c1", 3, "$pageview", "2026-05-02 09:00:00", 5, @email, %{}},
      {"c2", 3, "purchase", "2026-05-02 09:05:00", 5, @email,
       %{"revenue" => 40, "env_tag" => "qa"}},
      # user 5: a Google brand click no campaign name matches (the platform fallback), no purchase
      {"e1", 5, "$pageview", "2026-05-02 10:00:00", 6, @brand, %{}},
      # user 4: a backend purchase of 25 without any session
      {"d1", 4, "purchase", "2026-05-02 11:00:00", nil, %{}, %{"revenue" => 25}}
    ])

    insert_spend(fx, [
      # date, source, platform, campaign id, name, ad group, ad, utm_medium, spend, impressions, clicks, conv, value
      {"2026-04-30", @src1, "google_ads", "111", "Winter Sale", "", "", "", 99, 900, 90, 1, 50},
      {"2026-05-01", @src1, "google_ads", "111", "Winter Sale", "g1", "a1", "", 40, 1000, 100, 2,
       120},
      {"2026-05-02", @src1, "google_ads", "111", "Winter Sale", "", "", "", 10, 200, 20, 0, 0},
      {"2026-05-02", @src1, "google_ads", "444", "Display Promo", "", "", "", 10, 5000, 10, 0, 0},
      {"2026-05-01", @src2, "meta_ads", "222", "Retarget", "", "", "paid_social", 30, 3000, 60, 1,
       70},
      {"2026-05-02", @src2, "linkedin_ads", "333", "LI Brand", "", "", "", 20, 400, 4, 0, 0}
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
          '#{a[:src]}', '#{a[:med]}', '#{a[:cmp]}', '#{a[:cnt]}', '#{a[:trm]}',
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

  defp insert_spend(fx, rows) do
    selects =
      for {date, src, p, cid, name, gid, aid, med, spend, imp, clk, conv, value} <- rows do
        """
        SELECT toUUID('#{F.env()}'), toUUID('#{src}'), toDate('#{date}'), '#{cid}', '#{gid}', '#{aid}', '#{p}',
          'acct', '#{name}', '#{if gid != "", do: "Winter Group"}', '', '#{med}', '', '', '', 'USD',
          #{spend * 1_000_000}, #{spend * 1_000_000}, #{imp}, #{clk}, #{conv * 1.0}, #{value * 1_000_000},
          #{value * 1_000_000}, toDateTime64('2026-05-03 00:00:00', 3, 'UTC'), 1
        """
      end

    F.exec!(
      fx,
      """
      INSERT INTO #{fx.db}.ad_spend (env_id, source_id, date, campaign_id, ad_group_id, ad_id, platform, account_id,
        campaign_name, ad_group_name, utm_source, utm_medium, utm_campaign, utm_content, utm_term, currency,
        spend_micros, spend_reporting_micros, impressions, clicks, platform_conversions,
        platform_conversion_value_micros, platform_conversion_value_reporting_micros, imported_at, version)
      #{Enum.join(selects, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0]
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

  defp env(over \\ %{}) do
    settings =
      struct(
        %Settings{
          goals: [@purchase],
          filter_test_accounts: true,
          test_account_filters: [@test_filter],
          match_coverage_target: 80
        },
        Map.get(over, :settings, %{})
      )

    %{
      settings: settings,
      maps: Map.get(over, :maps, []),
      reporting_currency: "USD",
      fx_rates: %{}
    }
  end

  defp report(fx, input, env_over \\ %{}) do
    input = Map.merge(%{date_range: @range, goals: [@purchase, @signup]}, input)

    opts = [
      env_id: F.env(),
      database: fx.db,
      canon_fn: fx.canon,
      conn: fx.r,
      now: @now,
      timezone: "UTC"
    ]

    result = Report.run(env(env_over), input, opts)
    parity(result, {input, env_over})
    {:ok, r} = result
    r
  end

  defp rows(r), do: Map.new(r.rows, &{&1.key, &1})
  defp conv(m, goal \\ "purchase"), do: m.goals[goal].conversions

  describe "per model, group_by campaign" do
    test "last non-direct: each mapping rule, unattributed spend and unpaid conversions", %{
      fx: fx
    } do
      r = report(fx, %{})
      assert r.model == "last_non_direct" and r.group_by == "campaign" and r.currency == "USD"
      by = rows(r)

      # rule 3 (normalized name) and rule 2 (utm_id)
      g = by["campaign:google_ads:111"]
      assert %{label: "Winter Sale", platform: "google_ads", campaign_id: "111", spend: 50.0} = g
      assert conv(g) == 1 and g.revenue == 100.0 and g.roas == 2.0
      assert g.goals["purchase"].cost_per_conversion == 50.0
      assert conv(g, "signup") == 1 and g.cost_per_customer == 50.0
      assert g.impressions == 1200 and g.clicks == 120

      assert g.reported_conversions == 2.0 and g.reported_value == 120.0 and
               g.reported_roas == 2.4

      m = by["campaign:meta_ads:222"]
      assert %{label: "Retarget", spend: 30.0, revenue: 60.0, roas: 2.0} = m
      assert conv(m) == 1 and conv(m, "signup") == 1

      # rule 4: user 5's Google touch matches no campaign, so Display Promo's spend falls back to Google (other)
      o = by["other:google_ads"]
      assert %{label: "(other)", spend: 10.0} = o
      assert o.revenue == 0.0
      assert conv(o) == 0 and o.roas == 0.0

      assert map_size(by) == 3

      # LinkedIn spend no touch maps to; user 3 is a test account, user 4 has no session
      assert r.unattributed.spend == 20.0
      assert conv(r.unpaid) == 1 and r.unpaid.revenue == 25.0

      assert r.totals.spend == 110.0 and conv(r.totals) == 2 and r.totals.revenue == 160.0
      assert_in_delta r.totals.roas, 160 / 110, 1.0e-9
      assert_in_delta r.coverage, 90 / 110, 1.0e-9
      assert r.coverage_target == 0.8 and r.truncated == false
      assert Enum.map(r.goals, & &1.key) == ["purchase", "signup"]
    end

    test "first touch credits user 1's organic visit: unpaid", %{fx: fx} do
      r = report(fx, %{model: "first_touch"})
      by = rows(r)

      assert conv(by["campaign:google_ads:111"]) == 0 and
               conv(by["campaign:google_ads:111"], "signup") == 0

      assert conv(by["campaign:meta_ads:222"]) == 1
      assert conv(r.unpaid) == 2 and r.unpaid.revenue == 125.0
      assert conv(r.unpaid, "signup") == 1
    end

    test "last touch credits user 2's direct visit: unpaid", %{fx: fx} do
      r = report(fx, %{model: "last_touch"})
      by = rows(r)
      assert conv(by["campaign:google_ads:111"]) == 1

      assert conv(by["campaign:meta_ads:222"]) == 0 and
               conv(by["campaign:meta_ads:222"], "signup") == 1

      assert conv(r.unpaid) == 2 and r.unpaid.revenue == 85.0
    end

    test "linear and position based split each purchase over its two touches (22 §10.5)", %{
      fx: fx
    } do
      for model <- ["linear", "position_based"] do
        r = report(fx, %{model: model})
        by = rows(r)
        assert r.model == model and r.half_life_days == 7

        assert conv(by["campaign:google_ads:111"]) == 0.5 and
                 by["campaign:google_ads:111"].revenue == 50.0

        assert conv(by["campaign:google_ads:111"], "signup") == 0.5

        assert conv(by["campaign:meta_ads:222"]) == 0.5 and
                 by["campaign:meta_ads:222"].revenue == 30.0

        # user 2 signed up before the direct visit: the Meta touch is the only one
        assert conv(by["campaign:meta_ads:222"], "signup") == 1
        # the organic and direct halves and user 4's sessionless purchase
        assert conv(r.unpaid) == 2 and r.unpaid.revenue == 105.0
        assert r.truncated == false and r.truncated_counts == %{conversions: 0, touchpoints: 0}
      end
    end

    test "time decay weighs the later touch by the half-life", %{fx: fx} do
      w = fn mins, h -> :math.pow(2, -(mins / 1440) / h) end

      for h <- [7, 1] do
        r = report(fx, %{model: "time_decay", half_life_days: h})
        winter = w.(5, h) / (w.(5, h) + w.(6 * 1440 + 5, h))
        meta = w.(125, h) / (w.(125, h) + w.(5, h))

        assert_in_delta conv(rows(r)["campaign:google_ads:111"]), winter, 1.0e-9
        assert_in_delta rows(r)["campaign:google_ads:111"].revenue, 100 * winter, 1.0e-6
        assert_in_delta conv(rows(r)["campaign:meta_ads:222"]), meta, 1.0e-9
        assert_in_delta conv(r.unpaid), 3 - winter - meta, 1.0e-9
      end

      assert {:error, %{code: :invalid_input}} =
               Report.run(env(), %{date_range: @range, half_life_days: 91}, env_id: F.env())
    end
  end

  test "the test-account filter, include_unpaid", %{fx: fx} do
    r = report(fx, %{filter_test_accounts: false})
    assert conv(r.unpaid) == 2 and r.unpaid.revenue == 65.0

    # the settings' default
    r = report(fx, %{}, %{settings: %{filter_test_accounts: false}})
    assert conv(r.unpaid) == 2

    assert report(fx, %{include_unpaid: false}).unpaid == nil
  end

  test "a manual map (rule 1) links the newsletter touch to the LinkedIn spend", %{fx: fx} do
    map = %{
      id: "acm_t",
      name: "LinkedIn newsletter",
      source_id: nil,
      source_uuid: nil,
      platform: "linkedin_ads",
      campaign_id: nil,
      campaign_pattern: nil,
      utm_source: "news*",
      utm_medium: nil,
      utm_campaign: nil,
      utm_id: nil
    }

    r = report(fx, %{filter_test_accounts: false}, %{maps: [map]})
    l = rows(r)["map:acm_t"]

    assert %{label: "LinkedIn newsletter", platform: "linkedin_ads", spend: 20.0, revenue: 40.0} =
             l

    assert conv(l) == 1
    assert r.unattributed == nil and conv(r.unpaid) == 1
    assert r.coverage == 1.0
  end

  describe "goals" do
    test "saved goals resolve from the settings; no goal is refused", %{fx: fx} do
      r = report(fx, %{goals: [%{"kind" => "saved", "key" => "purchase"}]})
      assert [%{key: "purchase", revenue: true}] = r.goals
      assert r.totals.revenue == 160.0

      # the settings' goals by default
      r = report(fx, %{goals: nil})
      assert [%{key: "purchase"}] = r.goals

      opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]

      assert {:error, %{details: %{reason: "no_goals"}}} =
               Report.run(env(%{settings: %{goals: []}}), %{date_range: @range}, opts)

      assert {:error, %{code: :invalid_input}} =
               Report.run(env(), %{date_range: @range, goals: [@purchase, @purchase]}, opts)
    end

    test "unique conversions count each user once", %{fx: fx} do
      r =
        report(fx, %{goals: [Map.put(@purchase, "count", "unique")], filter_test_accounts: false})

      assert conv(r.totals) == 2 and conv(r.unpaid) == 2
    end

    test "table goals with a person (user_id or distinct_id) and without one", %{fx: fx} do
      where = [%{"column" => "event", "op" => "eq", "value" => "purchase"}]

      by_user = %{
        "name" => "Orders",
        "table" => "events",
        "columns" => %{"timestamp" => "ts", "user_id" => "user_id"},
        "where" => where
      }

      r = report(fx, %{goals: [by_user]})
      by = rows(r)
      assert conv(by["campaign:google_ads:111"], "orders") == 1
      assert conv(by["campaign:meta_ads:222"], "orders") == 1
      # the test-account filter is the events' own: a table goal keeps user 3
      assert conv(r.unpaid, "orders") == 2

      by_did =
        put_in(by_user, ["columns"], %{"timestamp" => "ts", "distinct_id" => "distinct_id"})

      r2 = report(fx, %{goals: [by_did]})

      assert Map.new(r2.rows, &{&1.key, conv(&1, "orders")}) ==
               Map.new(r.rows, &{&1.key, conv(&1, "orders")})

      # without a person: each row is its own touch from its UTM columns
      own =
        put_in(by_user, ["columns"], %{
          "timestamp" => "ts",
          "utm_source" => "utm_source",
          "utm_medium" => "utm_medium",
          "utm_campaign" => "utm_campaign"
        })

      r = report(fx, %{goals: [own]})
      by = rows(r)
      assert conv(by["campaign:google_ads:111"], "orders") == 1
      assert conv(by["campaign:meta_ads:222"], "orders") == 0
      assert conv(r.unpaid, "orders") == 3

      # numeric where
      gt =
        Map.put(
          by_user,
          "where",
          where ++ [%{"column" => "retention_days", "op" => "gt", "value" => 400}]
        )

      assert conv(report(fx, %{goals: [gt]}).totals, "orders") == 0
    end

    test "a table goal on an unknown or unexposed table is refused", %{fx: fx} do
      opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]
      bad = %{"name" => "X", "table" => "nope", "columns" => %{"timestamp" => "ts"}}

      assert {:error, %{code: :invalid_input}} =
               Report.run(env(), %{date_range: @range, goals: [bad]}, opts)
    end
  end

  describe "group_by" do
    test "platform, channel, source and channel_source", %{fx: fx} do
      by = fn g -> report(fx, %{group_by: g}) |> rows() end

      p = by.("platform")
      assert %{spend: 60.0, platform: "google_ads"} = p["google_ads"]

      assert conv(p["google_ads"]) == 1 and conv(p["meta_ads"]) == 1 and
               p["meta_ads"].spend == 30.0

      c = by.("channel")
      assert c["Paid Search"].spend == 60.0 and c["Paid Social"].spend == 30.0

      s = by.("source")
      assert s["google"].spend == 60.0 and conv(s["google"]) == 1
      assert s["facebook"].spend == 30.0 and conv(s["facebook"]) == 1

      cs = by.("channel_source")
      assert %{label: "Paid Search / google", spend: 60.0} = cs["Paid Search|google"]
    end

    test "ad_group and ad: id matches through utm_term/utm_content, none rows for the rest", %{
      fx: fx
    } do
      g = rows(report(fx, %{group_by: "ad_group"}))

      assert %{ad_group_id: "g1", ad_group: "Winter Group", label: "Winter Group", spend: 40.0} =
               g["google_ads|g1"]

      assert conv(g["google_ads|g1"]) == 1
      assert %{none: "spend", label: "—", spend: 50.0} = g["none|spend"]
      assert conv(g["none|spend"]) == nil
      assert %{none: "conv", spend: nil} = g["none|conv"]
      assert conv(g["none|conv"]) == 1

      a = rows(report(fx, %{group_by: "ad"}))
      assert %{ad_id: "a1", spend: 40.0} = a["google_ads|a1"]
      assert conv(a["google_ads|a1"]) == 1
    end

    test "utm_medium, utm_content and utm_term: null where a side has no key", %{fx: fx} do
      m = rows(report(fx, %{group_by: "utm_medium"}))
      assert %{spend: 30.0} = m["paid_social"]
      assert conv(m["paid_social"]) == 1
      assert %{spend: nil} = m["cpc"]
      assert conv(m["cpc"]) == 1
      assert m["none|spend"].spend == 60.0

      c = rows(report(fx, %{group_by: "utm_content"}))
      assert %{value: "a1", spend: nil} = c["a1"]
      assert conv(c["a1"]) == 1

      t = rows(report(fx, %{group_by: "utm_term"}))
      assert conv(t["g1"]) == 1
    end
  end

  describe "series" do
    test "by day, by week, split by platform and campaign", %{fx: fx} do
      r = report(fx, %{})

      assert [%{date: "2026-05-01", split: nil, spend: 70.0}, %{date: "2026-05-02", spend: 40.0}] =
               r.series

      assert hd(r.series).revenue == 160.0

      assert [%{date: "2026-04-27", spend: 110.0}] = report(fx, %{interval: "week"}).series

      p = report(fx, %{split_by: "platform"}).series
      assert Enum.find(p, &(&1.date == "2026-05-02" and &1.split == "linkedin_ads")).spend == 20.0
      assert Enum.find(p, &(&1.date == "2026-05-01" and &1.split == "google_ads")).spend == 40.0

      c = report(fx, %{split_by: "campaign"}).series

      assert Enum.find(c, &(&1.date == "2026-05-02" and &1.split == "Display Promo")).spend ==
               10.0

      assert Enum.find(c, &(&1.date == "2026-05-02" and &1.split == "LI Brand")).spend == 20.0
    end
  end

  test "compare with the previous period and a custom range", %{fx: fx} do
    r = report(fx, %{compare: "previous"})
    # 04-29..04-30: Winter Sale's 99 has no touch then
    assert r.unattributed.previous.spend == 99.0
    assert_in_delta r.unattributed.change.spend, (20 - 99) / 99, 1.0e-9
    g = rows(r)["campaign:google_ads:111"]
    assert g.previous.spend == 0.0 and g.change.spend == nil
    assert r.totals.previous.spend == 99.0

    custom = %{"from" => "2026-04-30", "to" => "2026-04-30", "timezone" => "UTC"}
    r = report(fx, %{compare: "custom", compare_range: custom})
    assert r.totals.previous.spend == 99.0

    opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]

    assert {:error, %{code: :invalid_input}} =
             Report.run(env(), %{date_range: @range, goals: [@purchase], compare: "custom"}, opts)
  end

  test "context: the range's touches and which spend they link (suggestions and previews)", %{
    fx: fx
  } do
    opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]
    {:ok, c} = Report.context(env(), %{date_range: @range}, opts)

    assert Enum.sum_by(c.touches, &elem(&1, 1)) == 5

    unattributed =
      for r <- c.linked_rows, r.identity == :unattributed, uniq: true, do: r.campaign_id

    assert unattributed == ["333"]

    for s <- Mapping.suggest(c.index, c.touches, c.linked_rows, 20),
        do: assert(s.platform == "linkedin_ads" and s.campaign_id == "333")
  end
end
