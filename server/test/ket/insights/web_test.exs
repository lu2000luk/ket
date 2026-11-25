defmodule Ket.Insights.WebTest do
  # The web dashboard from fixture traffic (#38): realistic sessions inserted into a fresh ClickHouse database
  # (the MVs fill `sessions` and `web_hourly`), every tile checked against hand-computed numbers.
  # Times are UTC; Europe/Rome is UTC+1 in March 2026 before the 29th, so the range 2026-03-10..11 (Rome)
  # is 03-09 23:00 .. 03-11 23:00 UTC, and the previous period is 03-08..09 (Rome).
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  # session dimensions, set on every event of the session (the session keeps its first event's)
  @google %{
    ref: "google.com",
    src: "google",
    med: "cpc",
    cmp: "spring",
    ctry: "IT",
    dev: "desktop",
    brw: "Chrome",
    os: "Windows"
  }
  @direct_de %{ctry: "DE", dev: "mobile", brw: "Safari", os: "iOS"}
  @hn %{ref: "news.ycombinator.com", ctry: "US", dev: "desktop", brw: "Firefox", os: "macOS"}
  @tw %{ref: "t.co", ctry: "US", dev: "desktop", brw: "Firefox", os: "macOS"}
  @fr %{ref: "google.com", ctry: "FR", dev: "tablet", brw: "Chrome", os: "Android"}
  @mail %{
    src: "newsletter",
    med: "email",
    cmp: "march",
    ctry: "IT",
    dev: "mobile",
    brw: "Safari",
    os: "iOS"
  }
  @it_desk %{ctry: "IT", dev: "desktop", brw: "Chrome", os: "Windows"}

  # session n starts at this time (its UUIDv7 encodes it, as the SDK's does)
  @starts %{
    0 => "2026-03-09 22:30:00",
    1 => "2026-03-10 08:00:00",
    2 => "2026-03-10 09:00:00",
    3 => "2026-03-10 10:00:00",
    4 => "2026-03-10 12:00:00",
    5 => "2026-03-10 22:50:00",
    6 => "2026-03-11 09:00:00",
    7 => "2026-03-11 15:00:00",
    8 => "2026-03-10 11:00:00",
    9 => "2026-03-10 11:00:00",
    10 => "2026-03-11 23:30:00"
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    insert(fx, [
      # S0: previous period (Rome 03-09 23:30), its second pageview is in range (Rome 03-10 00:10)
      {"e0a", 1, "$pageview", "2026-03-09 22:30:00", 0, "/", @it_desk, []},
      {"e0b", 1, "$pageview", "2026-03-09 23:10:00", 0, "/pricing", @it_desk, []},
      # S1: two pageviews and a pageleave, 120 s; the second pageview's referrer is internal
      {"e1a", 1, "$pageview", "2026-03-10 08:00:00", 1, "/", @google, []},
      {"e1b", 1, "$pageview", "2026-03-10 08:01:00", 1, "/pricing",
       %{@google | ref: "example.com"}, []},
      {"e1c", 1, "$pageleave", "2026-03-10 08:02:00", 1, "/pricing", @google, []},
      # S2: one pageview, 0 s: bounce
      {"e2a", 2, "$pageview", "2026-03-10 09:00:00", 2, "/", @direct_de, []},
      # S3: one pageview and a click 9 s later: bounce; S4: the same with 10 s: not a bounce
      {"e3a", 3, "$pageview", "2026-03-10 10:00:00", 3, "/blog", @hn, []},
      {"e3b", 3, "$autocapture", "2026-03-10 10:00:09", 3, "/blog", @hn, []},
      {"e4a", 3, "$pageview", "2026-03-10 12:00:00", 4, "/blog/post", @tw, []},
      {"e4b", 3, "$autocapture", "2026-03-10 12:00:10", 4, "/blog/post", @tw, []},
      # S5: starts Rome 23:50 on 03-10, ends 00:20 on 03-11
      {"e5a", 4, "$pageview", "2026-03-10 22:50:00", 5, "/docs", @fr, []},
      {"e5b", 4, "$pageview", "2026-03-10 23:20:00", 5, "/docs/start", @fr, []},
      # S6: anonymous user 5 identifies as user 6 mid-session (merged 6 -> 5); S7: user 6 again
      {"e6a", 5, "$pageview", "2026-03-11 09:00:00", 6, "/", @mail, []},
      {"e6b", 6, "$pageview", "2026-03-11 09:05:00", 6, "/signup", @mail, []},
      {"e7a", 6, "$pageview", "2026-03-11 15:00:00", 7, "/app", @it_desk, []},
      {"e7b", 6, "$pageleave", "2026-03-11 15:00:30", 7, "/app", @it_desk, []},
      # S8: a bot; S9: another environment; S10: Rome 03-12, after the range
      {"e8a", 7, "$pageview", "2026-03-10 11:00:00", 8, "/", @it_desk, bot: 1},
      {"e9a", 8, "$pageview", "2026-03-10 11:00:00", 9, "/", @it_desk, env: F.other_env()},
      {"eaa", 2, "$pageview", "2026-03-11 23:30:00", 10, "/", @direct_de, []},
      # cookieless: a daily id each day, no session (consent analytics + cookieless bit)
      {"c1", 9, "$pageview", "2026-03-10 14:00:00", nil, "/", %{ctry: "IT"}, consent: 0x8001},
      {"c2", 10, "$pageview", "2026-03-11 14:00:00", nil, "/", %{ctry: "IT"}, consent: 0x8001}
    ])

    F.merge(fx, 6, 5)
    fx
  end

  defp insert(fx, rows) do
    selects =
      for {id, user, event, ts, sess, path, a, opts} <- rows do
        sid = if sess, do: v7(@starts[sess], sess), else: F.uuid(0)

        """
        SELECT toUUID('#{opts[:env] || F.env()}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{F.uuid(user)}'), toUUID('#{sid}'),
          #{opts[:bot] || 0}, #{opts[:consent] || 1}, 365, toDateTime64('#{ts}', 3, 'UTC'),
          'https://example.com#{path}?q=1', 'example.com', '#{path}', '#{a[:ref]}', '#{a[:src]}', '#{a[:med]}',
          '#{a[:cmp]}', '#{a[:ctry]}', '#{a[:dev]}', '#{a[:brw]}', '#{a[:os]}'
        """
      end

    Ch.query!(
      fx.w,
      """
      INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot, consent,
        retention_days, received_at, url, host, pathname, referring_domain, utm_source, utm_medium,
        utm_campaign, country_code, device_type, browser, os)
      #{Enum.join(selects, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0]
    )
  end

  # a UUIDv7 whose time is `ts` (UTC) and whose random part is `n`
  defp v7(ts, n) do
    ms =
      ts
      |> NaiveDateTime.from_iso8601!()
      |> DateTime.from_naive!("Etc/UTC")
      |> DateTime.to_unix(:millisecond)

    <<a::binary-8, b::binary-4>> = ms |> Integer.to_string(16) |> String.pad_leading(12, "0")
    "#{a}-#{b}-7000-8000-" <> String.pad_leading(Integer.to_string(n, 16), 12, "0")
  end

  defp run(fx, over, opts \\ [prefer: :raw]) do
    q =
      Map.merge(
        %{
          "date_range" => %{
            "from" => "2026-03-10",
            "to" => "2026-03-11",
            "timezone" => "Europe/Rome"
          }
        },
        over
      )

    q
    |> Insights.web(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    )
    |> parity(q)
  end

  defp run!(fx, over \\ %{}, opts \\ [prefer: :raw]) do
    {:ok, r} = run(fx, over, opts)
    r
  end

  defp rows(table, keys), do: for(r <- table, do: Enum.map(keys, &Map.fetch!(r, &1)))
  defp sess(table), do: rows(table, [:value, :visitors, :sessions, :bounce_rate])

  test "overview: merged visitors, cookieless daily ids, bounce rule, sessions by start", fx do
    r = run!(fx)
    o = r.overview

    # visitors 1, 2, 3, 4, 5 (= 6), and the cookieless 9 and 10; S0's in-range pageview counts, S0 does not
    assert {o.visitors, o.pageviews, o.sessions} == {7, 13, 7}
    # S2 (0 s) and S3 (9 s) bounce; S4 (10 s) and S7 (one pageview, 30 s) do not
    assert o.bounce_rate == 2 / 7
    # 120 + 0 + 9 + 10 + 1800 + 300 + 30
    assert_in_delta o.avg_session_duration, 2269 / 7, 1.0e-9
    assert r.meta.rollup == nil and r.meta.plans == [:raw] and r.compare == nil
  end

  test "series: a session past midnight belongs to its start day, its pageviews to their own",
       fx do
    r = run!(fx)

    assert rows(r.series, [:bucket, :visitors, :pageviews, :sessions]) == [
             ["2026-03-10T00:00:00+01:00", 5, 8, 5],
             ["2026-03-11T00:00:00+01:00", 3, 5, 2]
           ]
  end

  test "pages by visitors then pageviews; limit", fx do
    r = run!(fx)

    assert rows(r.tables.pages, [:value, :visitors, :pageviews]) == [
             ["/", 5, 5],
             ["/pricing", 1, 2],
             ["/app", 1, 1],
             ["/blog", 1, 1],
             ["/blog/post", 1, 1],
             ["/docs", 1, 1],
             ["/docs/start", 1, 1],
             ["/signup", 1, 1]
           ]

    r3 = run!(fx, %{"limit" => 3})
    assert Enum.map(r3.tables.pages, & &1.value) == ["/", "/pricing", "/app"]
    assert Enum.all?(Map.values(r3.tables), &(length(&1) <= 3))
  end

  test "entry and exit pages", fx do
    t = run!(fx).tables

    assert sess(t.entry_pages) == [
             ["/", 3, 3, 1 / 3],
             ["/app", 1, 1, 0.0],
             ["/blog", 1, 1, 1.0],
             ["/blog/post", 1, 1, 0.0],
             ["/docs", 1, 1, 0.0]
           ]

    # the last event's path: S1 and S7 end on a pageleave, S3 and S4 on a click
    assert Enum.map(t.exit_pages, &{&1.value, &1.sessions}) == [
             {"/", 1},
             {"/app", 1},
             {"/blog", 1},
             {"/blog/post", 1},
             {"/docs/start", 1},
             {"/pricing", 1},
             {"/signup", 1}
           ]
  end

  test "referrers and UTM are the session's first touch", fx do
    t = run!(fx).tables

    assert sess(t.referrers) == [
             ["", 2, 3, 1 / 3],
             ["google.com", 2, 2, 0.0],
             ["news.ycombinator.com", 1, 1, 1.0],
             ["t.co", 1, 1, 0.0]
           ]

    assert sess(t.utm_sources) == [
             ["", 4, 5, 0.4],
             ["google", 1, 1, 0.0],
             ["newsletter", 1, 1, 0.0]
           ]

    assert Enum.map(t.utm_mediums, & &1.value) == ["", "cpc", "email"]
    assert Enum.map(t.utm_campaigns, & &1.value) == ["", "march", "spring"]
  end

  test "devices, browsers, OS and countries", fx do
    t = run!(fx).tables

    assert sess(t.device_types) == [
             ["desktop", 3, 4, 0.25],
             ["mobile", 2, 2, 0.5],
             ["tablet", 1, 1, 0.0]
           ]

    assert sess(t.browsers) == [
             ["Chrome", 3, 3, 0.0],
             ["Safari", 2, 2, 0.5],
             ["Firefox", 1, 2, 0.5]
           ]

    assert Enum.map(t.os, &{&1.value, &1.visitors, &1.sessions}) == [
             {"Windows", 2, 2},
             {"iOS", 2, 2},
             {"macOS", 1, 2},
             {"Android", 1, 1}
           ]

    assert sess(t.countries) == [
             ["IT", 2, 3, 0.0],
             ["US", 1, 2, 0.5],
             ["DE", 1, 1, 1.0],
             ["FR", 1, 1, 0.0]
           ]
  end

  test "filters select pageviews and the sessions with a matching pageview", fx do
    it = [%{"scope" => "event", "prop" => "$country_code", "op" => "eq", "value" => "IT"}]
    o = run!(fx, %{"filters" => it}).overview
    # S0's in-range pageview is IT, but S0 started before the range
    assert {o.visitors, o.pageviews, o.sessions, o.bounce_rate} == {4, 8, 3, 0.0}
    assert o.avg_session_duration == 150.0

    blog = [%{"scope" => "event", "prop" => "pathname", "op" => "eq", "value" => "/blog"}]
    o = run!(fx, %{"filters" => blog}).overview

    assert {o.visitors, o.pageviews, o.sessions, o.bounce_rate, o.avg_session_duration} ==
             {1, 1, 1, 1.0, 9.0}
  end

  test "the web_hourly rollup answers pageviews and visitors, with pre-merge visitors", fx do
    r = run!(fx, %{}, [])
    assert r.meta.rollup == "web_hourly" and :rollup in r.meta.plans
    # users 5 and 6 are two ids in the rollup sketch
    assert {r.overview.visitors, r.overview.pageviews, r.overview.sessions} == {8, 13, 7}
    assert rows(r.series, [:visitors, :pageviews, :sessions]) == [[5, 8, 5], [4, 5, 2]]
    assert Enum.map(r.tables.pages, & &1.value) == Enum.map(run!(fx).tables.pages, & &1.value)

    it = [%{"scope" => "event", "prop" => "country_code", "op" => "eq", "value" => "IT"}]
    r = run!(fx, %{"filters" => it}, [])
    assert r.meta.rollup == "web_hourly"
    assert {r.overview.visitors, r.overview.pageviews} == {5, 8}

    # a property outside the rollup, or bots included, reads raw events
    url = [%{"scope" => "event", "prop" => "$current_url", "op" => "contains", "value" => "blog"}]
    assert run!(fx, %{"filters" => url}, []).meta.rollup == nil
    assert run!(fx, %{"exclude_bots" => false}, []).meta.rollup == nil
  end

  test "bots are excluded by default", fx do
    o = run!(fx, %{"exclude_bots" => false}).overview
    assert {o.visitors, o.pageviews, o.sessions, o.bounce_rate} == {8, 14, 8, 3 / 8}
  end

  test "environments are isolated", fx do
    {:ok, r} = run(fx, %{}, prefer: :raw, env_id: F.other_env())
    assert {r.overview.visitors, r.overview.pageviews, r.overview.sessions} == {1, 1, 1}
    assert Enum.map(r.tables.pages, & &1.value) == ["/"]
  end

  test "compare: the previous period's overview and series", fx do
    r = run!(fx, %{"compare" => "previous_period"})
    p = r.compare.overview
    # S0 only: its first pageview; two pageviews in the session, 40 min, no bounce
    assert {p.visitors, p.pageviews, p.sessions, p.bounce_rate, p.avg_session_duration} ==
             {1, 1, 1, 0.0, 2400.0}

    assert rows(r.compare.series, [:bucket, :visitors, :pageviews, :sessions]) == [
             ["2026-03-08T00:00:00+01:00", 0, 0, 0],
             ["2026-03-09T00:00:00+01:00", 1, 1, 1]
           ]

    assert r.overview.pageviews == 13
  end

  test "an empty range has no rates", fx do
    o = run!(fx, %{"date_range" => %{"from" => "2026-01-01", "to" => "2026-01-02"}}).overview

    assert o == %{
             visitors: 0,
             pageviews: 0,
             sessions: 0,
             bounce_rate: nil,
             avg_session_duration: nil
           }
  end

  test "invalid queries", fx do
    assert {:error, %{code: :invalid_input}} = run(fx, %{"limit" => 26})
    assert {:error, %{code: :invalid_input}} = run(fx, %{"bogus" => 1})
    assert {:error, %{code: :invalid_input}} = run(fx, %{"interval" => "minute"})

    assert {:error, %{code: :invalid_input}} =
             run(fx, %{"filters" => [%{"scope" => "event", "prop" => "a'b", "op" => "is_set"}]})
  end
end
