defmodule Ket.Otel.TracingTest do
  # #407 (21 §6.1): the env's SDK tracing settings, Ops tracing_settings.get/update and their delivery on
  # GET /f/v1/bootstrap through the real edge. The env config cache is node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, Keys, Ops, Tenancy}
  alias Ket.Otel.Tracing
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: viewer.id, role: "viewer"})

    %{
      env: env,
      pk: pk,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }
  end

  defp patch(c, params, actor \\ nil),
    do: Ops.run("tracing_settings.update", actor || c.owner, Map.put(params, "env_id", c.env.id))

  defp bootstrap(c) do
    conn =
      conn(:get, "/f/v1/bootstrap")
      |> put_req_header("authorization", "Bearer " <> c.pk)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  test "defaults: off, every session, self, the plan's switches" do
    d = Tracing.defaults()
    assert d["enabled"] == false and d["sample"] == 1.0 and d["propagate_origins"] == ["self"]
    assert d["browser"]["fetch"] and not d["browser"]["interactions"]

    assert d["mobile"] == %{
             "app_start" => true,
             "screens" => true,
             "http" => true,
             "frames" => true
           }

    assert d["event_trace_ids"]
    # stored garbage falls back per field
    assert Tracing.effective(%{"sample" => 7, "browser" => %{"fetch" => "x"}}) == d
  end

  test "get and update: partial merges, switch by switch; viewers read only", c do
    assert {:ok, %{enabled: false, sample: 1.0}} =
             Ops.run("tracing_settings.get", c.viewer, %{"env_id" => c.env.id})

    assert {:ok, s} =
             patch(c, %{
               "enabled" => true,
               "sample" => 0.25,
               "propagate_origins" => ["self", "https://api.example.com", "https://*.example.org"],
               "browser" => %{"interactions" => true}
             })

    assert s.enabled and s.sample == 0.25
    assert s.browser["interactions"] and s.browser["fetch"]

    assert {:ok, s} = patch(c, %{"browser" => %{"fetch" => false}})
    assert s.enabled and s.browser["interactions"] and not s.browser["fetch"]

    assert {:error, %Error{code: :forbidden}} = patch(c, %{"enabled" => false}, c.viewer)
  end

  test "invalid values are refused with the field named", c do
    for {bad, field} <- [
          {%{"sample" => 1.5}, "sample"},
          {%{"propagate_origins" => ["ftp://x"]}, "propagate_origins"},
          {%{"propagate_origins" => ["https://a.com/path"]}, "propagate_origins"},
          {%{"propagate_origins" => List.duplicate("self", 51)}, "propagate_origins"}
        ] do
      assert {:error, %Error{code: :invalid_input} = e} = patch(c, bad)
      assert inspect(e) =~ field
    end

    assert {:error, m} = Tracing.merge(%{}, %{"browser" => %{"nope" => true}})
    assert m =~ "browser.nope"
  end

  test "the bootstrap carries the settings: enabled false while off, the full set once on", c do
    assert bootstrap(c)["tracing"] == %{"enabled" => false}

    {:ok, _} = patch(c, %{"enabled" => true, "sample" => 0.5})
    t = bootstrap(c)["tracing"]

    assert %{"enabled" => true, "sample" => 0.5, "propagate_origins" => ["self"]} = t
    assert t["otlp"] == "/otlp/v1/traces"
    assert t["browser"]["page_load"] and t["mobile"]["screens"] and t["event_trace_ids"]
    # the consent fields are unchanged next to it
    assert Map.has_key?(bootstrap(c), "consent_mode")
  end
end
