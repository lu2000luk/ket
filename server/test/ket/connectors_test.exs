defmodule Ket.ConnectorsTest do
  # Connector CRUD, environment configs, egress, grants, settings and audit through the Ops (03 §12). The app env
  # and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Connectors, Ops}
  alias Ket.Audit.Entry
  alias Ket.Connectors.{Connector, Driver}
  alias Ket.Scripts.Bridge.AppDb
  alias Ket.Test.{ConnectorsFixture, FakeRedis}

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    redis = FakeRedis.start()
    on_exit(fn -> FakeRedis.stop(redis) end)
    Map.put(c, :redis, redis)
  end

  defp create(c, params \\ %{}),
    do:
      Ops.run(
        "connectors.create",
        c.admin,
        Map.merge(%{project_id: c.project, name: "cache", kind: "redis"}, params)
      )

  defp configure(c, params, env \\ nil),
    do:
      Ops.run(
        "connectors.configure",
        c.admin,
        Map.merge(
          %{
            env_id: env || c.env,
            id: "cache",
            settings: %{"host" => "127.0.0.1", "port" => c.redis.port}
          },
          params
        )
      )

  describe "connectors" do
    test "create, list, get, update and delete", c do
      assert {:ok, %{id: "cnn_" <> _ = id, name: "cache", kind: "redis"}} = create(c)
      assert {:error, %{code: :conflict}} = create(c)
      assert {:error, %{code: :invalid_input}} = create(c, %{name: "Bad Name"})

      assert {:ok, %{connectors: [%{id: ^id}], next: nil}} =
               Ops.run("connectors.list", c.admin, %{project_id: c.project})

      assert {:ok, %{environments: []}} =
               Ops.run("connectors.get", c.admin, %{project_id: c.project, id: id})

      assert {:ok, %{name: "kv", description: "sessions"}} =
               Ops.run("connectors.update", c.admin, %{
                 project_id: c.project,
                 id: "cache",
                 name: "kv",
                 description: "sessions"
               })

      assert {:ok, _} = Ops.run("connectors.get", c.admin, %{project_id: c.project, id: "kv"})
      assert {:ok, _} = Ops.run("connectors.delete", c.admin, %{project_id: c.project, id: id})

      assert {:error, %{code: :not_found}} =
               Ops.run("connectors.get", c.admin, %{project_id: c.project, id: id})

      # the name is free again
      assert {:ok, _} = create(c, %{name: "kv"})
    end

    test "every kind of the schema has a driver" do
      assert Enum.sort(Connectors.driver_kinds()) == Enum.sort(Connector.kinds())
    end

    test "connection URLs of every kind" do
      assert {:ok,
              %{
                "host" => "db",
                "port" => 3307,
                "database" => "app",
                "flavor" => "mariadb",
                "tls" => %{"mode" => "require"}
              }, %{"username" => "u", "password" => "p w"}} =
               Connectors.parse_url(:mysql, "mariadb://u:p%20w@db:3307/app?ssl-mode=REQUIRED")

      assert {:ok,
              %{
                "host" => "m",
                "database" => "app",
                "auth_source" => "admin",
                "tls" => %{"mode" => "verify_full"}
              }, %{}} =
               Connectors.parse_url(:mongodb, "mongodb://m:27017/app?authSource=admin&tls=true")

      assert {:ok,
              %{
                "host" => "ch",
                "port" => 8443,
                "database" => "web",
                "tls" => %{"mode" => "verify_full"}
              }, %{"username" => "r"}} =
               Connectors.parse_url(:clickhouse, "https://r@ch:8443/web")

      assert {:ok, %{"url" => "https://db-org.turso.io"}, %{"auth_token" => "t"}} =
               Connectors.parse_url(:sqlite, "libsql://db-org.turso.io?authToken=t")

      assert {:ok, %{"path" => "/data/app.db"}, %{}} =
               Connectors.parse_url(:sqlite, "file:/data/app.db")

      assert {:ok, %{"path" => "/data/app.db"}, %{}} =
               Connectors.parse_url(:sqlite, "file:///data/app.db")

      assert {:ok, %{"base_url" => "https://api.test/v1"},
              %{"username" => "u", "password" => "p"}} =
               Connectors.parse_url(:http, "https://u:p@api.test/v1?x=1")

      assert {:error, %{code: :invalid_input}} = Connectors.parse_url(:mysql, "postgres://db/app")
      assert {:error, %{code: :invalid_input}} = Connectors.parse_url(:http, "ftp://x")
      assert {:error, %{code: :invalid_input}} = Connectors.parse_url(:sqlite, "file:")
    end

    test "the read-statement check" do
      for s <- [
            "SELECT 1",
            "  -- c\n select 1",
            "/* x */ WITH a AS (SELECT 1) SELECT * FROM a",
            "(SELECT 1)",
            "SELECT ';' ;",
            "WITH a AS (SELECT 'delete from t' AS s) SELECT replace(s, 'x', 'y') FROM a"
          ],
          do: assert(Driver.read_statement?(s), s)

      for s <- [
            "DELETE FROM t",
            "SELECT 1; DROP TABLE t",
            "PRAGMA writable_schema = 1",
            "-- SELECT\nDELETE FROM t",
            "WITH x AS (SELECT 1) DELETE FROM t",
            "with x as (select (1)) update t set a = 1",
            "WITH x AS (SELECT 1) INSERT OR REPLACE INTO t SELECT * FROM x",
            ""
          ],
          do: refute(Driver.read_statement?(s), s)
    end
  end

  describe "environment configs" do
    test "credentials are write-only, kept, fingerprinted and redacted in the audit", c do
      {:ok, _} = create(c)

      assert {:ok, e} =
               configure(c, %{credentials: %{"username" => "app", "password" => "PW-MARKER-91"}})

      assert %{version: 1, username: "app", has_credentials: true, status: "untested"} = e
      assert "sha256:" <> _ = fp = e.fingerprint
      refute inspect(e) =~ "PW-MARKER-91"

      # settings change only: credentials stay
      assert {:ok, e2} = configure(c, %{mode: "read_write", pool_size: 2})
      assert %{version: 2, fingerprint: ^fp, mode: "read_write", pool_size: 2} = e2

      assert {:ok, %{environments: [got]}} =
               Ops.run("connectors.get", c.admin, %{project_id: c.project, id: "cache"})

      refute inspect(got) =~ "PW-MARKER-91"

      rows = Repo.all(from a in Entry, where: a.op == "connectors.configure")
      assert length(rows) == 2
      refute inspect(rows) =~ "PW-MARKER-91"
    end

    test "a connection URL fills settings and credentials", c do
      {:ok, _} = create(c, %{name: "main", kind: "postgres"})

      assert {:ok, e} =
               Ops.run("connectors.configure", c.admin, %{
                 env_id: c.env,
                 id: "main",
                 url: "postgres://reader:p%40ss@127.0.0.1:6543/app?sslmode=require"
               })

      assert e.settings == %{
               "host" => "127.0.0.1",
               "port" => 6543,
               "database" => "app",
               "tls" => %{"mode" => "require"}
             }

      assert e.username == "reader"
      {:ok, cnn} = Connectors.get(%{project_id: c.project}, "main")

      assert Connectors.credentials(Connectors.config(cnn, c.env)) ==
               {:ok,
                %{
                  "username" => "reader",
                  "password" => "p@ss"
                }}

      assert {:error, %{code: :invalid_input}} =
               Ops.run("connectors.configure", c.admin, %{
                 env_id: c.env,
                 id: "main",
                 url: "redis://127.0.0.1"
               })
    end

    test "a new connection URL replaces the stored settings", c do
      {:ok, _} = create(c, %{name: "main", kind: "postgres"})

      {:ok, _} =
        Ops.run("connectors.configure", c.admin, %{
          env_id: c.env,
          id: "main",
          url: "postgres://u:p@127.0.0.1:6543/app?sslmode=require"
        })

      assert {:ok, e} =
               Ops.run("connectors.configure", c.admin, %{
                 env_id: c.env,
                 id: "main",
                 url: "postgres://u2:p2@127.0.0.1/app_staging"
               })

      # the old port, database and TLS are gone
      assert e.settings == %{"host" => "127.0.0.1", "database" => "app_staging"}
      assert e.username == "u2"

      # neither url nor settings keeps the stored settings
      assert {:ok, %{settings: %{"database" => "app_staging"}}} =
               Ops.run("connectors.configure", c.admin, %{env_id: c.env, id: "main", pool_size: 2})
    end

    test "configs are per environment", c do
      {:ok, _} = create(c)
      FakeRedis.put(c.redis, "k", "prod")
      FakeRedis.put(c.redis, "k", "staging", 1)
      {:ok, _} = configure(c, %{})

      {:ok, _} =
        configure(
          c,
          %{settings: %{"host" => "127.0.0.1", "port" => c.redis.port, "database" => 1}},
          c.staging
        )

      q = fn env -> Connectors.query(target(c, env), "cache", "get", %{"args" => ["k"]}) end
      assert {:ok, "prod"} = q.(c.env)
      assert {:ok, "staging"} = q.(c.staging)

      assert {:ok, _} =
               Ops.run("connectors.unconfigure", c.admin, %{env_id: c.staging, id: "cache"})

      assert {:error, %{code: :unavailable, details: %{reason: "not_configured"}}} = q.(c.staging)
    end

    test "egress: loopback and metadata always blocked, private ranges per config", c do
      {:ok, _} = create(c)

      for host <- ["127.0.0.2", "169.254.169.254", "localhost"],
          do:
            assert(
              {:error, %{code: :forbidden, details: %{reason: "egress_blocked"}}} =
                configure(c, %{settings: %{"host" => host}})
            )

      assert {:ok, _} = configure(c, %{settings: %{"host" => "10.1.2.3"}})

      assert {:error, %{code: :forbidden, message: "egress blocked: 10.1.2.3 is a private" <> _}} =
               configure(c, %{settings: %{"host" => "10.1.2.3"}, private_network: false})

      assert {:error, %{code: :invalid_input}} = configure(c, %{settings: %{"port" => 6379}})
      assert {:error, %{code: :invalid_input}} = configure(c, %{pool_size: 11})
    end

    test "a disabled config refuses calls", c do
      {:ok, _} = create(c)
      {:ok, %{status: "disabled"}} = configure(c, %{enabled: false})

      assert {:error, %{code: :unavailable, details: %{reason: "disabled"}}} =
               Connectors.query(target(c), "cache", "get", %{"args" => ["k"]})
    end
  end

  describe "connectors.query" do
    setup c do
      {:ok, _} = create(c)
      {:ok, _} = configure(c, %{mode: "read_write"})
      FakeRedis.put(c.redis, "k", "v")
      :ok
    end

    test "reads, writes with connectors:write, and audits without the payload", c do
      assert {:ok, %{result: "v"}} = run_query(c, c.admin, %{})

      assert {:ok, %{result: "OK"}} =
               run_query(c, c.admin, %{
                 kind_op: "set",
                 payload: %{"args" => ["k", "SECRET-VALUE-7"]},
                 access: "write"
               })

      # set without write access is refused before it is sent
      assert {:error, %{code: :forbidden}} =
               run_query(c, c.admin, %{kind_op: "set", payload: %{"args" => ["k", "x"]}})

      [_, _, _] = rows = Repo.all(from a in Entry, where: a.op == "connectors.query")
      refute inspect(rows) =~ "SECRET-VALUE-7"
      assert Enum.any?(rows, &(&1.changes["outcome"] == [nil, "forbidden"]))
    end

    test "models need the project's opt-in and stay read-only (OD-70)", c do
      mcp = %Actor{kind: :mcp, id: "tok_1", org_id: c.org, on_behalf_of: c.member}

      assert {:error, %{code: :forbidden, details: %{reason: "model_queries_off"}}} =
               run_query(c, mcp, %{})

      # models cannot turn it on themselves
      assert {:error, %{code: :forbidden}} =
               Ops.run("connector_settings.update", mcp, %{
                 project_id: c.project,
                 model_queries: true
               })

      assert {:ok, %{model_queries: true}} =
               Ops.run("connector_settings.update", c.admin, %{
                 project_id: c.project,
                 model_queries: true
               })

      assert {:ok, %{model_queries: true}} =
               Ops.run("connector_settings.get", c.admin, %{project_id: c.project})

      assert {:ok, %{result: "v"}} = run_query(c, mcp, %{})
      assert {:error, %{code: :forbidden}} = run_query(c, mcp, %{access: "write"})

      assert {:error, %{code: :forbidden}} =
               run_query(c, mcp, %{kind_op: "set", payload: %{"args" => ["k", "x"]}})
    end

    test "cache_ttl_ms serves a read from this node's cache", c do
      assert {:ok, %{result: "v"}} = run_query(c, c.admin, %{cache_ttl_ms: 60_000})
      FakeRedis.put(c.redis, "k", "changed")
      assert {:ok, %{result: "v"}} = run_query(c, c.admin, %{cache_ttl_ms: 60_000})
      assert {:ok, %{result: "changed"}} = run_query(c, c.admin, %{})
    end

    test "cache_ttl_ms does not keep results above 256 KiB", c do
      big = String.duplicate("x", 300_000)
      FakeRedis.put(c.redis, "k", big)
      assert {:ok, %{result: ^big}} = run_query(c, c.admin, %{cache_ttl_ms: 60_000})
      FakeRedis.put(c.redis, "k", "small")
      assert {:ok, %{result: "small"}} = run_query(c, c.admin, %{cache_ttl_ms: 60_000})
    end
  end

  describe "appdb.query grants (03 §12.5)" do
    setup c do
      {:ok, _} = create(c)
      {:ok, _} = configure(c, %{})
      FakeRedis.put(c.redis, "k", "v")
      :ok
    end

    test "per-connector and project-wide grants", c do
      get = %{"connector" => "cache", "kind_op" => "get", "payload" => %{"args" => ["k"]}}
      set = %{"connector" => "cache", "kind_op" => "set", "payload" => %{"args" => ["k", "w"]}}

      assert {:error, %{code: :forbidden}} = AppDb.query(call(c, ["kv:write"]), get)
      assert {:error, %{code: :forbidden}} = AppDb.query(call(c, ["appdb:other:read"]), get)
      assert {:ok, "v"} = AppDb.query(call(c, ["appdb:cache:read"]), get)
      assert {:ok, "v"} = AppDb.query(call(c, ["connectors:read"]), get)

      # a write grant on a read_only config reads
      assert {:error, %{code: :forbidden}} = AppDb.query(call(c, ["appdb:cache:write"]), set)
      {:ok, _} = configure(c, %{mode: "read_write"})
      assert {:ok, "OK"} = AppDb.query(call(c, ["appdb:cache:write"]), set)
      assert {:ok, "OK"} = AppDb.query(call(c, ["connectors:admin"]), set)
      assert {:error, %{code: :forbidden}} = AppDb.query(call(c, ["appdb:cache:read"]), set)
    end

    test "the invocation's deadline bounds the call", c do
      get = %{"connector" => "cache", "kind_op" => "get", "payload" => %{"args" => ["k"]}}

      late = %{
        call(c, ["connectors:read"])
        | deadline_mono_ms: System.monotonic_time(:millisecond) - 1
      }

      assert {:error, %{code: :deadline_exceeded}} = AppDb.query(late, get)
      assert {:error, %{code: :invalid_input}} = AppDb.query(late, %{"connector" => "cache"})
    end
  end

  describe "driver helpers" do
    test "json/1 makes results JSON-safe" do
      assert Driver.json(<<255, 0>>) == %{"$base64" => "/wA="}
      assert Driver.json(Decimal.new("1.50")) == "1.50"
      assert Driver.json(~U[2026-01-02 03:04:05Z]) == "2026-01-02T03:04:05Z"
      assert Driver.json(%{a: [{1, :x}]}) == %{"a" => [[1, "x"]]}
    end

    test "tls/1 defaults by address and honours the mode" do
      assert Driver.tls(%{tls: nil, host: "db.lan", ip: {10, 0, 0, 1}}) == false
      verify = Driver.tls(%{tls: nil, host: "db.example.com", ip: {93, 184, 216, 34}})

      assert verify[:verify] == :verify_peer and
               verify[:server_name_indication] == ~c"db.example.com"

      # a ca_pem without a mode verifies, also on a private address
      ca = Driver.tls(%{tls: %{"ca_pem" => "pem"}, host: "db.lan", ip: {10, 0, 0, 1}})
      assert ca[:verify] == :verify_peer

      assert Driver.tls(%{tls: %{"mode" => "require"}, host: "x", ip: {10, 0, 0, 1}}) == [
               verify: :verify_none
             ]

      assert {:error, _} = Driver.validate_tls(%{"mode" => "prefer"})
      assert {:error, _} = Driver.validate_tls(%{"ca_pem" => "not a pem"})
    end
  end

  defp run_query(c, actor, params),
    do:
      Ops.run(
        "connectors.query",
        actor,
        Map.merge(
          %{env_id: c.env, id: "cache", kind_op: "get", payload: %{"args" => ["k"]}},
          params
        )
      )

  defp call(c, caps),
    do: %{
      org_id: c.org,
      project_id: c.project,
      env_id: c.env,
      capabilities: caps,
      deadline_mono_ms: System.monotonic_time(:millisecond) + 5_000
    }

  defp target(c, env \\ nil), do: %{org_id: c.org, project_id: c.project, env_id: env || c.env}
end
