defmodule Ket.MaintenanceTest do
  # Maintenance mode (13 §8.6, #253): 503 `maintenance` with Retry-After only in its scope (an environment's keys and
  # Ops, or the whole public listener but the API router), `maintenance_ok` Ops still run, the state survives in
  # the app DB and KET_MAINTENANCE starts a node in instance maintenance. Global state: not async.
  use Ket.RepoCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ket.{Actor, Keys, Maintenance, Ops, Tenancy}
  alias Ket.Tenancy.{Member, Membership}
  alias KetWeb.{MaintenanceGate, PathDispatch}

  setup do
    on_exit(fn -> Maintenance.apply_state(%{instance: nil, envs: %{}}) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "p", name: "P"})

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: :staging})

      e
    end

    [e1, e2] = [env.("e1"), env.("e2")]
    {:ok, k1, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: e1.id, name: "k1"})
    {:ok, k2, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: e2.id, name: "k2"})
    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}
    %{org: org, e1: e1, e2: e2, k1: k1, k2: k2, owner: owner}
  end

  defp req(path, key) do
    conn(:get, path) |> put_req_header("authorization", "Bearer " <> key)
  end

  test "environment maintenance: 503 with Retry-After for that env's keys and Ops only", c do
    assert Maintenance.check([c.e1.id]) == :ok
    assert {:ok, _} = Maintenance.set({:env, c.e1.id}, true, "test", "data fix")

    conn = PathDispatch.call(req("/i/v1/flags", c.k1), PathDispatch.init([]))
    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["60"]
    assert %{"code" => "maintenance"} = Jason.decode!(conn.resp_body)

    assert {:ok, _} = MaintenanceGate.check(req("/i/v1/flags", c.k2))
    assert {:ok, _} = MaintenanceGate.check(conn(:get, "/i/v1/flags?k=" <> c.k2))

    assert {:error, %{code: :maintenance}} =
             MaintenanceGate.check(conn(:get, "/i/v1/flags?k=" <> c.k1))

    # the AI proxy's key carriers (Anthropic, Gemini, ?key=, the WebSocket subprotocol)
    for conn <- [
          conn(:post, "/ai/v1/messages") |> put_req_header("x-api-key", c.k1),
          conn(:post, "/ai/v1beta/models") |> put_req_header("x-goog-api-key", c.k1),
          conn(:post, "/ai/v1beta/models?key=" <> c.k1),
          conn(:get, "/ai/v1/realtime")
          |> put_req_header(
            "sec-websocket-protocol",
            "realtime, openai-insecure-api-key." <> c.k1
          )
        ] do
      assert {:error, %{code: :maintenance}} = MaintenanceGate.check(conn)
    end

    assert {:ok, _} =
             MaintenanceGate.check(
               conn(:post, "/ai/v1/messages")
               |> put_req_header("x-api-key", c.k2)
             )

    assert {:error,
            %Ket.Error{code: :maintenance, details: %{retry_after: 60, reason: "data fix"}}} =
             Ops.run("environments.get", c.owner, %{"env_id" => c.e1.id})

    assert {:ok, _} = Ops.run("environments.get", c.owner, %{"env_id" => c.e2.id})

    # stored: a node that starts later follows it
    assert {:ok, %{envs: %{} = envs}} = Maintenance.stored()
    assert Map.has_key?(envs, c.e1.id)

    assert {:ok, _} = Maintenance.set({:env, c.e1.id}, false, "test")
    assert {:ok, _} = MaintenanceGate.check(req("/i/v1/flags", c.k1))
    assert {:ok, _} = Ops.run("environments.get", c.owner, %{"env_id" => c.e1.id})
    refute Maintenance.active?()
  end

  test "instance maintenance: everything but the API router answers 503; maintenance_ok Ops run",
       c do
    assert {:ok, _} =
             Ops.run("maintenance.set", c.owner, %{
               "org_id" => c.org.id,
               "scope" => "instance",
               "on" => true
             })

    assert {:error, %{code: :maintenance}} = MaintenanceGate.check(req("/i/v1/flags", c.k2))
    assert {:error, %{code: :maintenance}} = MaintenanceGate.check(conn(:get, "/"))
    assert {:ok, _} = MaintenanceGate.check(conn(:get, "/api/v1/instance"))

    assert {:error, %Ket.Error{code: :maintenance}} =
             Ops.run("backups.list", c.owner, %{"org_id" => c.org.id})

    assert {:ok, %{instance: %{"by" => "member:" <> _}, retry_after: 60}} =
             Ops.run("maintenance.get", c.owner, %{"org_id" => c.org.id})

    assert {:ok, %{restores: []}} = Ops.run("restores.list", c.owner, %{"org_id" => c.org.id})

    assert {:ok, %{instance: nil}} =
             Ops.run("maintenance.set", c.owner, %{
               "org_id" => c.org.id,
               "scope" => "instance",
               "on" => false
             })

    assert {:ok, _} = Ops.run("backups.list", c.owner, %{"org_id" => c.org.id})
  end

  test "KET_MAINTENANCE keeps the node in instance maintenance without storing it" do
    System.put_env("KET_MAINTENANCE", "1")

    try do
      {:ok, s} = Maintenance.set({:env, "env_x"}, false, "test")
      assert %{"by" => "KET_MAINTENANCE"} = s.instance
      assert {:ok, %{instance: nil}} = Maintenance.stored()
    after
      System.delete_env("KET_MAINTENANCE")
    end
  end
end
