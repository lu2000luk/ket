defmodule Ket.Webhooks.IncomingTest do
  # Incoming webhooks (03 §6.2, §10.1): endpoint Ops, signature checks, the edge route and the durable job, against
  # a stand-in workerd. Oban, the edge ETS tables, the dispatcher and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Ingest.RateLimit
  alias Ket.Scripts.{Bridge, Dispatch, Runtime}
  alias Ket.Scripts.Jobs.WebhookReceive
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Webhooks.{Incoming, Verify}
  alias KetWeb.PathDispatch
  alias Oban.Job

  defmodule Standin do
    @moduledoc false
    # a workerd stand-in: reports each invoke; version key `scv_fail:…` answers like a handler that threw
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      [key] = get_req_header(conn, "ket-version-key")
      [hook] = get_req_header(conn, "ket-hook")
      [deadline] = get_req_header(conn, "ket-deadline-ms")
      [idem] = get_req_header(conn, "ket-idempotency-key")

      seen = %{
        key: key,
        hook: hook,
        idem: idem,
        deadline_ms: String.to_integer(deadline),
        ctx: Jason.decode!(body)["ctx"]
      }

      send(Application.fetch_env!(:ket, :incoming_test_pid), {:invoked, seen})

      out =
        if String.starts_with?(key, "scv_fail"),
          do: %{error: %{name: "Error", message: "boom"}, effects: [], logs: []},
          else: %{result: nil, effects: [], logs: []}

      send_resp(conn, 200, Jason.encode!(out))
    end
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})
    end

    {:ok, prod} = env.("prod", :production)
    {:ok, dev} = env.("dev", :development)

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    # the dispatcher and the runtime client against the stand-in (as in Ket.Scripts.DispatchTest)
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-whi-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})
    Application.put_env(:ket, :incoming_test_pid, self())

    :ets.delete_all_objects(RateLimit.table())
    ingest = Application.get_env(:ket, :ingest)

    test = self()

    :telemetry.attach_many(
      "incoming-test",
      [[:ket, :webhooks, :incoming, :rejected], [:ket, :scripts, :dead_letter]],
      fn event, _, meta, _ -> send(test, {:telemetry, event, meta}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach("incoming-test")
      Application.delete_env(:ket, :incoming_test_pid)
      Application.put_env(:ket, :ingest, ingest)
    end)

    %{org: org, prj: prj, env: prod.id, other: dev.id, admin: admin}
  end

  # --- helpers ---------------------------------------------------------------------------------------------------

  defp create(c, params, env \\ nil) do
    {:ok, e} =
      Ops.run(
        "incoming_webhooks.create",
        c.admin,
        Map.merge(%{env_id: env || c.env, name: "stripe", scheme: "standard_webhooks"}, params)
      )

    e
  end

  defp handler(script, key),
    do: %{
      script: script,
      script_id: "scr_" <> script,
      priority: 0,
      stable: %{
        deployment_id: "dpl_" <> script,
        version_key: key,
        scv_id: "scv_" <> script,
        capabilities: []
      }
    }

  defp install!(c, env, hooks),
    do:
      :ok =
        Dispatch.install(env, %{version: 1, project_id: c.prj.id, org_id: c.org.id, hooks: hooks})

  defp post(id, body, headers) do
    headers
    |> Enum.reduce(conn(:post, "/i/v1/hooks/#{id}", body), fn {k, v}, conn ->
      put_req_header(conn, k, v)
    end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp drain, do: Oban.drain_queue(queue: :scripts, with_scheduled: true, with_recursion: true)

  defp jobs,
    do: Repo.all(from j in Job, where: j.worker == ^inspect(WebhookReceive), order_by: j.id)

  defp now, do: System.os_time(:second)
  defp mac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bin), do: Base.encode16(bin, case: :lower)

  # signers written from each provider's documentation, not with Ket.Webhooks
  defp std(secret, body, id \\ "msg_1", ts \\ now()) do
    "whsec_" <> b64 = secret
    sig = Base.encode64(mac(Base.decode64!(b64), "#{id}.#{ts}.#{body}"))

    [
      {"webhook-id", id},
      {"webhook-timestamp", "#{ts}"},
      {"webhook-signature", "v1,c2lnbmF0dXJl v1,#{sig}"}
    ]
  end

  defp stripe(secret, body, ts \\ now()),
    do: [{"stripe-signature", "t=#{ts},v1=#{hex(mac(secret, "#{ts}.#{body}"))},v0=00"}]

  defp github(secret, body),
    do: [
      {"x-hub-signature-256", "sha256=" <> hex(mac(secret, body))},
      {"x-github-delivery", "72d3162e-cc78-11e3-81ab-4c9367dc0958"}
    ]

  defp raw(secret, body, header \\ "x-signature"), do: [{header, hex(mac(secret, body))}]

  defp endpoint(scheme, secret, extra \\ %{}),
    do: struct!(%Incoming{id: "whk_t", scheme: scheme, secret: secret}, extra)

  defp check(e, headers, body), do: Verify.check(e, Map.new(headers), body, now())

  @std_secret "whsec_" <> Base.encode64(:binary.copy(<<7>>, 32))
  @other_std "whsec_" <> Base.encode64(:binary.copy(<<8>>, 32))
  @body ~s({"type":"invoice.paid","id":"evt_1"})

  # --- signature vectors -----------------------------------------------------------------------------------------

  describe "Verify.check/4" do
    test "standard_webhooks: valid, wrong secret, tampered, stale, missing headers" do
      e = endpoint(:standard_webhooks, @std_secret)
      assert {:ok, "id:msg_1"} = check(e, std(@std_secret, @body), @body)
      assert {:error, :bad_signature} = check(e, std(@other_std, @body), @body)
      assert {:error, :bad_signature} = check(e, std(@std_secret, @body), @body <> " ")

      assert {:error, :stale_timestamp} =
               check(e, std(@std_secret, @body, "m", now() - 301), @body)

      assert {:error, :stale_timestamp} =
               check(e, std(@std_secret, @body, "m", now() + 301), @body)

      assert {:ok, _} = check(e, std(@std_secret, @body, "m", now() - 299), @body)
      assert {:error, :missing_signature} = check(e, [], @body)

      assert {:error, :missing_signature} =
               check(e, List.keydelete(std(@std_secret, @body), "webhook-id", 0), @body)
    end

    test "stripe: valid, wrong secret, tampered, stale, missing" do
      secret = "whsec_stripe_test_secret"
      e = endpoint(:stripe, secret)
      assert {:ok, "sig:" <> _} = check(e, stripe(secret, @body), @body)
      assert {:error, :bad_signature} = check(e, stripe("whsec_other_secret_x", @body), @body)
      assert {:error, :bad_signature} = check(e, stripe(secret, @body), ~s({"type":"x"}))
      assert {:error, :stale_timestamp} = check(e, stripe(secret, @body, now() - 400), @body)
      assert {:error, :missing_signature} = check(e, [{"stripe-signature", "t=1"}], @body)
      assert {:error, :missing_signature} = check(e, [], @body)
    end

    test "github: valid (delivery id as replay key), wrong secret, tampered, missing" do
      secret = "github-secret-0123456789"
      e = endpoint(:github, secret)
      assert {:ok, "id:72d3162e-" <> _} = check(e, github(secret, @body), @body)
      assert {:error, :bad_signature} = check(e, github("other-secret-0123456789", @body), @body)
      assert {:error, :bad_signature} = check(e, github(secret, @body), @body <> "x")
      assert {:error, :missing_signature} = check(e, [{"x-hub-signature-256", "sha256="}], @body)
    end

    test "hmac: hex or sha256=hex in the configured header" do
      secret = "hmac-secret-0123456789"
      e = endpoint(:hmac, secret)
      assert {:ok, "sig:" <> _} = check(e, raw(secret, @body), @body)
      assert {:ok, _} = check(e, [{"x-signature", "sha256=" <> hex(mac(secret, @body))}], @body)
      assert {:error, :bad_signature} = check(e, raw("wrong-secret-0123456789", @body), @body)
      assert {:error, :bad_signature} = check(e, raw(secret, @body), "{}")

      custom = endpoint(:hmac, secret, %{signature_header: "x-acme-signature"})
      assert {:ok, _} = check(custom, raw(secret, @body, "x-acme-signature"), @body)
      assert {:error, :missing_signature} = check(custom, raw(secret, @body), @body)
    end

    test "rotated secrets: the previous one is accepted until it expires" do
      later = DateTime.add(DateTime.utc_now(), 3600)
      earlier = DateTime.add(DateTime.utc_now(), -1)

      e =
        endpoint(:standard_webhooks, @other_std, %{
          previous_secret: @std_secret,
          previous_expires_at: later
        })

      assert {:ok, _} = check(e, std(@other_std, @body), @body)
      assert {:ok, _} = check(e, std(@std_secret, @body), @body)

      expired = %{e | previous_expires_at: earlier}
      assert {:error, :bad_signature} = check(expired, std(@std_secret, @body), @body)

      secret = "github-secret-0123456789"

      gh =
        endpoint(:github, "github-secret-new-0123456", %{
          previous_secret: secret,
          previous_expires_at: later
        })

      assert {:ok, _} = check(gh, github(secret, @body), @body)
    end

    test "none accepts anything, without a replay key" do
      assert {:ok, nil} = check(endpoint(:none, nil), [], "anything")
    end
  end

  # --- Ops -------------------------------------------------------------------------------------------------------

  describe "incoming_webhooks.* Ops" do
    test "create returns the url and the secret once; list and get never return it", c do
      e = create(c, %{description: "billing"})
      assert "whsec_" <> _ = e.secret
      assert e.url == "/i/v1/hooks/" <> e.id
      assert %{name: "stripe", scheme: :standard_webhooks, enabled: true, env_id: env} = e
      assert env == c.env

      assert {:ok, got} = Ops.run("incoming_webhooks.get", c.admin, %{env_id: c.env, id: e.id})
      refute Map.has_key?(got, :secret)
      assert got.url == e.url

      assert {:ok, %{endpoints: [listed]}} =
               Ops.run("incoming_webhooks.list", c.admin, %{env_id: c.env})

      refute Map.has_key?(listed, :secret)
      refute inspect(Repo.get!(Incoming, e.id)) =~ e.secret
    end

    test "per-scheme secrets: stripe needs one, none takes none, generated otherwise", c do
      assert {:error, %{code: :invalid_input}} =
               Ops.run("incoming_webhooks.create", c.admin, %{
                 env_id: c.env,
                 name: "s",
                 scheme: "stripe"
               })

      assert %{secret: "whsec_given_stripe_secret"} =
               create(c, %{name: "s", scheme: "stripe", secret: "whsec_given_stripe_secret"})

      none = create(c, %{name: "n", scheme: "none"})
      refute Map.has_key?(none, :secret)

      assert {:error, %{code: :invalid_input}} =
               Ops.run("incoming_webhooks.create", c.admin, %{
                 env_id: c.env,
                 name: "n2",
                 scheme: "none",
                 secret: "0123456789abcdef"
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("incoming_webhooks.create", c.admin, %{
                 env_id: c.env,
                 name: "w",
                 secret: "whsec_short",
                 scheme: "standard_webhooks"
               })

      assert %{secret: "whsec_" <> _} = create(c, %{name: "g", scheme: "github"})
    end

    test "names are unique per environment; environments are isolated", c do
      e = create(c, %{})

      assert {:error, %{code: :conflict}} =
               Ops.run("incoming_webhooks.create", c.admin, %{
                 env_id: c.env,
                 name: "stripe",
                 scheme: "github"
               })

      # the same name in another environment is another endpoint, and ids do not cross
      other = create(c, %{}, c.other)
      assert other.env_id == c.other

      assert {:error, %{code: :not_found}} =
               Ops.run("incoming_webhooks.get", c.admin, %{env_id: c.other, id: e.id})

      assert {:error, %{code: :not_found}} =
               Ops.run("incoming_webhooks.delete", c.admin, %{env_id: c.other, id: e.id})

      # deleting frees the name
      {:ok, _} = Ops.run("incoming_webhooks.delete", c.admin, %{env_id: c.env, id: e.id})
      assert %{name: "stripe"} = create(c, %{})
    end

    test "agents never create one or pass a secret; a viewer cannot write", c do
      agent = %Actor{kind: :agent, id: "agr_1", org_id: c.org.id, on_behalf_of: c.admin.id}

      assert {:error, %{code: :forbidden}} =
               Ops.run("incoming_webhooks.create", agent, %{
                 env_id: c.env,
                 name: "x",
                 scheme: "github"
               })

      e = create(c, %{})

      assert {:error, %{code: :input_required}} =
               Ops.run("incoming_webhooks.update", agent, %{
                 env_id: c.env,
                 id: e.id,
                 secret: @other_std
               })

      viewer = Repo.insert!(%Member{email: "v@b.c"})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: viewer.id, role: "viewer"})
      viewer = %Actor{kind: :member, id: viewer.id, org_id: c.org.id}

      assert {:error, %{code: :forbidden}} =
               Ops.run("incoming_webhooks.update", viewer, %{
                 env_id: c.env,
                 id: e.id,
                 enabled: false
               })

      assert {:ok, _} = Ops.run("incoming_webhooks.list", viewer, %{env_id: c.env})
    end

    test "rotation keeps the old secret for 24 h; secrets never reach the audit log", c do
      e = create(c, %{secret: @std_secret})

      {:ok, rotated} =
        Ops.run("incoming_webhooks.update", c.admin, %{
          env_id: c.env,
          id: e.id,
          secret: @other_std
        })

      refute Map.has_key?(rotated, :secret)

      assert DateTime.diff(rotated.previous_secret_valid_until, DateTime.utc_now(), :hour) in 23..24

      assert %{status: 202} = post(e.id, @body, std(@std_secret, @body, "m1"))
      assert %{status: 202} = post(e.id, @body, std(@other_std, @body, "m2"))

      assert %{status: 401} =
               post(
                 e.id,
                 @body,
                 std("whsec_" <> Base.encode64(:binary.copy(<<9>>, 32)), @body, "m3")
               )

      audit = Repo.all(from a in Entry, where: a.resource_id == ^e.id, order_by: a.inserted_at)
      assert Enum.map(audit, & &1.op) == ["incoming_webhooks.create", "incoming_webhooks.update"]
      assert List.last(audit).changes == %{"secret_rotated" => [false, true]}
      refute inspect(audit) =~ String.slice(@std_secret, 6, 20)
      refute inspect(audit) =~ String.slice(@other_std, 6, 20)
    end
  end

  # --- the edge route --------------------------------------------------------------------------------------------

  describe "POST /i/v1/hooks/:id" do
    test "a verified request is persisted as one job, then 202", c do
      e = create(c, %{})

      log =
        capture_log(fn ->
          conn = post(e.id, @body, std(e.secret, @body) ++ [{"content-type", "application/json"}])
          assert conn.status == 202
          assert Jason.decode!(conn.resp_body) == %{"status" => "accepted"}
        end)

      assert [%Job{state: "available", queue: "scripts", max_attempts: 5, args: args}] = jobs()

      assert %{
               "whk" => whk,
               "env" => env,
               "name" => "stripe",
               "verified" => "hmac",
               "headers" => %{"webhook-id" => "msg_1", "content-type" => "application/json"},
               "body_b64" => b64,
               "received_at" => at
             } = args

      assert {whk, env, Base.decode64!(b64)} == {e.id, c.env, @body}
      assert abs(at - System.os_time(:millisecond)) < 60_000
      refute log =~ "invoice.paid"
    end

    test "unknown, malformed, disabled and deleted endpoints and bad signatures are the same 401",
         c do
      e = create(c, %{})
      other = create(c, %{name: "other"})
      headers = std(e.secret, @body)

      bad = [
        post(Ket.ID.generate("whk"), @body, headers),
        post("nope", @body, headers),
        post(e.id, @body <> "x", headers),
        post(e.id, @body, std(other.secret, @body))
      ]

      {:ok, _} =
        Ops.run("incoming_webhooks.update", c.admin, %{env_id: c.env, id: e.id, enabled: false})

      bad = bad ++ [post(e.id, @body, headers)]
      {:ok, _} = Ops.run("incoming_webhooks.delete", c.admin, %{env_id: c.env, id: other.id})
      bad = bad ++ [post(other.id, @body, std(other.secret, @body))]

      assert Enum.map(bad, & &1.status) == List.duplicate(401, 6)
      assert bad |> Enum.map(& &1.resp_body) |> Enum.uniq() |> length() == 1
      assert jobs() == []

      assert_received {:telemetry, [:ket, :webhooks, :incoming, :rejected],
                       %{reason: :unknown_endpoint}}

      assert_received {:telemetry, _, %{reason: :bad_signature, endpoint_id: id}}
      assert id == e.id
    end

    test "a replayed or redelivered request runs once; scheme none does not dedupe", c do
      e = create(c, %{})
      headers = std(e.secret, @body)
      assert %{status: 202} = post(e.id, @body, headers)
      assert %{status: 202} = post(e.id, @body, headers)
      assert [_] = jobs()

      # a new message id is a new delivery
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body, "msg_2"))
      assert [_, _] = jobs()

      gh = create(c, %{name: "gh", scheme: "github"})
      assert %{status: 202} = post(gh.id, @body, github(gh.secret, @body))
      assert %{status: 202} = post(gh.id, @body, github(gh.secret, @body))
      assert length(jobs()) == 3

      none = create(c, %{name: "open", scheme: "none"})
      assert %{status: 202} = post(none.id, @body, [])
      assert %{status: 202} = post(none.id, @body, [])
      assert length(jobs()) == 5
    end

    test "bodies: over 1 MiB 413 unread, over 48 KiB 413 after verification, non-UTF-8 400", c do
      e = create(c, %{})
      huge = String.duplicate("x", 1_048_577)
      assert %{status: 413} = post(e.id, huge, std(e.secret, huge))

      # a declared length over the cap is refused before the endpoint is looked up
      assert %{status: 413} =
               post(Ket.ID.generate("whk"), "", [{"content-length", "2000000"}])

      big = String.duplicate("y", 49_153)
      assert %{status: 413} = post(e.id, big, std(e.secret, big))
      assert %{status: 401} = post(e.id, big, std(@other_std, big))

      binary = <<0xFF, 0xFE, 0>>
      assert %{status: 400} = post(e.id, binary, std(e.secret, binary, "b"))
      assert jobs() == []

      at_limit = String.duplicate("z", 49_152)
      assert %{status: 202} = post(e.id, at_limit, std(e.secret, at_limit, "ok"))
    end

    test "the per-endpoint rate limit answers 429 with Retry-After", c do
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest, []), :rates, %{webhook: {1, 1}})
      )

      e = create(c, %{})
      other = create(c, %{name: "other"})
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body, "a"))
      limited = post(e.id, @body, std(e.secret, @body, "b"))
      assert limited.status == 429
      assert get_resp_header(limited, "retry-after") == ["1"]
      # another endpoint has its own bucket
      assert %{status: 202} = post(other.id, @body, std(other.secret, @body, "c"))
    end
  end

  # --- the job ---------------------------------------------------------------------------------------------------

  describe "the webhooks.receive job" do
    test "runs the env's handlers (plain and .background alias) with the webhook ctx", c do
      e = create(c, %{})

      install!(c, c.env, %{
        "webhooks.receive:stripe" => [handler("a", "scv_ok:a")],
        "webhooks.receive.background:stripe" => [handler("b", "scv_ok:b")],
        "webhooks.receive:other" => [handler("c", "scv_ok:c")]
      })

      # the same name in another environment is not run
      install!(c, c.other, %{"webhooks.receive:stripe" => [handler("d", "scv_ok:d")]})

      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))
      [%Job{id: job_id}] = jobs()
      assert %{success: 1} = drain()

      seen =
        for _ <- 1..2 do
          assert_receive {:invoked, s}
          s
        end

      refute_receive {:invoked, _}, 50

      assert seen |> Enum.map(& &1.hook) |> Enum.sort() == [
               "webhooks.receive.background:stripe",
               "webhooks.receive:stripe"
             ]

      for s <- seen do
        assert %{
                 "webhook" => %{
                   "id" => whk,
                   "name" => "stripe",
                   "verified" => "hmac",
                   "body" => @body,
                   "headers" => %{"webhook-id" => "msg_1"},
                   "receivedAt" => at
                 },
                 "invocation" => %{"attempt" => 1}
               } = s.ctx

        assert whk == e.id and is_integer(at)
        # the durable default timeout, and an idempotency key from the job id
        assert s.deadline_ms <= 30_000 and s.deadline_ms > 25_000
        dpl = "dpl_" <> String.slice(s.key, 7, 1)
        assert s.idem == Runtime.idempotency_key(s.hook, "job:#{job_id}", dpl)
      end
    end

    test "a failing handler is retried with the same idempotency key, then dead-lettered", c do
      e = create(c, %{})
      install!(c, c.env, %{"webhooks.receive:stripe" => [handler("f", "scv_fail:f")]})
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))

      log = capture_log(fn -> drain() end)

      attempts =
        for _ <- 1..5 do
          assert_receive {:invoked, s}
          {s.idem, s.ctx["invocation"]["attempt"]}
        end

      refute_receive {:invoked, _}, 50
      assert attempts |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 1
      assert Enum.map(attempts, &elem(&1, 1)) == [1, 2, 3, 4, 5]

      assert [%Job{state: "discarded", attempt: 5, errors: errors}] = jobs()
      assert length(errors) == 5

      assert_received {:telemetry, [:ket, :scripts, :dead_letter],
                       %{hook: "webhooks.receive:stripe"}}

      refute_received {:telemetry, [:ket, :scripts, :dead_letter], _}

      for secret_or_body <- [e.secret, "invoice.paid"] do
        refute log =~ secret_or_body
        refute inspect(errors) =~ secret_or_body
      end

      assert for(
               n <- 1..4,
               do: WebhookReceive.backoff(%Job{attempt: n}) - trunc(:math.pow(2, n) * 5)
             )
             |> Enum.all?(&(&1 in 1..5))
    end

    test "no handlers: the job completes; a node without the dispatcher retries", c do
      e = create(c, %{})
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))
      assert %{success: 1} = drain()
      refute_received {:invoked, _}

      stop_supervised!(Dispatch)

      assert {:error, %{code: :unavailable}} =
               Dispatch.run_job(c.env, "webhooks.receive:stripe", fn -> %{} end, trigger_id: "t")
    end
  end
end
