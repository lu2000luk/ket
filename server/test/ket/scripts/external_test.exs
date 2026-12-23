defmodule Ket.Scripts.ExternalTest do
  # External script sources (12 §5, roadmap #233): ket.external.json, the hooks an external tool may take, and the
  # deliveries of a deployed version against a fake tool that verifies the Standard Webhooks signature: masking, the
  # size cut with its single-use ctx_url, retries, 410/429/503, the reply mode of journeys.node, git and canary
  # deploys, and scripts.test. The handler registry, Oban and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Test, only: [conn: 2, conn: 3]

  alias Ket.{Actor, Integrations, Keys, Ops}
  alias Ket.Ingest.RateLimit
  alias Ket.Integrations.{Integration, ScriptSource}
  alias Ket.Scripts.{Deployment, Dispatch, External, HookCatalog, Script, Store, Version}
  alias Ket.Scripts.External.{CtxLink, Payload}
  alias Ket.Scripts.Jobs.{Cron, Invoke}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.ConnectorsFixture

  @moduletag :capture_log

  @secret "whsec_" <> Base.encode64("0123456789abcdef0123456789abcdef")
  @hook "events.trigger.background:order_paid"

  defmodule Tool do
    @moduledoc false
    # the workflow tool: answers what the test put for the path (default an n8n-style 200) and reports each request
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 2_000_000)
      %{pid: pid, answers: answers} = :persistent_term.get(__MODULE__)

      send(
        pid,
        {:tool, conn.request_path, conn.query_string, Map.new(conn.req_headers), body}
      )

      {status, headers, text} =
        Agent.get_and_update(answers, fn a ->
          case a[conn.request_path] do
            [one] -> {one, a}
            [one | rest] -> {one, Map.put(a, conn.request_path, rest)}
            nil -> {{200, [], ~s({"executionId":"exec-4711"})}, a}
          end
        end)

      headers
      |> Enum.reduce(conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
      |> send_resp(status, text)
    end
  end

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})
    root = Path.join(System.tmp_dir!(), "ket-ext-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)
    Application.put_env(:ket, ScriptSource, allow_hosts: ["127.0.0.1"])
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))

    answers = start_supervised!({Agent, fn -> %{} end})
    :persistent_term.put(Tool, %{pid: self(), answers: answers})

    pid =
      start_supervised!({Bandit, plug: Tool, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    test = self()

    :telemetry.attach(
      "external-dispatch",
      [:ket, :scripts, :dispatch],
      fn _, _, meta, _ -> send(test, {:ran, meta}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach("external-dispatch")
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, ScriptSource)
      Application.put_env(:ket, :boot, boot)
      :persistent_term.erase(Tool)
      File.rm_rf(root)
    end)

    Map.merge(c, %{answers: answers, base: "http://127.0.0.1:#{port}"})
  end

  # --- helpers -------------------------------------------------------------------------------------------------

  defp answer(c, path, list), do: Agent.update(c.answers, &Map.put(&1, path, List.wrap(list)))

  defp install(c, extra \\ %{}) do
    {:ok, i} =
      Ops.run(
        "integrations.create",
        c.admin,
        Map.merge(
          %{
            org_id: c.org,
            project_id: c.project,
            kind: "n8n",
            name: "n8n",
            config: %{"base_url" => c.base, "header_name" => "X-Ket-Key"},
            credentials: %{"signing_secret" => @secret, "header_value" => "header-secret-1"}
          },
          extra
        )
      )

    i
  end

  defp script(c, slug \\ "orders") do
    {:ok, s} =
      Ops.run("scripts.create", c.admin, %{
        project_id: c.project,
        slug: slug,
        name: slug,
        runtime: "external"
      })

    s
  end

  defp file(hooks, ext \\ %{}) do
    hooks = Enum.map(hooks, &if(is_binary(&1), do: %{id: &1}, else: &1))
    ext = Map.merge(%{integration: "n8n", path: "orders"}, ext)
    %{"ket.external.json" => Jason.encode!(%{hooks: hooks, external: ext})}
  end

  defp create(c, hooks, ext \\ %{}, slug \\ "orders"),
    do:
      Ops.run("script_versions.create", c.admin, %{
        project_id: c.project,
        script_id: slug,
        files: file(hooks, ext)
      })

  defp deploy(c, v, extra \\ %{}, actor \\ nil),
    do:
      Ops.run(
        "scripts.deploy",
        actor || c.admin,
        Map.merge(%{env_id: c.env, script_id: v.script_id, version_id: v.id}, extra)
      )

  # an install, a script and a deployed version of `hooks`
  defp live(c, hooks, ext \\ %{}) do
    i = install(c)
    script(c)
    {:ok, v} = create(c, hooks, ext)
    {:ok, %{deployment: d}} = deploy(c, v)
    %{install: i, version: v, deployment: d}
  end

  defp fire(c, hook \\ @hook, ctx \\ %{"event" => %{"name" => "order_paid"}}, opts \\ []),
    do:
      Dispatch.run(
        c.env,
        hook,
        fn -> ctx end,
        Keyword.merge([trigger_id: Ket.ID.uuid7() |> Base.encode16()], opts)
      )

  defp jobs(c, hook, ctx) do
    args = Dispatch.durable_jobs(c.env, hook, ctx, trigger_id: "evt_1")
    1 = Invoke.spill(args, :scripts)
  end

  defp drain(opts \\ []),
    do: Oban.drain_queue([queue: :scripts, with_scheduled: true] ++ opts)

  # the request as the receiver checks it: signature over the exact body, a fresh timestamp
  defp received(path \\ "/webhook/orders") do
    assert_receive {:tool, ^path, _query, h, body}, 5_000
    key = Base.decode64!(String.replace_prefix(@secret, "whsec_", ""))
    signed = "#{h["webhook-id"]}.#{h["webhook-timestamp"]}.#{body}"
    sig = "v1," <> Base.encode64(:crypto.mac(:hmac, :sha256, key, signed))
    assert sig in String.split(h["webhook-signature"], " ")
    assert abs(System.os_time(:second) - String.to_integer(h["webhook-timestamp"])) < 60
    {h, Jason.decode!(body)}
  end

  defp status(c), do: Repo.get_by!(Integration, project_id: c.project, name: "n8n").status

  # --- eligibility and the manifest ----------------------------------------------------------------------------

  test "only hooks that change nothing in Ket are eligible; journeys.node needs an answer" do
    assert :ok = External.eligible(@hook, "async")
    assert :ok = External.eligible("schedules.cron:nightly", "async")
    assert :ok = External.eligible("users.deleted", "async")
    assert :ok = External.eligible("journeys.node:score", "reply")

    for {hook, mode} <- [
          {"ai.onRequest.initialPickModel", "async"},
          {"crash.report", "async"},
          {"events.trigger:order_paid", "async"},
          {"flags.evaluate:new", "reply"},
          {"policies.target:churn", "async"},
          {"journeys.node:score", "async"},
          {@hook, "reply"}
        ] do
      assert {:error, %{code: :invalid_input, details: %{reason: "hook_not_external"}}} =
               External.eligible(hook, mode)
    end

    # nothing with a result but journeys.node, and no request path, ever leaves Ket
    for f <- HookCatalog.families(), HookCatalog.external(f, :sync) != nil do
      assert f.id == "journeys.node" or (f.always_durable? and f.sync.result_schema == nil)
    end
  end

  test "a version is checked at once: ready with its manifest, or refused with the reason", c do
    script(c)

    assert {:ok, v} =
             create(c, [
               %{id: @hook, durable: true},
               %{id: "schedules.cron:nightly", cron: "0 3 * * *", timezone: "Europe/Rome"}
             ])

    assert v.status == "ready" or v.status == :ready

    assert %{
             "external" => %{
               "integration" => "n8n",
               "path" => "orders",
               "mode" => "async",
               "timeout_ms" => 10_000,
               "pii" => "masked"
             },
             "schedules" => [
               %{"name" => "nightly", "cron" => "0 3 * * *", "tz" => "Europe/Rome"}
             ],
             "capabilities" => caps
           } = v.manifest

    assert caps == %{}

    assert [%{hook_id: @hook, durable: true, timeout_ms: 10_000}, _] = Store.hooks(v.id)

    assert {:ok, %{files: %{"ket.external.json" => _}}} =
             Ops.run("script_versions.files", c.admin, %{project_id: c.project, id: v.id})

    assert {:error, %{details: %{reason: "hook_not_external", hook: "crash.report"}}} =
             create(c, ["crash.report"])

    assert {:error, %{message: m, details: %{reason: "hook_not_external"}}} =
             create(c, ["events.trigger:order_paid"])

    assert m =~ "events.trigger.background"

    for {hooks, ext, text} <- [
          {[], %{}, "at least one"},
          {["schedules.cron:x"], %{}, "cron expression"},
          {[%{id: @hook, cron: "* * * * *"}], %{}, "only for schedules.cron"},
          {[%{id: @hook, when: "x"}], %{}, "unknown setting"},
          {[@hook], %{mode: "sync"}, "async or reply"},
          {[@hook], %{timeout_ms: 60_000}, "100..30000"},
          {[@hook], %{pii: "raw"}, "masked or full"},
          {[@hook], %{url: "https://x.example.com"}, "not both"},
          {[%{id: "journeys.node:a", node: %{name: "A", execution: "sync"}}], %{mode: "reply"},
           "durable"}
        ] do
      assert {:error, %{code: :invalid_input, message: message}} = create(c, hooks, ext)
      assert message =~ text
    end

    assert {:error, %{message: m}} =
             Ops.run("script_versions.create", c.admin, %{
               project_id: c.project,
               script_id: "orders",
               files: Map.put(file([@hook]), "index.ts", "")
             })

    assert m =~ "index.ts"
  end

  test "a deploy needs the integration in the environment, its capability and a valid route", c do
    script(c)
    {:ok, v} = create(c, [@hook])

    assert {:error, %{message: m, details: %{reason: "integration_not_found"}}} = deploy(c, v)
    assert m =~ "add it under Integrations"

    install(c, %{provides: ["notification_channel"]})
    assert {:error, %{details: %{reason: "not_script_source"}}} = deploy(c, v)

    install(c, %{
      kind: "workflow",
      name: "flow",
      config: %{"url" => c.base},
      credentials: %{"signing_secret" => @secret}
    })

    # credentials never leave the install's own origin
    {:ok, v2} =
      create(c, [@hook], %{integration: "flow", path: nil, url: "https://evil.example.com/x"})

    assert {:error, %{message: m}} = deploy(c, v2)
    assert m =~ "the integration's own origin"

    {:ok, v3} =
      create(c, [@hook], %{integration: "flow", path: nil, url: c.base <> "/any?x=token-1"})

    assert {:ok, %{deployment: %{status: :active}}} = deploy(c, v3)
    assert :ok = fire(c)
    received("/any")
  end

  test "pii full is a capability escalation of the deploy", c do
    install(c)
    script(c)
    {:ok, v} = create(c, [@hook], %{pii: "full"})
    assert v.manifest["capabilities"] == %{"pii" => true}

    dev = member(c, "developer")
    assert {:error, %{code: :forbidden, details: %{capabilities: [cap]}}} = deploy(c, v, %{}, dev)
    assert cap =~ "pii"

    assert {:ok, _} = deploy(c, v)
    assert :ok = fire(c, @hook, %{"user" => %{"props" => %{"email" => "a@b.co"}}})
    {_, body} = received()
    assert body["data"]["ctx"]["user"]["props"]["email"] == "a@b.co"
  end

  defp member(c, role) do
    m = Repo.insert!(%Member{email: "#{role}@b.c"})

    Repo.insert!(%Membership{org_id: c.org, member_id: m.id, role: "member"})

    Repo.insert!(%ProjectGrant{project_id: c.project, member_id: m.id, role: role})

    %Actor{kind: :member, id: m.id, org_id: c.org}
  end

  # --- deliveries ----------------------------------------------------------------------------------------------

  test "an eligible hook delivers a signed payload with PII masked", c do
    %{version: v} = live(c, [@hook])
    {:ok, _, _} = Ket.Events.update_property(c.project, "vat", %{pii: "hash"})

    ctx = %{
      "event" => %{
        "name" => "order_paid",
        "props" => %{"total" => 12, "vat" => "IT123", "note" => "mail bob@example.com now"}
      },
      "user" => %{"id" => "usr_1", "appId" => "u-42", "props" => %{"email" => "bob@example.com"}}
    }

    assert :ok = fire(c, @hook, ctx)
    {h, body} = received()

    assert %{"x-ket-key" => "header-secret-1", "ket-hook" => @hook, "ket-env" => env} = h
    assert env == c.env
    refute Map.has_key?(h, "ket-test")
    assert h["traceparent"] =~ ~r/\A00-[0-9a-f]{32}-[0-9a-f]{16}-01\z/

    assert %{
             "type" => "ket.hook.invoke",
             "data" => %{
               "invocation_id" => "inv_" <> _ = inv,
               "attempt" => 1,
               "hook" => @hook,
               "org" => org,
               "project" => project,
               "env" => ^env,
               "script" => %{"slug" => "orders", "version" => 1},
               "test" => false,
               "ctx_truncated" => false,
               "ctx_url" => nil,
               "ctx" => sent
             }
           } = body

    assert {org, project, h["webhook-id"]} == {c.org, c.project, inv}
    assert sent["user"] == %{"id" => "usr_1", "appId" => "u-42", "props" => %{"email" => "‹pii›"}}

    assert sent["event"]["props"] == %{
             "total" => 12,
             "vat" => "‹pii›",
             "note" => "mail ‹pii› now"
           }

    assert_receive {:ran, %{status: :ok, runtime: :external, hook: @hook, script: "orders"}},
                   5_000

    assert v.number == 1
  end

  test "a secret in rotation signs twice", c do
    install(c, %{
      credentials: %{
        "signing_secret" => "a brand new secret of n8n",
        "previous_signing_secret" => @secret
      },
      config: %{"base_url" => c.base}
    })

    script(c)
    {:ok, v} = create(c, [@hook])
    {:ok, _} = deploy(c, v)
    assert :ok = fire(c)
    # `received` checks the old secret; the new one signs first
    {h, _} = received()
    assert [new, old] = String.split(h["webhook-signature"], " ")
    assert new != old
  end

  test "a ctx over the limit is cut field by field and readable once at ctx_url", c do
    live(c, [@hook])
    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :external_hook_max_bytes, 4_096))

    ctx = %{
      "event" => %{"name" => "order_paid", "props" => %{"blob" => String.duplicate("è", 9_000)}},
      "user" => %{"id" => "usr_1", "email" => "bob@example.com"}
    }

    assert :ok = fire(c, @hook, ctx)
    {_, %{"data" => d} = body} = received()
    assert byte_size(Jason.encode!(body)) <= 4_096
    assert d["ctx_truncated"]
    assert d["ctx"]["event"]["name"] == "order_paid" and d["ctx"]["user"]["id"] == "usr_1"
    assert String.length(d["ctx"]["event"]["props"]["blob"]) in 100..4_000

    "https://ket.example.com" <> path = d["ctx_url"]
    get = fn -> KetWeb.PathDispatch.call(conn(:get, path), KetWeb.PathDispatch.init([])) end
    assert %{status: 200, resp_body: json} = get.()
    full = Jason.decode!(json)
    assert String.length(full["event"]["props"]["blob"]) == 9_000
    # the link gives what the tool may see, not more
    assert full["user"]["email"] == "‹pii›"
    assert %{status: 404} = get.()

    # an unread link dies with its time
    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot, external_hook_max_bytes: 4_096, external_hook_ctx_ttl_s: -1)
    )

    assert :ok = fire(c, @hook, ctx)
    {_, %{"data" => %{"ctx_url" => url}}} = received()
    assert Repo.aggregate(CtxLink, :count) == 1
    assert External.prune_ctx_links() == 1
    assert :error = External.take_ctx(List.last(String.split(url, "/")))
  end

  test "Payload.mask keeps ids, hides people" do
    value = %{
      "user" => %{"id" => "bob@example.com", "name" => "Bob", "props" => %{"firstName" => "Bob"}},
      "event" => %{"name" => "order_paid", "context" => %{"ip" => "203.0.113.9"}},
      "peer" => "2001:db8::1",
      "note" => "login of bob@example.com from 1.2.3.4 (was [2001:db8::7]:443) at 10:20:30",
      "ref" => "R-1"
    }

    assert Payload.mask(value, ["ref"]) == %{
             "user" => %{
               "id" => "bob@example.com",
               "name" => "‹pii›",
               "props" => %{"firstName" => "‹pii›"}
             },
             "event" => %{"name" => "order_paid", "context" => %{"ip" => "‹pii›"}},
             "peer" => "‹pii›",
             "note" => "login of ‹pii› from ‹pii› (was [‹pii›]:443) at 10:20:30",
             "ref" => "‹pii›"
           }
  end

  test "Payload.fit keeps valid JSON under any limit" do
    value = %{
      "a" => "short",
      "list" => Enum.map(1..50, &%{"i" => &1, "t" => String.duplicate("\"\\", 40)}),
      "deep" => %{"x" => %{"y" => String.duplicate("ü", 2_000)}},
      "n" => 5
    }

    for max <- [0, 2, 20, 100, 500, 3_000, 20_000] do
      assert byte_size(Jason.encode!(Payload.fit(value, max))) <= max(max, 4)
    end

    assert %{"a" => "short", "n" => 5} = Payload.fit(value, 500)
  end

  test "a durable hook retries with the same webhook-id; the attempts are one delivery", c do
    live(c, [%{id: @hook, durable: true}])
    answer(c, "/webhook/orders", [{500, [], "boom"}, {200, [], "[]"}])

    jobs(c, @hook, %{"n" => 1})
    assert %{failure: 1} = drain()
    assert %{success: 1} = drain()

    {h1, b1} = received()
    {h2, b2} = received()
    assert h1["webhook-id"] == h2["webhook-id"]
    assert {b1["data"]["attempt"], b2["data"]["attempt"]} == {1, 2}
    assert b1["data"]["invocation_id"] != b2["data"]["invocation_id"]
    assert_received {:ran, %{status: :error, class: :durable}}
    assert_received {:ran, %{status: :ok, class: :durable}}
  end

  test "a non-durable hook has one attempt", c do
    live(c, [@hook])
    answer(c, "/webhook/orders", {500, [], "boom"})
    assert :ok = fire(c)
    received()
    assert_receive {:ran, %{status: :error}}, 5_000
    assert Repo.all(from j in Oban.Job, where: j.queue == "scripts") == []
  end

  test "429 and 503 wait as long as Retry-After asks", c do
    live(c, [%{id: @hook, durable: true}])
    in_two_hours = DateTime.add(DateTime.utc_now(), 7_200)
    date = Calendar.strftime(in_two_hours, "%a, %d %b %Y %H:%M:%S GMT")

    answer(c, "/webhook/orders", [
      {429, [{"retry-after", "1800"}], ""},
      {503, [{"retry-after", date}], ""}
    ])

    jobs(c, @hook, %{})
    assert %{failure: 1} = drain()
    assert_received {:ran, %{status: :rejected}}
    assert delay() in 1_790..1_806
    assert %{failure: 1} = drain()
    assert_received {:ran, %{status: :error}}
    # an hour at most
    assert delay() in 3_590..3_606
    # a busy tool is not a broken one
    assert Repo.get_by!(Integration, project_id: c.project, name: "n8n").failures <= 1
  end

  defp delay do
    [job] = Repo.all(from j in Oban.Job, where: j.queue == "scripts")
    assert job.state == "retryable"
    DateTime.diff(job.scheduled_at, DateTime.utc_now())
  end

  test "a cron occurrence honours Retry-After too", c do
    live(c, [%{id: "schedules.cron:nightly", cron: "0 3 * * *"}])
    answer(c, "/webhook/orders", {503, [{"retry-after", "900"}], ""})

    %{
      env: c.env,
      hook: "schedules.cron:nightly",
      name: "nightly",
      cron: "0 3 * * *",
      at: "2026-12-22T03:00:00Z",
      key: "k1",
      script: "orders"
    }
    |> Cron.new()
    |> Oban.insert!()

    assert %{failure: 1} = drain()
    assert delay() in 890..906
    {_, body} = received()
    assert body["data"]["ctx"]["schedule"]["name"] == "nightly"
  end

  test "410 pauses the route and marks the integration failing; resume and a success recover it",
       c do
    %{deployment: d, install: i} = live(c, [@hook])
    answer(c, "/webhook/orders", [{410, [], "gone"}, {200, [], ""}])
    assert :ok = fire(c)
    assert_receive {:ran, %{status: :error}}, 5_000

    assert %{status: :paused, reason: "410 Gone: " <> _} = Repo.get!(Deployment, d.id)
    assert :none = fire(c)
    assert status(c) == :failing
    # the kind has no health check: the periodic one leaves the delivery's verdict alone
    assert %{status: :failing} = Integration |> Repo.get!(i.id) |> Integrations.check()

    assert {:ok, _} =
             Ops.run("scripts.resume", c.admin, %{env_id: c.env, script_id: "orders"})

    assert :ok = fire(c)
    assert_receive {:ran, %{status: :ok}}, 5_000
    assert status(c) == :ok
  end

  test "redirects, 4xx and a closed port are failures; only an unreachable tool counts against it",
       c do
    %{install: i} = live(c, [@hook])
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}
    {:ok, inst} = Integrations.resolve(target, "n8n")
    assert inst.id == i.id

    for {answer, name} <- [
          {{302, [{"location", "/x"}], ""}, "status_302"},
          {{404, [], "no such webhook header-secret-1"}, "status_404"},
          {{204, [], ""}, nil}
        ] do
      answer(c, "/webhook/orders", answer)
      assert {:ok, resp} = invoke(c)
      assert get_in(resp, ["error", "name"]) == name
      # what the answer echoes of the credentials never reaches a row or a log
      refute inspect(resp) =~ "header-secret-1"
      # one log line per attempt, without the query
      assert [%{"msg" => "POST http://127.0.0.1:" <> _}] = resp["logs"]
      if name == "status_404", do: assert(resp["error"]["message"] =~ "activate it")
    end

    # a proxy's Latin-1 page: the bytes that are not UTF-8 never reach a row
    answer(c, "/webhook/orders", {502, [], <<"<p>Erreur r", 0xE9, "seau">>})
    assert {:ok, resp} = invoke(c)
    assert resp["error"] == %{"name" => "status_502", "message" => "<p>Erreur r�seau"}
    assert Jason.encode!(resp["logs"]) =~ "r�seau"

    assert {:ok, page} =
             Ops.run("integrations.list", c.admin, %{org_id: c.org, project_id: c.project})

    assert Jason.encode!(page) =~ "r�seau"

    answer(c, "/webhook/orders", {401, [], ""})
    assert {:ok, resp} = invoke(c)
    assert resp["error"]["message"] =~ "check those of the n8n integration"

    answer(c, "/webhook/orders", {200, [{"x-run-id", <<"r", 0xE9>>}], ""})
    assert {:ok, %{"external_ref" => "r�"}} = invoke(c)
    assert status(c) in [:ok, :unknown]

    {:ok, _} =
      Ops.run("integrations.update", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        id: i.id,
        config: %{"base_url" => "http://127.0.0.1:1"}
      })

    for _ <- 1..5 do
      assert {:ok, %{"error" => %{"name" => "connect"}}} = invoke(c)
    end

    # the install's own breaker: no further request, for any script that uses it
    assert {:ok, %{:external => %{status: :circuit_open}, "error" => %{"name" => "circuit_open"}}} =
             invoke(c)

    assert status(c) == :failing
  end

  defp invoke(c, extra \\ %{}) do
    [h] = Dispatch.handlers(c.env, @hook)

    External.invoke(
      h.stable,
      Map.merge(
        %{
          org_id: c.org,
          project_id: c.project,
          env_id: c.env,
          hook: @hook,
          result_schema: nil,
          script: "orders",
          trigger: "t",
          inv: Ket.ID.generate("inv"),
          delivery: Ket.ID.generate("inv"),
          ctx: %{},
          deadline_ms: 5_000
        },
        extra
      )
    )
  end

  test "the run id a tool answers with becomes external_ref", c do
    live(c, [@hook])

    for {body, ref} <- [
          {~s({"executionId": 912345}), "912345"},
          {"0190f7c2-4d5e-7a11-9d4a-0b1c2d3e4f50", "0190f7c2-4d5e-7a11-9d4a-0b1c2d3e4f50"},
          {~s("0190f7c2-4d5e-7a11-9d4a-0b1c2d3e4f50"), "0190f7c2-4d5e-7a11-9d4a-0b1c2d3e4f50"},
          {"Workflow was started", nil},
          {~s({"message": "Workflow was started"}), nil}
        ] do
      answer(c, "/webhook/orders", {200, [], body})
      assert {:ok, %{"external_ref" => ^ref}} = invoke(c)
    end
  end

  test "journeys.node replies with a port; anything else is the node's error", c do
    live(
      c,
      [%{id: "journeys.node:score", node: %{name: "Score", outputs: ["high", "low"]}}],
      %{mode: "reply", timeout_ms: 5_000}
    )

    node = fn ->
      case fire(c, "journeys.node:score", %{"input" => %{"x" => 1}}, idempotency_key: "k") do
        %Task{} = t -> Task.await(t)
        out -> out
      end
    end

    answer(c, "/webhook/orders", {200, [], ~s({"port": "high", "data": {"score": 9}})})

    assert {:ok, %{results: [%{"port" => "high", "data" => %{"score" => 9}}], effects: []}} =
             node.()

    {h1, _} = received()

    for {answer, status} <- [
          {{200, [], ~s({"data": {}})}, :invalid_result},
          {{200, [], "ok"}, :invalid_result},
          {{204, [], ""}, :timeout},
          {{408, [], ""}, :timeout},
          {{500, [], ""}, :error}
        ] do
      answer(c, "/webhook/orders", answer)

      assert {:error, %{code: :hook_failed, details: %{status: ^status}}} = node.()
      {h, _} = received()
      # the enrollment's idempotency key names the delivery
      assert h["webhook-id"] == h1["webhook-id"]
    end
  end

  # --- canary and git ------------------------------------------------------------------------------------------

  test "a canary of an external script takes its share", c do
    %{version: v1} = live(c, [@hook])
    {:ok, v2} = create(c, [@hook], %{path: "orders-v2"})

    assert {:ok, %{deployment: %{track: :canary}}} =
             deploy(c, v2, %{track: "canary", rollout_bp: 9_999})

    assert [%{canary: %{runtime: :external, external: %{"path" => "orders-v2"}}}] =
             Dispatch.handlers(c.env, @hook)

    assert :ok = fire(c)
    {_, body} = received("/webhook/orders-v2")
    assert body["data"]["script"]["version"] == 2

    assert {:ok, %{hooks: %{added: [], removed: []}, files: [%{path: "ket.external.json"}]}} =
             Ops.run("script_versions.diff", c.admin, %{
               project_id: c.project,
               from: v1.id,
               to: v2.id
             })
  end

  test "a push of ket.external.json creates and deploys the script; a bad one fails the push",
       c do
    install(c)

    push = fn files ->
      Ops.run("git_commits.create", c.admin, %{
        project_id: c.project,
        branch: "env/prod",
        message: "change",
        files: for({p, t} <- files, do: %{path: "scripts/orders/" <> p, content: t})
      })
    end

    assert {:ok, _} = push.(file([@hook]))
    assert %{runtime: :external, id: id} = Repo.get_by!(Script, slug: "orders")
    assert %{status: :active} = Repo.get_by!(Deployment, script_id: id)
    assert :ok = fire(c)
    received()

    assert {:error, e} = push.(file(["crash.report"]))
    assert inspect(e) =~ "crash.report"

    assert %{status: :failed, diagnostics: [%{"message" => m}]} =
             Repo.one!(from v in Version, order_by: [desc: v.number], limit: 1)

    assert m =~ "crash.report.background"
  end

  # --- tests ---------------------------------------------------------------------------------------------------

  test "scripts.test sends the hook with ket-test and shows the answer; nothing is recorded", c do
    install(c)
    script(c)
    {:ok, v} = create(c, [@hook])

    answer(
      c,
      "/webhook-test/orders",
      {200, [{"x-flow", "7"}, {"set-cookie", "sid=1"}], ~s({"executionId":"exec-1"})}
    )

    input = %{
      env_id: c.env,
      version_id: v.id,
      hook: @hook,
      fixture: %{event: %{props: %{email: "a@b.co"}}},
      test_url: true
    }

    # not deployed yet: the version is tested all the same
    assert {:ok, out} = Ops.run("scripts.test", c.admin, input)

    assert %{
             status: "ok",
             error: nil,
             wall_us: us,
             response: %{
               status: 200,
               body: ~s({"executionId":"exec-1"}),
               external_ref: "exec-1",
               headers: %{"x-flow" => "7"} = headers
             }
           } = out

    assert us > 0
    refute Map.has_key?(headers, "set-cookie")
    {h, body} = received("/webhook-test/orders")
    assert h["ket-test"] == "1"
    assert body["data"]["test"]
    assert body["data"]["ctx"]["event"]["props"]["email"] == "‹pii›"
    refute_received {:ran, _}

    answer(c, "/webhook/orders", {404, [], "not registered"})
    {:ok, _} = deploy(c, v)

    assert {:ok, %{status: "error", error: %{name: "status_404"}, response: %{status: 404}}} =
             Ops.run("scripts.test", c.admin, Map.drop(input, [:version_id, :test_url]))

    received()

    # a model's test is a real call: it waits for a member
    agent = %Actor{kind: :agent, id: "agt_1", org_id: c.org, on_behalf_of: c.member}

    assert {:error, %{code: :confirmation_required}} = Ops.run("scripts.test", agent, input)

    assert {:error, %{message: m}} =
             Ops.run("scripts.test_cases", c.admin, %{
               env_id: c.env,
               version_id: v.id,
               cases: %{source: "fixtures", ctx: [%{}]}
             })

    assert m =~ "scripts.test"
    refute_received {:tool, _, _, _, _}
  end

  # --- the shipped nodes (12 §5.5, #234) -------------------------------------------------------------------------

  test "the REST calls of the n8n and Activepieces triggers work with an environment's secret key",
       c do
    :ets.delete_all_objects(RateLimit.table())
    {:ok, key, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "n8n"})

    call = fn method, path, body ->
      conn =
        conn(method, "/api/v1" <> path, body && Jason.encode!(body))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> key)
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      {conn.status, Jason.decode!(conn.resp_body)}
    end

    assert {200, _} = call.(:get, "/environments/#{c.env}", nil)
    assert {200, %{"hooks" => hooks}} = call.(:get, "/projects/#{c.project}/script_hooks", nil)
    assert Enum.any?(hooks, &(&1["external_id"] == "events.trigger.background"))

    # the trigger adds its integration, then an external script, and tests it before a deploy
    install = "/orgs/#{c.org}/integrations"
    scope = "?project_id=#{c.project}&env_id=#{c.env}"
    assert {404, _} = call.(:get, install <> "/n8n" <> scope, nil)

    integration = %{
      kind: "n8n",
      name: "n8n",
      project_id: c.project,
      config: %{base_url: c.base},
      credentials: %{signing_secret: @secret}
    }

    assert {s, %{"kind" => "n8n"}} = call.(:post, install, integration)
    assert s in 200..201
    assert {409, _} = call.(:post, install, integration)
    assert {200, %{"kind" => "n8n"}} = call.(:get, install <> "/n8n" <> scope, nil)

    scripts = "/projects/#{c.project}/scripts"
    slug = "n8n-0123456789ab"
    assert {404, _} = call.(:get, "#{scripts}/#{slug}", nil)

    assert {_, %{"id" => id, "runtime" => "external"}} =
             call.(:post, scripts, %{slug: slug, name: "n8n: Orders", runtime: "external"})

    assert {_, %{"status" => "ready", "id" => version}} =
             call.(:post, "#{scripts}/#{id}/versions", %{
               files: file([%{id: @hook, durable: true}])
             })

    assert {200, %{"status" => "ok"}} =
             call.(:post, "/environments/#{c.env}/scripts/test", %{
               version_id: version,
               hook: @hook,
               fixture: %{event: %{name: "order_paid"}},
               test_url: true
             })

    received("/webhook-test/orders")

    assert {_, %{"deployment" => %{}, "deploy_request" => nil}} =
             call.(:post, "/environments/#{c.env}/scripts/#{id}/deploy", %{version_id: version})

    jobs(c, @hook, %{"event" => %{"name" => "order_paid"}})
    drain()
    received()

    assert {200, _} = call.(:delete, "#{scripts}/#{id}", nil)
    assert {404, _} = call.(:get, "#{scripts}/#{id}", nil)
  end

  # --- the kinds -----------------------------------------------------------------------------------------------

  test "each kind has its own address and auth" do
    inst = fn kind, config, creds -> %{kind: kind, config: config, credentials: creds} end
    base = %{"base_url" => "https://t.example.com/"}
    url = fn i, route, opts -> with {:ok, e} <- ScriptSource.endpoint(i, route, opts), do: e end

    n8n = inst.("n8n", Map.put(base, "username", "ket"), %{"password" => "pw"})

    assert %{url: "https://t.example.com/webhook/a/b", headers: [{"authorization", basic}]} =
             url.(n8n, %{"path" => "/a/b"}, [])

    assert basic == "Basic " <> Base.encode64("ket:pw")

    assert %{url: "https://t.example.com/webhook-test/a"} =
             url.(n8n, %{"path" => "a"}, test_url: true)

    red = inst.("node_red", Map.put(base, "http_node_root", "/api"), %{})

    assert %{url: "https://t.example.com/api/ket", headers: []} =
             url.(red, %{"path" => "ket"}, [])

    ap = inst.("activepieces", base, %{})
    hook = "https://t.example.com/api/v1/webhooks/abc"
    assert %{url: ^hook} = url.(ap, %{"url" => hook}, mode: "async")
    assert %{url: sync} = url.(ap, %{"url" => hook}, mode: "reply")
    assert sync == hook <> "/sync"
    assert %{url: sync} = url.(ap, %{"url" => hook <> "?x=1"}, mode: "reply")
    assert sync == hook <> "/sync?x=1"

    wm = inst.("windmill", Map.put(base, "workspace", "main"), %{"token" => "wm-token"})

    assert %{url: u, headers: [{"authorization", "Bearer wm-token"}]} =
             url.(wm, %{"path" => "f/ket/on_event"}, mode: "async")

    assert u =~ "https://t.example.com/api/w/main/jobs/run/p/f/ket/on_event?raw=true"

    assert %{url: u} = url.(wm, %{"path" => "f/ket/x", "target" => "flow"}, mode: "reply")
    assert u =~ "/jobs/run_wait_result/f/f/ket/x"

    assert %{url: "https://t.example.com/api/r/hook"} =
             url.(wm, %{"path" => "hook", "target" => "route"}, [])

    for path <- ["../admin", "a?b=1", "a#b", "a b"] do
      assert {:error, m} = ScriptSource.endpoint(n8n, %{"path" => path})
      assert m =~ "external.path"
    end
  end
end
