defmodule Ket.Ops.AdSpendDiagnoseOpsTest do
  # The readiness checklist, fixes and ad_spend.diagnose (22 §10.6, R-41b, #544): items passing and failing on
  # fixtures, each settings and map fix applied through its Op and undone through its inverse, the safe batch,
  # source fixes (stale, failing, sunsetting versions) and the same diagnosis over REST and MCP.
  use Ket.RepoCase

  alias Ket.AdSpend.{CampaignMap, Diagnose, Fixes, Roas, Source}
  alias Ket.{Keys, MCP, Ops, Repo}
  alias Ket.Test.ConnectorsFixture

  @now ~U[2027-01-15 12:00:00Z]

  setup do
    ConnectorsFixture.tenancy()
  end

  defp diagnose(c, over \\ %{}) do
    Diagnose.build(
      Map.merge(
        %{
          env_id: c.env,
          settings: Roas.settings(c.env),
          sources: [],
          currency: "USD",
          now: @now,
          audit: nil,
          recent: [],
          revenue_events: [{"purchase_completed", 12}],
          analytics_error: nil
        },
        over
      )
    )
  end

  defp item(d, key), do: Enum.find(d.readiness, &(&1.key == key))

  defp apply!(c, %{op: op, input: input}) do
    assert {:ok, out} = Ops.run(op, c.admin, input)
    out
  end

  defp undo!(c, %{undo: %{op: op, input: input, from_result: keys}}, out) do
    extra =
      Map.new(keys, &{String.to_existing_atom(&1), Map.fetch!(out, String.to_existing_atom(&1))})

    assert {:ok, _} = Ops.run(op, c.admin, Map.merge(input, extra))
  end

  # Diagnose.build is pure: sources need not be stored
  defp source(c, attrs) do
    struct(
      %Source{
        id: "ads_" <> attrs.name,
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        kind: "sheet",
        platform: "google_ads",
        status: "ok",
        schedule_hours: 6,
        enabled: true,
        inserted_at: DateTime.add(@now, -30, :day),
        last_success_at: DateTime.add(@now, -1, :hour)
      },
      attrs
    )
  end

  test "an empty environment: 1 of 6 ready; add_goal and the goal flags apply and undo", c do
    d = diagnose(c)
    assert d.total == 6 and d.ready == 1
    assert Enum.map(d.readiness, &{&1.key, &1.ok}) |> Map.new() |> Map.get("versions")

    assert [%{kind: "connect_source", safe: false, op: nil, page: "sources"}] =
             item(d, "spend_connected").fixes

    assert [add] = item(d, "goal").fixes
    assert %{kind: "add_goal", safe: true, op: "ad_spend_settings.update"} = add

    assert [%{"event" => "purchase_completed", "revenue" => true, "name" => "Purchase completed"}] =
             add.input.goals

    assert item(d, "revenue_goal").fixes == [] and not item(d, "coverage").ok
    # one fix per id across items
    assert length(d.fixes) == length(Enum.uniq_by(d.fixes, & &1.id))

    apply!(c, add)
    d = diagnose(c)
    assert item(d, "goal").ok and item(d, "revenue_goal").ok and d.ready == 3

    assert [cust] = item(d, "customer_goal").fixes
    assert %{kind: "set_customer_goal", safe: true} = cust
    apply!(c, cust)
    assert [%{"customer" => true, "revenue" => true}] = Roas.settings(c.env).goals
    assert item(diagnose(c), "customer_goal").ok

    undo!(c, cust, nil)
    assert [g] = Roas.settings(c.env).goals
    assert g["revenue"] == true and g["customer"] != true

    undo!(c, add, nil)
    assert Roas.settings(c.env).goals == []
  end

  test "set_revenue_goal flags the goal whose event carries revenue", c do
    goals = [
      %{"name" => "Signup", "event" => "signup"},
      %{"name" => "Buy", "event" => "purchase_completed"}
    ]

    assert {:ok, _} = Ops.run("ad_spend_settings.update", c.admin, %{env_id: c.env, goals: goals})

    d = diagnose(c)
    assert [fix] = item(d, "revenue_goal").fixes

    before = Roas.settings(c.env).goals
    assert [%{path: "goals", before: ^before, after: [_, %{"revenue" => true}]}] = fix.preview
    assert fix.input.goal_flags == [%{key: "buy", flag: "revenue", value: true}]

    apply!(c, fix)

    assert [%{"key" => "signup"} = s, %{"key" => "buy", "revenue" => true}] =
             Roas.settings(c.env).goals

    refute s["revenue"]

    # the customer goal goes to the first goal without revenue
    assert [cust] = item(diagnose(c), "customer_goal").fixes
    assert cust.input.goal_flags == [%{key: "signup", flag: "customer", value: true}]
  end

  test "settings fixes from one snapshot add up in a batch and undo in reverse", c do
    goals = [
      %{"name" => "Signup", "event" => "signup"},
      %{"name" => "Buy", "event" => "purchase_completed"}
    ]

    assert {:ok, _} = Ops.run("ad_spend_settings.update", c.admin, %{env_id: c.env, goals: goals})
    d = diagnose(c)
    assert [rev] = item(d, "revenue_goal").fixes
    assert [cust] = item(d, "customer_goal").fixes
    s = Roas.settings(c.env)

    fixes = [
      Fixes.add_source_alias(c.env, s, "linkedin_ads", "lnkd"),
      Fixes.add_source_alias(c.env, s, "microsoft_ads", "bingads"),
      rev,
      cust
    ]

    for f <- fixes, do: apply!(c, f)

    s = Roas.settings(c.env)
    assert "lnkd" in s.source_aliases["linkedin_ads"]
    assert "bingads" in s.source_aliases["microsoft_ads"]

    assert [%{"key" => "signup", "customer" => true}, %{"key" => "buy", "revenue" => true}] =
             s.goals

    # each undo removes only its own change, whatever was applied after it
    undo!(c, hd(fixes), nil)
    s = Roas.settings(c.env)
    refute "lnkd" in s.source_aliases["linkedin_ads"]
    assert "bingads" in s.source_aliases["microsoft_ads"]

    for f <- Enum.reverse(tl(fixes)), do: undo!(c, f, nil)
    s = Roas.settings(c.env)
    assert s.source_aliases == nil
    assert Enum.all?(s.goals, &(&1["revenue"] != true and &1["customer"] != true))

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ad_spend_settings.update", c.admin, %{
               env_id: c.env,
               goal_flags: [%{key: "nope", flag: "revenue", value: true}]
             })
  end

  test "alias and map fixes apply and undo; the safe batch runs them in sequence", c do
    alias_fix = Fixes.add_source_alias(c.env, Roas.settings(c.env), "microsoft_ads", "bingads")

    map_fix =
      Fixes.add_campaign_map(c.env, %{
        name: "Winter Sale (facebook)",
        platform: "google_ads",
        campaign_id: "111",
        utm_source: "facebook",
        utm_campaign: "winter_sale",
        utm_medium: nil
      })

    refute Map.has_key?(map_fix.input, :utm_medium)
    assert alias_fix.safe and map_fix.safe

    outs = for f <- [alias_fix, map_fix], f.safe, do: {f, apply!(c, f)}

    s = Roas.settings(c.env)
    assert "bingads" in s.source_aliases["microsoft_ads"]
    assert [%CampaignMap{campaign_id: "111", utm_source: "facebook"}] = Repo.all(CampaignMap)

    # a value of another platform is refused by the settings, so a stale alias fix cannot apply twice
    other = Fixes.add_source_alias(c.env, s, "tiktok_ads", "bingads")
    assert {:error, %{code: :invalid_input}} = Ops.run(other.op, c.admin, other.input)

    for {f, out} <- Enum.reverse(outs), do: undo!(c, f, out)
    assert Roas.settings(c.env).source_aliases == nil
    assert Repo.all(CampaignMap) == []

    # customized aliases undo to the old list, not the defaults
    assert {:ok, _} =
             Ops.run("ad_spend_settings.update", c.admin, %{
               env_id: c.env,
               source_aliases: %{"meta_ads" => ["fb"]}
             })

    f = Fixes.add_source_alias(c.env, Roas.settings(c.env), "meta_ads", "ig")
    assert f.undo.input == %{env_id: c.env, remove_source_aliases: %{"meta_ads" => ["ig"]}}
    apply!(c, f)
    undo!(c, f, nil)
    assert Roas.settings(c.env).source_aliases == %{"meta_ads" => ["fb"]}
    # ids are stable for the same kind and input
    assert f.id ==
             Fixes.add_source_alias(
               c.env,
               %{Roas.settings(c.env) | source_aliases: %{"meta_ads" => ["fb"]}},
               "meta_ads",
               "ig"
             ).id
  end

  test "sources: stale and failing ones, sunsetting versions and their fixes", c do
    ok = source(c, %{name: "fresh"})
    stale = source(c, %{name: "stale-sheet", last_success_at: DateTime.add(@now, -3, :day)})

    failing =
      source(c, %{
        name: "bad-columns",
        kind: "object_store",
        status: "failing",
        last_error: "no spend column"
      })

    upload =
      source(c, %{name: "csv", kind: "upload", last_success_at: DateTime.add(@now, -90, :day)})

    pinned =
      source(c, %{
        name: "google-main",
        kind: "integration",
        api_version: "v23",
        integration_id: "int_01h455vb4pex5vsknk084sn02q"
      })

    d = diagnose(c, %{sources: [ok, stale, failing, upload, pinned]})
    sc = item(d, "spend_connected")
    refute sc.ok
    assert sc.detail == %{sources: 5, stale: ["stale-sheet", "bad-columns"]}
    by = Map.new(d.sources, &{&1.name, &1})
    assert by["stale-sheet"].stale and not by["csv"].stale and not by["fresh"].stale
    assert by["stale-sheet"].freshness_hours == 72.0

    assert Enum.map(sc.fixes, &{&1.kind, &1.params[:source_id] || &1.input[:id]}) == [
             {"retry_sync", stale.id},
             {"retry_sync", failing.id},
             {"edit_column_map", failing.id}
           ]

    assert %{op: "ad_spend_sources.sync", undo: nil, safe: true} = hd(sc.fixes)

    # v23 ends on 2027-02-01: within 30 days of @now
    v = item(d, "versions")
    refute v.ok
    assert v.detail == %{due: ["google-main"]}
    assert by["google-main"].sunset == "2027-02-01" and by["google-main"].sunsetting

    assert [%{kind: "repin_version", op: "ad_spend_sources.repin"} = r] = v.fixes
    assert r.input == %{env_id: c.env, id: pinned.id, api_version: "v25"}
    assert r.undo.input == %{env_id: c.env, id: pinned.id, api_version: "v23"}

    # a degraded integration also offers reconnecting its install
    degraded = %{pinned | status: "failing"}
    fixes = item(diagnose(c, %{sources: [degraded]}), "spend_connected").fixes
    assert Enum.map(fixes, & &1.kind) == ["retry_sync", "reconnect_install"]

    assert item(diagnose(c, %{sources: [ok]}), "spend_connected").ok
  end

  test "coverage and the audit's fixes, detection and analytics errors", c do
    audit = %{
      coverage: 0.5,
      counts: %{"not_linked" => 1},
      platforms: [%{platform: "google_ads", spend: 10.0, mapped: 5.0, coverage: 0.5}],
      issues: [
        %{
          type: "not_linked",
          count: 1,
          fixes: [
            Fixes.add_campaign_map(c.env, %{
              platform: "google_ads",
              campaign_id: "1",
              utm_campaign: "x"
            })
          ]
        }
      ]
    }

    recent = [
      {%{
         source: "",
         medium: "",
         click: "msclkid",
         campaign: "",
         content: "",
         term: "",
         channel: "",
         utm_id: ""
       }, 40}
    ]

    d = diagnose(c, %{audit: audit, recent: recent})
    cov = item(d, "coverage")
    refute cov.ok
    assert cov.detail == %{value: 0.5, target: 0.8}
    assert [%{kind: "add_campaign_map"}] = cov.fixes
    assert d.coverage.platforms == audit.platforms and d.issues == %{"not_linked" => 1}
    assert [%{platform: "microsoft_ads", sessions: 40, kind: "template"}] = d.detected

    assert Enum.any?(
             d.fixes,
             &(&1.kind == "connect_source" and &1.params.platform == "microsoft_ads")
           )

    assert item(diagnose(c, %{audit: %{audit | coverage: 0.9}}), "coverage").ok

    e = diagnose(c, %{analytics_error: "analytics is down"})
    assert e.analytics_error == "analytics is down" and e.issues["not_linked"] == 0
  end

  test "ad_spend.diagnose and ad_spend.audit need insights:read; diagnose is the same over REST and MCP",
       c do
    for op <- ~w(ad_spend.diagnose ad_spend.audit) do
      assert {:ok, o} = Ops.fetch(op)
      assert String.length(o.description) <= 1200
    end

    assert {:ok, %{toolset: :insights, core: true}} = Ops.fetch("ad_spend.diagnose")

    {:ok, token, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: c.org,
        member_id: c.member,
        name: "p",
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    rest =
      Plug.Test.conn(:post, "/api/v1/environments/#{c.env}/ad-spend/diagnose", "{}")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert rest.status == 200
    rest_body = Jason.decode!(rest.resp_body)
    rest_body = Map.get(rest_body, "data", rest_body)

    {:ok, actor} = Keys.authenticate(token, "mcp", nil)

    req = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{
        "name" => "ad_spend_diagnose",
        "arguments" => %{"env_id" => c.env},
        "_meta" => %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
      }
    }

    assert {:reply, %{"result" => %{"isError" => false, "structuredContent" => mcp}}} =
             MCP.handle(req, %{actor: actor, era: :modern, version: "2026-07-28"})

    assert rest_body == Jason.decode!(Jason.encode!(mcp))
    assert %{"total" => 6, "readiness" => [_, _, _, _, _, _]} = rest_body
  end
end
