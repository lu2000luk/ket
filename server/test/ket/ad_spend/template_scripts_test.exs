defmodule Ket.AdSpend.TemplateScriptsTest do
  # The script source pack (22 §9.7, #543) for real: each template, bundled with esbuild, runs its cron job on
  # workerd with the vendored shim and the bridge (secrets.get, net.fetch, utils.adSpend.*) against the platform's
  # routes in Ket.Test.FakeAds, and writes the expected rows. Microsoft submits, polls and unzips its CSV report,
  # Pinterest rotates its refresh token between runs, X signs every request with OAuth 1.0a (the fake checks it),
  # TikTok and Reddit back off a rate limit. One analytics backend (DuckDB) is enough: the rows go through the same
  # `ad_spend.upsert` as the shared suite's tests.
  use Ket.AnalyticsCase, repo: true, backends: [:duckdb]

  @moduletag :workerd
  @moduletag :esbuild

  alias Ket.{AdSpend, Secrets}
  alias Ket.AdSpend.Templates
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.{Bridge, HookCatalog, Runtime}
  alias Ket.Test.{ConnectorsFixture, FakeAds}

  @runtime_js Path.wildcard(Path.expand("../../../priv/runtime/script-runtime/*.js", __DIR__))
              |> Enum.max()

  @secrets %{
    "tiktok_ads" => %{
      "TIKTOK_ADS_ACCESS_TOKEN" => "tt-token",
      "TIKTOK_ADS_ADVERTISER_IDS" => "adv1"
    },
    "microsoft_ads" => %{
      "MICROSOFT_ADS_CLIENT_ID" => "ms-client",
      "MICROSOFT_ADS_CLIENT_SECRET" => "ms-secret",
      "MICROSOFT_ADS_REFRESH_TOKEN" => "ms-refresh",
      "MICROSOFT_ADS_DEVELOPER_TOKEN" => "ms-dev",
      "MICROSOFT_ADS_CUSTOMER_ID" => "ms-customer",
      "MICROSOFT_ADS_ACCOUNT_IDS" => "111, 222"
    },
    "reddit_ads" => %{
      "REDDIT_ADS_CLIENT_ID" => "rd-client",
      "REDDIT_ADS_CLIENT_SECRET" => "rd-secret",
      "REDDIT_ADS_REFRESH_TOKEN" => "rd-refresh",
      "REDDIT_ADS_ACCOUNT_IDS" => "t2_acc"
    },
    "snapchat_ads" => %{
      "SNAPCHAT_ADS_CLIENT_ID" => "sc-client",
      "SNAPCHAT_ADS_CLIENT_SECRET" => "sc-secret",
      "SNAPCHAT_ADS_REFRESH_TOKEN" => "sc-refresh",
      "SNAPCHAT_ADS_ACCOUNT_IDS" => "snap-acc"
    },
    "pinterest_ads" => %{
      "PINTEREST_ADS_CLIENT_ID" => "pin-client",
      "PINTEREST_ADS_CLIENT_SECRET" => "pin-secret",
      "PINTEREST_ADS_REFRESH_TOKEN" => "pin-refresh-1",
      "PINTEREST_ADS_ACCOUNT_IDS" => "549"
    },
    "x_ads" => %{
      "X_ADS_CONSUMER_KEY" => "x-ck",
      "X_ADS_CONSUMER_SECRET" => "x-cs",
      "X_ADS_ACCESS_TOKEN" => "x-at",
      "X_ADS_ACCESS_TOKEN_SECRET" => "x-ats",
      "X_ADS_ACCOUNT_IDS" => "18ce54"
    }
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    Application.put_env(:ket, AdSpend, conn: F.db_conn(fx))
    fake = FakeAds.start()
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :scripts_allow_http, true))
    Application.put_env(:ket, Bridge.NetFetch, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      FakeAds.stop(fake)
      Application.delete_env(:ket, AdSpend)
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Bridge.NetFetch)
    end)

    dir = Path.join(System.tmp_dir!(), "ket-adspend-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, rt} =
      Ket.Config.from_env(
        Map.merge(
          %{
            "KET_WORKERD_PROCS" => "1",
            "KET_SCRIPTS_SANDBOX_PROCS" => "0",
            "KET_WORKERD_MODE" => "nocgroup"
          },
          Map.take(System.get_env(), ["KET_WORKERD_BIN"])
        )
      )

    start_supervised!({Runtime, Keyword.put(rt, :runtime_dir, dir)})
    :ok = wait_ready()

    c = ConnectorsFixture.tenancy()

    Map.merge(c, %{
      fake: fake,
      dir: dir,
      t: %{org_id: c.org, project_id: c.project, env_id: c.env}
    })
  end

  defp iso(n), do: Date.utc_today() |> Date.add(n) |> Date.to_iso8601()

  # canonical fake rows of one account: two days in the first window, one 40 days back (never asked for)
  defp rows(acct, prefix) do
    base = %{account: acct, currency: "USD", impressions: 1000, clicks: 40, conversions: 3}

    [
      Map.merge(base, %{
        date: iso(-2),
        campaign_id: prefix <> "1",
        campaign_name: "Winter",
        spend: 12.5,
        value: 90.0
      }),
      Map.merge(base, %{
        date: iso(-1),
        campaign_id: prefix <> "1",
        campaign_name: "Winter",
        spend: 7.25,
        value: 0.0,
        conversions: 0
      }),
      Map.merge(base, %{
        date: iso(-1),
        campaign_id: prefix <> "2",
        campaign_name: ~s(Spring, "Big" sale),
        spend: 3.1,
        value: 45.5,
        clicks: 7
      }),
      Map.merge(base, %{
        date: iso(-40),
        campaign_id: prefix <> "1",
        campaign_name: "Winter",
        spend: 99.0,
        value: 1.0
      })
    ]
  end

  defp fixture("microsoft_ads"), do: rows("111", "m") ++ rows("222", "n")
  defp fixture(id), do: rows(Map.fetch!(@secrets[id], id |> account_key()), "c")

  defp account_key("tiktok_ads"), do: "TIKTOK_ADS_ADVERTISER_IDS"
  defp account_key(id), do: (id |> String.upcase()) <> "_ACCOUNT_IDS"

  defp vars(c) do
    u = c.fake.url

    for(
      k <-
        ~w(TIKTOK_ADS_API_BASE MICROSOFT_ADS_API_BASE MICROSOFT_ADS_LOGIN_BASE REDDIT_ADS_API_BASE
        REDDIT_ADS_AUTH_BASE SNAPCHAT_ADS_API_BASE SNAPCHAT_ADS_AUTH_BASE PINTEREST_ADS_API_BASE X_ADS_API_BASE),
      into: %{},
      do: {k, u}
    )
    |> Map.put("AD_SPEND_BACKOFF_MS", "1")
  end

  # the template bundled like a script version: the shim first, then the script
  defp load(c, id) do
    {:ok, t} = Templates.get(id)
    src = Path.join(c.dir, id <> ".ts")
    File.write!(src, t.content)
    esbuild = System.find_executable(System.get_env("KET_ESBUILD_BIN", "esbuild"))

    {js, 0} =
      System.cmd(esbuild, [src, "--format=esm", "--target=es2022", "--log-level=error"],
        stderr_to_stdout: true
      )

    key = "scv_#{String.replace(id, "_", "")}:000000000001:00000001"

    Bridge.put_bundle(key, %{
      mainModule: "__ket_main.js",
      modules: %{
        "__ket_main.js" =>
          ~s|import E from "./__ket_runtime.js";\nimport "./script.js";\nexport default E;\n|,
        "__ket_runtime.js" => File.read!(@runtime_js),
        "script.js" => js
      },
      compatibilityDate: "2026-11-01"
    })

    for {name, v} <- @secrets[id] do
      {:ok, _} =
        Secrets.create(
          %{org_id: c.org, project_id: c.project},
          %{name: name, values: %{c.env => v}},
          "test"
        )
    end

    {:ok, s} = AdSpend.create(c.t, %{"template" => id}, "test")
    FakeAds.put(c.fake, :pack, %{id => fixture(id)})
    {key, s}
  end

  defp run(c, key) do
    {:ok, fam} = HookCatalog.family("schedules.cron")
    v = HookCatalog.variant(fam, :sync)

    Runtime.invoke(
      key,
      "schedules.cron:adSpend",
      %{
        v: 1,
        env: c.env,
        ctx: %{schedule: %{name: "adSpend", cron: "0 */6 * * *", scheduledAt: 0}},
        config: %{v: 1, vars: vars(c), models: [], clients: []}
      },
      deadline_ms: 60_000,
      bridge_ctx: %{
        env_id: c.env,
        project_id: c.project,
        org_id: c.org,
        scv_id: Ket.ID.generate("scv"),
        hook: "schedules.cron:adSpend",
        variant: :durable,
        idempotency_key: "cron:adSpend:#{System.unique_integer([:positive])}",
        limits: v.limits,
        capabilities: ["ad_spend:write"],
        grants: %{"adSpend" => "write"},
        ops_allowed: v.ops_allowed
      }
    )
  end

  # the written rows, by campaign and day (what ad_spend.query returns)
  defp written(c) do
    {:ok, rows} =
      AdSpend.query(c.t, %{from: iso(-60), to: iso(0), group_by: ["campaign", "date"]})

    rows
    |> Enum.map(
      &Map.take(
        &1,
        ~w(campaign_id campaign_name date spend impressions clicks platform_conversions platform_conversion_value)
      )
    )
    |> Enum.sort_by(&{&1["date"], &1["campaign_id"]})
  end

  defp expected(id) do
    for r <- fixture(id), r.date >= iso(-29) do
      %{
        "campaign_id" => r.campaign_id,
        "campaign_name" => r.campaign_name,
        "date" => r.date,
        "spend" => r.spend,
        "impressions" => r.impressions,
        "clicks" => r.clicks,
        "platform_conversions" => r.conversions * 1.0,
        "platform_conversion_value" => r.value
      }
    end
    |> Enum.sort_by(&{&1["date"], &1["campaign_id"]})
  end

  defp ok!({:ok, %{"result" => r}}), do: r
  defp ok!(other), do: flunk("the run failed: #{inspect(other, limit: :infinity)}")

  defp paths(c, re),
    do: for({m, p, _q} <- FakeAds.log(c.fake), p =~ re, do: {m, p})

  for id <- ~w(tiktok_ads reddit_ads snapchat_ads) do
    test "#{id} writes the expected rows and moves its cursor", c do
      id = unquote(id)
      if id == "tiktok_ads", do: FakeAds.fail(c.fake, :tiktok_rate)
      if id == "reddit_ads", do: FakeAds.fail(c.fake, :reddit_429)
      {key, s} = load(c, id)

      assert %{"from" => from, "to" => to, "rows" => 3} = ok!(run(c, key))
      assert {from, to} == {iso(-29), iso(0)}
      assert written(c) == expected(id)
      assert {:ok, %{"lastDay" => ^to}} = AdSpend.get_state(c.t, s.id)

      # the second run reads the restatement window only
      assert %{"from" => from2} = ok!(run(c, key))
      assert from2 == Date.utc_today() |> Date.add(-7) |> Date.to_iso8601()
      assert written(c) == expected(id)
    end
  end

  test "tiktok_ads pages through its report and retries code 40100", c do
    FakeAds.fail(c.fake, :tiktok_rate)
    {key, _} = load(c, "tiktok_ads")
    ok!(run(c, key))

    pages =
      for {"GET", "/open_api/" <> _, q} <- FakeAds.log(c.fake), do: q["page"]

    # window 1 (29 days): one rate-limited call, then pages 1 and 2 (pages of 2, 3 rows); window 2: today
    assert pages == ["1", "1", "2", "1"]
  end

  test "microsoft_ads submits, polls and reads the zipped CSV of both accounts", c do
    {key, s} = load(c, "microsoft_ads")
    assert %{"rows" => 6} = ok!(run(c, key))
    assert written(c) == expected("microsoft_ads")

    assert paths(c, ~r{^/(Reporting|download|common)}) == [
             {"POST", "/common/oauth2/v2.0/token"},
             {"POST", "/Reporting/v13/GenerateReport/Submit"},
             {"POST", "/Reporting/v13/GenerateReport/Poll"},
             {"POST", "/Reporting/v13/GenerateReport/Poll"},
             {"GET", "/download/rr-1.zip"}
           ]

    # Microsoft rotated the refresh token: the new one is kept in the source's state
    assert {:ok, %{"refreshToken" => "ms-refresh+"}} = AdSpend.get_state(c.t, s.id)
  end

  test "pinterest_ads keeps the rotated refresh token and uses it on the next run", c do
    {key, s} = load(c, "pinterest_ads")
    assert %{"rows" => 3} = ok!(run(c, key))
    assert written(c) == expected("pinterest_ads")
    assert {:ok, %{"refreshToken" => "pin-refresh-2"}} = AdSpend.get_state(c.t, s.id)

    # the secret's pin-refresh-1 no longer works: only the state's token gets the second run through
    assert %{"rows" => 3} = ok!(run(c, key))
    assert {:ok, %{"refreshToken" => "pin-refresh-3"}} = AdSpend.get_state(c.t, s.id)
    # campaigns come one per page (bookmark)
    assert length(paths(c, ~r{/v5/ad_accounts/549/campaigns$})) == 4
  end

  test "x_ads signs every request with OAuth 1.0a and reads 7-day windows", c do
    {key, _} = load(c, "x_ads")
    assert %{"rows" => 3} = ok!(run(c, key))
    assert written(c) == expected("x_ads")

    stats = paths(c, ~r{^/12/stats/})
    # 30 days in windows of at most 7
    assert length(stats) == 5
    assert Agent.get(c.fake.agent, & &1[:x_signed]) == length(paths(c, ~r{^/12/}))
  end

  test "a wrong secret fails the run and writes nothing", c do
    {key, s} = load(c, "x_ads")
    {:ok, _, _} = Secrets.rotate(c.project, "X_ADS_CONSUMER_SECRET", c.env, "wrong", "test")

    assert {:ok, %{"error" => %{"message" => msg}}} = run(c, key)
    assert msg =~ "HTTP 401"
    assert written(c) == []
    assert {:ok, nil} = AdSpend.get_state(c.t, s.id)
  end

  defp wait_ready(n \\ 100) do
    cond do
      Runtime.check() == :ok -> :ok
      n == 0 -> flunk("workerd not ready")
      true -> Process.sleep(100) && wait_ready(n - 1)
    end
  end
end
