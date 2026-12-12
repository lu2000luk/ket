defmodule Ket.GrowthAnalyticsTest do
  # 05 §13.2-§13.3, §14.1-§14.2 (#119) on a fresh analytics database (the MVs fill `sessions`): the attribution,
  # campaign and landing-page reports over fixture journeys (every number hand-computed), the AI Assistant channel,
  # the referral conversion check (self-referral, same device, reward cap, dedupe) and the click and grant stats.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Growth, IngestWALMemory, Insights, Tenancy}
  alias Ket.Growth.{Links, Offers, ReferralConversion, ReferralProgram, Referrals}
  alias Ket.QueryFixture, as: F

  @now ~U[2026-06-01 00:00:00Z]

  @organic %{ref: "www.google.com"}
  @email %{src: "newsletter", med: "email", cmp: "spring"}
  @ai %{ref: "chatgpt.com"}
  @paid %{src: "google", med: "cpc", ref: "google.com"}

  # session n's UUIDv7 time
  @starts %{
    1 => "2026-04-25 10:00:00",
    2 => "2026-05-01 10:00:00",
    3 => "2026-04-28 09:00:00",
    4 => "2026-05-01 12:00:00",
    5 => "2026-05-02 09:00:00"
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    insert(fx, [
      # user 1: organic search (outside the range, inside the lookback), then the spring email; buys for 100
      {"a1", 1, "$pageview", "2026-04-25 10:00:00", 1, "/blog", @organic, %{}},
      {"a2", 1, "$pageview", "2026-05-01 10:00:00", 2, "/landing", @email, %{}},
      {"a3", 1, "purchase", "2026-05-01 10:05:00", 2, "/landing", @email, %{"revenue" => 100}},
      # user 2: ChatGPT, then a direct visit; buys for 50
      {"b1", 2, "$pageview", "2026-04-28 09:00:00", 3, "/", @ai, %{}},
      {"b2", 2, "$pageview", "2026-05-01 12:00:00", 4, "/", %{}, %{}},
      {"b3", 2, "purchase", "2026-05-01 12:01:00", 4, "/", %{}, %{"revenue" => 50}},
      # user 3: paid search, no purchase
      {"c1", 3, "$pageview", "2026-05-02 09:00:00", 5, "/pricing", @paid, %{}},
      # user 4: a backend purchase without any session
      {"d1", 4, "purchase", "2026-05-02 10:00:00", nil, "", %{}, %{}}
    ])

    %{fx: fx}
  end

  defp insert(fx, rows) do
    selects =
      for {id, user, event, ts, sess, path, a, props} <- rows do
        sid = if sess, do: v7(@starts[sess], sess), else: F.uuid(0)
        url = if path == "", do: "", else: "https://example.com#{path}"

        """
        SELECT toUUID('#{F.env()}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{F.uuid(user)}'), toUUID('#{sid}'),
          0, 1, 365, toDateTime64('#{ts}', 3, 'UTC'), '#{url}', 'example.com', '#{path}', '#{a[:ref]}',
          '#{a[:src]}', '#{a[:med]}', '#{a[:cmp]}', CAST(#{F.str(fx, Jason.encode!(props))} AS JSON)
        """
      end

    F.exec!(
      fx,
      """
      INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot, consent,
        retention_days, received_at, url, host, pathname, referring_domain, utm_source, utm_medium, utm_campaign,
        properties)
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

  defp report(fx, kind, over \\ %{}, opts \\ []) do
    q =
      Map.merge(
        %{
          "date_range" => %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "UTC"},
          "goals" => [%{"name" => "Purchase", "event" => "purchase"}]
        },
        over
      )

    {:ok, r} =
      Insights.attribution(
        kind,
        q,
        [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
      )

    parity({:ok, r}, {kind, q, opts})
    r
  end

  defp by(rows, key), do: Map.new(rows, &{Map.fetch!(&1, key), {&1.conversions, &1.revenue}})

  test "attribution: first touch, last touch and last non-direct credit each conversion once", %{
    fx: fx
  } do
    r = report(fx, :attribution)
    assert r.totals == %{conversions: 3, revenue: 150.0}
    assert r.lookback_days == 30

    assert by(r.models["first_touch"], :channel) == %{
             "Organic Search" => {1, 100.0},
             "AI Assistant" => {1, 50.0},
             "Direct" => {1, 0.0}
           }

    assert by(r.models["last_touch"], :channel) == %{"Email" => {1, 100.0}, "Direct" => {2, 50.0}}

    assert by(r.models["last_non_direct"], :channel) == %{
             "Email" => {1, 100.0},
             "AI Assistant" => {1, 50.0},
             "Direct" => {1, 0.0}
           }

    assert [%{channel: "Direct", share: share} | _] = r.models["last_touch"]
    assert_in_delta share, 2 / 3, 1.0e-9

    # by campaign: the email touch carries its campaign, the others none
    r = report(fx, :attribution, %{}, models: ["last_non_direct"], group_by: "campaign")
    assert Map.keys(r.models) == ["last_non_direct"]

    assert by(r.models["last_non_direct"], :campaign) == %{
             "spring" => {1, 100.0},
             nil => {2, 50.0}
           }

    # a 2-day lookback loses the organic and ChatGPT touches
    r = report(fx, :attribution, %{"lookback_days" => 2})

    assert by(r.models["first_touch"], :channel) == %{
             "Email" => {1, 100.0},
             "Direct" => {2, 50.0}
           }
  end

  test "linear, position based and time decay split a conversion over its touches (22 §10.5)", %{
    fx: fx
  } do
    r = report(fx, :attribution, %{"half_life_days" => 3})
    assert r.half_life_days == 3 and r.truncated == %{conversions: 0, touchpoints: 0}
    assert r.totals == %{conversions: 3, revenue: 150.0}

    # two touches each: linear and position based give half to each; user 4 has none
    for m <- ["linear", "position_based"] do
      assert by(r.models[m], :channel) == %{
               "Organic Search" => {0.5, 50.0},
               "Email" => {0.5, 50.0},
               "AI Assistant" => {0.5, 25.0},
               "Direct" => {1.5, 25.0}
             }
    end

    # 2^(-days/3) of each touch, normalized: user 1 is 6 days + 5 min and 5 min before, user 2 3 days + 3h01 and 1 min
    w = fn mins -> :math.pow(2, -(mins / 1440) / 3) end
    email = w.(5) / (w.(5) + w.(6 * 1440 + 5))
    direct = w.(1) / (w.(1) + w.(3 * 1440 + 181))
    td = Map.new(r.models["time_decay"], &{&1.channel, &1})

    assert_in_delta td["Email"].conversions, email, 1.0e-9
    assert_in_delta td["Organic Search"].conversions, 1 - email, 1.0e-9
    assert_in_delta td["Email"].revenue, 100 * email, 1.0e-6
    assert_in_delta td["AI Assistant"].conversions, 1 - direct, 1.0e-9
    assert_in_delta td["Direct"].conversions, 1 + direct, 1.0e-9
    assert_in_delta td["Direct"].revenue, 50 * direct, 1.0e-6

    # campaigns.report credits by any model
    c = report(fx, :campaigns, %{}, model: "linear")

    assert [%{campaign: "spring", channel: "Email", conversions: 0.5, revenue: 50.0}] =
             Enum.filter(c.rows, &(&1.campaign == "spring"))
  end

  test "campaigns and landing pages: sessions started in the range by channel", %{fx: fx} do
    r = report(fx, :campaigns)
    assert r.model == "last_non_direct"
    rows = Map.new(r.rows, &{{&1.campaign, &1.channel}, &1})

    assert %{sessions: 1, visitors: 1, converting_sessions: 1, conversions: 1, revenue: 100.0} =
             rows[{"spring", "Email"}]

    # user 4's sessionless purchase is credited to Direct; user 2's to AI Assistant, which had no session here
    assert %{sessions: 1, converting_sessions: 1, conversions: 1, revenue: +0.0} =
             rows[{nil, "Direct"}]

    assert %{sessions: 1, converting_sessions: 0, conversions: 0} = rows[{nil, "Paid Search"}]
    assert map_size(rows) == 3

    r = report(fx, :landing_pages)
    pages = Map.new(r.rows, &{{&1.page, &1.channel}, {&1.sessions, &1.converting_sessions}})

    assert pages == %{
             {"/landing", "Email"} => {1, 1},
             {"/", "Direct"} => {1, 1},
             {"/pricing", "Paid Search"} => {1, 0}
           }
  end

  test "the reports validate their inputs", %{fx: fx} do
    opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]
    range = %{"from" => "2026-05-01", "to" => "2026-05-02"}

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Insights.attribution(:attribution, %{"date_range" => range}, opts)

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Insights.attribution(
               :attribution,
               %{
                 "date_range" => range,
                 "goals" => [%{"name" => "x", "event" => "x"}],
                 "lookback_days" => 91
               },
               opts
             )
  end

  describe "referrals, links and offers on the analytics store" do
    setup %{fx: fx} do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: "prod",
          name: "prod",
          kind: :production
        })

      IngestWALMemory.reset()
      %{env: env.id, prj: prj.id, uuid: Growth.uuid(env.id), opts: [database: fx.db, conn: fx.r]}
    end

    # rows `{id, user uuid, event, ts, opts}`: `app`, `url`, `device`, `props`
    defp raw(fx, env_uuid, rows) do
      selects =
        for {id, user, event, ts, o} <- rows do
          """
          SELECT toUUID('#{env_uuid}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
            reinterpretAsUUID(sipHash128('#{env_uuid}#{id}')), '#{id}', toUUID('#{user}'), '#{o[:app] || ""}',
            '#{o[:anon] || ""}', toUUID('#{o[:device] || F.uuid(0)}'), 365, toDateTime64('#{ts}', 3, 'UTC'),
            '#{o[:url] || ""}', CAST(#{F.str(fx, Jason.encode!(o[:props] || %{}))} AS JSON)
          """
        end

      F.exec!(
        fx,
        """
        INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, app_user_id, anonymous_id,
          device_id, retention_days, received_at, url, properties)
        #{Enum.join(selects, "UNION ALL\n")}
        """,
        [],
        settings: [insert_deduplicate: 0, json_type_escape_dots_in_keys: 1]
      )
    end

    defp usr_uuid(env, app), do: Growth.uuid(Ket.ID.derive_user(env, :app_user, app))

    test "conversions: converted, capped, self-referral, same device; once per user",
         %{fx: fx} = c do
      {:ok, p} =
        Referrals.create(c.env, %{
          key: "friends",
          destination_url: "https://example.com/signup",
          conversion_event: "subscribed",
          rules: %{"max_rewards_per_referrer" => 1}
        })

      {:ok, p} =
        p
        |> Ecto.Changeset.change(checked_until: ~U[2026-04-30 00:00:00.000000Z])
        |> Repo.update()

      {:ok, %{code: code, user_id: referrer}} =
        Referrals.code(c.env, "friends", %{app_user_id: "r1"})

      [r1, a, b, d, e] = for u <- ~w(r1 a1 b1 d1 e1), do: usr_uuid(c.env, u)
      dev = F.uuid(77)

      raw(fx, c.uuid, [
        {"r0", r1, "$pageview", "2026-04-30 09:00:00", device: dev},
        # a1 lands from the share link, subscribes an hour later: converted
        {"a0", a, "$pageview", "2026-05-01 10:00:00",
         app: "a1", url: "https://example.com/signup?ket_ref=#{code}"},
        {"a1", a, "subscribed", "2026-05-01 11:00:00", app: "a1"},
        # b1 carries the SDK's ket_ref property (lower case) and subscribes later: over the referrer's cap
        {"b0", b, "$pageview", "2026-05-01 12:00:00",
         props: %{"ket_ref" => String.downcase(code)}},
        {"b1", b, "subscribed", "2026-05-01 12:30:00", app: "b1"},
        # the referrer uses its own link
        {"r1", r1, "$pageview", "2026-05-01 13:00:00",
         url: "https://example.com/?ket_ref=#{code}"},
        {"r2", r1, "subscribed", "2026-05-01 13:10:00", app: "r1"},
        # d1 shares the referrer's device
        {"d0", d, "$pageview", "2026-05-01 14:00:00",
         device: dev, url: "https://example.com/?ket_ref=#{code}"},
        {"d1", d, "subscribed", "2026-05-01 14:05:00", app: "d1", device: dev},
        # e1 was a customer before clicking a share link: a repeat purchase is no referral
        {"e0", e, "subscribed", "2026-04-20 10:00:00", app: "e1"},
        {"e1", e, "$pageview", "2026-05-01 16:00:00",
         app: "e1", url: "https://example.com/signup?ket_ref=#{code}"},
        {"e2", e, "subscribed", "2026-05-01 16:30:00", app: "e1"},
        # an unreferred subscriber
        {"z1", F.uuid(99), "subscribed", "2026-05-01 15:00:00", app: "z1"}
      ])

      opts = [database: fx.db, conn: fx.r, canon_fn: fx.canon, now: ~U[2026-05-03 00:00:00Z]]
      assert {:ok, new} = Referrals.check_conversions(p, opts)

      statuses =
        Map.new(new, fn x ->
          {x.referred, x.status}
        end)

      assert statuses == %{
               Growth.usr(a) => "converted",
               Growth.usr(b) => "capped",
               Growth.usr(r1) => "self_referral",
               Growth.usr(d) => "same_device"
             }

      assert Enum.all?(new, &(&1.referrer == referrer))

      # one $referral_converted, for the referred user
      converted =
        for {_, evs} <- IngestWALMemory.appended(),
            {ev, _} <- evs,
            "$referral_converted" in Tuple.to_list(ev),
            do: ev

      assert length(converted) == 1
      assert Repo.get!(ReferralProgram, p.id).checked_until == ~U[2026-05-02 23:58:00.000000Z]

      # the next run re-reads the overlap and records nothing twice
      assert {:ok, []} = Referrals.check_conversions(Repo.get!(ReferralProgram, p.id), opts)

      assert Repo.aggregate(from(x in ReferralConversion, where: x.program_id == ^p.id), :count) ==
               4

      raw(fx, c.uuid, [
        {"k1", F.uuid(0), "$referral_click", "2026-05-01 10:00:00",
         anon: "ck_1", props: %{"program" => "friends", "code" => code}}
      ])

      assert {:ok,
              %{
                codes: 1,
                clicks: 1,
                filtered_clicks: 0,
                conversions: 1,
                blocked: blocked,
                conversion_rate: 1.0
              }} =
               Referrals.stats(
                 c.env,
                 "friends",
                 ~U[2026-05-01 00:00:00Z],
                 ~U[2026-05-02 00:00:00Z],
                 c.opts
               )

      assert blocked == %{"capped" => 1, "self_referral" => 1, "same_device" => 1}
    end

    test "link clicks and offer grant-to-redeem stats", %{fx: fx} = c do
      {:ok, l} = Links.create(c.env, %{destination_url: "https://example.com"}, "m")

      raw(fx, c.uuid, [
        {"l1", F.uuid(0), "$link_click", "2026-05-01 10:00:00",
         anon: "ck_1", props: %{"link" => l.id}},
        {"l2", F.uuid(0), "$link_click", "2026-05-01 11:00:00",
         anon: "ck_1", props: %{"link" => l.id}},
        {"l3", F.uuid(0), "$link_click", "2026-05-02 10:00:00",
         anon: "ck_2", props: %{"link" => l.id}},
        {"l4", F.uuid(0), "$link_click", "2026-05-02 10:00:00",
         anon: "ck_3", props: %{"link" => "lnk_other"}},
        {"l5", F.uuid(0), "$link_click_filtered", "2026-05-02 11:00:00",
         anon: "ck_4", props: %{"link" => l.id, "filter_type" => "ua", "filter_value" => "curl/"}},
        {"l6", F.uuid(0), "$link_click_filtered", "2026-05-03 11:00:00",
         anon: "ck_4", props: %{"link" => l.id, "filter_type" => "ua", "filter_value" => "curl/"}},
        {"o1", F.uuid(1), "$offer_granted", "2026-05-01 10:00:00",
         app: "u1", props: %{"offer" => "winback", "source" => "api"}},
        {"o2", F.uuid(2), "$offer_granted", "2026-05-01 10:00:00",
         app: "u2", props: %{"offer" => "winback", "source" => "api"}},
        {"o3", F.uuid(1), "$offer_redeemed", "2026-05-01 12:00:00",
         app: "u1", props: %{"offer" => "winback", "source" => "api"}}
      ])

      from = ~U[2026-05-01 00:00:00Z]
      to = ~U[2026-05-03 00:00:00Z]

      # filtered visits are their own number; they never add clicks or visitors
      assert {:ok,
              %{
                clicks: 3,
                visitors: 2,
                filtered: 1,
                by_day: [
                  %{day: "2026-05-01", clicks: 2, filtered: 0},
                  %{day: "2026-05-02", clicks: 1, filtered: 1}
                ]
              }} =
               Links.stats(c.env, l.id, from, to, c.opts)

      # a day with only filtered visits
      assert {:ok, %{clicks: 0, visitors: 0, filtered: 1, by_day: [%{clicks: 0, filtered: 1}]}} =
               Links.stats(
                 c.env,
                 l.id,
                 ~U[2026-05-03 00:00:00Z],
                 ~U[2026-05-04 00:00:00Z],
                 c.opts
               )

      assert {:ok,
              [%{offer: "winback", source: "api", granted: 2, redeemed: 1, redeem_rate: 0.5}]} =
               Offers.stats(c.env, from, to, c.opts)
    end
  end
end
