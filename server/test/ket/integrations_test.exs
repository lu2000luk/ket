defmodule Ket.IntegrationsTest do
  # The integrations framework (12 §2, roadmap #230) through its Ops: a fake kind with every capability passes
  # create, test, health, runs, query, inbound and delete at org, project and env level; scope resolution, env
  # overrides, credential handling, the org-admin rule and a real channel kind against a local HTTP fake. The app
  # env and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Integrations, Ops}
  alias Ket.Ingest.RateLimit
  alias Ket.Integrations.{Integration, Run, Schema}
  alias Ket.Integrations.Jobs.Receive
  alias Ket.Integrations.Jobs.Run, as: RunJob
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.{ConnectorsFixture, FakeIntegrationKind}
  alias Ket.Webhooks.{Dispatch, Verify}
  alias KetWeb.PathDispatch

  defmodule Sink do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      send(:persistent_term.get({__MODULE__, :pid}), {:http, conn.request_path, body})
      send_resp(conn, if(conn.request_path == "/gone", do: 404, else: 204), "")
    end
  end

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    Application.put_env(:ket, Ket.Integrations, kinds: %{"fake" => FakeIntegrationKind})
    :persistent_term.put({FakeIntegrationKind, :pid}, self())
    :persistent_term.put({Sink, :pid}, self())
    :ets.delete_all_objects(RateLimit.table())

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Integrations)
      Application.delete_env(:ket, Ket.Alerts)
      :persistent_term.erase({FakeIntegrationKind, :pid})
      :persistent_term.erase({Sink, :pid})
    end)

    c
  end

  defp org(c, extra \\ %{}), do: Map.merge(%{org_id: c.org}, extra)
  defp prj(c, extra \\ %{}), do: Map.merge(%{org_id: c.org, project_id: c.project}, extra)

  defp env(c, extra \\ %{}),
    do: Map.merge(%{org_id: c.org, project_id: c.project, env_id: c.env}, extra)

  defp fake(scope, name, extra \\ %{}),
    do:
      Map.merge(
        scope,
        Map.merge(
          %{
            kind: "fake",
            name: name,
            config: %{"url" => "https://fake.example.com", "mode" => "ok"},
            credentials: %{"token" => "tok-secret-123"}
          },
          extra
        )
      )

  defp run(c, op, input, actor \\ nil), do: Ops.run(op, actor || c.admin, input)

  describe "catalog" do
    test "kinds lists the built-in channels and the fake kind with schemas and capabilities", c do
      assert {:ok, %{kinds: kinds}} = run(c, "integrations.kinds", org(c))
      keys = Enum.map(kinds, & &1.kind)
      assert Enum.all?(~w(discord slack msteams email webhook pagerduty fake), &(&1 in keys))

      fake = Enum.find(kinds, &(&1.kind == "fake"))
      assert fake.capabilities == Integrations.capabilities()
      assert fake.inbound == "bearer" and fake.syncs and fake.queries
      assert %{"properties" => %{"token" => %{"writeOnly" => true}}} = fake.config_schema

      assert {:ok, %{kinds: [%{kind: "pagerduty"}]}} =
               run(c, "integrations.kinds", org(c, %{capability: "alert_sink", q: "pager"}))
    end
  end

  describe "a fake kind with every capability" do
    for level <- [:org, :project, :environment] do
      test "create, test, health, runs, query and delete at #{level} level", c do
        scope =
          case unquote(level) do
            :org -> org(c)
            :project -> prj(c)
            :environment -> env(c)
          end

        lifecycle(c, scope, unquote(to_string(level)))
      end
    end
  end

  defp lifecycle(c, scope, level) do
    assert {:ok, created} = run(c, "integrations.create", fake(scope, "everything"))

    assert %{
             scope: ^level,
             status: "unknown",
             credential_keys: ["token"],
             provides: provides,
             inbound: %{scheme: "bearer", url: "/i/v1/hooks/whk_" <> _},
             inbound_secret: "whsec_" <> _
           } = created

    assert provides == Integrations.capabilities()
    refute inspect(created) =~ "tok-secret-123"

    # the vault holds the token; the row never does
    row = Repo.get!(Integration, created.id)
    refute row.credentials_enc =~ "tok-secret-123"
    assert {:ok, %{credentials: %{"token" => "tok-secret-123"}}} = Integrations.resolved(row, nil)

    assert {:ok, %{integrations: [%{id: id}], next: nil}} =
             run(c, "integrations.list", scope)

    assert id == created.id

    assert {:ok, %{name: "everything", inbound: %{deliveries: []}}} =
             run(c, "integrations.get", Map.put(scope, :id, "everything"))

    # saved test: a run row; a failing test is still {:ok, ok: false} with the token masked
    assert {:ok, %{ok: true, details: %{"token_length" => 14}, run_id: "isr_" <> _}} =
             run(c, "integrations.test", Map.put(scope, :id, id))

    assert {:ok, %{ok: false, error: error}} =
             run(
               c,
               "integrations.test",
               Map.merge(scope, %{id: id, config: %{"mode" => "fail"}})
             )

    assert error == "refused token ***"

    # unsaved test
    assert {:ok, %{ok: true, run_id: nil}} =
             run(c, "integrations.test", Map.drop(fake(scope, "draft"), [:name]))

    # health: ok, then 3 failures → failing (one org event), then ok → recovered
    assert {:ok, %{status: "ok", failures: 0}} =
             run(c, "integrations.check_now", Map.put(scope, :id, id))

    assert {:ok, _} =
             run(
               c,
               "integrations.update",
               Map.merge(scope, %{id: id, config: %{"mode" => "fail"}})
             )

    for n <- 1..3,
        do:
          assert(
            {:ok, %{failures: ^n}} = run(c, "integrations.check_now", Map.put(scope, :id, id))
          )

    assert {:ok, %{integrations: [%{status: "failing", last_error: "down for ***"}]}} =
             run(c, "integrations.health", scope)

    assert [%{args: %{"type" => "integration.failing", "object" => %{"name" => "everything"}}}] =
             all_enqueued(worker: Dispatch)

    run(c, "integrations.update", Map.merge(scope, %{id: id, config: %{"mode" => "ok"}}))
    assert {:ok, %{status: "ok"}} = run(c, "integrations.check_now", Map.put(scope, :id, id))

    assert Enum.any?(
             all_enqueued(worker: Dispatch),
             &(&1.args["type"] == "integration.recovered")
           )

    # import runs: one at a time, the cursor moves, cancel
    assert {:ok, %{status: "running", kind: "sync", id: run_id}} =
             run(c, "integrations.sync_now", Map.put(scope, :id, id))

    assert {:error, %{code: :conflict}} = run(c, "integrations.sync_now", Map.put(scope, :id, id))
    assert [job] = all_enqueued(worker: RunJob)
    assert :ok = perform_job(RunJob, job.args)
    assert %Run{status: :ok, stats: %{"rows_read" => 3}} = Repo.get!(Run, run_id)
    assert %Integration{cursor: %{"page" => 1}} = Repo.get!(Integration, id)

    assert {:ok, %{status: "running", id: bf}} =
             run(
               c,
               "integrations.backfill",
               Map.merge(scope, %{id: id, from: "2026-09-01T00:00:00Z"})
             )

    assert {:ok, %{status: "cancelled"}} =
             run(c, "integrations.cancel_run", Map.put(scope, :run_id, bf))

    assert {:error, %{code: :conflict}} =
             run(c, "integrations.cancel_run", Map.put(scope, :run_id, bf))

    assert {:ok, %{runs: runs}} = run(c, "integration_runs.list", Map.put(scope, :id, id))

    assert Enum.map(runs, & &1.kind) |> Enum.uniq() |> Enum.sort() ==
             ~w(backfill health sync test)

    assert {:ok, %{runs: [_, _, _, _, _]}} =
             run(c, "integration_runs.list", Map.merge(scope, %{id: id, kind: "health"}))

    assert {:ok, %{result: %{"echo" => %{"q" => "up"}}}} =
             run(c, "integrations.query", Map.merge(scope, %{id: id, query: %{"q" => "up"}}))

    # inbound: the edge verifies the bearer token and hands the body to the kind
    assert receive_inbound(created) == :ok

    assert {:ok, %{inbound: %{deliveries: deliveries}}} =
             run(c, "integrations.get", Map.put(scope, :id, id))

    assert Enum.sort(Enum.map(deliveries, & &1.status)) == ["received", "rejected"]

    assert {:ok, %{secret: rotated}} =
             run(c, "integrations.rotate_inbound_secret", Map.put(scope, :id, id))

    assert rotated != created.inbound_secret

    assert {:ok, _} = run(c, "integrations.delete", Map.put(scope, :id, id))
    assert {:error, %{code: :not_found}} = run(c, "integrations.get", Map.put(scope, :id, id))
    assert post_hook(created.inbound.url, created.inbound_secret).status == 401
    # the name is free again
    assert {:ok, _} = run(c, "integrations.create", fake(scope, "everything"))
  end

  defp receive_inbound(created) do
    conn = post_hook(created.inbound.url, created.inbound_secret)
    assert conn.status == 202
    assert [job] = all_enqueued(worker: Receive)
    assert job.args["int"] == created.id
    assert :ok = perform_job(Receive, job.args)
    assert_received {:received, "everything", ~s({"alert":"fired"})}
    assert post_hook(created.inbound.url, "wrong-token").status == 401
    :ok
  end

  defp post_hook(url, token) do
    [_, path] = String.split(url, "/i/v1/hooks/", parts: 2)

    conn(:post, "/i/v1/hooks/" <> path, ~s({"alert":"fired"}))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp perform_job(worker, args), do: Oban.Testing.perform_job(worker, args, repo: Repo.impl())

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)

  describe "scopes" do
    test "an env resolves the narrowest install; overrides and project disables apply", c do
      {:ok, o} = run(c, "integrations.create", fake(org(c), "alerts"))
      {:ok, p} = run(c, "integrations.create", fake(prj(c), "alerts"))

      # the org sees only its own; the project sees both, the org one overridden by its own
      assert {:ok, %{integrations: [%{id: oid}]}} = run(c, "integrations.list", org(c))
      assert oid == o.id
      assert {:ok, %{integrations: rows}} = run(c, "integrations.list", prj(c))
      assert Enum.find(rows, &(&1.id == o.id)).overridden_by == p.id

      # an env override of the project install changes the config in that env only
      assert {:ok,
              %{
                env_overrides: [
                  %{env_id: env_id, config: %{"url" => "https://staging.example.com"}}
                ]
              }} =
               run(
                 c,
                 "integrations.update",
                 env(c, %{
                   id: "alerts",
                   env_id: c.staging,
                   config: %{"url" => "https://staging.example.com"}
                 })
               )

      assert env_id == c.staging
      staging = %{org_id: c.org, project_id: c.project, env_id: c.staging}

      assert {:ok, %{id: pid, config: %{"url" => "https://staging.example.com"}}} =
               Integrations.resolve(staging, "alerts")

      assert pid == p.id

      assert {:ok, %{config: %{"url" => "https://fake.example.com"}}} =
               Integrations.resolve(env(c), "alerts")

      # an override cannot rename; reset drops it
      assert {:error, %{code: :invalid_input}} =
               run(
                 c,
                 "integrations.update",
                 env(c, %{id: "alerts", env_id: c.staging, name: "x"})
               )

      run(
        c,
        "integrations.update",
        env(c, %{id: "alerts", env_id: c.staging, reset_override: true})
      )

      assert {:ok, %{config: %{"url" => "https://fake.example.com"}}} =
               Integrations.resolve(staging, "alerts")

      # with the project install gone, the env sees the org one; the project disables it for itself
      run(c, "integrations.delete", prj(c, %{id: p.id}))
      assert {:ok, %{id: ^oid}} = Integrations.resolve(env(c), "alerts")

      assert {:error, %{code: :invalid_input}} =
               run(c, "integrations.update", prj(c, %{id: oid, config: %{"mode" => "fail"}}))

      assert {:error, %{code: :forbidden}} = run(c, "integrations.delete", prj(c, %{id: oid}))

      assert {:ok, %{env_overrides: ovs}} =
               run(c, "integrations.update", prj(c, %{id: oid, disabled: true}))

      assert length(ovs) == 2 and Enum.all?(ovs, & &1.disabled)
      assert {:error, %{code: :unavailable}} = Integrations.resolve(env(c), "alerts")
      # still fine for the org itself
      assert {:ok, _} = Integrations.resolve(org(c), "alerts")
    end

    test "org installs need integrations:admin at org scope", c do
      mem = Repo.insert!(%Member{email: "dev@b.c"})
      Repo.insert!(%Membership{org_id: c.org, member_id: mem.id, role: "member"})
      Repo.insert!(%ProjectGrant{project_id: c.project, member_id: mem.id, role: "developer"})
      dev = %Actor{kind: :member, id: mem.id, org_id: c.org}

      assert {:error, %{code: :forbidden}} = run(c, "integrations.create", fake(org(c), "o"), dev)
      assert {:ok, %{scope: "project"}} = run(c, "integrations.create", fake(prj(c), "p"), dev)

      assert {:ok, %{scope: "environment"}} =
               run(c, "integrations.create", fake(env(c), "e"), dev)
    end
  end

  describe "settings" do
    test "the kind's schema decides config and credentials", c do
      bad = fn extra -> run(c, "integrations.create", Map.merge(fake(prj(c), "x"), extra)) end

      assert {:error, %{code: :invalid_input, details: %{errors: errors}}} =
               bad.(%{config: %{"url" => "https://a.example", "token" => "in-plain-config"}})

      assert %{path: "config.token", message: "is a credential; send it in credentials"} in errors
      assert {:error, %{code: :invalid_input}} = bad.(%{credentials: %{}})
      assert {:error, %{code: :invalid_input}} = bad.(%{config: %{"url" => "ftp://x"}})
      assert {:error, %{code: :invalid_input}} = bad.(%{provides: ["nope"]})
      assert {:error, %{code: :invalid_input}} = bad.(%{kind: "nope"})
      assert {:error, %{code: :invalid_input}} = bad.(%{name: "Bad Name"})

      {:ok, _} = run(c, "integrations.create", fake(prj(c), "x"))
      assert {:error, %{code: :conflict}} = run(c, "integrations.create", fake(prj(c), "x"))

      # credentials merge: a new key keeps the old ones, nil removes, absent keeps
      assert {:ok, %{credential_keys: ["token"], config: config}} =
               run(c, "integrations.update", prj(c, %{id: "x", config: %{"mode" => nil}}))

      refute Map.has_key?(config, "mode")

      assert {:error, %{code: :invalid_input}} =
               run(c, "integrations.update", prj(c, %{id: "x", credentials: %{"token" => nil}}))
    end

    test "a secret ref resolves from the env's project secret", c do
      {:ok, _} =
        run(c, "secrets.create", %{
          project_id: c.project,
          name: "FAKE_TOKEN",
          values: %{c.env => "from-the-secret-store"}
        })

      {:ok, i} =
        run(
          c,
          "integrations.create",
          fake(prj(c), "ref", %{
            credentials: %{"token" => "https://ket-secret.invalid/FAKE_TOKEN"}
          })
        )

      assert {:ok, %{credentials: %{"token" => "from-the-secret-store"}}} =
               Integrations.resolve(env(c), "ref")

      # without an environment a project secret cannot be read
      assert {:error, %{code: :unavailable}} = run(c, "integrations.test", prj(c, %{id: i.id}))

      # ...and the health job skips it instead of counting failures toward `failing`
      assert {:ok, %{status: "unknown", last_check_at: %DateTime{}}} =
               run(c, "integrations.check_now", prj(c, %{id: i.id}))

      assert {:ok, %{runs: []}} =
               run(c, "integration_runs.list", prj(c, %{id: i.id, kind: "health"}))
    end

    test "schema validator" do
      s = %{
        "type" => "object",
        "properties" => %{
          "to" => %{
            "type" => "array",
            "items" => %{"type" => "string", "format" => "email"},
            "maxItems" => 2
          },
          "n" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
          "h" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}},
          "k" => %{"type" => "string", "writeOnly" => true, "pattern" => "^sk_"}
        },
        "required" => ["to"]
      }

      assert :ok =
               Schema.validate(s, %{"to" => ["a@b.c"], "n" => 3, "h" => %{"x" => "y"}}, %{
                 "k" => "sk_1"
               })

      assert :ok =
               Schema.validate(s, %{}, %{"k" => "https://ket-secret.invalid/K"}, partial: true)

      assert {:error, errs} =
               Schema.validate(
                 s,
                 %{"to" => ["nope", "a@b.c", "c@d.e"], "n" => 9, "h" => %{"x" => 1}},
                 %{"k" => "pk"}
               )

      paths = Enum.map(errs, & &1.path)

      assert Enum.sort(paths) ==
               Enum.sort(["config.to", "config.to[0]", "config.n", "config.h.x", "credentials.k"])

      assert {:error, [%{path: "to", message: "is required"}]} = Schema.validate(s, %{}, %{})
      assert Schema.secret_keys(s) == ["k"]
    end
  end

  describe "channel kinds" do
    setup do
      bandit = start_supervised!({Bandit, plug: Sink, port: 0, ip: :loopback, startup_log: false})
      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"])
      %{base: "http://127.0.0.1:#{port}"}
    end

    test "a webhook channel sends a signed test and delivers by name; a 404 fails the test", c do
      {:ok, _} =
        run(c, "integrations.create", %{
          org_id: c.org,
          project_id: c.project,
          kind: "webhook",
          name: "hook",
          config: %{"url" => c.base <> "/in"},
          credentials: %{"secret" => "a-signing-secret"}
        })

      assert {:ok, %{ok: true}} = run(c, "integrations.test", prj(c, %{id: "hook"}))
      assert_received {:http, "/in", body}
      assert %{"type" => "integration.test", "integration" => "hook"} = Jason.decode!(body)

      assert :ok = Integrations.deliver(env(c), "hook", %{title: "T", text: "x", dedup_key: "k"})
      assert_received {:http, "/in", _}

      assert {:ok, %{ok: false, error: "HTTP 404"}} =
               run(
                 c,
                 "integrations.test",
                 prj(c, %{id: "hook", config: %{"url" => c.base <> "/gone"}})
               )

      # a notification channel has no cheap health check: only the check time moves
      assert {:ok, %{status: "unknown", last_check_at: %DateTime{}}} =
               run(c, "integrations.check_now", prj(c, %{id: "hook"}))
    end
  end

  describe "verify schemes" do
    defp endpoint(scheme, extra \\ %{}),
      do:
        Map.merge(
          %{
            scheme: scheme,
            secret: "a-shared-secret-123",
            previous_secret: nil,
            previous_expires_at: nil,
            signature_header: nil,
            timestamp_header: nil
          },
          extra
        )

    defp hmac_hex(data),
      do: Base.encode16(:crypto.mac(:hmac, :sha256, "a-shared-secret-123", data), case: :lower)

    test "bearer" do
      e = endpoint(:bearer)

      assert {:ok, nil} =
               Verify.check(e, %{"authorization" => "Bearer a-shared-secret-123"}, "", 0)

      assert {:error, :bad_signature} =
               Verify.check(e, %{"authorization" => "Bearer nope"}, "", 0)

      assert {:error, :missing_signature} = Verify.check(e, %{}, "", 0)
    end

    test "grafana, with and without a timestamp header" do
      body = ~s({"alerts":[]})
      now = 1_800_000_000
      e = endpoint(:grafana)
      h = %{"x-grafana-alerting-signature" => hmac_hex(body)}
      assert {:ok, "sig:" <> _} = Verify.check(e, h, body, now)
      assert {:error, :bad_signature} = Verify.check(e, h, body <> " ", now)

      e = endpoint(:grafana, %{timestamp_header: "x-grafana-alerting-timestamp"})
      ts = Integer.to_string(now)

      h = %{
        "x-grafana-alerting-signature" => hmac_hex(ts <> ":" <> body),
        "x-grafana-alerting-timestamp" => ts
      }

      assert {:ok, _} = Verify.check(e, h, body, now)
      assert {:error, :stale_timestamp} = Verify.check(e, h, body, now + 301)

      assert {:error, :missing_signature} =
               Verify.check(e, Map.delete(h, "x-grafana-alerting-timestamp"), body, now)
    end

    test "cap" do
      body = ~s({"type":"cap.test"})
      now = 1_800_000_000
      sig = hmac_hex("#{now}.#{body}")
      e = endpoint(:cap)

      assert {:ok, "sig:" <> _} =
               Verify.check(e, %{"cap-signature" => "t=#{now},v1=#{sig}"}, body, now)

      assert {:error, :bad_signature} =
               Verify.check(e, %{"cap-signature" => "t=#{now},v1=00"}, body, now)

      assert {:error, :stale_timestamp} =
               Verify.check(e, %{"cap-signature" => "t=#{now},v1=#{sig}"}, body, now + 400)
    end
  end
end
