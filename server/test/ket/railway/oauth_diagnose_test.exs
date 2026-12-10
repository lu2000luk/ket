defmodule Ket.Railway.OAuthDiagnoseTest do
  # Sign in with Railway against the fake's OAuth server (#574, 27 §16 idea 12), and the cluster troubleshooter:
  # `ket doctor`'s Railway checks on each failure fixture and railway_cluster.diagnose with Railway's DNS and
  # network flow logs (§16 idea 13). Node-global app env: not async.
  use Ket.RepoCase, async: false

  import Plug.Test

  alias Ket.{Actor, Integrations, Ops, Railway, Tenancy}
  alias Ket.Cluster.Doctor
  alias Ket.Cluster.Railway, as: Strategy
  alias Ket.Railway.{Diagnose, Env, OAuth}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRailway

  @fixtures Path.expand("../../fixtures/railway", __DIR__)
  @pg [app_db_url: "postgres://k@db/ket", analytics_db: :clickhouse, storage_url: "s3://ket"]

  setup do
    saved = Application.get_env(:ket, Ket.Railway)
    saved_boot = Application.get_env(:ket, :boot)
    fake = FakeRailway.start()
    rw = Path.join(@fixtures, "env/new.json") |> File.read!() |> Jason.decode!() |> Env.read()

    Application.put_env(:ket, Ket.Railway,
      env: rw,
      adaptations: [],
      api_url: fake.url,
      allow_hosts: ["127.0.0.1"]
    )

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(saved_boot || [], [public_url: "https://ket.example.com"] ++ @pg)
    )

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
      Application.put_env(:ket, :boot, saved_boot || [])
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    {:ok, org} = Tenancy.create_org(%{slug: "oa-" <> suffix, name: "Acme"})

    ids = %{
      project_id: rw.project_id,
      environment_id: rw.environment_id,
      service_id: rw.service_id,
      workspace_id: "ws-acme"
    }

    %{fake: fake, rw: rw, ids: ids, org: org.id, owner: member(org.id, "owner"), suffix: suffix}
  end

  defp member(org, role) do
    m = Repo.insert!(%Member{email: "#{role}-#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: org}
  end

  defp register(c) do
    FakeRailway.oauth_client(c.fake, "ket-app", "s3cret-app")

    assert {:ok, %{configured: true, client_id: "ket-app"}} =
             Ops.run("railway_oauth.update", c.owner, %{
               "org_id" => c.org,
               "client_id" => "ket-app",
               "client_secret" => "s3cret-app"
             })
  end

  defp start(c, actor \\ nil) do
    assert {:ok, %{url: url, state: state}} =
             Ops.run("railway_oauth.start", actor || c.owner, %{"org_id" => c.org})

    {URI.parse(url), URI.decode_query(URI.parse(url).query), state}
  end

  describe "Sign in with Railway" do
    test "not set up until the app is registered; the secret is never shown or audited", c do
      assert {:ok,
              %{configured: false, redirect_uri: "https://ket.example.com/oauth/railway/callback"}} =
               Ops.run("railway_oauth.get", c.owner, %{"org_id" => c.org})

      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "not_configured"}}} =
               Ops.run("railway_oauth.start", c.owner, %{"org_id" => c.org})

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("railway_oauth.update", c.owner, %{
                 "org_id" => c.org,
                 "client_id" => "ket-app"
               })

      register(c)
      assert {:ok, got} = Ops.run("railway_oauth.get", c.owner, %{"org_id" => c.org})
      refute inspect(got) =~ "s3cret"

      audit = Repo.all(Ket.Audit.Entry) |> Enum.filter(&(&1.op == "railway_oauth.update"))
      assert [_] = audit
      refute inspect(audit) =~ "s3cret"

      # a new scope list keeps the stored secret; client_id null removes the app
      assert {:ok, %{scopes: ["openid", "project:viewer"]}} =
               Ops.run("railway_oauth.update", c.owner, %{
                 "org_id" => c.org,
                 "scopes" => ["openid", "project:viewer"]
               })

      assert {:ok, %{configured: false}} =
               Ops.run("railway_oauth.update", c.owner, %{"org_id" => c.org, "client_id" => nil})
    end

    test "the flow completes against the fake: PKCE, the connection, the refresh token and its renewal",
         c do
      register(c)
      {url, q, state} = start(c)

      assert url.host == "127.0.0.1" and url.path == "/oauth/auth"
      assert q["redirect_uri"] == "https://ket.example.com/oauth/railway/callback"
      assert q["code_challenge_method"] == "S256" and q["prompt"] == "consent"
      assert q["scope"] =~ "offline_access" and q["state"] == state

      FakeRailway.oauth_code(c.fake, "code-1", q["code_challenge"], c.ids)

      # only the admin who started it may finish it
      other = member(c.org, "admin")

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("railway_oauth.complete", other, %{
                 "org_id" => c.org,
                 "state" => state,
                 "code" => "code-1"
               })

      assert {:ok, %{connection: conn, check: %{kind: "account"}}} =
               Ops.run("railway_oauth.complete", c.owner, %{
                 "org_id" => c.org,
                 "state" => state,
                 "code" => "code-1"
               })

      assert conn.project_id == c.rw.project_id

      [req] = FakeRailway.oauth_requests(c.fake)
      assert req["grant_type"] == "authorization_code" and is_binary(req["code_verifier"])

      i = Railway.connection()
      assert i.config["oauth"] == true

      assert_in_delta i.config["token_expires_at"],
                      System.system_time(:millisecond) + 3_600_000,
                      60_000

      {:ok, inst} = Integrations.resolved(i, nil)
      assert "oat-" <> _ = old = inst.credentials["token"]
      assert "ort-" <> _ = inst.credentials["refresh_token"]

      audit = Repo.all(Ket.Audit.Entry) |> Enum.filter(&(&1.op == "railway_oauth.complete"))
      refute inspect(audit) =~ "code-1"
      refute inspect(audit) =~ old

      # the state is taken once
      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("railway_oauth.complete", c.owner, %{
                 "org_id" => c.org,
                 "state" => state,
                 "code" => "code-1"
               })

      # nothing due yet; within 15 minutes of the expiry the job renews it and keeps the rotated refresh token
      assert OAuth.refresh_due() == []
      assert [id] = OAuth.refresh_due(System.system_time(:millisecond) + 3_000_000)
      assert id == i.id
      {:ok, inst2} = Integrations.resolved(Railway.connection(), nil)
      assert inst2.credentials["token"] != old
      assert inst2.credentials["refresh_token"] != inst.credentials["refresh_token"]

      assert {:ok, %{"me" => _}, _} =
               Ket.Railway.Client.run(%{token: inst2.credentials["token"], kind: "account"}, :me)

      # a wrong code is Railway's refusal, not a connection
      {_url, q2, state2} = start(c)
      FakeRailway.oauth_code(c.fake, "code-2", q2["code_challenge"] <> "x", c.ids)

      assert {:error,
              %Ket.Error{
                code: :upstream_error,
                message: "Railway refused the sign-in: invalid_grant"
              }} =
               Ops.run("railway_oauth.complete", c.owner, %{
                 "org_id" => c.org,
                 "state" => state2,
                 "code" => "code-2"
               })
    end

    test "the callback redirects to the dashboard with the outcome", c do
      register(c)

      cb = fn query ->
        conn(:get, "/oauth/railway/callback?" <> URI.encode_query(query))
        |> KetWeb.RailwayOAuth.call()
        |> Plug.Conn.get_resp_header("location")
      end

      assert cb.(%{"error" => "access_denied"}) == ["/?railway_error=access_denied"]
      assert cb.(%{"state" => "nope", "code" => "x"}) == ["/?railway_error=not_found"]
      {_url, _q, state} = start(c)
      assert cb.(%{"state" => state, "code" => "x"}) == ["/?railway_error=unauthenticated"]
    end
  end

  describe "ket doctor on Railway" do
    @env %{
      "RAILWAY_ENVIRONMENT_ID" => "env-1",
      "RAILWAY_SERVICE_ID" => "svc-1",
      "RAILWAY_SERVICE_NAME" => "ket",
      "RAILWAY_PRIVATE_DOMAIN" => "ket.railway.internal",
      "RAILWAY_REPLICA_ID" => "r-1"
    }
    @secret String.duplicate("k", 64)
    @own {64_786, 13_398, 30_874, 0, 0, 0, 0, 7}
    @peer {64_786, 13_398, 30_874, 0, 0, 0, 0, 4}

    defp doctor(env \\ @env, boot \\ [], opts \\ []) do
      boot = Keyword.merge([cluster_strategy: :railway, secret_key_base: @secret] ++ @pg, boot)

      opts =
        Keyword.merge(
          [
            resolve: fn _ -> [@own, @peer] end,
            connect: fn _, _ -> :ok end,
            own_addrs: [@own],
            node_cookie: Strategy.cookie(env, @secret)
          ],
          opts
        )

      Doctor.railway(env, boot, opts) |> Map.new(fn {name, s, d} -> {name, {s, d}} end)
    end

    test "a healthy replica passes every check; off Railway it is one info line" do
      checks = doctor()
      assert Enum.all?(checks, fn {_, {s, _}} -> s == :ok end), inspect(checks)
      assert {_, "service ket in env-1, replica r-1"} = checks["railway"]
      assert [{"railway", :info, "not on Railway"}] = Doctor.railway(%{}, [], [])
    end

    test "each failure fixture is reported" do
      assert {:error, "RAILWAY_PRIVATE_DOMAIN is unset" <> _} =
               doctor(Map.delete(@env, "RAILWAY_PRIVATE_DOMAIN"))["private DNS"]

      assert {:error, "ket.railway.internal does not resolve" <> _} =
               doctor(@env, [], resolve: fn _ -> [] end)["private DNS"]

      refused = fn _, port -> if port == 9100, do: {:error, :econnrefused}, else: :ok end

      assert {:error, "unreachable: fd12:3456:789a::4:9100 econnrefused"} =
               doctor(@env, [], connect: refused)["replica ports"]

      assert {:error, "unreachable: fd12:3456:789a::4:9200 timeout" <> _} =
               doctor(Map.put(@env, "KET_DIST_PORT", "9200"), [],
                 connect: fn _, _ -> {:error, :timeout} end
               )[
                 "replica ports"
               ]

      assert {:error, "this node's cookie differs" <> _} =
               doctor(@env, [], node_cookie: "another")["cluster cookie"]

      assert {:error, "no cookie" <> _} =
               doctor(@env, [secret_key_base: nil], node_cookie: nil)["cluster cookie"]

      assert {:error, "2 replicas run with a local SQLite app DB and DuckDB" <> _} =
               doctor(@env, [app_db_url: "file:/data/ket.db", analytics_db: :duckdb], replicas: 2)[
                 "single-node backends"
               ]

      assert {:warn, "DuckDB: this service must keep one replica"} =
               doctor(@env, [analytics_db: :duckdb], replicas: 1)["single-node backends"]

      assert {:warn, "KET_CLUSTER" <> _} =
               doctor(@env, cluster_strategy: :none, cluster_strategy_note: "KET_CLUSTER=off")[
                 "cluster strategy"
               ]
    end
  end

  describe "railway_cluster.diagnose" do
    setup c do
      token = "rw-project-" <> c.suffix
      FakeRailway.put_token(c.fake, token, Map.put(c.ids, :kind, :project))

      assert {:ok, _} =
               Ops.run("railway.connect", c.owner, %{"org_id" => c.org, "token" => token})

      %{token: token}
    end

    test "unclustered replicas come with Railway's DNS and flow logs", c do
      d = Diagnose.run(nodes: %{})
      assert d.connected and d.api_error == nil
      assert [%{check: "railway", status: "info"}] = d.checks
      assert [r1, r2] = d.replicas
      assert r1.status == "RUNNING" and r1.clustered == false and r1.logs_error == nil

      assert [%{type: "AAAA", rcode: "NOERROR"}, %{type: "A", rcode: "NXDOMAIN", answers: []}] =
               r1.dns_logs

      assert [
               %{
                 dst: "fd12:3456:789a::4:9100",
                 drop_cause: "connection refused",
                 state: "partial"
               },
               _
             ] =
               r2.flow_logs

      ids =
        c.fake
        |> FakeRailway.calls()
        |> Enum.filter(&(&1.op == "KetDnsQueryLogs"))
        |> Enum.map(& &1.vars["deploymentInstanceId"])

      assert Enum.sort(ids) == Enum.sort([r1.id, r2.id])

      # one replica asked for
      d = Diagnose.run(nodes: %{}, replica_id: r2.id)
      assert [%{dns_logs: nil}, %{dns_logs: [_, _]}] = d.replicas
    end

    test "a token that cannot read the logs says so; the Op works without a connection", c do
      FakeRailway.put_token(
        c.fake,
        c.token,
        Map.merge(c.ids, %{kind: :project, deny: ["KetNetworkFlowLogs"]})
      )

      d = Diagnose.run(nodes: %{})
      assert Enum.all?(d.replicas, &(&1.flow_logs == nil and &1.logs_error =~ "networkFlowLogs"))
      assert Enum.all?(d.replicas, &match?([_, _], &1.dns_logs))

      assert {:ok, %{connected: true, replicas: [_, _]}} =
               Ops.run("railway_cluster.diagnose", c.owner, %{"org_id" => c.org})

      Railway.put_setting("railway.connection_id", nil)

      assert {:ok, %{connected: false, replicas: [], api_error: msg}} =
               Ops.run("railway_cluster.diagnose", c.owner, %{"org_id" => c.org})

      assert is_binary(msg)
    end
  end
end
