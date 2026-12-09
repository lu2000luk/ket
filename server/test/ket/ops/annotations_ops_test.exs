defmodule Ket.Ops.AnnotationsOpsTest do
  # 22 §19-§20 (#431): the annotations.* Ops, their scopes, include ["annotations"], the script bridge and the
  # `current` project of a server key. Shares the key cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Annotations, Keys, Ops, Tenancy}
  alias Ket.Scripts.Bridge.{Catalog, Dispatch}
  alias Ket.Scripts.Capabilities
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    {:ok, dev} =
      Tenancy.create_environment(%{project_id: p.id, slug: "dev", name: "D", kind: :development})

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    {:ok, ins} =
      Ops.run("insights.create", actor, %{
        "project_id" => p.id,
        "name" => "Orders",
        "query" => %{"kind" => "sql", "query" => "SELECT count() AS orders FROM events"}
      })

    %{org: org.id, p: p.id, prod: prod.id, dev: dev.id, actor: actor, ins: ins.id}
  end

  defp run(c, op, params, actor \\ nil),
    do: Ops.run(op, actor || c.actor, Map.put(params, "project_id", c.p))

  test "create, list, get, update, hide, unhide, delete with scopes and envs", c do
    assert {:ok,
            %{
              id: "ann_" <> _ = id,
              kind: "manual",
              source: "member",
              env_id: env,
              color: "chart-1"
            }} =
             run(c, "annotations.create", %{
               "text" => "Launched **checkout**",
               "starts_at" => "2026-12-01T10:00:00Z",
               "env_id" => "production",
               "tags" => ["launch"]
             })

    assert env == c.prod

    {:ok, dsh} = run(c, "dashboards.create", %{"name" => "Growth"})

    assert {:ok, %{scope: "dashboard"}} =
             run(c, "annotations.create", %{
               "text" => "Dashboard note",
               "starts_at" => "2026-12-02T10:00:00Z",
               "ends_at" => "2026-12-03T10:00:00Z",
               "scope" => "dashboard",
               "scope_id" => dsh.id
             })

    assert {:ok, %{scope: "insight", scope_id: ins}} =
             run(c, "annotations.create", %{
               "text" => "Insight note",
               "scope" => "insight",
               "scope_id" => c.ins
             })

    assert ins == c.ins

    # a scope id of another kind, or one not in the project, is refused
    assert {:error, %{code: :invalid_input}} =
             run(c, "annotations.create", %{
               "text" => "x",
               "scope" => "dashboard",
               "scope_id" => c.ins
             })

    assert {:error, %{code: :invalid_input}} =
             run(c, "annotations.create", %{
               "text" => "x",
               "scope" => "insight",
               "scope_id" => "ins_0000000000000000000000"
             })

    assert {:error, %{code: :invalid_input}} =
             run(c, "annotations.create", %{"text" => "x", "env_id" => "staging"})

    assert {:error, %{code: :invalid_input}} =
             run(c, "annotations.create", %{"text" => "x", "url" => "javascript:alert(1)"})

    assert {:ok, %{annotations: [_, _, _], next: nil}} = run(c, "annotations.list", %{})

    assert {:ok, %{annotations: [%{id: ^id}]}} =
             run(c, "annotations.list", %{"tags" => ["launch"], "env_id" => "production"})

    assert {:ok, %{annotations: [%{text: "Dashboard note"}]}} =
             run(c, "annotations.list", %{
               "from" => "2026-12-02T12:00:00Z",
               "to" => "2026-12-02T13:00:00Z",
               "scope" => "dashboard"
             })

    assert {:ok, %{text: "Launched v2", env_id: nil}} =
             run(c, "annotations.update", %{"id" => id, "text" => "Launched v2", "env_id" => nil})

    assert {:ok, %{hidden: true, visible: false}} = run(c, "annotations.hide", %{"id" => id})
    assert {:ok, %{annotations: [_, _]}} = run(c, "annotations.list", %{})

    assert {:ok, %{annotations: [_, _, _]}} =
             run(c, "annotations.list", %{"include_hidden" => true})

    assert {:ok, %{hidden: false}} = run(c, "annotations.unhide", %{"id" => id})
    assert {:ok, _} = run(c, "annotations.delete", %{"id" => id})
    assert {:error, %{code: :not_found}} = run(c, "annotations.get", %{"id" => id})
  end

  test "automatic annotations are hidden, not edited or deleted; settings toggle their kinds",
       c do
    {:ok, auto} =
      Annotations.upsert_auto(c.p, %{
        kind: "deploy",
        source_ref: "deploy:1",
        text: "Deployed 1.0",
        starts_at: DateTime.utc_now(),
        env_id: c.prod
      })

    assert {:error, %{code: :conflict}} =
             run(c, "annotations.update", %{"id" => auto.id, "text" => "x"})

    assert {:error, %{code: :conflict}} = run(c, "annotations.delete", %{"id" => auto.id})

    assert {:ok, %{kinds: %{"deploy" => %{"enabled" => true}}, retention_days: 730}} =
             run(c, "annotations.settings_get", %{})

    assert {:ok, %{kinds: %{"deploy" => %{"enabled" => false}}}} =
             run(c, "annotations.settings_update", %{
               "kinds" => %{"deploy" => %{"enabled" => false}}
             })

    assert {:ok, %{annotations: []}} = run(c, "annotations.list", %{})
    assert {:ok, %{visible: false}} = run(c, "annotations.get", %{"id" => auto.id})

    assert {:ok, _} =
             run(c, "annotations.settings_update", %{
               "kinds" => %{"deploy" => %{"enabled" => true}}
             })

    assert {:ok, %{annotations: [%{id: id, source: "auto"}]}} = run(c, "annotations.list", %{})
    assert id == auto.id
  end

  test "include annotations on dashboards.get: the project's, the dashboard's and its tiles' insights'",
       c do
    {:ok, dsh} =
      run(c, "dashboards.create", %{
        "name" => "Growth",
        "tiles" => [%{"type" => "insight", "insight_id" => c.ins}]
      })

    {:ok, other} = run(c, "dashboards.create", %{"name" => "Other"})
    now = DateTime.utc_now()

    for {text, extra} <- [
          {"Project", %{}},
          {"Dash", %{"scope" => "dashboard", "scope_id" => dsh.id}},
          {"Tile", %{"scope" => "insight", "scope_id" => c.ins}},
          {"Elsewhere", %{"scope" => "dashboard", "scope_id" => other.id}},
          {"Old", %{"starts_at" => DateTime.to_iso8601(DateTime.add(now, -90 * 86_400))}}
        ],
        do: {:ok, _} = run(c, "annotations.create", Map.put(extra, "text", text))

    assert {:ok, d} = run(c, "dashboards.get", %{"id" => dsh.id})
    refute Map.has_key?(d, :annotations)

    assert {:ok, %{annotations: rows}} =
             run(c, "dashboards.get", %{"id" => dsh.id, "include" => ["annotations"]})

    assert Enum.sort(Enum.map(rows, & &1.text)) == ["Dash", "Project", "Tile"]

    assert {:ok, %{annotations: wide}} =
             run(c, "dashboards.get", %{
               "id" => dsh.id,
               "include" => ["annotations"],
               "from" => "-120d"
             })

    assert "Old" in Enum.map(wide, & &1.text)
  end

  test "a script writes and reads through utils.annotations (capability annotations)", c do
    assert Capabilities.grants(%{"annotations" => "write"}) == ["annotations:write"]
    assert {:ok, _} = Capabilities.validate(%{"annotations" => "read"})

    assert {:ok, {"annotations:write", {:op, "annotations.create", "insights:write"}}} =
             Catalog.fetch("annotations.create")

    # what `invoke({:op, name, also}, ...)` runs with: the granted capability plus the Op's permission
    call = %{
      env_id: c.prod,
      project_id: c.p,
      org_id: c.org,
      scv_id: Ket.ID.generate("scv"),
      capabilities: ["annotations:write", "insights:write"]
    }

    # what the shim sends for utils.annotations.create({ text, at, tags })
    assert {:ok, %{kind: "api", source: "script", env_id: env, tags: ["job"]}} =
             Dispatch.run_op("annotations.create", call, %{
               "text" => "Nightly import done",
               "starts_at" => "2026-12-01T03:00:00.000Z",
               "tags" => ["job"]
             })

    assert env == c.prod

    assert {:ok, %{annotations: [%{text: "Nightly import done"}]}} =
             Dispatch.run_op("annotations.list", %{call | capabilities: ["insights:read"]}, %{})
  end

  test "a server key names its project `current`; its annotations default to its env", c do
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.dev, name: "ci"})

    conn =
      Plug.Test.conn(
        :post,
        "/api/v1/projects/current/annotations",
        Jason.encode!(%{text: "Deployed"})
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> sk)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status in [200, 201], conn.resp_body
    p = c.p
    dev = c.dev

    assert %{"project_id" => ^p, "env_id" => ^dev, "kind" => "api", "source" => "sdk"} =
             Jason.decode!(conn.resp_body)

    conn =
      Plug.Test.conn(:get, "/api/v1/projects/current/annotations")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> sk)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert %{"annotations" => [%{"text" => "Deployed"}]} = Jason.decode!(conn.resp_body)
  end
end
