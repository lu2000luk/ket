defmodule Ket.AdSpend.KindsTest do
  # The ad spend integration kinds (22 §9.2, §9.8, R-41b) against `Ket.Test.FakeAds`: Google searchStream with a
  # failure mid-stream, Meta paging, async report runs and the Business Use Case header, LinkedIn's version header
  # and element cap, the LinkedIn campaign-group rollup and Meta's purchase family as goldens, and the owner-app
  # OAuth of Meta and LinkedIn with the daily refresh (a failed one degrades the install and fires the org
  # webhook). The app env and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Integrations
  alias Ket.Integrations.AdSpend
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Kinds.AdSpend.Meta
  alias Ket.Test.{ConnectorsFixture, FakeAds}
  alias Ket.Webhooks.Dispatch

  @golden Path.expand("../../support/fixtures/ad_spend/golden", __DIR__)

  setup do
    fake = FakeAds.start()

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    configure(fake)

    on_exit(fn ->
      FakeAds.stop(fake)
      Application.delete_env(:ket, AdSpend)
    end)

    Map.put(ConnectorsFixture.tenancy(), :fake, fake)
  end

  defp configure(fake, extra \\ []) do
    Application.put_env(
      :ket,
      AdSpend,
      [base_urls: FakeAds.base_urls(fake), allow_hosts: ["127.0.0.1"], max_wait_ms: 0, poll_ms: 0] ++
        extra
    )
  end

  defp inst(kind, config, creds),
    do: %{
      id: "int_test",
      name: kind,
      kind: kind,
      org_id: nil,
      project_id: nil,
      env_id: nil,
      provides: ["ad_spend"],
      config: config,
      credentials: creds,
      cursor: %{}
    }

  defp google,
    do:
      inst("google_ads", %{"client_id" => "cid"}, %{
        "client_secret" => "cs",
        "developer_token" => "dev-token",
        "refresh_token" => "g-refresh"
      })

  defp meta, do: inst("meta_ads", %{}, %{"access_token" => "m-token"})

  defp linkedin,
    do:
      inst("linkedin_ads", %{"client_id" => "li"}, %{
        "client_secret" => "cs",
        "refresh_token" => "li-refresh"
      })

  defp req(account, from, to, extra \\ %{}),
    do:
      Map.merge(
        %{
          account: account,
          from: from,
          to: to,
          level: "campaign",
          api_version: nil,
          conversions: %{}
        },
        extra
      )

  defp golden!(name, value) do
    path = Path.join(@golden, name <> ".json")
    json = Jason.encode!(value, pretty: true) <> "\n"

    if System.get_env("KET_GOLDEN_UPDATE") == "1" do
      File.mkdir_p!(@golden)
      File.write!(path, json)
    else
      assert File.read!(path) == json,
             "#{name} differs from its golden (KET_GOLDEN_UPDATE=1 rewrites it)"
    end
  end

  # --- Google ---------------------------------------------------------------------------------------------------------

  defp g(date, id, name, cost, conv) do
    %{
      "segments" => %{"date" => date},
      "customer" => %{"currencyCode" => "EUR", "timeZone" => "Europe/Rome"},
      "campaign" => %{"id" => id, "name" => name},
      "metrics" => %{
        "costMicros" => cost,
        "impressions" => "100",
        "clicks" => "5",
        "conversions" => conv,
        "conversionsValue" => 40.5
      }
    }
  end

  test "Google: accounts, a searchStream window in batches, a failure mid-stream fails the fetch",
       %{fake: fake} do
    assert {:ok, [%{id: "1234567890"}, %{id: "2222222222"}]} = AdSpend.accounts(google())

    FakeAds.put(fake, :google, [
      g("2026-11-01", "1801", "Winter", "1500000", 2.0),
      g("2026-11-01", "1801", "Winter", "500000", 1.0),
      g("2026-11-02", "1802", "Brand", "2000000", 0),
      g("2026-11-09", "1801", "Winter", "9000000", 0)
    ])

    assert {:ok, rows, %{"batches" => 2, "rows_read" => 3}} =
             AdSpend.fetch(google(), req("123-456-7890", ~D[2026-11-01], ~D[2026-11-03]))

    assert [
             %{
               "date" => ~D[2026-11-01],
               "campaign_id" => "1801",
               "spend_micros" => 2_000_000,
               "currency" => "EUR",
               "platform_conversions" => 3.0,
               "platform_conversion_value_micros" => 81_000_000,
               "account_id" => "1234567890"
             },
             %{"date" => ~D[2026-11-02], "campaign_id" => "1802", "spend_micros" => 2_000_000}
           ] = rows

    assert Enum.any?(
             FakeAds.log(fake),
             &match?({"POST", "/v25/customers/1234567890/googleAds:searchStream", _}, &1)
           )

    FakeAds.fail(fake, :google_stream)

    assert {:error, "Google Ads stream failed: Internal error encountered."} =
             AdSpend.fetch(google(), req("1234567890", ~D[2026-11-01], ~D[2026-11-03]))

    bad = put_in(google().credentials["developer_token"], "wrong")
    assert {:error, "HTTP 401" <> _} = AdSpend.accounts(bad)
  end

  # --- Meta -----------------------------------------------------------------------------------------------------------

  defp m(date, campaign, spend, actions \\ []) do
    %{
      "date_start" => date,
      "campaign_id" => campaign,
      "campaign_name" => "Campaign #{campaign}",
      "account_currency" => "EUR",
      "spend" => spend,
      "impressions" => "1000",
      "clicks" => "10",
      "actions" => for({t, v} <- actions, do: %{"action_type" => t, "value" => v}),
      "action_values" => for({t, v} <- actions, do: %{"action_type" => t, "value" => "#{v}0.5"})
    }
  end

  test "Meta: insights pages, the Business Use Case header waits, a long window runs as an async report",
       %{fake: fake} do
    rows = for d <- 1..5, do: m("2026-11-0#{d}", "120", "1.50")
    FakeAds.put(fake, :meta, rows)

    assert {:ok, out,
            %{"pages" => 3, "rate_limit_waits" => 1, "rows_read" => 5, "async" => false}} =
             AdSpend.fetch(meta(), req("act_111", ~D[2026-11-01], ~D[2026-11-05]))

    assert length(out) == 5 and
             Enum.all?(out, &(&1["spend_micros"] == 1_500_000 and &1["account_id"] == "111"))

    afters = for {"GET", "/v26.0/act_111/insights", q} <- FakeAds.log(fake), do: q["after"]
    assert afters == [nil, "2", "4"]

    assert {:ok, out, %{"async" => true, "polls" => 2, "pages" => 3}} =
             AdSpend.fetch(meta(), req("111", ~D[2026-10-01], ~D[2026-11-30]))

    assert length(out) == 5
    assert Enum.any?(FakeAds.log(fake), &match?({"POST", "/v26.0/act_111/insights", _}, &1))
    assert Enum.count(FakeAds.log(fake), &match?({"GET", "/v26.0/run-1", _}, &1)) == 2

    assert {:ok, [%{id: "111", currency: "EUR"}]} = AdSpend.accounts(meta())
  end

  test "Meta: the purchase family counts its first present type; listed action types each count (golden)",
       %{fake: fake} do
    family = [
      {"omni_purchase", 3},
      {"purchase", 3},
      {"offsite_conversion.fb_pixel_purchase", 3},
      {"lead", 7}
    ]

    pixel = [{"offsite_conversion.fb_pixel_purchase", 2}, {"lead", 1}]

    FakeAds.put(fake, :meta, [
      m("2026-11-01", "120", "10", family),
      m("2026-11-01", "121", "5", pixel)
    ])

    assert {:ok, default, _} = AdSpend.fetch(meta(), req("111", ~D[2026-11-01], ~D[2026-11-01]))

    listed = %{
      "action_types" => ["purchase", "lead"],
      "action_attribution_windows" => ["1d_click"]
    }

    assert {:ok, custom, _} =
             AdSpend.fetch(
               meta(),
               req("111", ~D[2026-11-01], ~D[2026-11-01], %{conversions: listed})
             )

    [{"GET", _, q} | _] = Enum.reverse(FakeAds.log(fake))

    assert q["action_attribution_windows"] == ~s(["1d_click"]) and
             q["use_unified_attribution_setting"] == "true"

    pick = fn rows ->
      Enum.map(
        rows,
        &Map.take(&1, ~w(campaign_id platform_conversions platform_conversion_value_micros))
      )
    end

    golden!("meta_action_types", %{default: pick.(default), listed: pick.(custom)})

    assert Meta.conversions(
             %{"actions" => [%{"action_type" => "omni_purchase", "value" => "3"}]},
             %{}
           ) == {3.0, 0}
  end

  # --- LinkedIn -------------------------------------------------------------------------------------------------------

  defp li(day, campaign, cost) do
    %{
      "pivotValues" => ["urn:li:sponsoredCampaign:#{campaign}"],
      "dateRange" => %{
        "start" => %{"year" => 2026, "month" => 11, "day" => day},
        "end" => %{"year" => 2026, "month" => 11, "day" => day}
      },
      "costInLocalCurrency" => cost,
      "impressions" => 100,
      "clicks" => 3,
      "externalWebsiteConversions" => 1,
      "conversionValueInLocalCurrency" => "50"
    }
  end

  defp li_setup(fake) do
    group = "urn:li:sponsoredCampaignGroup:610000001"

    FakeAds.put(fake, :linkedin_campaigns, [
      %{"id" => 520_000_001, "name" => "Decision makers", "campaignGroup" => group},
      %{"id" => 520_000_002, "name" => "Retarget", "campaignGroup" => group}
    ])

    FakeAds.put(fake, :linkedin_groups, [%{"id" => 610_000_001, "name" => "Q4 Pipeline"}])

    FakeAds.put(
      fake,
      :linkedin,
      for(d <- 1..4, c <- [520_000_001, 520_000_002], do: li(d, c, "10.25"))
    )
  end

  test "LinkedIn: the version header, campaign groups as Ket's campaign (golden), ad groups below",
       %{fake: fake} do
    li_setup(fake)

    assert {:ok, rows, %{"rows_read" => 8, "calls" => 1}} =
             AdSpend.fetch(linkedin(), req("507000001", ~D[2026-11-01], ~D[2026-11-04]))

    golden!("linkedin_group_rollup", rows)

    assert length(rows) == 4 and
             Enum.all?(
               rows,
               &(&1["campaign_id"] == "610000001" and &1["spend_micros"] == 20_500_000)
             )

    assert {:ok, rows, _} =
             AdSpend.fetch(
               linkedin(),
               req("507000001", ~D[2026-11-01], ~D[2026-11-01], %{level: "ad_group"})
             )

    assert [
             %{"ad_group_name" => "Decision makers", "campaign_name" => "Q4 Pipeline"},
             %{"ad_group_id" => "520000002"}
           ] = rows

    assert FakeAds.versions(fake) |> Enum.uniq() == ["202610"]
    assert {:ok, [%{id: "507000001"}]} = AdSpend.accounts(linkedin(), api_version: "202607")
    assert List.last(FakeAds.versions(fake)) == "202607"

    # the fake refuses what LinkedIn refuses: no LinkedIn-Version header
    assert {:error, "HTTP 400: A version must be present"} =
             AdSpend.request("GET", fake.url <> "/rest/adAccounts", [
               {"authorization", "Bearer li-access"}
             ])
  end

  test "LinkedIn: a response at the element cap is split; a capped single day fails", %{
    fake: fake
  } do
    li_setup(fake)
    configure(fake, linkedin_cap: 5)
    FakeAds.put(fake, :linkedin_cap, 5)

    assert {:ok, rows, %{"rows_read" => 8, "calls" => 3}} =
             AdSpend.fetch(linkedin(), req("507000001", ~D[2026-11-01], ~D[2026-11-04]))

    assert length(rows) == 4

    configure(fake, linkedin_cap: 2)
    FakeAds.put(fake, :linkedin_cap, 2)

    assert {:error, "LinkedIn analytics hit the element cap for a single day"} =
             AdSpend.fetch(linkedin(), req("507000001", ~D[2026-11-01], ~D[2026-11-04]))
  end

  # --- OAuth and the daily refresh --------------------------------------------------------------------------------------

  defp target(c), do: %{org_id: c.org, project_id: c.project, env_id: c.env}

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)

  test "Meta OAuth: the code becomes a long-lived token, the daily job renews it, a failed renewal degrades",
       c do
    t = target(c)

    {:ok, i, _} =
      Integrations.create(
        t,
        %{
          kind: "meta_ads",
          name: "meta-ads",
          config: %{"app_id" => "1234"},
          credentials: %{"app_secret" => "app-secret"}
        },
        "test"
      )

    assert {:ok, %{url: url, state: state}} =
             AdSpend.oauth_start(t, "meta-ads", "https://ket.example.com/cb")

    assert String.starts_with?(url, c.fake.url <> "/v26.0/dialog/oauth?")
    assert URI.decode_query(URI.parse(url).query)["client_id"] == "1234"

    assert {:error, %{code: :invalid_input}} = AdSpend.oauth_finish(t, state <> "x", "meta-code")

    assert {:ok, %{integration_id: id, token_expires_at: at}} =
             AdSpend.oauth_finish(t, state, "meta-code")

    assert id == i.id
    {:ok, at, _} = DateTime.from_iso8601(at)
    assert DateTime.diff(at, DateTime.utc_now(), :day) in 59..60
    assert creds(i)["access_token"] == "m-long-m-short"
    assert %{status: :ok} = Repo.get!(Integration, i.id)

    # far from expiry: nothing to do
    assert %{skipped: 1, refreshed: 0} = AdSpend.refresh_tokens()

    soon = DateTime.utc_now() |> DateTime.add(3 * 86_400) |> DateTime.to_iso8601()

    {:ok, _} =
      Integrations.put_cursor(
        Repo.get!(Integration, i.id),
        %{"token_expires_at" => soon},
        :ok,
        nil
      )

    assert %{refreshed: 1} = AdSpend.refresh_tokens()
    assert creds(i)["access_token"] == "m-long-m-long-m-short"

    {:ok, _} =
      Integrations.put_cursor(
        Repo.get!(Integration, i.id),
        %{"token_expires_at" => soon},
        :ok,
        nil
      )

    FakeAds.fail(c.fake, :meta_exchange)
    assert %{failed: 1} = AdSpend.refresh_tokens()

    assert %{status: :degraded, last_error: "HTTP 400: Error validating access token" <> _} =
             Repo.get!(Integration, i.id)

    assert [
             %{
               args: %{
                 "type" => "ad_spend.token_refresh_failed",
                 "object" => %{"integration_id" => ^id, "kind" => "meta_ads"}
               }
             }
           ] =
             all_enqueued(worker: Dispatch)
  end

  test "LinkedIn OAuth stores both tokens; a refresh token in its last 14 days degrades the install",
       c do
    t = target(c)

    {:ok, i, _} =
      Integrations.create(
        t,
        %{
          kind: "linkedin_ads",
          name: "li",
          config: %{"client_id" => "li"},
          credentials: %{"client_secret" => "cs"}
        },
        "test"
      )

    assert {:error, "not connected: no token"} = li_accounts(t)
    {:ok, %{state: state}} = AdSpend.oauth_start(t, "li", "https://ket.example.com/cb")
    assert {:ok, _} = AdSpend.oauth_finish(t, state, "li-code")
    assert creds(i)["refresh_token"] == "li-refresh"
    assert {:ok, [_]} = li_accounts(t)
    assert %{skipped: 1} = AdSpend.refresh_tokens()

    soon = DateTime.utc_now() |> DateTime.add(10 * 86_400) |> DateTime.to_iso8601()

    {:ok, _} =
      Integrations.put_cursor(
        Repo.get!(Integration, i.id),
        %{"refresh_token_expires_at" => soon},
        :ok,
        nil
      )

    assert %{failed: 1} = AdSpend.refresh_tokens()
    assert %{status: :degraded} = Repo.get!(Integration, i.id)

    assert [%{args: %{"type" => "ad_spend.token_refresh_failed"}}] =
             all_enqueued(worker: Dispatch)
  end

  defp li_accounts(t) do
    {:ok, inst} = AdSpend.resolve(t, "li")
    AdSpend.accounts(inst)
  end

  defp creds(i) do
    {:ok, inst} = Integrations.resolved(Repo.get!(Integration, i.id), i.env_id)
    inst.credentials
  end
end
