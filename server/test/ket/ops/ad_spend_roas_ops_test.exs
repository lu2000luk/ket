defmodule Ket.Ops.AdSpendRoasOpsTest do
  # ad_spend_settings.get/update and ad_campaign_maps.* (22 §10.2, §10.7, #423) through the Op registry: defaults,
  # alias validation (one platform per value), goals and KPIs, map selectors with a source by name, paging.
  use Ket.RepoCase

  alias Ket.AdSpend.Mapping
  alias Ket.Insights.Saved
  alias Ket.{Ops, Repo}
  alias Ket.Ops.Dashboards.Runner
  alias Ket.Test.ConnectorsFixture

  setup do
    ConnectorsFixture.tenancy()
  end

  test "settings: defaults, aliases, goals, KPIs and reset", c do
    assert {:ok, s} = Ops.run("ad_spend_settings.get", c.admin, %{env_id: c.env})
    assert s.source_aliases == Mapping.default_aliases() and s.aliases_customized == false
    assert s.goals == [] and s.match_coverage_target == 80 and s.filter_test_accounts == true
    assert hd(s.kpis) == "spend"

    assert {:ok, s} =
             Ops.run("ad_spend_settings.update", c.admin, %{
               env_id: c.env,
               source_aliases: %{"meta_ads" => ["FB", "ig"], "google_ads" => ["google"]},
               goals: [%{"name" => "Purchase", "event" => "purchase", "revenue" => true}],
               kpis: ["spend", "roas", "conversions:purchase"],
               match_coverage_target: 90
             })

    assert s.source_aliases == %{"meta_ads" => ["fb", "ig"], "google_ads" => ["google"]}
    assert s.aliases_customized and s.kpis == ["spend", "roas", "conversions:purchase"]
    assert [%{"key" => "purchase", "revenue" => true}] = s.goals
    assert {:ok, ^s} = Ops.run("ad_spend_settings.get", c.admin, %{env_id: c.env})

    # a value listed for two platforms, two revenue goals, a KPI of an unknown goal, 7 KPIs
    for bad <- [
          %{source_aliases: %{"meta_ads" => ["x"], "x_ads" => ["X"]}},
          %{goals: [%{"event" => "a", "revenue" => true}, %{"event" => "b", "revenue" => true}]},
          %{kpis: ["conversions:nope"]},
          %{kpis: ~w(spend roas revenue impressions clicks reported_value reported_roas)},
          %{match_coverage_target: 101}
        ] do
      assert {:error, %{code: :invalid_input}} =
               Ops.run("ad_spend_settings.update", c.admin, Map.put(bad, :env_id, c.env)),
             inspect(bad)
    end

    assert {:ok, s} =
             Ops.run("ad_spend_settings.update", c.admin, %{env_id: c.env, reset_aliases: true})

    assert s.source_aliases == Mapping.default_aliases() and not s.aliases_customized
    assert [%{"key" => "purchase"}] = s.goals
  end

  test "campaign maps: create with a source by name, update, list paged, delete", c do
    assert {:ok, src} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               name: "google-export",
               kind: "upload",
               column_map: %{"preset" => "google_ads"}
             })

    assert {:ok, m} =
             Ops.run("ad_campaign_maps.create", c.admin, %{
               env_id: c.env,
               name: "Brand",
               source: "google-export",
               campaign_pattern: "brand*",
               utm_campaign: "brand_*"
             })

    assert "acm_" <> _ = m.id
    assert m.source_id == src.id and m.enabled and m.created_by == "member:#{c.member}"

    # each selector needs a field
    assert {:error, %{code: :invalid_input}} =
             Ops.run("ad_campaign_maps.create", c.admin, %{env_id: c.env, platform: "google_ads"})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ad_campaign_maps.create", c.admin, %{env_id: c.env, utm_source: "google"})

    assert {:error, %{code: :not_found}} =
             Ops.run("ad_campaign_maps.create", c.admin, %{
               env_id: c.env,
               source: "nope",
               utm_id: "1"
             })

    assert {:ok, m2} =
             Ops.run("ad_campaign_maps.create", c.admin, %{
               env_id: c.env,
               platform: "meta_ads",
               utm_id: "222"
             })

    assert {:ok, u} =
             Ops.run("ad_campaign_maps.update", c.admin, %{
               env_id: c.env,
               id: m.id,
               enabled: false,
               source: ""
             })

    assert u.enabled == false and u.source_id == nil and u.campaign_pattern == "brand*"

    assert {:ok, %{maps: [%{id: first}], next: next}} =
             Ops.run("ad_campaign_maps.list", c.admin, %{env_id: c.env, limit: 1})

    assert first == m.id and is_binary(next)

    assert {:ok, %{maps: [%{id: second}], next: nil}} =
             Ops.run("ad_campaign_maps.list", c.admin, %{env_id: c.env, limit: 1, after: next})

    assert second == m2.id

    assert {:ok, _} = Ops.run("ad_campaign_maps.delete", c.admin, %{env_id: c.env, id: m.id})

    assert {:error, %{code: :not_found}} =
             Ops.run("ad_campaign_maps.delete", c.admin, %{env_id: c.env, id: m.id})

    assert Repo.aggregate(Ket.AdSpend.CampaignMap, :count) == 1
  end

  test "an ad_spend insight saves, and its dashboard tile reads ad_spend.query over the window's days",
       c do
    query = %{"kind" => "ad_spend", "group_by" => ["date", "platform"], "range" => "30d"}

    assert {:ok, %{query: ^query}} =
             Ops.run("insights.create", c.admin, %{
               "project_id" => c.project,
               "name" => "Spend",
               "query" => query
             })

    for bad <- [
          %{"group_by" => ["country"]},
          %{"range" => "1h"},
          %{"oops" => 1},
          %{"sources" => "x"}
        ] do
      assert {:error, %{code: :invalid_input}} =
               Saved.check_query(Map.merge(query, bad)),
             inspect(bad)
    end

    tile = %{"type" => "query", "query" => Map.delete(query, "range")}

    assert {:ok, [{"ad_spend.query", input}]} =
             Runner.tile_calls(
               tile,
               %{"date_from" => "2026-05-01", "date_to" => "2026-05-07"},
               %{env_id: c.env},
               ~U[2026-06-01 12:00:00Z]
             )

    assert %{"env_id" => env, "group_by" => ["date", "platform"], "sources" => []} = input
    assert env == c.env and input["from"] == "2026-05-01" and input["to"] == "2026-05-07"
  end
end
