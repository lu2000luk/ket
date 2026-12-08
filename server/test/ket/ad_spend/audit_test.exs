defmodule Ket.AdSpend.AuditTest do
  # The UTM audit and platform detection (22 §10.6, R-41b, #544) on a fresh analytics database per backend: one
  # fixture per issue type (not_linked, name_collision, missing_source, unknown_source, source_mismatch,
  # untagged_spend), the map picker's two lists, coverage, detection from click ids and the revenue events of the
  # add_goal fix. Doris is covered by the statements' goldens (ReportGoldenTest, revenue_events included).
  use Ket.AnalyticsCase

  alias Ket.AdSpend.{Audit, Report, Settings}
  alias Ket.QueryFixture, as: F

  @now ~U[2026-06-01 00:00:00Z]
  @range %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "UTC"}
  @src "0196f1a2-0000-7000-8000-000000000001"

  @starts %{
    1 => "2026-05-01 10:00:00",
    2 => "2026-05-01 11:00:00",
    3 => "2026-05-01 12:00:00",
    4 => "2026-05-01 13:00:00",
    5 => "2026-05-02 09:00:00",
    6 => "2026-05-02 10:00:00",
    7 => "2026-05-02 11:00:00",
    8 => "2026-05-02 12:00:00"
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    insert_events(fx, [
      # the Winter Sale ad (by name, gclid) and a purchase
      {"a1", 1, "$pageview", 1, %{src: "google", med: "cpc", cmp: "winter_sale"},
       %{"$gclid" => "g"}},
      {"a2", 1, "purchase", 1, %{src: "google", med: "cpc", cmp: "winter_sale"},
       %{"revenue" => 100}},
      # name_collision: "Spring Push" on Meta and on LinkedIn, each with its own touch
      {"b1", 2, "$pageview", 2, %{src: "facebook", med: "paid_social", cmp: "spring_push"}, %{}},
      {"c1", 3, "$pageview", 3, %{src: "linkedin", med: "paid_social", cmp: "spring_push"}, %{}},
      # missing_source: a campaign without utm_source
      {"d1", 4, "$pageview", 4, %{cmp: "winter_sale"}, %{}},
      # unknown_source: a paid medium from a source no alias knows; its campaign is Microsoft's
      {"e1", 5, "$pageview", 5, %{src: "bingads", med: "cpc", cmp: "bing_brand"}, %{}},
      # source_mismatch: a Google campaign with a Meta source
      {"f1", 6, "$pageview", 6, %{src: "facebook", med: "paid_social", cmp: "winter_sale"}, %{}},
      # detection: a Microsoft Ads click
      {"g1", 7, "$pageview", 7, %{}, %{"$msclkid" => "m"}},
      # the not_linked suggestion: a newsletter campaign named like Display Promo
      {"h1", 8, "$pageview", 8, %{src: "newsletter", med: "email", cmp: "display-promo-x"}, %{}}
    ])

    insert_spend(fx, [
      {"2026-05-01", "google_ads", "111", "Winter Sale", 40},
      {"2026-05-01", "google_ads", "444", "Display Promo", 10},
      {"2026-05-01", "meta_ads", "222", "Spring Push", 30},
      {"2026-05-02", "linkedin_ads", "333", "Spring Push", 20},
      # untagged_spend: no TikTok session at all
      {"2026-05-02", "tiktok_ads", "555", "Creator", 15},
      {"2026-05-02", "microsoft_ads", "666", "Bing Brand", 5}
    ])

    %{fx: fx}
  end

  defp insert_events(fx, rows) do
    selects =
      for {id, user, event, sess, a, props} <- rows do
        ts = @starts[sess]
        sid = v7(ts, sess)

        """
        SELECT toUUID('#{F.env()}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{F.uuid(user)}'), toUUID('#{sid}'),
          0, 1, 365, toDateTime64('#{ts}', 3, 'UTC'), 'https://example.com/', 'example.com', '/', '',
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

  defp insert_spend(fx, rows) do
    selects =
      for {date, p, cid, name, spend} <- rows do
        """
        SELECT toUUID('#{F.env()}'), toUUID('#{@src}'), toDate('#{date}'), '#{cid}', '', '', '#{p}',
          'acct', '#{name}', '', '', '', '', '', '', 'USD',
          #{spend * 1_000_000}, #{spend * 1_000_000}, 100, 10, 0.0, 0, 0,
          toDateTime64('2026-05-03 00:00:00', 3, 'UTC'), 1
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

  @env_id "env_01h455vb4pex5vsknk084sn02q"

  defp opts(fx),
    do: [
      env_id: F.env(),
      database: fx.db,
      canon_fn: fx.canon,
      conn: fx.r,
      now: @now,
      timezone: "UTC"
    ]

  defp context(fx) do
    env = %{settings: %Settings{}, maps: [], reporting_currency: "USD", fx_rates: %{}}
    {:ok, c} = Report.context(env, %{date_range: @range}, opts(fx))
    c
  end

  defp audit(fx) do
    a = Audit.run(%{env_id: @env_id, settings: %Settings{}}, context(fx))
    parity({:ok, a}, :audit)
    a
  end

  defp issue(a, type), do: Enum.find(a.issues, &(&1.type == type))

  test "one issue per type, with its samples and fixes", %{fx: fx} do
    a = audit(fx)
    assert a.counts == Map.new(Audit.types(), &{&1, if(&1 == "not_linked", do: 2, else: 1)})

    # not_linked: Display Promo and Creator, and the suggested map for Display Promo
    nl = issue(a, "not_linked")
    assert nl.spend == 25.0
    assert Enum.map(nl.samples, & &1.campaign_name) == ["Creator", "Display Promo"]

    assert [%{kind: "add_campaign_map", safe: true, op: "ad_campaign_maps.create"} = f] =
             Enum.filter(nl.fixes, &(&1.input[:campaign_id] == "444"))

    assert f.input.utm_campaign == "display-promo-x" and f.input.env_id == @env_id

    assert f.undo == %{
             op: "ad_campaign_maps.delete",
             input: %{env_id: @env_id},
             from_result: ["id"]
           }

    # name_collision across platforms: one map per campaign from its own platform's touches
    nc = issue(a, "name_collision")
    assert [%{name: "spring-push", spend: 50.0, campaigns: [_, _]}] = nc.samples

    assert nc.fixes
           |> Enum.map(&{&1.input.platform, &1.input.campaign_id, &1.input.utm_source})
           |> Enum.sort() ==
             [{"linkedin_ads", "333", "linkedin"}, {"meta_ads", "222", "facebook"}]

    assert [%{utm_campaign: "winter_sale", sessions: 1, platform: "google_ads"}] =
             issue(a, "missing_source").samples

    us = issue(a, "unknown_source")
    assert [%{utm_source: "bingads", sessions: 1, platform: "microsoft_ads"}] = us.samples
    assert [%{kind: "add_source_alias", safe: true} = alias_fix] = us.fixes
    assert alias_fix.input.add_source_aliases == %{"microsoft_ads" => ["bingads"]}
    assert [%{after: ~w(bing microsoft msads bingads)}] = alias_fix.preview

    assert alias_fix.undo.input == %{
             env_id: @env_id,
             remove_source_aliases: %{"microsoft_ads" => ["bingads"]}
           }

    sm = issue(a, "source_mismatch")

    assert [
             %{utm_source: "facebook", utm_campaign: "winter_sale", source_platform: "meta_ads"} =
               m
           ] =
             sm.samples

    assert m.campaign_platform == "google_ads" and m.campaign == "Winter Sale"

    assert [%{input: %{platform: "google_ads", campaign_id: "111", utm_source: "facebook"}}] =
             sm.fixes

    assert [%{platform: "tiktok_ads", spend: 15.0, hint: "tracking_template"}] =
             issue(a, "untagged_spend").samples
  end

  test "the map picker's lists and coverage", %{fx: fx} do
    a = audit(fx)

    assert %{campaign_name: "Spring Push", platform: "meta_ads", spend: 30.0, linked: true} =
             Enum.find(a.spend_campaigns, &(&1.campaign_id == "222"))

    refute Enum.find(a.spend_campaigns, &(&1.campaign_id == "444")).linked
    refute Enum.any?(a.spend_campaigns, &Map.has_key?(&1, :identity))

    by = Map.new(a.utm_campaigns, &{&1.utm_campaign, &1})
    assert %{sessions: 3, matched: true, platform: "google_ads"} = by["winter_sale"]
    assert %{sessions: 1, matched: false, sources: ["newsletter"]} = by["display-promo-x"]

    assert_in_delta a.coverage, 95 / 120, 1.0e-9

    assert %{spend: 15.0, mapped: +0.0, coverage: +0.0} =
             Enum.find(a.platforms, &(&1.platform == "tiktok_ads"))
  end

  test "platform detection from click ids and aliased paid sources without a source", %{fx: fx} do
    c = context(fx)
    covered = MapSet.new(~w(google_ads meta_ads))
    detected = Audit.detect(c.touches, %Settings{}, covered)
    parity({:ok, Enum.map(detected, &Map.delete(&1, :fix))}, :detect)

    assert [
             %{platform: "linkedin_ads", sessions: 1, click_sessions: 0, kind: "integration"},
             %{platform: "microsoft_ads", sessions: 1, click_sessions: 1, kind: "template"} = ms
           ] = detected

    assert %{kind: "connect_source", safe: false, op: nil, page: "sources"} = ms.fix
    assert ms.fix.params == %{platform: "microsoft_ads", kind: "template"}

    # every platform covered: nothing to connect
    assert Audit.detect(
             c.touches,
             %Settings{},
             MapSet.new(~w(google_ads meta_ads linkedin_ads microsoft_ads))
           ) ==
             []
  end

  test "revenue events for the add_goal fix", %{fx: fx} do
    r = Report.revenue_events(%{date_range: @range}, opts(fx))
    parity(r, :revenue_events)
    assert {:ok, [{"purchase", 1}]} = r
  end
end
