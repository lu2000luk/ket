defmodule Ket.RevenueTest do
  # Revenue analytics end to end (roadmap #35 "Revenue dashboard from fixture webhooks"): fixture deliveries of the
  # three providers (hand-built from Stripe's API reference, Apple's App Store Server Notifications V2 and Google's
  # RTDN / Pub/Sub push documentation; signed here with test keys) go through the real `POST /i/v1/hooks/<rev_id>`
  # route, the import jobs, the disk WAL and the revenue_events / events batchers into a fresh ClickHouse database,
  # then `revenue.query` answers. Every expected number is computed by hand in the comments. The WAL log, Oban and
  # the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Ingest.{Batcher, RateLimit}
  alias Ket.Ingest.WAL.{Disk, Log}
  alias Ket.QueryFixture, as: F
  alias Ket.Revenue.{Money, Play, Source}
  alias Ket.RevenueFakes, as: Fake
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @pool :a35_ch
  @secret "whsec_a35_stripe_signing_secret"
  @audience "https://ket.example/i/v1/hooks/play"
  @pusher "play-push@example.iam.gserviceaccount.com"
  @sa Jason.encode!(%{
        "type" => "service_account",
        "client_email" => "play-api@example.iam.gserviceaccount.com",
        "private_key" =>
          "-----BEGIN PRIVATE KEY-----\nMIIBVQIBADANBgkqhkiG9w0BAQEFAASCAT8wggE7AgEAAkEA\n-----END PRIVATE KEY-----\n"
      })

  setup_all do
    fx = F.setup_db()

    # DuckDB: the fixture's owner is the users' connection too
    users_ch =
      if fx.backend == :duckdb,
        do: fx.w,
        else:
          elem(
            Ch.start_link(
              hostname: @host,
              port: 18_123,
              username: "ket",
              password: "ket",
              database: fx.db,
              pool_size: 4
            ),
            1
          )

    chain = Fake.chain()
    google = Fake.rsa()
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{fx.db}")
    )

    Application.put_env(:ket, Ket.Users, ch: users_ch)

    Application.put_env(:ket, Ket.Revenue,
      http: Fake,
      play_api: Fake.Play,
      apple_roots: [chain.root]
    )

    Application.put_env(:ket, :revenue_test_jwks, [Map.put(google.jwk, "kid", "k1")])

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Ket.Users)
      Application.delete_env(:ket, Ket.Revenue)
      Application.delete_env(:ket, :revenue_test_jwks)
      F.drop(fx)
    end)

    %{fx: fx, chain: chain, google: google}
  end

  setup %{fx: fx, tmp_dir: dir} do
    Process.put(:revenue_fx, fx)

    if fx.backend == :clickhouse,
      do:
        start_supervised!(
          {Ch,
           [hostname: @host, port: 18_123, username: "ket", password: "ket"] ++
             [name: @pool, database: fx.db, settings: [async_insert: 0, wait_end_of_query: 1]]}
        )

    start_supervised!({Log, dir: dir, disk_free: fn _ -> nil end})
    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.merge(old, wal: Disk, wal_dir: dir))
    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)

    for t <- [:revenue_events, :events],
        do: start_supervised!({Batcher, table: t, log: Log, conn: pool(fx), flush_ms: 20}, id: t)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    :ets.delete_all_objects(RateLimit.table())
    Play.reset_jwks()
    Application.put_env(:ket, :revenue_test_pid, self())
    on_exit(fn -> Application.delete_env(:ket, :revenue_test_pid) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug ->
      Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: :production})
    end

    {:ok, prod} = env.("prod")
    {:ok, other} = env.("other")

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})

    %{
      env: prod,
      other: other,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-35"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id},
      agent: %Actor{kind: :agent, id: "agt_1", org_id: org.id, on_behalf_of: mem.id}
    }
  end

  # ---- helpers --------------------------------------------------------------------------------------------------

  defp source!(c, env, provider, extra \\ %{}) do
    base =
      case provider do
        "stripe" ->
          %{"secret" => @secret}

        "app_store" ->
          %{"config" => %{"bundle_id" => "com.example.app"}}

        "play" ->
          %{
            "config" => %{
              "package_name" => "com.example.app",
              "audience" => @audience,
              "service_account_email" => @pusher,
              "plans" => %{"monthly" => "P1M", "monthly-plus" => "P1M"}
            },
            "credentials" => @sa
          }
      end

    params =
      base
      |> Map.merge(extra)
      |> Map.merge(%{"env_id" => env.id, "provider" => provider, "name" => provider})

    {:ok, s} = Ops.run("revenue_sources.create", c.admin, params)
    s
  end

  defp post(id, body, headers) do
    headers
    |> Enum.reduce(conn(:post, "/i/v1/hooks/#{id}", body), fn {k, v}, conn ->
      put_req_header(conn, k, v)
    end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp now, do: System.os_time(:second)
  defp hex(bin), do: Base.encode16(bin, case: :lower)

  # Stripe's documented scheme: t=<ts>,v1=hex(HMAC-SHA256(secret, "<ts>.<body>"))
  defp stripe_headers(body, secret \\ @secret, ts \\ now()),
    do: [
      {"stripe-signature",
       "t=#{ts},v1=#{hex(:crypto.mac(:hmac, :sha256, secret, "#{ts}.#{body}"))}"}
    ]

  defp stripe!(src, name), do: stripe_raw!(src, Fake.fixture("stripe/#{name}.json"))

  defp stripe_raw!(src, evt) do
    body = Jason.encode!(evt)
    assert post(src.id, body, stripe_headers(body)).status == 202
  end

  defp apple!(c, src, name, chain \\ nil) do
    body = Fake.apple_body(chain || c.chain, Fake.fixture("app_store/#{name}.json"))
    post(src.id, body, [{"content-type", "application/json"}])
  end

  defp google_claims(extra \\ %{}),
    do:
      Map.merge(
        %{
          "iss" => "https://accounts.google.com",
          "aud" => @audience,
          "email" => @pusher,
          "email_verified" => true,
          "iat" => now(),
          "exp" => now() + 3600,
          "sub" => "1234567890"
        },
        extra
      )

  defp play!(c, src, name, claims \\ %{}, kid \\ "k1") do
    body = Fake.push_body(Fake.fixture("play/#{name}.json"))
    token = Fake.jwt(c.google, kid, google_claims(claims))
    post(src.id, body, [{"authorization", "Bearer " <> token}])
  end

  defp drain, do: Oban.drain_queue(queue: :revenue, with_scheduled: true, with_recursion: true)

  # the batchers caught up with the WAL head (bounded polling: the inserts are background work)
  defp caught_up(n \\ 400) do
    {:ok, head} = Log.subscribe(self())
    ck = Log.checkpoints()

    cond do
      ck[:ch_revenue_events] == head and ck[:ch_events] == head -> :ok
      n == 0 -> flunk("the batchers did not catch up")
      true -> Process.sleep(25) && caught_up(n - 1)
    end
  end

  defp settle(c) do
    drain()
    caught_up()
    sql!("SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")
  end

  defp query(c, env, params, actor \\ nil) do
    params =
      Map.merge(
        %{
          "env_id" => env.id,
          "date_range" => %{"from" => "2026-01-01", "to" => "2026-05-31", "timezone" => "UTC"},
          "interval" => "month"
        },
        params
      )

    Ops.run("revenue.query", actor || c.admin, params, conn: c.fx.r, canon_fn: c.fx.canon)
  end

  defp q(sql), do: sql!(sql).rows

  # the test's own pool (ClickHouse: database fx.db, so names are bare; DuckDB: the fixture owner, schema ket)
  defp pool(%{backend: :duckdb, w: w}), do: w
  defp pool(_fx), do: @pool

  defp sql!(sql) do
    case Process.get(:revenue_fx) do
      %{backend: :duckdb} = fx -> F.exec!(fx, sql)
      _ -> Ch.query!(@pool, sql)
    end
  end

  defp env_uuid(env) do
    {:ok, bin} = Ket.ID.decode(env.id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp usr(env, kind, id) do
    {:ok, {_, bin}} = env.id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    Ecto.UUID.cast!(bin)
  end

  defp col(points, key), do: Enum.map(points, &Map.fetch!(&1, key))

  # ---- the dashboard --------------------------------------------------------------------------------------------

  test "revenue dashboard from fixture webhooks of Stripe, the App Store and Play", c do
    stripe = source!(c, c.env, "stripe")
    ios = source!(c, c.env, "app_store")
    android = source!(c, c.env, "play")

    {:ok, _} =
      Ops.run("revenue_settings.update", c.admin, %{
        "env_id" => c.env.id,
        "fx_rates" => %{"EUR" => 1.25}
      })

    # Stripe. Out of order: bob's trial conversion (b02) before the trial start (b01); the checkout session that
    # names bob (b06) last of all. Duplicates: a02 twice (same event id) and in_A1 again as invoice.payment_succeeded.
    for f <-
          ~w(a01_sub_created a02_invoice_paid a02_invoice_paid a02b_invoice_payment_succeeded b02_trial_converted
                b01_sub_trialing b03_invoice_paid a03_invoice_paid a04_sub_upgraded a05_invoice_proration
                c01_sub_annual c02_invoice_paid b04_invoice_paid b05_charge_refunded a06_invoice_paid
                a07_sub_cancel_at_period_end c03_dispute_created a08_sub_deleted a09_resubscribed a10_invoice_paid
                b06_checkout_completed),
        do: stripe!(stripe, f)

    # App Store: carol's trial, conversion, renewal (delivered twice), cancellation at period end, expiry; dave's
    # yearly purchase refunded in its first period; a Sandbox notification is acknowledged and ignored.
    for f <-
          ~w(i1_subscribed_trial i2_did_renew_after_trial i3_did_renew i3_did_renew i4_auto_renew_disabled
                i5_expired d1_subscribed_yearly d2_refund i6_sandbox),
        do: assert(apple!(c, ios, f).status == 202)

    # Play: erin buys, renews (pushed twice), upgrades (a new token replacing the old), has the upgrade voided,
    # renews; a license-tester purchase is skipped.
    for f <-
          ~w(p1_purchased p2_renewed p2_renewed p3_upgraded p4_voided p5_renewed p6_test_purchase),
        do: assert(play!(c, android, f).status == 202)

    # 21 Stripe + 8 App Store (i3 once, no Sandbox) + 6 Play (p2 once) jobs; a02 and i3 / p2 redeliveries collapse
    jobs = Repo.all(from j in Oban.Job, where: j.queue == "revenue")
    assert length(jobs) == 20 + 7 + 6

    settle(c)

    # every delivery once in revenue_events (in_A1 is one row; b06, i6, p6 write none)
    assert [[n]] =
             q("SELECT count() FROM revenue_events FINAL WHERE env_id = '#{env_uuid(c.env)}'")

    assert n == 18 + 7 + 5

    # bob's rows were written before his user was known: the identity merge folds them into him
    bob = usr(c.env, :app_user, "bob")

    assert q(
             "SELECT DISTINCT toString(#{c.fx.canon}(user_id)) FROM revenue_events FINAL WHERE env_id = '#{env_uuid(c.env)}' AND customer_id = 'cus_B'"
           ) ==
             [[bob]]

    # the user's timeline: one $revenue event per revenue event, in the reporting currency
    assert [[25_000_000, "EUR", 20_000_000]] =
             q("""
             SELECT toInt64(properties.revenue_micros), toString(properties.currency), toInt64(properties.amount_micros)
             FROM events FINAL WHERE event = '$revenue' AND toString(properties.subscription_id) = 'sub_B'
               AND toString(properties.kind) = 'renewal' AND ts = toDateTime64('2026-01-24 00:00:00', 3, 'UTC')
             """)

    assert {:ok, d} = query(c, c.env, %{"metric" => "dashboard"})
    assert d.meta.cached == false

    # ---- MRR (USD micros; EUR at 1.25) ----
    #        alice           bob              carl     carol           dave              erin
    # Jan    +10 new 01-05   trial 01-10,     -        trial 01-15,    -                 -
    #                        +25 new 01-24             +9.99 new 01-22
    # Feb    +20 exp 02-15   -                +10 new  -               +4.999166 new,    +4.99 new
    #        (upgrade)                        (120/yr)                 -4.999166 churn
    #                                                                  (refund)
    # Mar    cancel 03-10    -                -        cancel 03-01,   -                 +5 exp 03-15 (upgrade)
    #        (MRR kept)                                -9.99 churn 03-22
    # Apr    -30 churn 04-05 -                -        -               -                 -
    # May    +10 react 05-02 -                -        -               -                 -
    [mrr] = d.mrr.series
    p = mrr.data

    assert col(p, :bucket) ==
             ~w(2026-01-01T00:00:00+00:00 2026-02-01T00:00:00+00:00 2026-03-01T00:00:00+00:00 2026-04-01T00:00:00+00:00 2026-05-01T00:00:00+00:00)

    assert col(p, :mrr) == [44_990_000, 79_980_000, 74_990_000, 44_990_000, 54_990_000]
    assert col(p, :arr) == Enum.map(col(p, :mrr), &(&1 * 12))
    assert col(p, :new) == [44_990_000, 19_989_166, 0, 0, 0]
    assert col(p, :expansion) == [0, 20_000_000, 5_000_000, 0, 0]
    assert col(p, :contraction) == [0, 0, 0, 0, 0]
    assert col(p, :churned) == [0, -4_999_166, -9_990_000, -30_000_000, 0]
    assert col(p, :reactivation) == [0, 0, 0, 0, 10_000_000]
    assert col(p, :net_new) == [44_990_000, 34_990_000, -4_990_000, -30_000_000, 10_000_000]
    assert col(p, :customers) == [3, 5, 4, 3, 4]
    assert col(p, :subscriptions) == [3, 5, 4, 3, 4]
    assert col(p, :trials) == [0, 0, 0, 0, 0]
    assert col(p, :new_customers) == [3, 3, 0, 0, 0]
    assert col(p, :churned_customers) == [0, 1, 1, 1, 0]
    assert col(p, :reactivated_customers) == [0, 0, 0, 0, 1]
    # churned / customers at the bucket start: -, 1/3, 1/5, 1/4, 0/3
    assert col(p, :customer_churn_rate) == [nil, 0.333333, 0.2, 0.25, 0.0]
    # -(churned + contraction) / MRR at the start
    assert col(p, :gross_mrr_churn_rate) ==
             [
               nil,
               Float.round(4_999_166 / 44_990_000, 6),
               Float.round(9_990_000 / 79_980_000, 6),
               Float.round(30_000_000 / 74_990_000, 6),
               0.0
             ]

    assert Enum.at(p, 2).net_mrr_churn_rate ==
             Float.round((9_990_000 - 5_000_000) / 79_980_000, 6)

    assert col(p, :arpa) == [
             div(44_990_000, 3),
             div(79_980_000, 5),
             div(74_990_000, 4),
             div(44_990_000, 3),
             div(54_990_000, 4)
           ]

    assert {mrr.mrr, mrr.customers, mrr.totals.new_customers} == {54_990_000, 4, 6}

    # ---- cash ----
    # Jan: in_A1 10, in_B1 25, carol 9.99                                  gross 44.99, payers 3
    # Feb: in_A2 10, in_A3 20, in_B2 25, in_C1 120, carol 9.99, dave 59.99, erin 4.99
    #      gross 249.97, refund dave 59.99, net 189.98, payers 6
    # Mar: in_A4 30, erin 4.99; refund re_B2 25; chargeback dp_C 120      net -110.01, payers 2
    # Apr: erin 9.99; voided upgrade (refund of the last paid 4.99)       net 5.00
    # May: in_A5 10
    [rev] = d.revenue.series
    r = rev.data
    assert col(r, :gross) == [44_990_000, 249_970_000, 34_990_000, 9_990_000, 10_000_000]
    assert col(r, :refunds) == [0, 59_990_000, 25_000_000, 4_990_000, 0]
    assert col(r, :chargebacks) == [0, 0, 120_000_000, 0, 0]
    assert col(r, :net) == [44_990_000, 189_980_000, -110_010_000, 5_000_000, 10_000_000]
    assert col(r, :payments) == [3, 7, 2, 1, 1]
    assert col(r, :payers) == [3, 6, 2, 1, 1]
    assert col(r, :refund_count) == [0, 1, 1, 1, 0]
    assert Enum.at(r, 1).refund_rate == Float.round(59_990_000 / 249_970_000, 6)
    assert Enum.at(r, 1).arppu == div(189_980_000, 6)
    # active users are users with an event in the bucket: here the $revenue timeline events only
    assert Enum.at(r, 0).active_users == 3

    assert %{
             gross: 349_940_000,
             refunds: 89_980_000,
             chargebacks: 120_000_000,
             net: 139_960_000,
             payers: 6
           } =
             rev.totals

    # ---- trials: bob (01-10) and carol (01-15) started and converted in January ----
    [t] = d.trial_conversion.series
    assert {t.started, t.converted, t.conversion_rate} == {2, 2, 1.0}
    assert col(t.data, :started) == [2, 0, 0, 0, 0]

    # a second call is served from the cache
    assert {:ok, %{meta: %{cached: true}}} = query(c, c.env, %{"metric" => "dashboard"})

    # ---- breakdown by provider, at the end of May: stripe alice 10 + bob 25 + carl 10, play erin 9.99 ----
    {:ok, b} = query(c, c.env, %{"metric" => "mrr", "breakdown" => "provider"})
    ends = Map.new(b.series, &{&1.breakdown, &1.mrr})
    assert ends == %{"stripe" => 45_000_000, "play" => 9_990_000, "app_store" => 0}

    # ---- where: Play only (erin 4.99 from February, 9.99 after the upgrade) ----
    {:ok, w} = query(c, c.env, %{"metric" => "arr", "where" => %{"providers" => ["play"]}})
    assert w.metric == "arr"
    assert col(hd(w.series).data, :mrr) == [0, 4_990_000, 9_990_000, 9_990_000, 9_990_000]

    # ---- where on the plan: Pro holds alice's MRR from the upgrade to the churn ----
    {:ok, pro} = query(c, c.env, %{"metric" => "mrr", "where" => %{"plans" => ["Pro"]}})
    assert col(hd(pro.series).data, :mrr) == [0, 30_000_000, 30_000_000, 0, 0]
    assert col(hd(pro.series).data, :new) == [0, 30_000_000, 0, 0, 0]

    # ---- user filter by cohort: a Ket cohort of alice and erin (members are canonical users) ----
    cohort = Ket.ID.generate("coh")
    {:ok, cbin} = Ket.ID.decode(cohort, "coh")
    cuuid = Ecto.UUID.cast!(cbin)

    for u <- ["alice", "erin"] do
      sql!("""
      INSERT INTO cohort_members (env_id, cohort_id, user_id, version, is_deleted)
      VALUES ('#{env_uuid(c.env)}', '#{cuuid}', '#{usr(c.env, :app_user, u)}', 1, 0)
      """)
    end

    {:ok, f} =
      query(c, c.env, %{
        "metric" => "mrr",
        "filters" => [%{"scope" => "cohort", "op" => "in", "value" => cohort}]
      })

    assert hd(f.series).mrr == 10_000_000 + 9_990_000

    # revenue per Ket cohort: alice 10 + 30 + 30 + 10, erin 4.99 + 4.99 + 5.00 (9.99 - the 4.99 refund)
    {:ok, cr} = query(c, c.env, %{"metric" => "cohort_revenue", "cohort_ids" => [cohort]})
    assert [%{cohort_id: ^cohort, members: 2, payers: 2, revenue: 94_980_000} = row] = cr.cohorts
    assert row.revenue_per_member == 47_490_000
    assert col(row.data, :revenue) == [10_000_000, 34_990_000, 34_990_000, 5_000_000, 10_000_000]

    # ---- LTV by first-payment month ----
    # Jan cohort alice, bob, carol: k0 10+25+9.99, k1 30+25+9.99, k2 30-25, k3 0, k4 10
    # Feb cohort carl, dave, erin: k0 120 + (59.99-59.99) + 4.99, k1 4.99, k2 9.99-4.99
    {:ok, l} = query(c, c.env, %{"metric" => "ltv", "periods" => 5})
    [jan, feb | _] = l.cohorts
    assert {jan.cohort, jan.size, feb.size} == {"2026-01-01T00:00:00+00:00", 3, 3}
    assert col(jan.data, :revenue) == [44_990_000, 64_990_000, 5_000_000, 0, 10_000_000]

    assert col(jan.data, :cumulative) == [
             44_990_000,
             109_980_000,
             114_980_000,
             114_980_000,
             124_980_000
           ]

    assert List.last(jan.data).ltv == div(124_980_000, 3)
    assert col(feb.data, :revenue) == [124_990_000, 4_990_000, 5_000_000, 0, 0]
    # ARPA at the end (54.99 / 4) over the mean customer churn rate of the buckets that have one
    churn = (0.333333 + 0.2 + 0.25 + 0.0) / 4
    assert l.estimate == round(div(54_990_000, 4) / churn)

    # signup cohorts: everyone's first event is a $revenue event, so the cohorts match here
    {:ok, s} = query(c, c.env, %{"metric" => "ltv", "cohort_by" => "signup", "periods" => 2})
    assert hd(s.cohorts).size >= 3

    # ---- env isolation: the other environment sees nothing; its Ops cannot reach these sources ----
    {:ok, o} = query(c, c.other, %{"metric" => "mrr"})
    assert col(hd(o.series).data, :mrr) == [0, 0, 0, 0, 0]

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("revenue_sources.get", c.admin, %{"env_id" => c.other.id, "id" => stripe.id})
  end

  # Pub/Sub does not keep order and a retried job runs after later ones: erin's Play history gives the same numbers
  # in any processing order (CI once ran the upgrade before the purchase it replaced and counted it as a new 9.99).
  # The API fake answers each token's final state, as the real API answers its current one.
  for {name, order} <- [
        {"in order", ~w(p1_purchased p2_renewed p3_upgraded p4_voided p5_renewed)},
        {"reversed", ~w(p5_renewed p4_voided p3_upgraded p2_renewed p1_purchased)},
        {"upgrade first", ~w(p3_upgraded p1_purchased p2_renewed p4_voided p5_renewed)},
        {"void first", ~w(p4_voided p1_purchased p5_renewed p2_renewed p3_upgraded)}
      ] do
    test "Play notifications in any processing order give the same revenue: #{name}", c do
      android = source!(c, c.env, "play")
      for f <- unquote(order), do: assert(play!(c, android, f).status == 202)
      settle(c)

      assert {:ok, d} = query(c, c.env, %{"metric" => "dashboard"})
      [mrr] = d.mrr.series
      assert col(mrr.data, :mrr) == [0, 4_990_000, 9_990_000, 9_990_000, 9_990_000]
      assert col(mrr.data, :new) == [0, 4_990_000, 0, 0, 0]
      assert col(mrr.data, :expansion) == [0, 0, 5_000_000, 0, 0]
      [rev] = d.revenue.series

      # Feb purchase 4.99, Mar renewal 4.99, the upgrade charges nothing, Apr renewal 9.99; the void (Apr 1)
      # refunds the 4.99 the replacement started at, not the later 9.99 renewal
      assert col(rev.data, :gross) == [0, 4_990_000, 4_990_000, 9_990_000, 0]
      assert col(rev.data, :refunds) == [0, 0, 0, 4_990_000, 0]
      assert col(rev.data, :payers) == [0, 1, 1, 1, 0]

      assert q("""
             SELECT kind, toString(subscription_id), customer_id FROM revenue_events FINAL
             WHERE env_id = '#{env_uuid(c.env)}' ORDER BY ts
             """) == [
               ["purchase", "tok1", "erin"],
               ["renewal", "tok1", "erin"],
               ["upgrade", "tok1", "erin"],
               ["refund", "tok1", "erin"],
               ["renewal", "tok1", "erin"]
             ]
    end
  end

  test "merged identities count once: a web and an app subscription of one person", c do
    stripe = source!(c, c.other, "stripe")
    android = source!(c, c.other, "play")

    # erin pays on the web as "erin-web" ($10/month from 02-01) and in the app as "erin" ($4.99 from 02-01)
    evt =
      "stripe/c01_sub_annual.json"
      |> Fake.fixture()
      |> put_in(["data", "object", "metadata"], %{"ket_user_id" => "erin-web"})
      |> put_in(
        ["data", "object", "items", "data"],
        Fake.fixture("stripe/a01_sub_created.json")["data"]["object"]["items"]["data"]
      )

    body = Jason.encode!(evt)
    assert post(stripe.id, body, stripe_headers(body)).status == 202
    assert play!(c, android, "p1_purchased").status == 202
    settle(c)

    {:ok, before} = query(c, c.other, %{"metric" => "mrr"})
    assert Enum.at(hd(before.series).data, 1).customers == 2

    # merge erin-web into erin (as a $create_alias or users.merge would)
    sql!("""
    INSERT INTO user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    VALUES ('#{env_uuid(c.other)}', '#{usr(c.other, :app_user, "erin-web")}', '#{usr(c.other, :app_user, "erin")}', '', 'merge', 1, 0, now64(3))
    """)

    sql!("SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")

    {:ok, after_merge} = query(c, c.other, %{"metric" => "mrr", "refresh" => true})
    [feb] = Enum.slice(hd(after_merge.series).data, 1, 1)
    # one customer: the first subscription is new, the second an expansion of the same customer
    assert {feb.mrr, feb.customers, feb.new_customers, feb.subscriptions} == {14_990_000, 1, 1, 2}
    assert feb.new + feb.expansion == 14_990_000 and feb.expansion > 0
  end

  test "same-second states follow the status lifecycle, filtered signup cohorts, a reporting currency change",
       c do
    src = source!(c, c.env, "stripe")
    sign = fn evt -> stripe_raw!(src, evt) end
    a01 = Fake.fixture("stripe/a01_sub_created.json")

    # Checkout's created (incomplete) and updated (active) in one second; the updated event id sorts first
    sign.(%{
      a01
      | "id" => "evt_zz_created",
        "data" => put_in(a01["data"], ["object", "status"], "incomplete")
    })

    sign.(%{
      a01
      | "id" => "evt_aa_updated",
        "type" => "customer.subscription.updated",
        "data" => Map.put(a01["data"], "previous_attributes", %{"status" => "incomplete"})
    })

    stripe!(src, "a02_invoice_paid")
    # bob's trial: a $revenue event of another (stand-in) user in January
    stripe!(src, "b01_sub_trialing")

    # automatic links: the first user wins, a later metadata user does not move the customer
    for {evt, u} <- [{"evt_cus_1", "first"}, {"evt_cus_2", "second"}] do
      sign.(%{
        "id" => evt,
        "type" => "customer.updated",
        "created" => 1_767_571_200,
        "data" => %{"object" => %{"id" => "cus_Q", "metadata" => %{"ket_user_id" => u}}}
      })

      drain()
    end

    settle(c)

    {:ok, %{customers: cs}} =
      Ops.run("revenue_customers.list", c.admin, %{"env_id" => c.env.id, "source_id" => src.id})

    assert %{app_user_id: "first"} = Enum.find(cs, &(&1.customer_id == "cus_Q"))

    # OD-26: a viewer (users:read, no pii:read) gets the app user ids masked
    {:ok, %{customers: masked}} =
      Ops.run("revenue_customers.list", c.viewer, %{"env_id" => c.env.id, "source_id" => src.id})

    assert %{app_user_id: "[pii]"} = Enum.find(masked, &(&1.customer_id == "cus_Q"))

    {:ok, m} = query(c, c.env, %{"metric" => "mrr"})
    p = hd(m.series).data
    assert col(p, :mrr) == List.duplicate(10_000_000, 5)
    assert col(p, :new) == [10_000_000, 0, 0, 0, 0]
    assert col(p, :churned) == [0, 0, 0, 0, 0]

    # the signup cohort takes the filters: alice only, not bob's stand-in
    cohort = Ket.ID.generate("coh")
    {:ok, cbin} = Ket.ID.decode(cohort, "coh")

    sql!("""
    INSERT INTO cohort_members (env_id, cohort_id, user_id, version, is_deleted)
    VALUES ('#{env_uuid(c.env)}', '#{Ecto.UUID.cast!(cbin)}', '#{usr(c.env, :app_user, "alice")}', 1, 0)
    """)

    ltv = %{"metric" => "ltv", "cohort_by" => "signup", "periods" => 2}
    {:ok, all} = query(c, c.env, ltv)
    assert hd(all.cohorts).size == 2
    filter = [%{"scope" => "cohort", "op" => "in", "value" => cohort}]
    {:ok, only} = query(c, c.env, Map.put(ltv, "filters", filter))
    assert hd(only.cohorts).size == 1

    # USD rows re-convert into EUR at today's rate instead of mixing with EUR rows
    {:ok, _} =
      Ops.run("revenue_settings.update", c.admin, %{
        "env_id" => c.env.id,
        "reporting_currency" => "EUR"
      })

    eur = &round(&1 * Money.rate(%{}, "USD", "EUR"))
    {:ok, m} = query(c, c.env, %{"metric" => "mrr", "refresh" => true})
    p = hd(m.series).data
    assert col(p, :mrr) == List.duplicate(eur.(10_000_000), 5)
    assert col(p, :contraction) == [0, 0, 0, 0, 0]
    {:ok, r} = query(c, c.env, %{"metric" => "revenue", "refresh" => true})
    assert hd(r.series).totals.gross == eur.(10_000_000)
  end

  # ---- verification at the edge ---------------------------------------------------------------------------------

  describe "verification" do
    test "Stripe: bad, stale or missing signatures are 401 and keep nothing; the previous secret works for 24 h",
         c do
      src = source!(c, c.env, "stripe")
      body = Jason.encode!(Fake.fixture("stripe/a01_sub_created.json"))
      test = self()

      :telemetry.attach(
        "rev-test",
        [:ket, :revenue, :rejected],
        fn _, _, m, _ -> send(test, {:rejected, m}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("rev-test") end)

      assert post(src.id, body, stripe_headers(body, "whsec_other_secret_value")).status == 401
      assert post(src.id, body, stripe_headers(body, @secret, now() - 400)).status == 401
      assert post(src.id, body <> " ", stripe_headers(body)).status == 401
      assert post(src.id, body, []).status == 401
      assert_received {:rejected, %{reason: :bad_signature, source_id: id}}
      assert id == src.id
      assert_received {:rejected, %{reason: :stale_timestamp}}
      assert Repo.aggregate(Oban.Job, :count) == 0

      {:ok, _} =
        Ops.run("revenue_sources.update", c.admin, %{
          "env_id" => c.env.id,
          "id" => src.id,
          "secret" => "whsec_rotated_secret_value"
        })

      assert post(src.id, body, stripe_headers(body)).status == 202
      assert post(src.id, body, stripe_headers(body, "whsec_rotated_secret_value")).status == 202

      # unknown, disabled and deleted sources look like a bad signature
      assert post("rev_01h455vb4pex5vsknk084sn02q", body, stripe_headers(body)).status == 401

      {:ok, _} =
        Ops.run("revenue_sources.update", c.admin, %{
          "env_id" => c.env.id,
          "id" => src.id,
          "enabled" => false
        })

      assert post(src.id, body, stripe_headers(body)).status == 401
    end

    test "App Store: an untrusted chain, a chain without Apple's markers, a tampered payload or another bundle is 401",
         c do
      src = source!(c, c.env, "app_store")
      assert apple!(c, src, "i1_subscribed_trial", Fake.chain()).status == 401

      # a chain to a trusted root, but without Apple's leaf and intermediate markers
      nomark = Fake.chain(markers: false)
      cfg = Application.get_env(:ket, Ket.Revenue)

      Application.put_env(
        :ket,
        Ket.Revenue,
        Keyword.put(cfg, :apple_roots, [c.chain.root, nomark.root])
      )

      assert apple!(c, src, "i1_subscribed_trial", nomark).status == 401
      Application.put_env(:ket, Ket.Revenue, cfg)

      %{"signedPayload" => jws} =
        Jason.decode!(
          Fake.apple_body(c.chain, Fake.fixture("app_store/i1_subscribed_trial.json"))
        )

      [h, p, s] = String.split(jws, ".")

      claims =
        p
        |> Base.url_decode64!(padding: false)
        |> Jason.decode!()
        |> Map.put("notificationType", "REFUND")

      forged = Enum.join([h, Base.url_encode64(Jason.encode!(claims), padding: false), s], ".")
      assert post(src.id, Jason.encode!(%{"signedPayload" => forged}), []).status == 401

      other =
        put_in(
          Fake.fixture("app_store/i1_subscribed_trial.json"),
          ["data", "bundleId"],
          "com.evil.app"
        )

      assert post(src.id, Fake.apple_body(c.chain, other), []).status == 401
      assert post(src.id, ~s({"signedPayload":"x.y.z"}), []).status == 401
      assert Repo.aggregate(Oban.Job, :count) == 0

      assert apple!(c, src, "i1_subscribed_trial").status == 202
    end

    test "Play: the OIDC token must be Google's, for the audience and the push identity, and not expired",
         c do
      src = source!(c, c.env, "play")
      assert play!(c, src, "p1_purchased", %{"aud" => "https://elsewhere"}).status == 401
      assert play!(c, src, "p1_purchased", %{"exp" => now() - 3600}).status == 401
      assert play!(c, src, "p1_purchased", %{"iss" => "https://evil.example"}).status == 401
      assert play!(c, src, "p1_purchased", %{"email" => "someone@else.com"}).status == 401
      assert play!(c, src, "p1_purchased", %{}, "unknown-kid").status == 401
      other_key = Fake.rsa()
      body = Fake.push_body(Fake.fixture("play/p1_purchased.json"))

      assert post(src.id, body, [
               {"authorization", "Bearer " <> Fake.jwt(other_key, "k1", google_claims())}
             ]).status == 401

      assert post(src.id, body, []).status == 401
      assert Repo.aggregate(Oban.Job, :count) == 0

      assert play!(c, src, "p1_purchased").status == 202
      # the JWKS was fetched through the HTTP adapter (Ket.Egress in production) and is cached
      assert_received {:http, "GET", "https://www.googleapis.com/oauth2/v3/certs"}
    end
  end

  # ---- Ops ------------------------------------------------------------------------------------------------------

  describe "Ops" do
    test "CRUD with authz and audit; secrets are never returned or audited, and never taken from an agent",
         c do
      s = source!(c, c.env, "play")
      assert s.has_credentials and not Map.has_key?(s, :credentials)
      assert s.url =~ "/i/v1/hooks/" <> s.id

      assert {:ok, %{sources: [listed]}} =
               Ops.run("revenue_sources.list", c.admin, %{"env_id" => c.env.id})

      refute inspect(listed) =~ "BEGIN PRIVATE KEY"

      assert {:ok, %{name: "play"}} =
               Ops.run("revenue_sources.get", c.viewer, %{"env_id" => c.env.id, "id" => s.id})

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("revenue_sources.create", c.viewer, %{
                 "env_id" => c.env.id,
                 "provider" => "stripe",
                 "name" => "x",
                 "secret" => @secret
               })

      assert {:error, %Ket.Error{code: :input_required}} =
               Ops.run("revenue_sources.create", c.agent, %{
                 "env_id" => c.env.id,
                 "provider" => "stripe",
                 "name" => "x",
                 "secret" => @secret
               })

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("revenue_sources.create", c.admin, %{
                 "env_id" => c.env.id,
                 "provider" => "stripe",
                 "name" => "nosecret"
               })

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("revenue_sources.create", c.admin, %{
                 "env_id" => c.env.id,
                 "provider" => "app_store",
                 "name" => "x",
                 "config" => %{"bundle_id" => "a", "nope" => 1}
               })

      {:ok, _} =
        Ops.run("revenue_sources.update", c.admin, %{
          "env_id" => c.env.id,
          "id" => s.id,
          "credentials" => @sa,
          "description" => "Android"
        })

      audits =
        Repo.all(
          from a in Entry, where: a.op in ["revenue_sources.create", "revenue_sources.update"]
        )

      assert length(audits) == 2
      refute inspect(audits) =~ "PRIVATE KEY"
      assert Enum.any?(audits, &(&1.changes["credentials_changed"] == [false, true]))

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("revenue_sources.backfill", c.admin, %{"env_id" => c.env.id, "id" => s.id})

      {:ok, %{reporting_currency: "USD", default_rates: %{"EUR" => 1.16}}} =
        Ops.run("revenue_settings.get", c.viewer, %{"env_id" => c.env.id})

      {:ok, %{reporting_currency: "EUR", default_rates: rates}} =
        Ops.run("revenue_settings.update", c.admin, %{
          "env_id" => c.env.id,
          "reporting_currency" => "eur"
        })

      assert rates["USD"] == Float.round(1 / 1.16, 8)

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("revenue_settings.update", c.admin, %{
                 "env_id" => c.env.id,
                 "fx_rates" => %{"usd" => -1}
               })

      {:ok, %{id: _}} =
        Ops.run("revenue_sources.delete", c.admin, %{"env_id" => c.env.id, "id" => s.id})

      assert {:ok, %{sources: []}} =
               Ops.run("revenue_sources.list", c.admin, %{"env_id" => c.env.id})

      assert {:error, %Ket.Error{code: :forbidden}} =
               query(c, c.env, %{"metric" => "mrr"}, %Actor{
                 kind: :member,
                 id: Ket.ID.generate("mem"),
                 org_id: c.admin.org_id
               })
    end

    test "explicit customer mapping: earlier rows of the customer follow the user", c do
      src = source!(c, c.env, "stripe")
      body = Jason.encode!(Fake.fixture("stripe/b01_sub_trialing.json"))
      assert post(src.id, body, stripe_headers(body)).status == 202
      settle(c)

      {:ok, m} =
        Ops.run("revenue_customers.map", c.admin, %{
          "env_id" => c.env.id,
          "source_id" => src.id,
          "customer_id" => "cus_B",
          "app_user_id" => "bobby"
        })

      assert {m.app_user_id, m.origin} == {"bobby", "explicit"}
      caught_up()
      sql!("SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")

      assert q(
               "SELECT DISTINCT toString(#{c.fx.canon}(user_id)) FROM revenue_events FINAL WHERE env_id = '#{env_uuid(c.env)}' AND customer_id = 'cus_B'"
             ) ==
               [[usr(c.env, :app_user, "bobby")]]

      # an automatic link never replaces an explicit one
      cs = Fake.fixture("stripe/b06_checkout_completed.json") |> Jason.encode!()
      assert post(src.id, cs, stripe_headers(cs)).status == 202
      drain()

      assert {:ok, %{customers: [%{app_user_id: "bobby", origin: "explicit"}]}} =
               Ops.run("revenue_customers.list", c.admin, %{
                 "env_id" => c.env.id,
                 "source_id" => src.id
               })
    end

    test "Stripe backfill through the API pages, deduped with the webhook rows", c do
      src = source!(c, c.env, "stripe", %{"api_key" => "rk_test_" <> String.duplicate("a", 24)})
      sub = Fake.fixture("stripe/a01_sub_created.json")["data"]["object"]
      inv = Fake.fixture("stripe/a02_invoice_paid.json")["data"]["object"]

      Application.put_env(:ket, :revenue_test_stripe, %{
        "/v1/customers?limit=100" => %{
          "data" => [
            %{
              "id" => "cus_A",
              "metadata" => %{"ket_user_id" => "alice"},
              "address" => %{"country" => "US"}
            }
          ],
          "has_more" => false
        },
        "/v1/subscriptions?status=all&limit=100" => %{"data" => [sub], "has_more" => false},
        "/v1/invoices?status=paid&limit=100" => %{"data" => [inv], "has_more" => false},
        "/v1/refunds?limit=100&expand[]=data.charge" => %{"data" => [], "has_more" => false}
      })

      on_exit(fn -> Application.delete_env(:ket, :revenue_test_stripe) end)

      # the webhook delivered the same invoice before
      body = Jason.encode!(Fake.fixture("stripe/a02_invoice_paid.json"))
      assert post(src.id, body, stripe_headers(body)).status == 202

      {:ok, %{backfill_status: "running"}} =
        Ops.run("revenue_sources.backfill", c.admin, %{"env_id" => c.env.id, "id" => src.id})

      assert {:error, %Ket.Error{code: :conflict}} =
               Ops.run("revenue_sources.backfill", c.admin, %{
                 "env_id" => c.env.id,
                 "id" => src.id
               })

      settle(c)

      assert {:ok, %{backfill_status: "done"}} =
               Ops.run("revenue_sources.get", c.admin, %{"env_id" => c.env.id, "id" => src.id})

      assert q(
               "SELECT kind, event_key, reporting_amount_micros, mrr_micros, country FROM revenue_events FINAL WHERE env_id = '#{env_uuid(c.env)}' ORDER BY event_key"
             ) ==
               [
                 ["subscription_start", "stripe:bf:sub:sub_A1:start", 0, 10_000_000, "US"],
                 ["purchase", "stripe:inv:in_A1", 10_000_000, 0, "US"]
               ]
    end

    test "a backfill never stays running: its source going away ends it, a lost job does not block",
         c do
      src = source!(c, c.env, "stripe", %{"api_key" => "rk_test_" <> String.duplicate("a", 24)})
      args = %{"env_id" => c.env.id, "id" => src.id}

      # `running` with no job left (discarded after a crash): a new backfill starts
      Source
      |> Repo.get!(src.id)
      |> Ecto.Changeset.change(backfill_status: "running")
      |> Repo.update!()

      assert {:ok, %{backfill_status: "running"}} =
               Ops.run("revenue_sources.backfill", c.admin, args)

      {:ok, _} = Ops.run("revenue_sources.update", c.admin, Map.put(args, "enabled", false))
      drain()

      assert {:ok, %{backfill_status: "failed", backfill_error: "source_unavailable"}} =
               Ops.run("revenue_sources.get", c.admin, args)
    end
  end
end
