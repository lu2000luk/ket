defmodule Ket.AdSpendTest do
  # Spend sources end to end (22 §9, §11) on every analytics backend of the shared suite (Doris: its DDL golden,
  # R-25): a Google integration sync whose restated days replace the earlier rows (and campaigns no longer
  # reported go), a failed sync that writes nothing, uploads with a preset, upserts and range deletes, the FX
  # recompute, the encrypted script state, version sunsets with the webhook and repin, and a script's
  # `utils.adSpend.upsert` through the bridge. The app env and Oban are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{AdSpend, Integrations, Ops, Revenue}
  alias Ket.AdSpend.{Run, Source}
  alias Ket.Integrations.AdSpend, as: Kinds
  alias Ket.Integrations.AdSpend.Versions
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.Bridge.{Catalog, Dispatch}
  alias Ket.Scripts.Capabilities
  alias Ket.Test.{ConnectorsFixture, FakeAds}
  alias Ket.Webhooks.Dispatch, as: Hooks

  @fixtures Path.expand("../support/fixtures/ad_spend", __DIR__)

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    Application.put_env(:ket, AdSpend, conn: F.db_conn(fx))
    fake = FakeAds.start()

    Application.put_env(:ket, Kinds,
      base_urls: FakeAds.base_urls(fake),
      allow_hosts: ["127.0.0.1"],
      max_wait_ms: 0,
      poll_ms: 0
    )

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    on_exit(fn ->
      FakeAds.stop(fake)
      Application.delete_env(:ket, AdSpend)
      Application.delete_env(:ket, Kinds)
      Application.delete_env(:ket, Versions)
    end)

    c = ConnectorsFixture.tenancy()
    Map.merge(c, %{fake: fake, t: %{org_id: c.org, project_id: c.project, env_id: c.env}})
  end

  defp day(n), do: Date.add(Date.utc_today(), n)
  defp iso(n), do: Date.to_iso8601(day(n))

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)
  # the ad_spend.* webhook events enqueued so far (an install create sends its own)
  defp hooks,
    do:
      for(%{args: %{"type" => "ad_spend." <> _ = t}} <- all_enqueued(worker: Hooks), do: t)
      |> Enum.sort()

  defp google_source(c, extra \\ %{}) do
    {:ok, _, _} =
      Integrations.create(
        c.t,
        %{
          kind: "google_ads",
          name: "google-ads",
          config: %{"client_id" => "cid"},
          credentials: %{
            "client_secret" => "cs",
            "developer_token" => "dev-token",
            "refresh_token" => "g-refresh"
          }
        },
        "test"
      )

    attrs =
      Map.merge(
        %{
          "name" => "google-main",
          "kind" => "integration",
          "integration" => "google-ads",
          "accounts" => ["1234567890"],
          "restatement_days" => 2
        },
        extra
      )

    {:ok, s} = AdSpend.create(c.t, attrs, "test")
    s
  end

  defp g(n, id, cost) do
    %{
      "segments" => %{"date" => iso(n)},
      "customer" => %{"currencyCode" => "USD"},
      "campaign" => %{"id" => id, "name" => "Campaign #{id}"},
      "metrics" => %{
        "costMicros" => Integer.to_string(cost),
        "impressions" => "10",
        "clicks" => "1",
        "conversions" => 1.0,
        "conversionsValue" => 2.0
      }
    }
  end

  defp sync!(c, ref) do
    assert {:ok, %Run{status: "running"} = run} = AdSpend.sync(c.t, ref, "test")
    assert :ok = AdSpend.perform_run(run.id)
    Repo.get!(Run, run.id)
  end

  defp spend(c, n) do
    {:ok, rows} =
      AdSpend.query(c.t, %{from: iso(-10), to: iso(0), group_by: ["date", "campaign"]})

    rows
    |> parity()
    |> Enum.filter(&(&1["date"] == iso(n)))
    |> Map.new(&{&1["campaign_id"], &1["spend_reporting_micros"]})
  end

  test "a sync's restated days replace the earlier rows; campaigns no longer reported go; a partial answer writes nothing",
       c do
    s = google_source(c)
    assert s.platform == "google_ads" and s.api_version == "v25" and s.next_sync_at != nil

    FakeAds.put(c.fake, :google, [
      g(-4, "1801", 4_000_000),
      g(-1, "1801", 1_000_000),
      g(-1, "1802", 5_000_000),
      g(0, "1801", 3_000_000)
    ])

    assert %Run{status: "ok", stats: %{"written" => 4, "from" => from}} = sync!(c, "google-main")
    assert from == iso(-29)
    assert spend(c, -1) == %{"1801" => 1_000_000, "1802" => 5_000_000}
    assert %Source{status: "ok", last_synced_day: today, failures: 0} = Repo.get!(Source, s.id)
    assert today == day(0)

    # the platform restates day -1 (1802 gone, 1801 higher) and day -4 (outside the 2-day restatement window)
    FakeAds.put(c.fake, :google, [
      g(-4, "1801", 9_000_000),
      g(-1, "1801", 7_000_000),
      g(0, "1801", 3_500_000)
    ])

    assert %Run{status: "ok", stats: %{"from" => from}} = sync!(c, s.id)
    assert from == iso(-2)
    assert spend(c, -1) == %{"1801" => 7_000_000}
    assert spend(c, 0) == %{"1801" => 3_500_000}
    assert spend(c, -4) == %{"1801" => 4_000_000}

    # a failure mid-stream: an error run, nothing written, the failure counted and the webhook sent
    FakeAds.put(c.fake, :google, [g(-1, "1801", 1)])
    FakeAds.fail(c.fake, :google_stream)

    assert %Run{status: "error", error: "account 1234567890: Google Ads stream failed" <> _} =
             sync!(c, s.id)

    assert spend(c, -1) == %{"1801" => 7_000_000}

    assert %Source{failures: 1, status: "ok", last_error: "account" <> _} =
             Repo.get!(Source, s.id)

    assert hooks() == ["ad_spend.sync_failed"]

    assert {:ok, {[_, _, _], nil}} = AdSpend.runs(c.t, "google-main", limit: 10)

    assert {:error, %{code: :conflict}} =
             with({:ok, _} <- AdSpend.sync(c.t, s.id, "t"), do: AdSpend.sync(c.t, s.id, "t"))
  end

  test "a backfill runs month windows and resumes from its cursor", c do
    s = google_source(c)
    FakeAds.put(c.fake, :google, [g(-40, "1801", 1_000_000), g(-3, "1801", 2_000_000)])
    FakeAds.fail(c.fake, :google_stream)

    assert {:ok, run} = AdSpend.backfill(c.t, s.id, %{"from" => iso(-45), "to" => iso(0)}, "test")
    :ok = AdSpend.perform_run(run.id)
    assert %Run{status: "error", cursor: %{"next" => next}} = Repo.get!(Run, run.id)
    assert next == iso(-45)

    FakeAds.heal(c.fake)

    assert {:ok, %Run{status: "running"}} =
             AdSpend.backfill(c.t, s.id, %{"resume" => run.id}, "test")

    :ok = AdSpend.perform_run(run.id)
    assert %Run{status: "ok"} = Repo.get!(Run, run.id)
    assert spend(c, -3) == %{"1801" => 2_000_000}

    assert {:error, %{code: :invalid_input}} =
             AdSpend.backfill(c.t, s.id, %{"from" => "2020-01-01"}, "test")
  end

  test "uploads with a preset replace the file's dates; upsert, query, delete_range and the Ops",
       c do
    assert {:ok, %{id: id, kind: "upload"}} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               name: "google-export",
               kind: "upload",
               column_map: %{"preset" => "google_ads"}
             })

    csv = File.read!(Path.join(@fixtures, "google_ads.csv"))

    assert {:ok,
            %{status: "ok", stats: %{"written" => 2, "rejected" => 0, "from" => "2026-11-01"}}} =
             Ops.run("ad_spend.upload", c.admin, %{
               env_id: c.env,
               source: "google-export",
               content: Base.encode64(csv)
             })

    # EUR rows in the USD reporting currency: the built-in table converts them
    assert {:ok, %{rows: [%{"campaign_id" => "1801", "spend" => usd}]}} =
             Ops.run("ad_spend.query", c.admin, %{
               env_id: c.env,
               from: "2026-11-01",
               to: "2026-11-02",
               group_by: ["campaign"]
             })

    assert usd > 1334.49

    rows = [
      %{date: "2026-11-02", spend: 10, currency: "USD", campaign_id: "1801"},
      %{date: "2026-11-03", spend: 2.5, currency: "USD", campaign_name: "Brand"},
      %{date: "2026-11-03", spend: 1, currency: "USD"}
    ]

    assert {:ok, %{written: 2, rejected: [%{index: 2}]}} =
             Ops.run("ad_spend.upsert", c.admin, %{
               env_id: c.env,
               source: id,
               rows: rows,
               replace_dates: true
             })

    {:ok, %{rows: by_day}} =
      Ops.run("ad_spend.query", c.admin, %{
        env_id: c.env,
        from: "2026-11-01",
        to: "2026-11-30",
        group_by: ["date", "source"]
      })

    assert Enum.all?(by_day, &(&1["source_id"] == id))

    # source ids differ per backend run
    assert [
             %{"date" => "2026-11-01"},
             %{"date" => "2026-11-02", "spend" => 10.0},
             %{"date" => "2026-11-03", "spend" => 2.5}
           ] =
             parity(Enum.map(by_day, &Map.delete(&1, "source_id")))

    assert {:ok, _} =
             Ops.run("ad_spend.delete_range", c.admin, %{
               env_id: c.env,
               source: id,
               from: "2026-11-01",
               to: "2026-11-02"
             })

    {:ok, %{rows: left}} =
      Ops.run("ad_spend.query", c.admin, %{
        env_id: c.env,
        from: "2026-11-01",
        to: "2026-11-30",
        group_by: ["date"]
      })

    assert Enum.map(left, & &1["date"]) == ["2026-11-03"]

    assert {:ok, %{status: "partial", stats: %{"rejected" => 1, "errors" => [%{line: 3}]}}} =
             AdSpend.upload(
               c.t,
               id,
               "Day,Campaign,Cost,Currency code\n2026-11-04,A,1,USD\n2026-13-01,A,1,USD\n",
               %{},
               "test"
             )

    assert {:error, %{code: :invalid_input}} =
             AdSpend.create(c.t, %{"name" => "bucket", "kind" => "object_store"}, "test")

    # purging a source's rows is a delete: ad_spend:write alone may not
    writer = %{c.admin | scopes: ["ad_spend:write"]}

    assert {:error, %{code: :forbidden}} =
             Ops.run("ad_spend_sources.delete", writer, %{env_id: c.env, id: id, purge: true})

    assert {:ok, %{id: ^id}} =
             Ops.run("ad_spend_sources.delete", %{writer | scopes: ["ad_spend:delete"]}, %{
               env_id: c.env,
               id: id,
               purge: true
             })
  end

  test "recompute_fx rewrites the reporting currency with today's FX table", c do
    {:ok, s} =
      AdSpend.create(c.t, %{"name" => "eur", "kind" => "upload", "currency" => "EUR"}, "test")

    {:ok, _} = Revenue.update_settings(c.t, %{fx_rates: %{"EUR" => 1.5}})

    {:ok, _} =
      AdSpend.upsert(c.t, "eur", [%{"date" => "2026-11-01", "spend" => 10, "campaign_id" => "c"}])

    {:ok, [%{"spend_reporting_micros" => 15_000_000}]} =
      AdSpend.query(c.t, %{from: "2026-11-01", to: "2026-11-01"})

    {:ok, _} = Revenue.update_settings(c.t, %{fx_rates: %{"EUR" => 2.0}})

    assert {:ok, [%Run{kind: "recompute_fx", stats: %{"rewritten" => 1, "skipped" => 0}}]} =
             AdSpend.recompute_fx(c.t, s.id, "test")

    assert {:ok, [%{"spend_reporting_micros" => 20_000_000}]} =
             AdSpend.query(c.t, %{from: "2026-11-01", to: "2026-11-01"})
  end

  test "a script source keeps an encrypted state; other kinds have none", c do
    {:ok, s} =
      AdSpend.create(
        c.t,
        %{"name" => "tiktok", "kind" => "script", "script" => "spend.ts", "job" => "tiktokSpend"},
        "test"
      )

    assert {:ok, nil} = AdSpend.get_state(c.t, "tiktok")

    assert {:ok, _} =
             AdSpend.set_state(c.t, "tiktok", %{
               "cursor" => "2026-12-04",
               "refresh" => "rt-secret"
             })

    assert {:ok, %{"cursor" => "2026-12-04"}} = AdSpend.get_state(c.t, s.id)
    refute Repo.get!(Source, s.id).script_state_enc =~ "rt-secret"

    assert {:error, %{code: :payload_too_large}} =
             AdSpend.set_state(c.t, "tiktok", String.duplicate("x", 20_000))

    assert {:ok, %{source_id: _, bytes: 0}} =
             Ops.run("ad_spend_sources.set_state", c.admin, %{
               env_id: c.env,
               id: "tiktok",
               state: nil
             })

    assert {:ok, %{state: nil}} =
             Ops.run("ad_spend_sources.get_state", c.admin, %{env_id: c.env, id: "tiktok"})

    {:ok, _} = AdSpend.create(c.t, %{"name" => "file", "kind" => "upload"}, "test")
    assert {:error, %{code: :invalid_input}} = AdSpend.get_state(c.t, "file")
  end

  test "a pin near its sunset degrades the source and fires the webhooks once; repin keeps the pin when the test fails",
       c do
    s = google_source(c)
    sunset = day(10)

    Application.put_env(:ket, Versions, %{
      "google_ads" => %{supported: ["v24", "v25"], default: "v25", sunsets: %{"v25" => sunset}}
    })

    assert %{sunsetting: 1} = AdSpend.check_versions()

    assert %Source{status: "degraded", status_reason: "API version v25 ends on " <> _} =
             Repo.get!(Source, s.id)

    assert hooks() == ["ad_spend.api_version_sunsetting", "ad_spend.source_degraded"]
    assert %{sunsetting: 0} = AdSpend.check_versions()

    FakeAds.fail(c.fake, :google_accounts)

    assert {:ok, %{repinned: false, run: %Run{kind: "repin", status: "error"}}} =
             AdSpend.repin(c.t, s.id, "v24", "test")

    assert %Source{api_version: "v25", status: "degraded"} = Repo.get!(Source, s.id)

    FakeAds.heal(c.fake)

    assert {:ok, %{repinned: true}} =
             Ops.run("ad_spend_sources.repin", c.admin, %{
               env_id: c.env,
               id: s.id,
               api_version: "v24"
             })

    assert %Source{api_version: "v24", status: "ok"} = Repo.get!(Source, s.id)

    assert {:error, %{code: :invalid_input}} = AdSpend.repin(c.t, s.id, "v1", "test")

    # a release drops v24: the daily check moves the source to the default and logs a repin run
    Application.put_env(:ket, Versions, %{
      "google_ads" => %{supported: ["v25"], default: "v25", sunsets: %{}}
    })

    assert %{repinned: 1} = AdSpend.check_versions()
    assert %Source{api_version: "v25"} = Repo.get!(Source, s.id)

    assert Enum.any?(
             Repo.all(from(r in Run, where: r.source_id == ^s.id)),
             &(&1.params["reason"] == "dropped")
           )
  end

  test "a script writes through utils.adSpend.upsert (the bridge op of capability adSpend)", c do
    {:ok, _} =
      AdSpend.create(
        c.t,
        %{"name" => "tiktok", "kind" => "script", "script" => "spend.ts", "job" => "tiktokSpend"},
        "test"
      )

    caps = Capabilities.grants(%{"adSpend" => "write"})
    assert caps == ["ad_spend:write"]
    assert {:ok, {"ad_spend:write", {:op, "ad_spend.upsert"}}} = Catalog.fetch("ad_spend.upsert")

    call = %{
      env_id: c.env,
      project_id: c.project,
      org_id: c.org,
      scv_id: Ket.ID.generate("scv"),
      capabilities: caps
    }

    # what the shim sends for utils.adSpend.upsert("tiktok", [{ date, spend, currency, campaignId, campaignName }])
    args = %{
      "source" => "tiktok",
      "rows" => [
        %{
          "date" => "2026-12-04",
          "spend" => 120.5,
          "currency" => "USD",
          "campaign_id" => "1801",
          "campaign_name" => "Winter"
        }
      ]
    }

    assert {:ok, %{written: 1, rejected: []}} = Dispatch.run_op("ad_spend.upsert", call, args)

    assert {:ok, %{rows: [%{"spend" => 120.5}]}} =
             Dispatch.run_op("ad_spend.query", call, %{
               "from" => "2026-12-04",
               "to" => "2026-12-04"
             })

    assert {:ok, _} =
             Dispatch.run_op("ad_spend_sources.set_state", call, %{
               "id" => "tiktok",
               "state" => %{"n" => 1}
             })

    assert {:ok, %{state: %{"n" => 1}}} =
             Dispatch.run_op("ad_spend_sources.get_state", call, %{"id" => "tiktok"})

    read_only = %{call | capabilities: Capabilities.grants(%{"adSpend" => "read"})}
    assert {:error, %{code: :forbidden}} = Dispatch.run_op("ad_spend.upsert", read_only, args)
  end
end
