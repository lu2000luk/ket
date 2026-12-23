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

    test "github: valid (signature as replay key, never the unsigned delivery id), wrong secret, tampered" do
      secret = "github-secret-0123456789"
      e = endpoint(:github, secret)
      sig = hex(mac(secret, @body))
      assert {:ok, "sig:" <> ^sig} = check(e, github(secret, @body), @body)
      # a replay with a fresh x-github-delivery keeps the same key
      replayed =
        List.keyreplace(
          github(secret, @body),
          "x-github-delivery",
          0,
          {"x-github-delivery", "new"}
        )

      assert {:ok, "sig:" <> ^sig} = check(e, replayed, @body)
      assert {:error, :bad_signature} = check(e, github("other-secret-0123456789", @body), @body)
      assert {:error, :bad_signature} = check(e, github(secret, @body), @body <> "x")
      assert {:error, :missing_signature} = check(e, [{"x-hub-signature-256", "sha256="}], @body)
    end

    test "hmac: hex or sha256=hex in the configured header" do
      secret = "hmac-secret-0123456789"
      e = endpoint(:hmac, secret)
      # no nonce in the scheme, so no replay key: an equal body sent twice is two requests
      assert {:ok, nil} = check(e, raw(secret, @body), @body)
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

    test "docusign: any of the numbered headers, one per key of the account" do
      secret = "docusign-hmac-key-1"
      e = endpoint(:docusign, secret)
      sig = Base.encode64(mac(secret, @body))
      old = Base.encode64(mac("another-hmac-key-01", @body))
      two = [{"x-docusign-signature-1", old}, {"x-docusign-signature-2", sig}]
      assert {:ok, "sig:" <> _} = check(e, two, @body)
      assert {:error, :bad_signature} = check(e, two, @body <> " ")
      assert {:error, :bad_signature} = check(e, [hd(two)], @body)
      assert {:error, :missing_signature} = check(e, [], @body)
    end

    test "dropbox_sign: the event hash inside the form" do
      secret = "dropbox-sign-api-key"
      e = endpoint(:dropbox_sign, secret)

      form = fn key, type ->
        hash = hex(mac(key, "1797000000signature_request_signed"))
        event = %{event_time: "1797000000", event_type: type, event_hash: hash}
        json = Jason.encode!(%{event: event})

        "--b1\r\nContent-Disposition: form-data; name=\"json\"\r\n\r\n#{json}\r\n--b1--\r\n"
      end

      type = [{"content-type", "multipart/form-data; boundary=b1"}]
      good = form.(secret, "signature_request_signed")
      assert {:ok, "sig:" <> _} = check(e, type, good)
      other = form.("other-dropbox-api-key", "signature_request_signed")
      assert {:error, :bad_signature} = check(e, type, other)

      assert {:error, :bad_signature} =
               check(e, type, form.(secret, "signature_request_all_signed"))

      # read before the signature is known to be good
      odd = String.replace(good, ~s("event_time":"1797000000"), ~s("event_time":{}))
      assert odd != good
      assert {:error, :missing_signature} = check(e, type, odd)

      assert {:error, :missing_signature} = check(e, type, "--b1--")
      assert {:error, :missing_signature} = check(e, [], good)
    end

    test "documenso: the secret as a header" do
      secret = "documenso-secret-0123"
      e = endpoint(:documenso, secret)
      assert {:ok, nil} = check(e, [{"x-documenso-secret", secret}], @body)
      wrong = [{"x-documenso-secret", secret <> "x"}]
      assert {:error, :bad_signature} = check(e, wrong, @body)
      assert {:error, :missing_signature} = check(e, [], @body)
    end

    test "opensign: over the body or what JSON.stringify makes of it" do
      secret = "opensign-webhook-key"
      e = endpoint(:opensign, secret)
      sig = raw(secret, @body, "x-webhook-signature")
      assert {:ok, "sig:" <> _} = check(e, sig, @body)
      assert {:ok, _} = check(e, sig, String.replace(@body, ":", ": "))
      assert {:error, :bad_signature} = check(e, sig, ~s({"type":"x"}))
      assert {:error, :missing_signature} = check(e, [], @body)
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

    test "agents create one without seeing its secret and never pass one; a viewer cannot write",
         c do
      agent = %Actor{kind: :agent, id: "agr_1", org_id: c.org.id, on_behalf_of: c.admin.id}

      # (development: an agent's production writes wait for a human approval, 07 §4.7)
      assert {:ok, made} =
               Ops.run("incoming_webhooks.create", agent, %{
                 env_id: c.other,
                 name: "x",
                 scheme: "github"
               })

      refute Map.has_key?(made, :secret)
      assert Repo.get!(Incoming, made.id).secret != nil

      assert {:error, %{code: :input_required}} =
               Ops.run("incoming_webhooks.create", agent, %{
                 env_id: c.other,
                 name: "y",
                 scheme: "github",
                 secret: String.duplicate("s", 20)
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
               "verified" => "standard_webhooks",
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
      # the same body but for its own request id
      bodies = Enum.map(bad, &(&1.resp_body |> Jason.decode!() |> Map.delete("request_id")))
      assert bodies |> Enum.uniq() |> length() == 1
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
                   "verified" => "standard_webhooks",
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

    test "no handlers: the job completes; without any scripts node it retries", c do
      e = create(c, %{})
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))
      assert %{success: 1} = drain()
      refute_received {:invoked, _}

      install!(c, c.env, %{"webhooks.receive:stripe" => [handler("a", "scv_ok:a")]})
      stop_supervised!(Dispatch)

      assert {:error, %{code: :unavailable}} =
               Dispatch.run_job(c.env, "webhooks.receive:stripe", fn -> %{} end, trigger_id: "t")
    end

    test "an endpoint's handlers list runs only those scripts", c do
      e = create(c, %{handlers: ["a"]})

      install!(c, c.env, %{
        "webhooks.receive:stripe" => [handler("a", "scv_ok:a"), handler("b", "scv_ok:b")]
      })

      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))
      assert [%Job{args: %{"handlers" => ["a"]}}] = jobs()
      assert %{success: 1} = drain()
      assert_receive {:invoked, %{key: "scv_ok:a"}}
      refute_receive {:invoked, _}, 50
    end
  end

  # --- presets, sources, delivery log, replay -------------------------------------------------------------------

  describe "verification presets (vectors computed from each provider's documented algorithm)" do
    @secret "s3cr3t-signing-key-0123456789"

    test "gitlab: the token header, compared as is; the event uuid dedupes" do
      e = endpoint(:gitlab, @secret)
      h = [{"x-gitlab-token", @secret}, {"x-gitlab-event-uuid", "u-1"}]
      assert {:ok, "id:u-1"} = check(e, h, @body)
      assert {:ok, "id:k-1"} = check(e, [{"idempotency-key", "k-1"} | h], @body)
      assert {:ok, nil} = check(e, [{"x-gitlab-token", @secret}], @body)
      assert {:error, :bad_signature} = check(e, [{"x-gitlab-token", "nope"}], @body)
      assert {:error, :missing_signature} = check(e, [], @body)
    end

    test "gitea and forgejo: hex HMAC-SHA256 of the body" do
      e = endpoint(:gitea, @secret)
      sig = hex(mac(@secret, @body))

      assert {:ok, "sig:" <> ^sig} =
               check(e, [{"x-gitea-signature", sig}, {"x-gitea-delivery", "d-1"}], @body)

      assert {:ok, "sig:" <> ^sig} = check(e, [{"x-forgejo-signature", sig}], @body)
      assert {:error, :bad_signature} = check(e, [{"x-gitea-signature", sig}], @body <> " ")
    end

    test "slack: v0=hex(HMAC-SHA256(secret, v0:ts:body)) within 5 minutes" do
      e = endpoint(:slack, @secret)
      body = "token=xyz&team_id=T1&command=%2Fweather"
      ts = now()
      sig = "v0=" <> hex(mac(@secret, "v0:#{ts}:#{body}"))
      h = [{"x-slack-signature", sig}, {"x-slack-request-timestamp", "#{ts}"}]
      assert {:ok, "sig:" <> _} = check(e, h, body)
      assert {:error, :bad_signature} = check(e, h, body <> "&x=1")

      old = ts - 301

      stale = [
        {"x-slack-signature", "v0=" <> hex(mac(@secret, "v0:#{old}:#{body}"))},
        {"x-slack-request-timestamp", "#{old}"}
      ]

      assert {:error, :stale_timestamp} = check(e, stale, body)
      assert {:error, :missing_signature} = check(e, [{"x-slack-signature", sig}], body)
    end

    test "shopify: base64 HMAC-SHA256 of the body; the signature dedupes, not the webhook id" do
      e = endpoint(:shopify, @secret)
      sig = Base.encode64(mac(@secret, @body))
      h = [{"x-shopify-hmac-sha256", sig}, {"x-shopify-webhook-id", "w-1"}]
      assert {:ok, "sig:" <> ^sig} = check(e, h, @body)

      assert {:error, :bad_signature} =
               check(e, [{"x-shopify-hmac-sha256", hex(mac(@secret, @body))}], @body)
    end

    test "twilio: base64 HMAC-SHA1 of the URL and the sorted form parameters" do
      e = endpoint(:twilio, "12345")
      url = "https://mycompany.com/myapp.php?foo=1&bar=2"
      body = "To=%2B18005551212&From=%2B14158675309&CallSid=CA1234567890ABCDE&Digits=1234"

      data =
        url <>
          "CallSidCA1234567890ABCDE" <> "Digits1234" <> "From+14158675309" <> "To+18005551212"

      sig = Base.encode64(:crypto.mac(:hmac, :sha, "12345", data))
      h = %{"x-twilio-signature" => sig, "content-type" => "application/x-www-form-urlencoded"}
      assert {:ok, "sig:" <> _} = Verify.check(e, h, body, now(), url: url)
      assert {:error, :bad_signature} = Verify.check(e, h, body, now(), url: url <> "&x=1")
      assert {:error, :missing_signature} = Verify.check(e, h, body, now(), [])
      assert {:error, :bad_signature} = Verify.check(e, h, "a=%zz", now(), url: url)

      # a JSON body signs the URL alone
      json_sig = Base.encode64(:crypto.mac(:hmac, :sha, "12345", url))
      h = %{"x-twilio-signature" => json_sig, "content-type" => "application/json"}
      assert {:ok, _} = Verify.check(e, h, @body, now(), url: url)
    end

    test "jwt: HS256/HS512 bearer tokens, exp and nbf, jti as replay key; alg none is refused" do
      e = endpoint(:jwt, @secret)

      jwt = fn header, claims, key ->
        enc = &Base.url_encode64(Jason.encode!(&1), padding: false)
        input = enc.(header) <> "." <> enc.(claims)
        alg = %{"HS256" => :sha256, "HS512" => :sha512}[header["alg"]] || :sha256
        input <> "." <> Base.url_encode64(:crypto.mac(:hmac, alg, key, input), padding: false)
      end

      bearer = &[{"authorization", "Bearer " <> &1}]

      ok =
        jwt.(%{"alg" => "HS256", "typ" => "JWT"}, %{"jti" => "j1", "exp" => now() + 60}, @secret)

      assert {:ok, "id:j1:" <> k1} = check(e, bearer.(ok), @body)
      # one reused token over different bodies: distinct replay keys; the same body: the same key
      assert {:ok, "id:j1:" <> k2} = check(e, bearer.(ok), "{}")
      assert k1 != k2
      assert {:ok, "id:j1:" <> ^k1} = check(e, bearer.(ok), @body)

      assert {:ok, "sig:" <> _} =
               check(e, bearer.(jwt.(%{"alg" => "HS512"}, %{}, @secret)), @body)

      assert {:error, :bad_signature} =
               check(e, bearer.(jwt.(%{"alg" => "HS256"}, %{}, "other")), @body)

      expired = jwt.(%{"alg" => "HS256"}, %{"exp" => now() - 120}, @secret)
      assert {:error, :stale_timestamp} = check(e, bearer.(expired), @body)
      early = jwt.(%{"alg" => "HS256"}, %{"nbf" => now() + 120}, @secret)
      assert {:error, :stale_timestamp} = check(e, bearer.(early), @body)

      [h, p, _] = String.split(ok, ".")
      none = Base.url_encode64(~s({"alg":"none"}), padding: false) <> "." <> p <> "."
      assert {:error, :missing_signature} = check(e, bearer.(none), @body)
      assert {:error, :missing_signature} = check(e, bearer.(h <> "." <> p), @body)
    end

    test "basic: user:password" do
      e = endpoint(:basic, "hook:pa55")

      assert {:ok, nil} =
               check(e, [{"authorization", "Basic " <> Base.encode64("hook:pa55")}], @body)

      assert {:error, :bad_signature} =
               check(e, [{"authorization", "Basic " <> Base.encode64("hook:x")}], @body)

      assert {:error, :missing_signature} = check(e, [{"authorization", "Bearer x"}], @body)
    end

    test "source CIDRs: IPv4 and IPv6 prefixes and plain addresses" do
      cidrs = ["192.0.2.0/24", "2001:db8::/32", "198.51.100.7"]
      assert Verify.source_allowed?(cidrs, "192.0.2.200")
      assert Verify.source_allowed?(cidrs, "2001:db8:1::5")
      assert Verify.source_allowed?(cidrs, "198.51.100.7")
      refute Verify.source_allowed?(cidrs, "198.51.100.8")
      refute Verify.source_allowed?(cidrs, "192.0.3.1")
      refute Verify.source_allowed?(cidrs, "not an ip")
      assert Verify.source_allowed?(nil, "203.0.113.1")
      assert Verify.cidr?("10.0.0.0/8") and Verify.cidr?("::1")
      refute Verify.cidr?("10.0.0.0/33") or Verify.cidr?("x/8") or Verify.cidr?(7)
    end
  end

  describe "edge: sources, unknown ids, delivery log and replay" do
    test "new schemes need the provider's secret or generate one; basic needs user:password", c do
      for scheme <- ~w(slack shopify twilio) do
        assert {:error, %{code: :invalid_input}} =
                 Ops.run("incoming_webhooks.create", c.admin, %{
                   env_id: c.env,
                   name: scheme,
                   scheme: scheme
                 })
      end

      b = create(c, %{name: "b", scheme: "basic"})
      assert "ket:" <> _ = b.secret

      assert {:error, %{code: :invalid_input}} =
               Ops.run("incoming_webhooks.create", c.admin, %{
                 env_id: c.env,
                 name: "b2",
                 scheme: "basic",
                 secret: "no-colon-here"
               })

      for scheme <- ~w(gitlab gitea jwt),
          do: assert(create(c, %{name: scheme, scheme: scheme}).secret)

      assert {:error, %{code: :invalid_input}} =
               Ops.run("incoming_webhooks.create", c.admin, %{
                 env_id: c.env,
                 name: "c",
                 scheme: "github",
                 allowed_cidrs: ["10.0.0.0/99"]
               })
    end

    test "allowed_cidrs: other addresses get the 401 before the body is read, logged as source_ip",
         c do
      e = create(c, %{allowed_cidrs: ["10.1.0.0/16"]})
      assert %{status: 401} = post(e.id, @body, std(e.secret, @body))
      assert jobs() == []
      assert_received {:telemetry, _, %{reason: :source_ip}}

      {:ok, _} =
        Ops.run("incoming_webhooks.update", c.admin, %{
          env_id: c.env,
          id: e.id,
          allowed_cidrs: ["127.0.0.0/8"]
        })

      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))

      assert {:ok, %{deliveries: [ok, refused]}} =
               Ops.run("incoming_webhooks.deliveries", c.admin, %{env_id: c.env, id: e.id})

      assert {ok.status, refused.status, refused.reason} == {:received, :rejected, "source_ip"}
      assert ok.ip == "127.0.0.1" and is_integer(ok.job_id)
    end

    test "refused source addresses are rate-limited per IP before a log row is written", c do
      put_rates(%{webhook_unknown: {1, 2}})
      e = create(c, %{allowed_cidrs: ["10.1.0.0/16"]})
      assert %{status: 401} = post(e.id, @body, std(e.secret, @body))
      assert %{status: 401} = post(e.id, @body, std(e.secret, @body))
      assert %{status: 429} = post(e.id, @body, std(e.secret, @body))

      assert {:ok, %{deliveries: [_, _]}} =
               Ops.run("incoming_webhooks.deliveries", c.admin, %{env_id: c.env, id: e.id})
    end

    test "unknown endpoint ids are rate-limited per IP", c do
      put_rates(%{webhook_unknown: {1, 2}})
      e = create(c, %{})
      # a live endpoint does not take from the bucket
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))
      id = Ket.ID.generate("whk")
      assert %{status: 401} = post(id, @body, [])
      assert %{status: 401} = post(Ket.ID.generate("whk"), @body, [])
      limited = post(id, @body, [])
      assert limited.status == 429
      assert get_resp_header(limited, "retry-after") != []

      # while the bucket is empty every id is 429 before any lookup: no query per request, no live/unknown oracle
      me = self()
      handler = "whk-no-query-#{System.unique_integer()}"

      :telemetry.attach_many(
        handler,
        [[:ket, :repo, :lite, :query], [:ket, :repo, :pg, :query]],
        fn _, _, _, pid -> if self() == pid, do: send(pid, :queried) end,
        me
      )

      assert %{status: 429} = post(e.id, @body, std(e.secret, @body))
      assert %{status: 429} = post(Ket.ID.generate("whk"), @body, [])
      :telemetry.detach(handler)
      refute_received :queried
    end

    test "the delivery log: received, duplicate, rejected with reasons; no bodies; filters", c do
      e = create(c, %{})
      headers = std(e.secret, @body)
      assert %{status: 202} = post(e.id, @body, headers)
      assert %{status: 202} = post(e.id, @body, headers)
      assert %{status: 401} = post(e.id, @body, std(@other_std, @body))
      assert %{status: 401} = post(e.id, @body, [])
      big = String.duplicate("y", 49_153)
      assert %{status: 413} = post(e.id, big, std(e.secret, big, "big"))

      {:ok, %{deliveries: ds}} =
        Ops.run("incoming_webhooks.deliveries", c.admin, %{env_id: c.env, id: e.id})

      assert Enum.map(ds, &{&1.status, &1.reason}) == [
               {:rejected, "payload_too_large"},
               {:rejected, "missing_signature"},
               {:rejected, "bad_signature"},
               {:duplicate, nil},
               {:received, nil}
             ]

      [_, _, _, dup, first] = ds
      assert dup.job_id == first.job_id
      refute inspect(ds) =~ "invoice.paid"

      assert {:ok, %{deliveries: [_, _, _]}} =
               Ops.run("incoming_webhooks.deliveries", c.admin, %{
                 env_id: c.env,
                 id: e.id,
                 status: "rejected"
               })

      # another environment's endpoint id is not found
      assert {:error, %{code: :not_found}} =
               Ops.run("incoming_webhooks.deliveries", c.admin, %{env_id: c.other, id: e.id})
    end

    test "replay runs a received request again as a new job; rejected or pruned ones cannot", c do
      e = create(c, %{})
      install!(c, c.env, %{"webhooks.receive:stripe" => [handler("a", "scv_ok:a")]})
      assert %{status: 202} = post(e.id, @body, std(e.secret, @body))
      assert %{status: 401} = post(e.id, @body, [])
      assert %{success: 1} = drain()
      assert_receive {:invoked, first}

      {:ok, %{deliveries: [rejected, received]}} =
        Ops.run("incoming_webhooks.deliveries", c.admin, %{env_id: c.env, id: e.id})

      params = %{env_id: c.env, id: e.id, delivery_id: received.id}
      assert {:ok, row} = Ops.run("incoming_webhooks.replay", c.admin, params)
      assert row.replay_of == received.id and row.status == :received
      assert [_, %Job{id: new_job}] = jobs()
      assert new_job == row.job_id
      assert %{success: 1} = drain()
      assert_receive {:invoked, again}
      assert again.ctx["webhook"]["body"] == @body
      assert again.idem != first.idem

      assert {:error, %{code: :not_found}} =
               Ops.run("incoming_webhooks.replay", c.admin, %{params | delivery_id: rejected.id})

      Repo.delete_all(from j in Job, where: j.id == ^received.job_id)

      assert {:error, %{code: :gone}} = Ops.run("incoming_webhooks.replay", c.admin, params)

      viewer = Repo.insert!(%Member{email: "v2@b.c"})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: viewer.id, role: "viewer"})
      viewer = %Actor{kind: :member, id: viewer.id, org_id: c.org.id}
      assert {:error, %{code: :forbidden}} = Ops.run("incoming_webhooks.replay", viewer, params)
      assert Repo.exists?(from a in Entry, where: a.op == "incoming_webhooks.replay")
    end

    test "Twilio requests verify against the public URL with the query", c do
      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://hooks.example"))
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

      e = create(c, %{name: "tw", scheme: "twilio", secret: "twilio-auth-token-0123456789"})
      body = "From=%2B1555&Body=hi"
      url = "https://hooks.example/i/v1/hooks/#{e.id}?x=1"
      data = url <> "Bodyhi" <> "From+1555"
      sig = Base.encode64(:crypto.mac(:hmac, :sha, e.secret, data))

      conn =
        conn(:post, "/i/v1/hooks/#{e.id}?x=1", body)
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> put_req_header("x-twilio-signature", sig)
        |> PathDispatch.call(PathDispatch.init([]))

      assert conn.status == 202
      assert [%Job{args: %{"verified" => "twilio"}}] = jobs()
    end
  end

  defp put_rates(rates) do
    ingest = Application.get_env(:ket, :ingest, [])
    Application.put_env(:ket, :ingest, Keyword.put(ingest, :rates, rates))
  end
end
