defmodule Ket.Insights.WebMoreTest do
  # The web dashboard's newer tiles (channel types, UTM content/term, geo, language, screen, hostname, vitals,
  # engagement, outbound links, 404 pages, goals), the path prefix, bot modes, $channel_type filters, a session
  # whose id carries a skewed client clock, realtime visitors and release adoption, on a fresh ClickHouse
  # database (the MVs fill `sessions`). Range 2026-05-01..02 UTC; every number below is hand-computed.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.Query.Web
  alias Ket.QueryFixture, as: F

  @now ~U[2026-06-01 00:00:00Z]

  @s1 %{
    ref: "www.google.com",
    ctry: "IT",
    reg: "Lombardy",
    city: "Milan",
    loc: "it-IT",
    host: "shop.example.com"
  }
  @s2 %{
    ref: "google.com",
    src: "google",
    med: "cpc",
    cnt: "ad1",
    trm: "shoes",
    ctry: "US",
    reg: "California",
    city: "San Francisco",
    loc: "en-US",
    host: "shop.example.com"
  }
  @s3 %{
    src: "newsletter",
    med: "email",
    cmp: "may",
    ctry: "GB",
    reg: "England",
    city: "London",
    loc: "en-GB",
    host: "www.example.com"
  }
  @s4 %{ctry: "IT", reg: "Lazio", city: "Rome", loc: "it-IT", host: "shop.example.com"}
  @s7 %{ref: "news.ycombinator.com"}

  # session n's UUIDv7 time; S7's client clock is 12 days behind
  @starts %{
    1 => "2026-05-01 10:00:00",
    2 => "2026-05-01 12:00:00",
    3 => "2026-05-02 09:00:00",
    4 => "2026-05-02 15:00:00",
    5 => "2026-05-01 13:00:00",
    6 => "2026-05-01 13:00:00",
    7 => "2026-04-20 18:00:00",
    8 => "2026-04-30 10:00:00"
  }

  @screen_hd %{"$screen_width" => 1920, "$screen_height" => 1080}
  @click ~s(a.btn:href="https://github.com/ket"nth-child="1";div)

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    insert(fx, [
      # S1 user 1, organic search: two pageviews, an outbound click, a goal event, a pageleave, vitals, and a
      # backend event without a page last (the exit page stays /pricing)
      {"e1a", 1, "$pageview", "2026-05-01 10:00:00", 1, "/", @s1,
       Map.put(@screen_hd, "$title", "Home")},
      {"e1b", 1, "$pageview", "2026-05-01 10:01:00", 1, "/pricing", @s1,
       %{"$title" => "Pricing"}},
      {"e1c", 1, "$autocapture", "2026-05-01 10:02:00", 1, "/pricing", @s1,
       %{"$event_type" => "click", "$elements_chain" => @click}},
      {"e1d", 1, "signup", "2026-05-01 10:03:00", 1, "/pricing", @s1, %{}},
      {"e1e", 1, "$pageleave", "2026-05-01 10:04:00", 1, "/pricing", @s1,
       %{"$prev_pageview_max_scroll_pct" => 80, "$prev_pageview_duration_ms" => 60_000}},
      {"e1f", 1, "$web_vitals", "2026-05-01 10:04:00", 1, "/pricing", @s1,
       %{"$lcp" => 2000, "$inp" => 100, "$cls" => 0.05, "$fcp" => 1000, "$ttfb" => 300}},
      {"e1g", 1, "invoice", "2026-05-01 10:05:00", 1, "", %{}, %{}},
      # S2 user 2, paid search (gclid), one pageview, 6 s: bounce
      {"e2a", 2, "$pageview", "2026-05-01 12:00:00", 2, "/", @s2,
       %{"$gclid" => "abc", "$screen_width" => 390, "$screen_height" => 844}},
      {"e2b", 2, "$web_vitals", "2026-05-01 12:00:05", 2, "/", @s2,
       %{"$lcp" => 3000, "$inp" => 300, "$cls" => 0.3, "$fcp" => 2000, "$ttfb" => 900}},
      {"e2c", 2, "$pageleave", "2026-05-01 12:00:06", 2, "/", @s2,
       %{"$prev_pageview_max_scroll_pct" => 30, "$prev_pageview_duration_ms" => 6000}},
      # S3 user 4 (merged into 3), email, ends on a 404 page
      {"e3a", 4, "$pageview", "2026-05-02 09:00:00", 3, "/blog/post-1", @s3,
       %{"$title" => "Post"}},
      {"e3b", 4, "$pageview", "2026-05-02 09:00:20", 3, "/missing", @s3,
       %{"$title" => "404 Not Found"}},
      {"e3c", 4, "$web_vitals", "2026-05-02 09:00:30", 3, "/blog/post-1", @s3,
       %{"$lcp" => 5000, "$inp" => 600, "$cls" => 0.1, "$fcp" => 3500, "$ttfb" => 2000}},
      # S4 user 3, direct: an internal click, an outbound click, a goal; one pageview, 7 s: bounce
      {"e4a", 3, "$pageview", "2026-05-02 15:00:00", 4, "/", @s4,
       %{"$title" => "Error 4040 codes"}},
      {"e4b", 3, "$autocapture", "2026-05-02 15:00:05", 4, "/", @s4,
       %{
         "$event_type" => "click",
         "$elements_chain" => ~s(a:href="https://shop.example.com/cart")
       }},
      {"e4c", 3, "$autocapture", "2026-05-02 15:00:06", 4, "/", @s4,
       %{"$event_type" => "click", "$elements_chain" => ~s(a:href="https://twitter.com/ket")}},
      {"e4d", 3, "signup", "2026-05-02 15:00:07", 4, "/", @s4, %{}},
      # S5 a bot from t.co; S6 another environment; S7 skewed session id; S8 the previous period
      {"e5a", 9, "$pageview", "2026-05-01 13:00:00", 5, "/", %{ref: "t.co"}, %{}, bot: 1},
      {"e6a", 8, "$pageview", "2026-05-01 13:00:00", 6, "/", %{}, %{}, env: F.other_env()},
      {"e7a", 5, "$pageview", "2026-05-02 18:00:00", 7, "/docs", @s7, %{}},
      {"e8a", 6, "$pageview", "2026-04-30 10:00:00", 8, "/", %{}, %{}},
      # release adoption: app events with versions (no session); 15 is merged into 12
      {"r1", 11, "app_open", "2026-05-01 08:00:00", nil, "", %{app: "1.0"}, %{}},
      {"r2", 11, "app_open", "2026-05-01 09:00:00", nil, "", %{app: "1.1"}, %{}},
      {"r3", 12, "app_open", "2026-05-01 10:00:00", nil, "", %{app: "1.0"}, %{}},
      {"r4", 13, "app_open", "2026-05-01 10:00:00", nil, "", %{}, %{}},
      {"r5", 11, "app_open", "2026-05-02 08:00:00", nil, "", %{app: "1.1"}, %{}},
      {"r6", 12, "app_open", "2026-05-02 10:00:00", nil, "", %{app: "1.1"}, %{}},
      {"r7", 15, "app_open", "2026-05-02 20:00:00", nil, "", %{app: "0.9"}, %{}}
    ])

    F.merge(fx, 4, 3)
    F.merge(fx, 15, 12)
    fx
  end

  defp insert(fx, rows) do
    selects =
      for row <- rows do
        {id, user, event, ts, sess, path, a, props, opts} =
          case row do
            {_, _, _, _, _, _, _, _} = r -> Tuple.insert_at(r, 8, [])
            r -> r
          end

        sid = if sess, do: v7(@starts[sess], sess), else: F.uuid(0)
        url = if path == "", do: "", else: "https://#{a[:host] || "example.com"}#{path}"

        json =
          props |> Jason.encode!() |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")

        """
        SELECT toUUID('#{opts[:env] || F.env()}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{F.uuid(user)}'), toUUID('#{sid}'),
          #{opts[:bot] || 0}, 1, 365, toDateTime64('#{ts}', 3, 'UTC'), '#{url}', '#{a[:host]}', '#{path}',
          '#{a[:ref]}', '#{a[:src]}', '#{a[:med]}', '#{a[:cmp]}', '#{a[:cnt]}', '#{a[:trm]}', '#{a[:ctry]}',
          '#{a[:reg]}', '#{a[:city]}', '#{a[:loc]}', '#{a[:app]}', CAST('#{json}' AS JSON)
        """
      end

    Ch.query!(
      fx.w,
      """
      INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot, consent,
        retention_days, received_at, url, host, pathname, referring_domain, utm_source, utm_medium,
        utm_campaign, utm_content, utm_term, country_code, region, city, locale, app_version, properties)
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

  @goals [
    %{"name" => "Signup", "event" => "signup"},
    %{"name" => "Pricing", "path" => "/pricing*"}
  ]

  defp run(fx, over, opts \\ []) do
    q =
      Map.merge(
        %{"date_range" => %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "UTC"}},
        over
      )

    q
    |> Insights.web(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now, prefer: :raw] ++
        opts
    )
    |> parity(q)
  end

  defp run!(fx, over \\ %{}) do
    {:ok, r} = run(fx, over)
    r
  end

  defp rows(table, keys), do: for(r <- table, do: Enum.map(keys, &Map.fetch!(r, &1)))
  defp vs(table), do: rows(table, [:value, :visitors, :sessions])

  test "overview: merged visitors, the skewed session counts, bounces", fx do
    o = run!(fx).overview
    # pageviews e1a e1b e2a e3a e3b e4a e7a; visitors 1, 2, 3 (= 4), 5; sessions S1 S2 S3 S4 S7
    assert {o.visitors, o.pageviews, o.sessions} == {4, 7, 5}
    # S2 (6 s), S4 (7 s) and S7 (0 s) have one pageview
    assert o.bounce_rate == 3 / 5
    assert_in_delta o.avg_session_duration, (300 + 6 + 30 + 7 + 0) / 5, 1.0e-9
  end

  test "channel types, entry and exit pages over pageviews only", fx do
    t = run!(fx).tables

    assert vs(t.channel_types) == [
             ["Direct", 1, 1],
             ["Email", 1, 1],
             ["Organic Search", 1, 1],
             ["Paid Search", 1, 1],
             ["Referral", 1, 1]
           ]

    assert vs(t.entry_pages) == [["/", 3, 3], ["/blog/post-1", 1, 1], ["/docs", 1, 1]]
    # S1's last event (a backend event) has no page: its exit is its last pageview
    assert vs(t.exit_pages) == [
             ["/", 2, 2],
             ["/docs", 1, 1],
             ["/missing", 1, 1],
             ["/pricing", 1, 1]
           ]
  end

  test "UTM content and term, geo, language, screen size, hostname", fx do
    t = run!(fx).tables
    assert vs(t.utm_contents) == [["", 3, 4], ["ad1", 1, 1]]
    assert vs(t.utm_terms) == [["", 3, 4], ["shoes", 1, 1]]

    assert rows(t.regions, [:value, :country, :sessions]) == [
             ["", "", 1],
             ["England", "GB", 1],
             ["Lazio", "IT", 1],
             ["Lombardy", "IT", 1],
             ["California", "US", 1]
           ]

    assert rows(t.cities, [:value, :country]) == [
             ["", ""],
             ["London", "GB"],
             ["Milan", "IT"],
             ["Rome", "IT"],
             ["San Francisco", "US"]
           ]

    assert vs(t.languages) == [["it-IT", 2, 2], ["", 1, 1], ["en-GB", 1, 1], ["en-US", 1, 1]]
    assert vs(t.screen_sizes) == [["", 2, 3], ["1920x1080", 1, 1], ["390x844", 1, 1]]

    assert vs(t.hostnames) == [
             ["shop.example.com", 3, 3],
             ["", 1, 1],
             ["www.example.com", 1, 1]
           ]
  end

  test "web vitals: percentiles, ratings, per page", fx do
    v = run!(fx).vitals
    assert v.samples == 3

    # LCP 2000, 3000, 5000: interpolated percentiles; one each of good (<= 2500), poor (> 4000) and between
    assert {v.lcp.p50, v.lcp.p75, v.lcp.samples} == {3000.0, 4000.0, 3}
    assert_in_delta v.lcp.p90, 4600, 1.0e-6
    assert_in_delta v.lcp.p99, 4960, 1.0e-6
    assert {v.lcp.good, v.lcp.needs_improvement, v.lcp.poor} == {1 / 3, 1 / 3, 1 / 3}
    assert v.lcp.rating == "needs_improvement"
    # INP 100, 300, 600: p75 450; CLS 0.05, 0.1, 0.3: p75 0.2, two good (0.1 is good)
    assert {v.inp.p75, v.inp.rating} == {450.0, "needs_improvement"}
    assert_in_delta v.cls.p75, 0.2, 1.0e-9
    assert {v.cls.good, v.cls.poor} == {2 / 3, 1 / 3}
    # TTFB 300, 900, 2000: p75 1450 (800 < x <= 1800)
    assert v.ttfb.rating == "needs_improvement"

    assert rows(v.pages, [:value, :samples, :lcp, :inp]) == [
             ["/", 1, 3000.0, 300.0],
             ["/blog/post-1", 1, 5000.0, 600.0],
             ["/pricing", 1, 2000.0, 100.0]
           ]
  end

  test "engagement: scroll depth and time on page from pageleaves", fx do
    e = run!(fx).engagement

    assert {e.pageleaves, e.avg_scroll_pct, e.deep_scroll_rate, e.avg_time_on_page} ==
             {2, 55.0, 0.5, 33.0}

    assert rows(e.pages, [:value, :avg_scroll_pct, :avg_time_on_page]) == [
             ["/", 30.0, 6.0],
             ["/pricing", 80.0, 60.0]
           ]
  end

  test "outbound links skip the site's own domain; 404 pages by title", fx do
    t = run!(fx).tables

    assert rows(t.outbound_links, [:value, :visitors, :clicks]) == [
             ["https://github.com/ket", 1, 1],
             ["https://twitter.com/ket", 1, 1]
           ]

    # "Error 4040 codes" is not a 404 title
    assert rows(t.not_found_pages, [:value, :visitors, :pageviews]) == [["/missing", 1, 1]]
  end

  test "goals: converting visitors and per-row conversions", fx do
    r = run!(fx, %{"goals" => @goals})

    assert r.overview.goals == [
             %{name: "Signup", visitors: 2, conversions: 2, conversion_rate: 0.5},
             %{name: "Pricing", visitors: 1, conversions: 1, conversion_rate: 0.25}
           ]

    # S1 (signup, /pricing) and S4 (signup) converted
    assert rows(r.tables.channel_types, [:value, :conversions, :conversion_rate]) == [
             ["Direct", 1, 1.0],
             ["Email", 0, 0.0],
             ["Organic Search", 1, 1.0],
             ["Paid Search", 0, 0.0],
             ["Referral", 0, 0.0]
           ]

    refute Map.has_key?(hd(run!(fx).tables.channel_types), :conversions)

    assert {:error, %{code: :invalid_input}} =
             run(fx, %{"goals" => [%{"name" => "x", "event" => "a", "path" => "/b"}]})

    assert {:error, %{code: :invalid_input}} = run(fx, %{"goals" => [%{"name" => "x"}]})
  end

  test "path prefix and $channel_type filters reach every tile", fx do
    r = run!(fx, %{"path_prefix" => "/blog"})
    assert {r.overview.pageviews, r.overview.visitors, r.overview.sessions} == {1, 1, 1}
    assert r.vitals.samples == 1 and r.engagement.pageleaves == 0
    assert Enum.map(r.tables.pages, & &1.value) == ["/blog/post-1"]

    paid = [
      %{"scope" => "event", "prop" => "$channel_type", "op" => "eq", "value" => "Paid Search"}
    ]

    r = run!(fx, %{"filters" => paid})
    assert {r.overview.pageviews, r.overview.sessions} == {1, 1}
    assert vs(r.tables.channel_types) == [["Paid Search", 1, 1]]
    # the vitals event of S2 has the same touch
    assert r.vitals.samples == 1
  end

  test "bots: exclude by default, include, only", fx do
    assert run!(fx, %{"bots" => "include"}).overview.pageviews == 8
    assert run!(fx, %{"exclude_bots" => false}).overview.pageviews == 8
    o = run!(fx, %{"bots" => "only"}).overview
    assert {o.pageviews, o.visitors, o.sessions} == {1, 1, 1}
    assert vs(run!(fx, %{"bots" => "only"}).tables.channel_types) == [["Organic Social", 1, 1]]
  end

  test "compare repeats every tile for the previous period", fx do
    r = run!(fx, %{"compare" => "previous_period", "goals" => @goals})
    p = r.compare
    assert {p.overview.pageviews, p.overview.visitors, p.overview.sessions} == {1, 1, 1}
    assert Enum.map(p.tables.pages, & &1.value) == ["/"]
    assert vs(p.tables.channel_types) == [["Direct", 1, 1]]
    assert p.vitals.samples == 0 and p.vitals.lcp.rating == nil and p.vitals.lcp.good == nil
    assert p.engagement.pageleaves == 0 and p.engagement.avg_scroll_pct == nil
    assert Enum.map(p.overview.goals, & &1.visitors) == [0, 0]
    assert r.overview.pageviews == 7
  end

  test "environments are isolated", fx do
    {:ok, r} = run(fx, %{}, env_id: F.other_env())
    assert {r.overview.pageviews, r.overview.sessions} == {1, 1}
    assert r.vitals.samples == 0 and r.tables.outbound_links == []
  end

  test "glob goals" do
    assert Web.glob("/blog/*") == "^/blog/[^/]*$"
    assert Web.glob("/a/**.html") == "^/a/.*\\.html$"
    assert Web.glob("/p(1)") == "^/p\\(1\\)$"
  end

  describe "realtime" do
    defp live(fx, now, q) do
      Insights.web_live(q,
        env_id: F.env(),
        database: fx.db,
        canon_fn: fx.canon,
        conn: fx.r,
        now: now
      )
    end

    test "visitors, sessions and pageviews in the last minutes", fx do
      {:ok, r} = live(fx, ~U[2026-05-01 12:04:00Z], %{})
      assert {r.minutes, r.visitors, r.sessions, r.pageviews} == {5, 1, 1, 1}
      assert rows(r.pages, [:value, :visitors, :pageviews]) == [["/", 1, 1]]
      assert Enum.map(r.referrers, & &1.value) == ["google.com"]
      assert Enum.map(r.countries, & &1.value) == ["US"]

      assert {:ok, %{visitors: 0, pageviews: 0, pages: []}} =
               live(fx, ~U[2026-05-01 12:04:00Z], %{minutes: 1})

      # (10:00, 10:05]: S1 without its first pageview, with the backend event at 10:05
      {:ok, r} = live(fx, ~U[2026-05-01 10:05:00Z], %{"minutes" => 5})
      assert {r.visitors, r.pageviews, Enum.map(r.pages, & &1.value)} == {1, 1, ["/pricing"]}

      assert {:error, %{code: :invalid_input}} = live(fx, @now, %{minutes: 61})
    end
  end

  describe "release adoption" do
    defp releases(fx, over) do
      q =
        Map.merge(
          %{"date_range" => %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "UTC"}},
          over
        )

      Insights.release_adoption(q,
        env_id: F.env(),
        database: fx.db,
        canon_fn: fx.canon,
        conn: fx.r,
        now: @now
      )
    end

    test "share of active users per version, by the last version of the day, merged users once",
         fx do
      {:ok, r} = releases(fx, %{})
      assert r.versions == ["1.1", "0.9", "1.0"]

      assert for(
               b <- r.buckets,
               do: {b.bucket, b.users, rows(b.versions, [:version, :users, :share])}
             ) ==
               [
                 {"2026-05-01T00:00:00+00:00", 2, [["1.0", 1, 0.5], ["1.1", 1, 0.5]]},
                 {"2026-05-02T00:00:00+00:00", 2, [["0.9", 1, 0.5], ["1.1", 1, 0.5]]}
               ]

      {:ok, r} = releases(fx, %{"limit" => 2})
      assert r.versions == ["1.1", "0.9", "$other"]
      assert hd(r.buckets).versions |> Enum.map(& &1.version) == ["$other", "1.1"]

      assert {:error, %{code: :invalid_input}} = releases(fx, %{"goals" => []})
    end
  end
end
