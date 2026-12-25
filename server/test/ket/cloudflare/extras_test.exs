defmodule Ket.Cloudflare.ExtrasTest do
  # #586 and #587 (28 §18, §19) against Ket.Test.FakeCloudflare and through the real edge: utils.cloudflare and its
  # capabilities, the three hook families once per event, one crash occurrence per exception whichever path brought
  # it, deployments, delivery changes, the Tail Worker, zone trace context, usage and Zaraz events. What reads
  # analytics is in metrics_storage_test.exs. Node-global app env and hook registry: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, IngestWALMemory, Integrations, Ops, Tenancy}
  alias Ket.Annotations.Annotation
  alias Ket.Audit.Entry

  alias Ket.Cloudflare.{
    Deploys,
    Destination,
    Destinations,
    Exceptions,
    LogpushJobs,
    Poller,
    State
  }

  alias Ket.Crashes.Grouping
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.RateLimit
  alias Ket.Integrations.Integration
  alias Ket.Krm.IngestState
  alias Ket.Scripts.Bridge.Dispatch, as: Bridge
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Capabilities, Dispatch, ElixirHooks}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeCloudflare, as: Fake

  @moduletag :capture_log

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        {"cloudflare.workerException", []},
        {"cloudflare.deployChanged", []},
        {"cloudflare.deliveryChanged", []}
      ]

    @impl true
    def handle(id, ctx, _api) do
      send(:ket_cloudflare_extras_test, {id, ctx})
      {:ok, nil, []}
    end
  end
  """

  @deployment %{
    "id" => "dep-1",
    "created_on" => "2027-02-01T10:00:00Z",
    "source" => "wrangler",
    "author_email" => "dev@example.com",
    "versions" => [%{"version_id" => "11111111-aaaa-4bbb-8ccc-dddddddddddd", "percentage" => 100}],
    "annotations" => %{"workers/message" => "first"}
  }

  setup do
    boot = Application.get_env(:ket, :boot, [])
    saved = Application.get_env(:ket, Ket.Cloudflare, [])
    fake = Fake.start()

    # a bare exception waits longer than any test runs
    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot,
        public_url: "https://ket.example.com",
        cloudflare_exception_wait_s: 900
      )
    )

    Application.put_env(
      :ket,
      Ket.Cloudflare,
      Keyword.merge(saved, api_url: fake.url, allow_hosts: ["127.0.0.1"], exceptions: :sync)
    )

    on_exit(fn ->
      Fake.stop(fake)
      Application.put_env(:ket, Ket.Cloudflare, saved)
      Application.put_env(:ket, :boot, boot)
    end)

    Process.register(self(), :ket_cloudflare_extras_test)
    IngestWALMemory.reset()
    IngestState.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    token = "cfut_" <> Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
    scripts = [%{id: "shop-api", modified_on: "1", deployments: [@deployment]}, %{id: "cron"}]
    Fake.put_token(fake, token, scripts: scripts)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "live", name: "L", kind: :custom})

    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    {:ok, i, _} =
      Integrations.create(
        %{org_id: org.id},
        %{
          kind: "cloudflare",
          name: "cf",
          config: %{
            "token_kind" => "user",
            "account_ids" => ["acc-1"],
            "env_id" => env.id,
            "workers" => ["acc-1/shop-api"]
          },
          credentials: %{"token" => token}
        },
        "system"
      )

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "cf-hooks", files: %{"hooks.ex" => @hooks}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(prj.id, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_cf"}, script: "cf-hooks")

    :ok =
      Dispatch.install(env.id, %{version: 1, project_id: prj.id, org_id: org.id, hooks: hooks})

    %{
      fake: fake,
      token: token,
      i: i,
      org: org.id,
      prj: prj.id,
      env: env.id,
      target: %{org_id: org.id, project_id: prj.id, env_id: env.id},
      owner: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"},
      now: System.system_time(:millisecond)
    }
  end

  defp post!(path, key, body, type \\ "application/json") do
    conn(:post, path, body)
    |> put_req_header("content-type", type)
    |> put_req_header("authorization", "Bearer " <> key)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp env_op(c, op, input),
    do: Ops.run(op, c.owner, Map.merge(%{"env_id" => c.env}, input))

  defp org_op(c, op, input \\ %{}),
    do: Ops.run(op, c.owner, Map.merge(%{"org_id" => c.org, "id" => "cf"}, input))

  defp entries(kind),
    do: for({_, es} <- IngestWALMemory.appended(), {^kind, cols} <- es, do: cols)

  defp script(c, name),
    do: c.fake |> Fake.rows(c.token, :scripts) |> Enum.find(&(&1["id"] == name))

  defp poll!(c, after_s) do
    now = c.now + after_s * 1000
    {:ok, r} = Poller.poll(c.i.id, now, sink: fn _, _ -> :ok end, force: true)
    r
  end

  # --- worker exceptions --------------------------------------------------------------------------------------------

  @tail_logs Path.expand("../../support/fixtures/cloudflare/tail_logs.json", __DIR__)

  test "one exception over the Tail Worker, Logpush and the OTLP export is one occurrence and one hook",
       c do
    {:ok, {_, tail}} = Destinations.create_named(c.target, :logs, "ket-tail", %{mode: :tail})
    {:ok, _, logpush} = LogpushJobs.create(c.target, %{dataset: "workers_trace_events"})
    {:ok, {_, otlp}} = Destinations.create_named(c.target, :traces, "ket-traces", %{})

    # what packages/cloudflare-tail makes of its recorded TraceItems (its test checks the file)
    assert %{status: 200, resp_body: "{}"} = post!("/otlp/v1/logs", tail, File.read!(@tail_logs))
    logs = entries(:otel_log)
    assert length(logs) == 5
    assert Enum.all?(logs, &(&1.source == "cloudflare:tail"))
    assert Enum.map(logs, & &1.service_name) |> Enum.uniq() == ["shop-api", "image-resizer"]

    assert %{trace_id: "7b2f9c0d1e3a4b5c6d7e8f9012345678", severity_number: 17, attrs: attrs} =
             Enum.find(logs, &(&1.event_name == "exception"))

    assert %{"cloudflare.ray_id" => "8f3a1c2d4e5f6071", "exception.type" => "TypeError"} =
             Jason.decode!(attrs)

    lines = "workers_trace_events" |> Fixtures.logpush() |> Enum.map_join("\n", &Jason.encode!/1)
    conn = post!("/logpush/v1/workers_trace_events", logpush, lines, "application/x-ndjson")
    assert conn.status == 200, conn.resp_body

    # the span only says that it failed
    span = String.replace(Fixtures.body(:traces), "exceededCpu", "exception")
    assert post!("/otlp/v1/traces", otlp, span).status == 200

    assert [crash] = entries(:crash_raw)
    assert %{platform: "cloudflare-worker", exception_type: "TypeError"} = crash.columns

    assert_receive {"cloudflare.workerException", ctx}, 5_000

    assert %{
             "worker" => "shop-api",
             "rayId" => "8f3a1c2d4e5f6071",
             "source" => "tail",
             "version" => "5a6b7c8d-1111-4222-8333-944445555666",
             "exception" => %{"name" => "TypeError", "stack" => "    at cart" <> _}
           } = ctx

    refute_receive {"cloudflare.workerException", _}, 300
  end

  test "a span that only says it failed waits for the path with the details", c do
    {:ok, {_, otlp}} = Destinations.create_named(c.target, :traces, "ket-traces", %{})
    {:ok, {_, tail}} = Destinations.create_named(c.target, :logs, "ket-tail", %{mode: :tail})
    span = String.replace(Fixtures.body(:traces), "exceededCpu", "exception")
    assert post!("/otlp/v1/traces", otlp, span).status == 200
    assert entries(:crash_raw) == []
    bare = for cols <- entries(:otel_span), do: {:otel_span, cols}
    assert [%{bare?: true}] = found = Exceptions.collect(bare)

    assert post!("/otlp/v1/logs", tail, File.read!(@tail_logs)).status == 200

    assert_receive {"cloudflare.workerException", %{"exception" => %{"name" => "TypeError"}}},
                   5_000

    # what runs when the wait is over
    assert Exceptions.record(c.env, found, "otlp") == 0
    assert [%{columns: %{exception_type: "TypeError"}}] = entries(:crash_raw)
    refute_receive {"cloudflare.workerException", _}, 300
  end

  test "an exception that no path details is stored when the wait is over, grouped by its message",
       c do
    now = c.now

    group = fn invocation, message ->
      attrs = %{
        "cloudflare.script_name" => "shop-api",
        "faas.invocation_id" => invocation,
        "cloudflare.outcome" => "exception",
        "$cloudflare.$metadata.type" => "cf-worker-event",
        "$cloudflare.$metadata.error" => message
      }

      found = Exceptions.collect([log(attrs, now, source: "cloudflare")])
      assert Exceptions.record(c.env, found, "otlp") == 1

      event =
        entries(:crash_raw)
        |> Enum.map(
          &(&1.payload
            |> :zstd.decompress()
            |> IO.iodata_to_binary()
            |> Jason.decode!())
        )
        |> Enum.find(&(outer(&1)["value"] == message))

      Grouping.group(event).fingerprint
    end

    first = group.("i1", "order 17 not found")
    assert group.("i2", "order 18 not found") == first
    refute group.("i3", "connection refused") == first
  end

  defp outer(%{"exception" => %{"values" => [x | _]}}), do: x
  defp outer(%{"exception" => [x | _]}), do: x

  defp log(attrs, ts, changes) do
    {:otel_log,
     Map.merge(
       %{
         attrs: Jason.encode!(attrs),
         ts: ts,
         service_name: "shop-api",
         trace_id: "",
         span_id: "",
         event_name: "",
         source: "cloudflare:tail"
       },
       Map.new(changes)
     )}
  end

  test "a cron or queue run without a ray id is the same exception on every path", c do
    line = fn event, type ->
      %{
        "ScriptName" => "jobs",
        "EventType" => type,
        "Outcome" => "exception",
        "EventTimestampMs" => c.now,
        "Event" => event,
        "Exceptions" => [%{"Name" => "Error", "Message" => type, "TimestampMs" => c.now + 5}]
      }
    end

    minute = div(c.now, 60_000) * 60_000
    cron = %{"Cron" => "* * * * *", "ScheduledTimeMs" => minute}
    lines = [line.(cron, "scheduled"), line.(%{"Queue" => "mail"}, "queue")]
    {:ok, _, logpush} = LogpushJobs.create(c.target, %{dataset: "workers_trace_events"})
    body = Enum.map_join(lines, "\n", &Jason.encode!/1)
    conn = post!("/logpush/v1/workers_trace_events", logpush, body, "application/x-ndjson")
    assert conn.status == 200, conn.resp_body
    assert length(entries(:crash_raw)) == 2

    tail = fn attrs ->
      base = %{"cloudflare.script_name" => "jobs", "exception.type" => "Error"}
      log(Map.merge(base, attrs), c.now + 5, event_name: "exception", trace_id: "t1")
    end

    found =
      Exceptions.collect([
        tail.(%{"faas.cron" => "* * * * *", "cloudflare.scheduled_time" => minute}),
        tail.(%{"cloudflare.event_time" => c.now})
      ])

    assert length(found) == 2
    assert Exceptions.record(c.env, found, "tail") == 0

    # an item of the export that has only the invocation id belongs to the run that has both
    run = %{
      "faas.cron" => "* * * * *",
      "cloudflare.scheduled_time" => minute + 60_000,
      "faas.invocation_id" => "inv-1"
    }

    assert [%{index: 0, keys: [_, _]} = one] =
             Exceptions.collect([tail.(run), tail.(%{"faas.invocation_id" => "inv-1"})])

    assert Exceptions.record(c.env, [one], "otlp") == 1
    later = Exceptions.collect([tail.(%{"faas.invocation_id" => "inv-1"})])
    assert Exceptions.record(c.env, later, "otlp") == 0
  end

  test "an exception Ket could not store is taken from the next path; its hook fires once", c do
    attrs = %{
      "cloudflare.script_name" => "shop-api",
      "cloudflare.ray_id" => "8f3a1c2d4e5f6071",
      "exception.type" => "TypeError"
    }

    found = Exceptions.collect([log(attrs, c.now, event_name: "exception")])
    IngestWALMemory.fail(true)
    Exceptions.record(c.env, found, "tail")
    IngestWALMemory.fail(false)
    assert entries(:crash_raw) == []
    assert_receive {"cloudflare.workerException", _}, 5_000

    assert Exceptions.record(c.env, found, "logpush") == 1
    assert [_] = entries(:crash_raw)
    refute_receive {"cloudflare.workerException", _}, 300
  end

  test "KET_CLOUDFLARE_CRASHES=false stores no crash and still fires", c do
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :cloudflare_crashes, false))
    {:ok, {_, tail}} = Destinations.create_named(c.target, :logs, "ket-tail", %{mode: :tail})
    assert post!("/otlp/v1/logs", tail, File.read!(@tail_logs)).status == 200
    assert_receive {"cloudflare.workerException", _}, 5_000
    assert entries(:crash_raw) == []
  end

  # --- deployments --------------------------------------------------------------------------------------------------

  test "a new deployment is one annotation and fires cloudflare.deployChanged once", c do
    assert poll!(c, 0).errors == %{}
    # where Ket starts is no event
    assert Repo.all(Annotation) == []

    next = %{
      @deployment
      | "id" => "dep-2",
        "versions" => [
          %{"version_id" => "22222222-aaaa-4bbb-8ccc-dddddddddddd", "percentage" => 90},
          %{"version_id" => "11111111-aaaa-4bbb-8ccc-dddddddddddd", "percentage" => 10}
        ],
        "annotations" => %{
          "workers/message" => "faster cart",
          "workers/triggered_by" => "deployment"
        }
    }

    Fake.update_row(c.fake, c.token, :scripts, "shop-api", fn s ->
      %{s | "modified_on" => "2", "deployments" => [next, @deployment]}
    end)

    # an audit log that names the worker has the poller look at once; another worker is not tracked
    assert Deploys.hint(c.env, ["shop-api", "cron"]) == ["shop-api"]
    poll!(c, 60)

    assert [%{kind: "deploy", text: text, env_id: env}] = Repo.all(Annotation)
    assert env == c.env
    assert text =~ "deployed shop-api v22222222 at 90 %" and text =~ "faster cart"
    refute text =~ "dev@example.com"

    assert_receive {"cloudflare.deployChanged", ctx}, 5_000

    assert %{
             "worker" => "shop-api",
             "accountId" => "acc-1",
             "deployment" => %{
               "id" => "dep-2",
               "versionId" => "22222222-" <> _,
               "previousVersionId" => "11111111-" <> _,
               "message" => "faster cart"
             }
           } = ctx

    poll!(c, 7 * 3600)
    refute_receive {"cloudflare.deployChanged", _}, 300
    assert [_] = Repo.all(Annotation)
  end

  # --- delivery -----------------------------------------------------------------------------------------------------

  test "a delivery that goes silent and comes back fires once each; the first look fires nothing",
       c do
    {:ok, {d, _}} =
      Destinations.create_named(c.target, :logs, "ket-logs", %{silence_after_s: 900})

    now = DateTime.utc_now()

    put = fn changes ->
      Destination |> Repo.get!(d.id) |> Ecto.Changeset.change(changes) |> Repo.update!()
    end

    put.(%{verified_at: now, last_delivery_at: now, items: 1})
    :ok = Poller.dispatch(now)
    refute_receive {"cloudflare.deliveryChanged", _}, 300

    :ok = Poller.dispatch(DateTime.add(now, 3600))
    id = d.id

    assert_receive {"cloudflare.deliveryChanged",
                    %{
                      "kind" => "destination",
                      "id" => ^id,
                      "change" => "silent",
                      "signal" => "logs"
                    }},
                   5_000

    :ok = Poller.dispatch(DateTime.add(now, 3660))
    refute_receive {"cloudflare.deliveryChanged", _}, 300

    put.(%{last_delivery_at: DateTime.add(now, 3700)})
    :ok = Poller.dispatch(DateTime.add(now, 3720))

    assert_receive {"cloudflare.deliveryChanged",
                    %{"change" => "recovered", "previous" => "silent"}},
                   5_000
  end

  # --- utils.cloudflare ---------------------------------------------------------------------------------------------

  defp call(c, caps),
    do: %{
      inv: "inv_cf586_" <> Base.encode16(:crypto.strong_rand_bytes(3)),
      variant: :sync,
      capabilities: Capabilities.grants(caps),
      org_id: c.org,
      project_id: c.prj,
      env_id: c.env,
      scv_id: "scv_test",
      trace: nil
    }

  test "utils.cloudflare: refused without the capability, setWorkerExport only with admin", c do
    {:ok, _} = env_op(c, "cloudflare_destinations.create", %{"integration" => "cf"})
    {:ok, _, _} = LogpushJobs.create(c.target, %{dataset: "http_requests"})
    none = call(c, %{"metrics" => "read"})
    read = call(c, %{"cloudflare" => "read"})
    set = %{"worker" => "shop-api", "logs" => true}

    for op <- ~w(destinations workers logpush_jobs set_worker_export),
        do:
          assert(
            {:error, :forbidden_capability, _, _} = Bridge.run(none, "cloudflare." <> op, set)
          )

    assert {:error, :forbidden_capability, _, _} =
             Bridge.run(none, "cloudflare_edge.http_log", %{"ray_id" => "8f3a1c2d4e5f6071"})

    # what capabilities("all") has
    all = call(c, %{"all" => true})
    assert {:ok, _} = Bridge.run(all, "cloudflare.destinations", %{})

    for who <- [read, all],
        do:
          assert(
            {:error, :forbidden_capability, _, _} =
              Bridge.run(who, "cloudflare.set_worker_export", set)
          )

    assert {:ok, [_, _] = rows} = Bridge.run(read, "cloudflare.destinations", %{})
    assert %{"signals" => ["traces"], "mode" => "api"} = hd(rows)
    refute inspect(rows) =~ "ket_sk_"

    assert {:ok, [%{"dataset" => "http_requests"}]} =
             Bridge.run(read, "cloudflare.logpush_jobs", %{})

    assert {:ok, [_, _] = workers} = Bridge.run(read, "cloudflare.workers", %{})

    assert %{"tracked" => true, "logs" => false} =
             Enum.find(workers, &(&1["name"] == "shop-api"))

    admin = call(c, %{"cloudflare" => "admin"})

    assert {:ok, %{"ok" => true, "wranglerDiff" => diff}} =
             Bridge.run(admin, "cloudflare.set_worker_export", set)

    assert diff =~ "ket-live-logs"

    assert %{"logs" => %{"destinations" => ["ket-live-logs"]}} =
             script(c, "shop-api")["observability"]

    assert [%Entry{actor_kind: "script", actor_id: "scv_test"}] =
             Repo.all(from e in Entry, where: e.op == "cloudflare_workers.enable")

    off = %{"worker" => "shop-api", "logs" => false}
    assert {:ok, %{"ok" => true}} = Bridge.run(admin, "cloudflare.set_worker_export", off)
    refute inspect(script(c, "shop-api")["observability"]) =~ "ket-live-logs"

    assert {:error, :not_found, message, _} =
             Bridge.run(admin, "cloudflare.set_worker_export", %{off | "worker" => "nope"})

    assert message =~ "utils.cloudflare.workers()"
  end

  test "setWorkerExport: a change made is in the audit log when the next one fails", c do
    {:ok, _} = env_op(c, "cloudflare_destinations.create", %{"integration" => "cf"})
    admin = call(c, %{"cloudflare" => "admin"})
    set = &Bridge.run(admin, "cloudflare.set_worker_export", Map.put(&1, "worker", "shop-api"))
    assert {:ok, %{"ok" => true}} = set.(%{"logs" => true})

    # the traces are written, then Cloudflare stops answering
    Fake.lose(c.fake, ~r/^PATCH/, break: ~r/shop-api/, answer: true)
    assert {:error, _, _, _} = set.(%{"traces" => true, "logs" => false})
    assert inspect(script(c, "shop-api")["observability"]) =~ "ket-live-traces"

    audited =
      Repo.all(from e in Entry, where: like(e.op, "cloudflare_workers.%"), order_by: e.id)

    assert [_, %{op: "cloudflare_workers.enable", changes: changes}] = audited
    assert %{"traces" => true} = List.last(changes["export"])
  end

  # --- the Tail Worker ----------------------------------------------------------------------------------------------

  defp tail!(c, input) do
    {:ok, out} =
      env_op(c, "cloudflare_tail.create", Map.merge(%{"integration" => "cf"}, input))

    out
  end

  test "the Tail Worker is uploaded with its own key, attached beside others and removed whole",
       c do
    other = %{"service" => "their-tail"}

    Fake.update_row(
      c.fake,
      c.token,
      :scripts,
      "shop-api",
      &Map.put(&1, "tail_consumers", [other])
    )

    out = tail!(c, %{"workers" => ["shop-api", "nope"]})
    assert %{mode: "tail", cloudflare_ref: "ket-tail", signal: "logs"} = out.destination
    refute Map.has_key?(out.destination, :token)

    assert [%{ok: true, changed: true}, %{script: "nope", ok: false, reason: "not_found"}] =
             out.workers

    assert %{"source" => source, "bindings" => bindings} = script(c, "ket-tail")
    assert source =~ "async function send" and source == out.guide.worker_js

    assert [
             %{"name" => "KET_URL", "type" => "plain_text", "text" => url},
             %{"name" => "KET_KEY", "type" => "secret_text", "text" => key}
           ] = bindings

    assert url == "https://ket.example.com/otlp/v1/logs"
    assert post!("/otlp/v1/logs", key, File.read!(@tail_logs)).status == 200
    assert [other, %{"service" => "ket-tail"}] == script(c, "shop-api")["tail_consumers"]
    refute inspect(Repo.all(Entry), limit: :infinity, printable_limit: :infinity) =~ key

    id = %{"id" => out.destination.id}

    # a name in use is not overwritten, and nothing of the attempt stays
    assert {:error, %Error{code: :conflict}} =
             env_op(c, "cloudflare_tail.create", %{"integration" => "cf", "name" => "cron"})

    assert [_] = Repo.all(Destination)

    assert {:ok, %{workers: [%{changed: true}]}} =
             env_op(c, "cloudflare_tail.attach", Map.put(id, "workers", ["cron"]))

    # it cannot listen to itself
    assert {:error, %Error{message: message}} =
             env_op(c, "cloudflare_tail.attach", Map.put(id, "workers", ["ket-tail"]))

    assert message =~ "itself"

    # a deploy detaches it: the health check says so
    Fake.update_row(c.fake, c.token, :scripts, "cron", &Map.put(&1, "tail_consumers", []))
    Integrations.check(Repo.get!(Integration, c.i.id))

    assert Repo.get!(Destination, out.destination.id).cloudflare_problem =~
             "detached it from cron"

    {:ok, _} = env_op(c, "cloudflare_destinations.rotate_key", id)
    assert %{"bindings" => [_, %{"text" => new}]} = script(c, "ket-tail")
    assert new != key

    assert {:ok, %{workers: [%{changed: true}]}} =
             env_op(c, "cloudflare_tail.detach", Map.put(id, "workers", ["shop-api"]))

    assert [other] == script(c, "shop-api")["tail_consumers"]
    {:ok, _} = env_op(c, "cloudflare_tail.attach", Map.put(id, "workers", ["shop-api"]))
    {:ok, _} = env_op(c, "cloudflare_destinations.delete", id)
    assert script(c, "ket-tail") == nil
    assert [other] == script(c, "shop-api")["tail_consumers"]
  end

  test "a Tail Worker by hand: the code, the commands and the key once", c do
    assert {:ok, out} = env_op(c, "cloudflare_tail.create", %{})
    assert %{mode: "tail", token: "ket_sk_" <> _ = key} = out.destination
    assert out.guide.wrangler_toml =~ ~s(KET_URL = "https://ket.example.com/otlp/v1/logs")
    refute inspect(out.guide, printable_limit: :infinity) =~ key

    assert {:error, %Error{details: %{reason: "not_managed"}}} =
             env_op(c, "cloudflare_tail.attach", %{
               "id" => out.destination.id,
               "workers" => ["shop-api"]
             })

    # the code and the key are not for a model
    assert {:ok, %{exposure: [:rest]}} = Ops.fetch("cloudflare_tail.create")
  end

  # --- zones and usage ----------------------------------------------------------------------------------------------

  test "forwarding a zone's trace context turns tracing on without storing it; cloudflare.remove puts it back",
       c do
    zone = %{"zone" => "example.com"}

    assert {:ok, %{enabled: false, forward_context: false, changed_by_ket: false}} =
             org_op(c, "cloudflare_zones.tracing", zone)

    set = Map.put(zone, "forward_context", true)

    assert {:ok, %{forward_context: true}} =
             org_op(c, "cloudflare_zones.set_tracing", Map.put(set, "dry_run", true))

    refute Enum.any?(Fake.calls(c.fake), &(&1.method == "PATCH"))

    assert {:ok, %{enabled: true, forward_context: true, persist: false, changed_by_ket: true}} =
             org_op(c, "cloudflare_zones.set_tracing", set)

    {:ok, _} = org_op(c, "cloudflare_zones.set_tracing", Map.put(zone, "sampling_ratio", 0.5))
    {:ok, _} = org_op(c, "cloudflare.remove", %{})
    patches = for %{method: "PATCH", body: body} <- Fake.calls(c.fake), do: Jason.decode!(body)

    assert %{
             "enabled" => false,
             "forward_context" => false,
             "persist" => true,
             "sampling_ratio" => 1
           } =
             List.last(patches)
  end

  test "zones by domain, only those of the connection's accounts", c do
    assert {:ok, %{zones: [%{id: "zone-1", name: "example.com", account_id: "acc-1"}], next: nil}} =
             org_op(c, "cloudflare_zones.list", %{"q" => "EXAMPLE"})

    assert {:ok, %{zones: [], truncated: false}} =
             org_op(c, "cloudflare_zones.list", %{"q" => "elsewhere"})
  end

  test "the month's usage and its estimate, which says it is one", c do
    Fake.respond(c.fake, "KetUsage", fn _ ->
      [%{sum: %{requests: 12_000_000, cpuTimeUs: 40_000_000_000}}]
    end)

    assert {:ok, %{approximate: true, accounts: [a], pricing: %{currency: "USD"}}} =
             org_op(c, "cloudflare_usage.get")

    assert %{account_id: "acc-1", requests: 12_000_000, cpu_ms: 40_000_000} = a
    # $5, 2 million requests at $0.30 and 10 million CPU ms at $0.02 per million
    assert_in_delta a.estimate.total, 5 + 0.6 + 0.2, 0.001
  end

  # --- Zaraz --------------------------------------------------------------------------------------------------------

  test "Zaraz events become product events once", c do
    {:ok, _, key} = LogpushJobs.create(c.target, %{dataset: "zaraz_events"})
    lines = "zaraz_events" |> Fixtures.logpush() |> Enum.map_join("\n", &Jason.encode!/1)
    now = DateTime.to_unix(DateTime.utc_now(), :nanosecond)
    lines = String.replace(lines, "1793491200000000000", to_string(now))

    for body <- [lines, lines <> "\n"] do
      conn = post!("/logpush/v1/zaraz_events", key, body, "application/x-ndjson")
      assert conn.status == 200, conn.resp_body
    end

    events = for {_env, es} <- IngestWALMemory.appended(), {ev, cols} <- es, do: {ev, cols}

    names = for {ev, _} <- events, do: elem(ev, 0)
    assert names |> Enum.uniq() |> Enum.sort() == ["$pageview", "Purchase"]
    ids = for {ev, _} <- events, do: elem(ev, 7)
    assert ids |> Enum.uniq() |> length() == 2
    text = inspect(events, limit: :infinity, printable_limit: :infinity)
    assert text =~ "import:cloudflare_zaraz" and text =~ "https://shop.example.com/thanks"
    refute text =~ "order=1"
  end
end
