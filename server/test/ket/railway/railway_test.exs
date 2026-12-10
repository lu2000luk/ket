defmodule Ket.RailwayTest do
  # Railway core (#563): the client, the token check per token kind, the Ops, the instance connection and its
  # bootstrap, the `railway` kind's health and schema drift, the proxy preset and the public listener adaptations,
  # all against Ket.Test.FakeRailway. Node-global app env: not async.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ket.{Actor, Integrations, Ops, Proxy, Railway, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Integrations.Integration
  alias Ket.Proxy.{CIDR, Presets}
  alias Ket.Railway.{Budget, Client, Env, Kind}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRailway

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @project "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
  @environment "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
  @service "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"

  setup do
    saved = Application.get_env(:ket, Ket.Railway)
    fake = FakeRailway.start()
    rw = @env_fixture |> File.read!() |> Jason.decode!() |> Env.read()
    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    pg = [app_db_url: "postgres://k@db/ket", analytics_db: :clickhouse]

    Application.put_env(:ket, Ket.Railway,
      env: rw,
      adaptations: Env.boot_adaptations(rw, %{}, pg),
      api_url: fake.url,
      allow_hosts: ["127.0.0.1"]
    )

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
    end)

    tokens = %{
      project: "rw-project-" <> suffix,
      other_env: "rw-other-env-" <> suffix,
      other_project: "rw-other-project-" <> suffix,
      workspace: "rw-workspace-" <> suffix,
      account: "rw-account-" <> suffix,
      blind: "rw-blind-" <> suffix,
      revoked: "rw-revoked-" <> suffix
    }

    ids = %{
      project_id: @project,
      environment_id: @environment,
      service_id: @service,
      workspace_id: "ws-acme"
    }

    FakeRailway.put_token(
      fake,
      tokens.project,
      Map.merge(ids, %{kind: :project, deny: ["KetProbeUsage"]})
    )

    FakeRailway.put_token(
      fake,
      tokens.other_env,
      %{ids | environment_id: "env-staging"} |> Map.put(:kind, :project)
    )

    FakeRailway.put_token(
      fake,
      tokens.other_project,
      %{ids | project_id: "proj-blog"} |> Map.put(:kind, :project)
    )

    FakeRailway.put_token(fake, tokens.workspace, Map.put(ids, :kind, :workspace))
    FakeRailway.put_token(fake, tokens.account, Map.put(ids, :kind, :account))

    FakeRailway.put_token(
      fake,
      tokens.blind,
      Map.merge(ids, %{kind: :account, deny: ["KetProject"]})
    )

    FakeRailway.put_token(fake, tokens.revoked, Map.put(ids, :kind, :revoked))

    {:ok, org} = Tenancy.create_org(%{slug: "acme-" <> suffix, name: "Acme"})
    m = Repo.insert!(%Member{email: "o-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    %{fake: fake, t: tokens, org: org.id, owner: %Actor{kind: :member, id: m.id, org_id: org.id}}
  end

  describe "client" do
    test "a project token goes in Project-Access-Token, the others as Bearer", c do
      assert {:ok, %{"projectToken" => %{"projectId" => @project}}, rate} =
               Client.run(%{token: c.t.project, kind: "project"}, :project_token)

      assert rate.limit == 1000 and rate.remaining == 999
      assert {:ok, %{"me" => _}, _} = Client.run(%{token: c.t.account, kind: "account"}, :me)

      assert [%{op: "KetProjectToken", auth: :project}, %{op: "KetMe", auth: :bearer}] =
               FakeRailway.calls(c.fake)
    end

    test "Not Authorized, a redirect and a 429 are errors; a 429 pauses the token", c do
      assert {:error, %Ket.Error{code: :forbidden, details: %{reason: "not_authorized"}}} =
               Client.run(%{token: c.t.revoked, kind: "account"}, :me)

      FakeRailway.throttle(c.fake, 1, 45)
      conn = %{token: c.t.account, kind: "account"}

      assert {:error, %Ket.Error{code: :rate_limited, details: %{retry_after: s}}} =
               Client.run(conn, :me)

      assert s in 44..45
      calls = length(FakeRailway.calls(c.fake))

      assert {:error, %Ket.Error{code: :rate_limited, details: %{reason: "paused"}}} =
               Client.run(conn, :me)

      assert length(FakeRailway.calls(c.fake)) == calls
      Budget.reset(Budget.key(c.t.account))

      FakeRailway.redirect(c.fake)

      assert {:error, %Ket.Error{code: :upstream_error, details: %{reason: "redirect"}}} =
               Client.run(%{token: c.t.workspace, kind: "workspace"}, :projects)
    end

    test "only KET_RAILWAY_API_URL is called, and a private address is refused without the test allowance",
         c do
      Application.put_env(
        :ket,
        Ket.Railway,
        Keyword.delete(Application.get_env(:ket, Ket.Railway), :allow_hosts)
      )

      assert {:error, %Ket.Error{code: :upstream_error, details: %{reason: "transport"}}} =
               Client.run(%{token: c.t.project, kind: "project"}, :project_token)

      assert Client.url() == c.fake.url
    end
  end

  describe "token check" do
    test "a project token of Ket's environment: kind, scope, probes and guidance", c do
      assert {:ok, check} = Railway.token_check(c.t.project)
      assert check.kind == "project"
      assert check.project_id == @project and check.environment_id == @environment
      assert check.project_name == "shop"

      assert check.can == %{
               metrics: true,
               deployments: true,
               http_logs: true,
               traces: true,
               scale: true,
               usage: false
             }

      assert check.guidance =~ "least privilege"
      assert check.rate_limit.limit == 1000
    end

    test "a project token of another environment or project is refused", c do
      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "other_environment"}}} =
               Railway.token_check(c.t.other_env)

      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "other_project"}}} =
               Railway.token_check(c.t.other_project)
    end

    test "workspace and account tokens are told apart; one that cannot see the project is refused",
         c do
      assert {:ok, ws} = Railway.token_check(c.t.workspace)
      assert ws.kind == "workspace" and ws.projects_visible == 2
      assert ws.workspaces == [%{id: "ws-acme", name: nil}]
      assert ws.project_id == @project and ws.environment_id == @environment

      assert {:ok, acc} = Railway.token_check(c.t.account)
      assert acc.kind == "account"
      assert Enum.map(acc.workspaces, & &1.id) == ["ws-acme", "ws-personal"]
      assert acc.can.usage

      assert {:error, %Ket.Error{details: %{reason: "project_not_visible"}}} =
               Railway.token_check(c.t.blind)
    end

    test "a revoked token is rejected; an empty one is required", c do
      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "token_rejected"}}} =
               Railway.token_check(c.t.revoked)

      assert {:error, %Ket.Error{details: %{reason: "token_required"}}} = Railway.token_check(" ")
    end
  end

  describe "ops" do
    test "status, token check and connect; the token is never in logs, output or audit", c do
      log =
        capture_log([level: :debug], fn ->
          assert {:ok, status} = Ops.run("railway.status", c.owner, %{"org_id" => c.org})
          assert status.detected and status.mode == "auto"
          assert status.railway.service_id == @service
          assert status.connection == nil
          assert status.strategy.effective in ["railway", "none"]
          assert "bind" in Enum.map(status.adaptations, & &1.key)

          assert status.token_page_url ==
                   "https://railway.com/project/#{@project}/settings/tokens"

          assert {:ok, check} =
                   Ops.run("railway.token_check", c.owner, %{
                     "org_id" => c.org,
                     "token" => c.t.project
                   })

          refute inspect(check) =~ c.t.project

          assert {:ok, out} =
                   Ops.run("railway.connect", c.owner, %{
                     "org_id" => c.org,
                     "token" => c.t.project,
                     "services" => ["svc-pg"]
                   })

          refute inspect(out) =~ c.t.project
          assert out.connection.token_kind == "project"
          assert out.connection.services == [@service, "svc-pg"]
          assert out.connection.token_set

          assert {:ok, status} = Ops.run("railway.status", c.owner, %{"org_id" => c.org})
          assert status.connection.id == out.connection.id
          refute inspect(status) =~ c.t.project
        end)

      refute log =~ c.t.project
      entries = Repo.all(from e in Entry, where: e.op == "railway.connect")
      assert [_] = entries
      refute inspect(entries) =~ c.t.project
      assert Railway.setting("railway.connection_id") == Railway.connection().id
    end

    test "connect again rotates the token: same project and environment, services kept", c do
      assert {:ok, first} =
               Ops.run("railway.connect", c.owner, %{
                 "org_id" => c.org,
                 "token" => c.t.project,
                 "services" => ["svc-pg"]
               })

      assert {:ok, second} =
               Ops.run("railway.connect", c.owner, %{"org_id" => c.org, "token" => c.t.account})

      assert second.connection.id == first.connection.id
      assert second.connection.token_kind == "account"
      assert second.connection.services == [@service, "svc-pg"]

      {:ok, inst} = Integrations.resolved(Railway.connection(), nil)
      assert inst.credentials["token"] == c.t.account

      assert {:error, %Ket.Error{details: %{reason: "other_environment"}}} =
               Ops.run("railway.connect", c.owner, %{"org_id" => c.org, "token" => c.t.other_env})
    end

    test "a model actor never passes a Railway token", c do
      %Actor{} = owner = c.owner
      model = %Actor{owner | via: :mcp}

      assert {:error, %Ket.Error{code: :input_required, details: %{fields: [:token]}}} =
               Ops.run("railway.token_check", model, %{"org_id" => c.org, "token" => c.t.project})
    end

    test "connect refuses service_envs that are not live envs of the org", c do
      {:ok, prj} = Tenancy.create_project(%{org_id: c.org, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: "prod",
          name: "prod",
          kind: "production"
        })

      {:ok, other} =
        Tenancy.create_org(%{slug: "other-#{System.unique_integer([:positive])}", name: "O"})

      {:ok, oprj} = Tenancy.create_project(%{org_id: other.id, slug: "app", name: "App"})

      {:ok, oenv} =
        Tenancy.create_environment(%{
          project_id: oprj.id,
          slug: "prod",
          name: "prod",
          kind: "production"
        })

      for bad <- [oenv.id, "env_01h455vb4pex5vsknk084sn02r"] do
        assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "unknown_env"}}} =
                 Ops.run("railway.connect", c.owner, %{
                   "org_id" => c.org,
                   "token" => c.t.project,
                   "service_envs" => %{"svc-pg" => bad}
                 })
      end

      assert Railway.connection() == nil

      assert {:ok, _} =
               Ops.run("railway.connect", c.owner, %{
                 "org_id" => c.org,
                 "token" => c.t.project,
                 "env_id" => env.id,
                 "service_envs" => %{"svc-pg" => env.id}
               })
    end

    test "concurrent bootstraps store one connection", c do
      results =
        1..3
        |> Enum.map(fn _ -> Task.async(fn -> Railway.bootstrap(c.t.project) end) end)
        |> Enum.map(&Task.await(&1, 30_000))

      assert Enum.sort(results) == [:connected, :exists, :exists]
      assert [_] = Repo.all(from i in Integration, where: i.kind == "railway")
    end

    test "a refused KET_RAILWAY_TOKEN is logged without its value and stores nothing", c do
      log = capture_log(fn -> assert {:error, _} = Railway.bootstrap(c.t.revoked) end)
      assert log =~ "KET_RAILWAY_TOKEN was not stored"
      refute log =~ c.t.revoked
      assert Railway.connection() == nil
    end

    test "KET_RAILWAY_TOKEN bootstraps the instance connection once", c do
      assert Railway.bootstrap(c.t.project) == :connected
      assert %Integration{kind: "railway", org_id: org} = Railway.connection()
      assert is_binary(org)
      assert Railway.bootstrap(c.t.account) == :exists

      # an admin removed the connection: the variable is not re-applied on the next boot
      {:ok, _} = Integrations.delete(%{org_id: org}, Railway.connection().id)
      assert Railway.bootstrap(c.t.project) == :declined
      assert Railway.connection() == nil
    end
  end

  describe "kind" do
    test "health: ok, then degraded on a schema drift; test runs the token check", c do
      {:ok, i, _} =
        Integrations.create(
          %{org_id: c.org},
          %{
            kind: "railway",
            name: "rw",
            config: %{
              "token_kind" => "project",
              "project_id" => @project,
              "environment_id" => @environment
            },
            credentials: %{"token" => c.t.project}
          },
          "test"
        )

      assert %Integration{status: :ok} = Integrations.check(i)

      FakeRailway.drift(c.fake, {"Query", "projectToken"})
      :ets.delete(Budget, {:due, {:fingerprint, i.id}})
      assert %Integration{status: :degraded, last_error: err} = Integrations.check(i)
      assert err =~ "Query.projectToken"

      assert {:ok, %{ok: true, details: details}} =
               Integrations.test(%{org_id: c.org}, %{id: i.id}, "test")

      assert details["kind"] == "project"
      assert Kind.capabilities() -- Integrations.capabilities() == []
    end
  end

  describe "public listener" do
    test "binds :: and answers the health paths on Railway only" do
      assert Railway.listen_ip() == {0, 0, 0, 0, 0, 0, 0, 0}
      spec = KetWeb.PathDispatch.child_spec(port: 0, ip: Railway.listen_ip(), roles: [:api])
      assert inspect(spec) =~ "ip: {0, 0, 0, 0, 0, 0, 0, 0}"

      conn = KetWeb.PathDispatch.call(Plug.Test.conn(:get, "/_health/live"), [:api])
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"status" => "live"}

      conn = KetWeb.PathDispatch.call(Plug.Test.conn(:get, "/_health/ready"), [:api])
      assert conn.status in [200, 503]
      assert Map.keys(Jason.decode!(conn.resp_body)) == ["status"]

      Application.put_env(
        :ket,
        Ket.Railway,
        Keyword.put(Application.get_env(:ket, Ket.Railway), :env, nil)
      )

      assert Railway.listen_ip() == :any
      refute Railway.public_health?()
    end

    test "the railway preset trusts X-Real-IP from non-private peers only" do
      boot = Application.get_env(:ket, :boot)
      ingest = Application.get_env(:ket, :ingest)

      on_exit(fn ->
        Application.put_env(:ket, :boot, boot)
        Application.put_env(:ket, :ingest, ingest)
      end)

      Application.put_env(:ket, :boot, Keyword.put(boot, :trusted_proxies, []))
      Application.put_env(:ket, :ingest, Keyword.put(ingest || [], :trusted_proxies, []))

      ranges = CIDR.compile(Presets.railway_ranges())

      assert CIDR.member?(ranges, {8, 8, 8, 8}) and
               CIDR.member?(ranges, {0x2001, 0x4860, 0, 0, 0, 0, 0, 1})

      for ip <- [
            {10, 1, 2, 3},
            {100, 64, 0, 1},
            {127, 0, 0, 1},
            {169, 254, 1, 1},
            {0xFD12, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0, 0, 1}
          ] do
        refute CIDR.member?(ranges, ip), inspect(ip)
      end

      headers = [{"x-real-ip", "203.0.113.9"}]

      assert %{trusted: true, preset: "railway", client: {203, 0, 113, 9}} =
               Proxy.resolve({34, 1, 2, 3}, headers)

      assert %{trusted: false, client: {10, 1, 2, 3}} = Proxy.resolve({10, 1, 2, 3}, headers)

      Application.put_env(
        :ket,
        Ket.Railway,
        Keyword.put(Application.get_env(:ket, Ket.Railway), :env, nil)
      )

      assert %{trusted: false} = Proxy.resolve({34, 1, 2, 3}, headers)

      # a manual `railway` entry off Railway is ignored
      Application.put_env(:ket, :boot, Keyword.put(boot, :trusted_proxies, ["railway"]))
      assert %{trusted: false} = Proxy.resolve({34, 1, 2, 3}, headers)

      # a TCP proxy reaches the container past the HTTP edge: the preset is off
      Application.put_env(:ket, :boot, Keyword.put(boot, :trusted_proxies, []))

      Application.put_env(
        :ket,
        Ket.Railway,
        Keyword.put(Application.get_env(:ket, Ket.Railway), :env, %{
          service_id: "svc",
          tcp_proxy_domain: "shuttle.proxy.rlwy.net"
        })
      )

      assert %{trusted: false, client: {34, 1, 2, 3}} = Proxy.resolve({34, 1, 2, 3}, headers)

      assert %{detail: "the railway proxy preset is off" <> _} =
               Enum.find(
                 Env.boot_adaptations(%{tcp_proxy_domain: "shuttle.proxy.rlwy.net"}, %{}, []),
                 &(&1.key == "trusted_proxies")
               )
    end

    test "preflight lists what stops replicas" do
      checks = fn boot -> Enum.map(Railway.preflight(boot), &{&1.check, &1.level}) end

      assert checks.(
               app_db_url: "postgres://k@db/ket",
               analytics_db: :clickhouse,
               storage_url: "s3://b"
             ) ==
               [{"wal", "warn"}]

      assert {"app_db", "refuse"} in checks.(app_db_url: "file:/var/lib/ket/app.db")
      assert {"analytics_db", "refuse"} in checks.(analytics_db: :duckdb)
      assert {"storage", "refuse"} in checks.(storage_url: "file:///var/lib/ket/objects")
    end
  end
end
