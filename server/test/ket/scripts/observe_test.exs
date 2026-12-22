defmodule Ket.Scripts.ObserveTest do
  # Script observability (03 §14): script_invocations / script_logs in a real ClickHouse through the writer,
  # redaction, filtered aggregation, ctx capture policy and PII masking, the Ops that read them, the live tail,
  # DSR erasure and the 7-day capture lifecycle. The writer, boot ch_url and storage root are node-global.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Ingest.Tail
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.Observe
  alias Ket.Scripts.Observe.{Redact, Writer}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])
    host = System.get_env("KET_DEPS_HOST", "127.0.0.1")

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    Application.put_env(:ket, Ket.Storage, root: dir)
    on_exit(fn -> Application.delete_env(:ket, Ket.Storage) end)
    w = F.db_conn(fx)
    start_supervised!({Writer, conn: w, flush_ms: 3_600_000})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})

      e
    end

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})
    {:ok, _, _} = Ket.Events.update_property(prj.id, "email", %{pii: "hash"})

    %{
      org: org,
      prj: prj,
      env: env.("dev", :development),
      prod: env.("prod", :production),
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"},
      o: [conn: fx.r]
    }
  end

  defp inv(c, env, extra \\ %{}) do
    Map.merge(
      %{
        env_id: env.id,
        org_id: c.org.id,
        project_id: c.prj.id,
        hook: "crash.report",
        family: "crash.report",
        variant: :sync,
        class: :post_ack,
        status: :ok,
        script: "alerts",
        script_id: Ket.ID.generate("scr"),
        deployment_id: Ket.ID.generate("dpl"),
        scv_id: Ket.ID.generate("scv"),
        version_key: "scv_x:000000000001:00000001",
        capabilities: [],
        trigger_id: "crs_1",
        inv_id: Ket.ID.generate("inv"),
        request_id: "req-1",
        duration_us: 1_234,
        ctx: %{
          "user" => %{"id" => usr(), "props" => %{"email" => "a@b.c", "plan" => "pro"}},
          "n" => 1
        },
        resp: {:ok, %{"result" => %{"ok" => true}, "effects" => [], "logs" => []}}
      },
      extra
    )
  end

  defp usr, do: Ket.ID.encode("usr", <<1::128>>)

  defp failing do
    {:ok,
     %{
       "error" => %{
         "name" => "TypeError",
         "message" => "upstream said Bearer abcdefghijklmnopqrstu",
         "stack" => "TypeError: x\n    at handler (main.js:3:9)\n    at run (main.js:9:1)"
       },
       "effects" => [],
       "logs" => [
         %{"ts" => System.os_time(:millisecond), "lvl" => "info", "msg" => "start"},
         %{
           "ts" => System.os_time(:millisecond),
           "lvl" => "warn",
           "msg" => "retry with token=s3cr3tvalue99",
           "attrs" => %{"email" => "a@b.c", "n" => 2}
         }
       ],
       "bridge" => %{"calls" => 2, "us" => 300},
       "spans" => [
         %{"op" => "user.kv.get", "start_offset_us" => 10, "dur_us" => 100, "status" => "ok"}
       ],
       "cold" => true,
       "proc" => 1,
       "cpu_ms" => 1.5
     }}
  end

  defp list(c, actor, env, params \\ %{}),
    do: Ops.run("script_invocations.list", actor, Map.put(params, "env_id", env.id), c.o)

  test "a failed invocation: row, redacted error, logs, spans and a PII-masked capture", c do
    i = inv(c, c.env, %{status: :error, resp: failing()})
    :ok = Observe.record(i)
    :ok = Writer.flush()

    assert {:ok, %{invocations: [row], next: nil}} = list(c, c.viewer, c.env)
    assert row.inv_id == i.inv_id
    assert row.script_id == i.script_id and row.version_id == i.scv_id
    assert row.deployment_id == i.deployment_id
    assert %{status: "error", hook: "crash.report", hook_class: "sync", runtime: "js"} = row
    assert %{trigger_id: "crs_1", user_id: user, request_id: "req-1", wall_us: 1_234} = row
    assert user == usr()

    assert %{bridge_calls: 2, bridge_us: 300, cpu_us: 1_500, cold: true, proc: 1, log_lines: 2} =
             row

    assert row.error.name == "TypeError"
    assert row.error.message =~ "[redacted]"
    refute row.error.message =~ "abcdefghijklmnop"
    assert row.error.frame == "at handler (main.js:3:9)"
    assert is_binary(row.ctx_ref)

    # the viewer (no pii:read) sees PII masked in the log attrs; the capture was masked when stored
    assert {:ok, got} =
             Ops.run(
               "script_invocations.get",
               c.viewer,
               %{"env_id" => c.env.id, "inv_id" => i.inv_id},
               c.o
             )

    assert [%{seq: 0, level: "info", message: "start"}, %{seq: 1, level: "warn"} = warn] =
             got.logs

    assert warn.message =~ "token=[redacted]"
    assert warn.attrs == %{"email" => "[pii]", "n" => 2}
    assert [%{"op" => "user.kv.get", "dur_us" => 100}] = got.spans
    assert got.capture.ctx["user"]["props"] == %{"email" => "[pii]", "plan" => "pro"}
    assert got.capture.output["status"] == "error"
    assert got.capture.version_key == i.version_key
    assert got.capture.pii_masked

    assert {:ok, %{logs: [line]}} =
             Ops.run(
               "script_logs.query",
               c.viewer,
               %{"env_id" => c.env.id, "level" => "warn", "q" => "RETRY"},
               c.o
             )

    assert line.inv_id == i.inv_id

    assert {:ok, %{logs: [_, _]}} =
             Ops.run("script_logs.query", c.owner, %{"env_id" => c.env.id, "spans" => false}, c.o)

    assert {:ok, %{logs: [_, _, _]}} =
             Ops.run(
               "script_logs.query",
               c.owner,
               %{"env_id" => c.env.id, "inv_id" => i.inv_id},
               c.o
             )
  end

  test "with the pii grant the capture keeps PII; readers without pii:read still see it masked",
       c do
    i =
      inv(c, c.env, %{
        status: :timeout,
        capabilities: ["pii"],
        resp: {:error, Ket.Error.new(:script_timeout, "late")}
      })

    :ok = Observe.record(i)
    :ok = Writer.flush()
    params = %{"env_id" => c.env.id, "inv_id" => i.inv_id}

    assert {:ok, %{capture: owner}} = Ops.run("script_invocations.get", c.owner, params, c.o)
    assert owner.ctx["user"]["props"]["email"] == "a@b.c"
    refute owner.pii_masked

    assert {:ok, %{capture: viewer, invocation: row}} =
             Ops.run("script_invocations.get", c.viewer, params, c.o)

    assert viewer.ctx["user"]["props"]["email"] == "[pii]"
    assert row.status == "timeout" and row.error.name == "script_timeout"
  end

  test "ok invocations: captured at the env's rate; production defaults to none", c do
    # production: the default rate is 0
    p = inv(c, c.prod)
    :ok = Observe.record(p)
    :sys.get_state(Writer)
    :ok = Observe.record(%{p | inv_id: Ket.ID.generate("inv")})

    assert {:ok, %{capture_ok_rate: +0.0}} =
             Ops.run("script_settings.get", c.owner, %{"env_id" => c.prod.id})

    assert {:ok, %{capture_ok_rate: 0.01}} =
             Ops.run("script_settings.get", c.viewer, %{"env_id" => c.env.id})

    assert {:ok, %{capture_ok_rate: 1.0}} =
             Ops.run("script_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "capture_ok_rate" => 1
             })

    # the first ok call of the env loads its rate (and is not captured), later ones use it
    first = inv(c, c.env)
    :ok = Observe.record(first)
    :sys.get_state(Writer)
    second = inv(c, c.env)
    :ok = Observe.record(second)
    :ok = Writer.flush()

    assert {:ok, %{invocations: prod_rows}} = list(c, c.owner, c.prod)
    assert length(prod_rows) == 2 and Enum.all?(prod_rows, &(&1.ctx_ref == nil))

    assert {:ok, %{invocations: [%{inv_id: id}]}} = list(c, c.owner, c.env, %{"captured" => true})
    assert id == second.inv_id

    assert {:ok, %{env_id: _, capture_ok_rate: 0.01}} =
             Ops.run("script_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "capture_ok_rate" => nil
             })

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("script_settings.update", c.viewer, %{
               "env_id" => c.env.id,
               "capture_ok_rate" => 1
             })
  end

  test "filtered invocations are one row per minute with the count in effects; filters and paging",
       c do
    base = inv(c, c.env, %{status: :filtered, ctx: nil, resp: nil})
    for _ <- 1..3, do: :ok = Observe.record(base)
    other = %{base | hook: "crash.regressed"}
    :ok = Observe.record(other)

    for _ <- 1..3,
        do:
          :ok =
            Observe.record(
              inv(c, c.env, %{script_id: base.script_id, status: :shed, resp: nil, ctx: nil})
            )

    :ok = Writer.flush()

    assert {:ok, %{invocations: [f]}} =
             list(c, c.owner, c.env, %{"status" => ["filtered"], "hook" => "crash.report"})

    assert f.effects == 3 and f.trigger_id == "" and f.ctx_ref == nil

    assert {:ok, %{invocations: [_, _], next: next}} =
             list(c, c.owner, c.env, %{
               "script_id" => base.script_id,
               "status" => ["shed"],
               "limit" => 2
             })

    assert {:ok, %{invocations: [_], next: nil}} =
             list(c, c.owner, c.env, %{
               "script_id" => base.script_id,
               "status" => ["shed"],
               "limit" => 2,
               "after" => next
             })

    assert {:error, %Ket.Error{code: :invalid_input}} =
             list(c, c.owner, c.env, %{"script_id" => "nope"})

    assert {:ok, %{invocations: []}} = list(c, c.owner, c.prod)
  end

  test "q searches the hook, error and trigger id; min_wall_us keeps the slow ones", c do
    sid = Ket.ID.generate("scr")
    :ok = Observe.record(inv(c, c.env, %{script_id: sid, duration_us: 900}))

    :ok =
      Observe.record(
        inv(c, c.env, %{
          script_id: sid,
          hook: "events.trigger:signup",
          status: :error,
          resp: failing(),
          trigger_id: "evt_42",
          duration_us: 2_000_000
        })
      )

    :ok = Writer.flush()
    q = &list(c, c.owner, c.env, Map.put(&1, "script_id", sid))

    assert {:ok, %{invocations: [%{hook: "events.trigger:signup"}]}} = q.(%{"q" => "SIGNUP"})
    assert {:ok, %{invocations: [%{status: "error"}]}} = q.(%{"q" => "typeerror"})
    assert {:ok, %{invocations: [%{trigger_id: "evt_42"}]}} = q.(%{"q" => "evt_42"})
    assert {:ok, %{invocations: [_, _]}} = q.(%{"q" => ""})
    assert {:ok, %{invocations: [%{wall_us: 2_000_000}]}} = q.(%{"min_wall_us" => 1_000_000})
    assert {:ok, %{invocations: []}} = q.(%{"q" => "crash", "min_wall_us" => 1_000_000})
  end

  test "the live tail: invocation rows on `invocations`, log lines on `scripts`", c do
    :ok = Tail.admit(c.env.id, {:member, "tail-1"}, "invocations")
    :ok = Observe.record(inv(c, c.env, %{status: :error, resp: failing()}))
    env = c.env.id
    assert_receive {:ket_tail, {^env, "invocations"}, [row], 0}
    assert row.status == "error" and row.event == "crash.report" and row.captured
    :ok = Tail.release()

    :ok = Tail.admit(c.env.id, {:member, "tail-2"}, "scripts")
    :ok = Observe.record(inv(c, c.env, %{status: :error, resp: failing()}))
    assert_receive {:ket_tail, {^env, "scripts"}, [_, warn, spans], 0}
    assert warn.level == "warn" and warn.message =~ "[redacted]"
    assert spans.message == "bridge spans"
    :ok = Tail.release()

    assert {:ok, %{stream: "scripts"}} =
             Ops.run("events.tail", c.viewer, %{"env_id" => c.env.id, "stream" => "scripts"})
  end

  test "late logs from invocation.complete join the invocation's lines", c do
    i = inv(c, c.env)
    :ok = Observe.record(i)

    call = %{
      env_id: c.env.id,
      inv: i.inv_id,
      script: "alerts",
      script_id: i.script_id,
      scv_id: i.scv_id,
      hook: i.hook
    }

    :ok =
      Observe.late(
        call,
        [%{"ts" => System.os_time(:millisecond), "lvl" => "info", "msg" => "after"}],
        [%{"name" => "KetError", "message" => "late"}],
        []
      )

    :ok = Writer.flush()

    assert {:ok, %{logs: [a, b]}} =
             Ops.run(
               "script_logs.query",
               c.owner,
               %{"env_id" => c.env.id, "inv_id" => i.inv_id},
               c.o
             )

    assert {a.message, a.seq} == {"after", 256}
    assert b.level == "error" and b.message =~ "late error KetError: late"
  end

  test "DSR erasure and the 7-day lifecycle delete captures", %{fx: fx} = c do
    i = inv(c, c.env, %{status: :error, resp: failing()})
    :ok = Observe.record(i)
    :ok = Writer.flush()
    {:ok, %{invocations: [row]}} = list(c, c.owner, c.env)
    path = Path.join(Ket.Storage.root(), row.ctx_ref)
    assert File.exists?(path)

    assert {:ok, 1} = Observe.forget_user(c.env.id, usr(), c.o)
    refute File.exists?(path)

    # a snapshot captured 8 days ago
    old = "#{c.org.id}/#{c.prj.id}/#{c.env.id}/script-ctx/2026/11/inv_old.json"
    {:ok, _} = Ket.Storage.put(old, ~s({"ctx":{"n":1},"output":{}}))
    {:ok, env_bin} = Ket.ID.decode(c.env.id, "env")
    old_inv = Ket.ID.generate("inv")
    {:ok, inv_bin} = Ket.ID.decode(old_inv, "inv")

    F.exec!(
      fx,
      """
      INSERT INTO #{fx.db}.script_invocations (env_id, ts, inv_id, script_id, version_id, hook, hook_class,
        runtime, status, ctx_ref)
      VALUES ({env:UUID}, now64(3) - INTERVAL 8 DAY, {inv:UUID}, toUUID('00000000-0000-0000-0000-000000000000'),
        toUUID('00000000-0000-0000-0000-000000000000'), 'crash.report', 'sync', 'js', 'error', {ref:String})
      """,
      %{"env" => Ecto.UUID.load!(env_bin), "inv" => Ecto.UUID.load!(inv_bin), "ref" => old}
    )

    # a get never serves a snapshot past the lifecycle, even one the pruner has not deleted yet
    assert {:ok, %{capture: nil}} =
             Ops.run(
               "script_invocations.get",
               c.owner,
               %{"env_id" => c.env.id, "inv_id" => old_inv},
               c.o
             )

    assert {:ok, 1} = Observe.prune_captures(c.o)
    assert {:error, _} = Ket.Storage.get(old)
  end

  test "Elixir rows, spans over several lines, oversized attrs stay valid JSON", c do
    spans =
      for n <- 1..300,
          do: %{"op" => "user.kv.get", "start_offset_us" => n, "dur_us" => 1, "status" => "ok"}

    big = %{"blob" => String.duplicate("x\"y", 10_000)}

    resp =
      {:ok,
       %{
         "result" => %{"ok" => true},
         "effects" => [],
         "logs" => [
           %{
             "ts" => System.os_time(:millisecond),
             "lvl" => "info",
             "msg" => "big",
             "attrs" => big
           }
         ],
         "spans" => spans
       }}

    i = inv(c, c.env, %{runtime: :elixir, resp: resp})
    :ok = Observe.record(i)
    :ok = Writer.flush()

    assert {:ok, got} =
             Ops.run(
               "script_invocations.get",
               c.owner,
               %{"env_id" => c.env.id, "inv_id" => i.inv_id},
               c.o
             )

    assert got.invocation.runtime == "elixir"
    assert length(got.spans) == 256
    assert [%{message: "big", attrs: %{"truncated" => t}}] = got.logs
    assert is_binary(t) and t =~ "blob"
  end

  test "an external invocation is one row with runtime external, its external_ref and one request line",
       c do
    line = %{
      "ts" => System.os_time(:millisecond),
      "lvl" => "error",
      "msg" => "POST https://n8n.example.com/webhook/orders 500 12 ms",
      "attrs" => %{"method" => "POST", "status" => 500, "response" => "boom"}
    }

    resp =
      {:ok,
       %{
         :external => %{status: :error, retry_after: nil},
         "error" => %{"name" => "status_500", "message" => "boom"},
         "external_ref" => "exec-4711",
         "effects" => [],
         "logs" => [line],
         "spans" => [%{"kind" => "external", "name" => "ket.external_hook", "dur_us" => 12_000}]
       }}

    i = inv(c, c.env, %{runtime: :external, status: :error, resp: resp, class: :durable})
    :ok = Observe.record(i)
    :ok = Writer.flush()

    assert {:ok, %{invocation: row, logs: logs, spans: []}} =
             Ops.run(
               "script_invocations.get",
               c.owner,
               %{"env_id" => c.env.id, "inv_id" => i.inv_id},
               c.o
             )

    assert %{
             runtime: "external",
             external_ref: "exec-4711",
             status: "error",
             error: %{name: "status_500", message: "boom"},
             cpu_us: nil,
             bridge_calls: 0,
             log_lines: 1
           } = row

    assert [%{level: "error", message: "POST https://n8n.example.com" <> _, attrs: attrs}] = logs
    assert attrs["response"] == "boom"
  end

  test "a failed insert retries on the timer only; captures past the per-minute cap are dropped",
       c do
    stop_supervised!(Writer)
    # a real server without the tables: inserts fail at once
    bad = F.empty_conn(c.fx)
    start_supervised!({Writer, conn: bad, flush_ms: 3_600_000, max_rows: 1})
    old = Application.get_env(:ket, Ket.Scripts.Observe, [])
    Application.put_env(:ket, Ket.Scripts.Observe, Keyword.put(old, :max_captures_per_min, 1))
    on_exit(fn -> Application.put_env(:ket, Ket.Scripts.Observe, old) end)

    me = self()
    id = "obs-#{System.unique_integer()}"

    :telemetry.attach_many(
      id,
      [[:ket, :scripts, :observe, :flush], [:ket, :scripts, :observe, :dropped]],
      fn name, m, meta, _ -> send(me, {name, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    fail = %{status: :error, resp: {:ok, %{"error" => %{"name" => "E", "message" => "m"}}}}

    for _ <- 1..3 do
      :ok = Observe.record(inv(c, c.env, fail))
    end

    :sys.get_state(Writer)

    # one insert attempt (the first push filled max_rows); the next pushes wait for the timer
    assert_received {[:ket, :scripts, :observe, :flush], _,
                     %{table: "script_invocations", result: :error}}

    refute_received {[:ket, :scripts, :observe, :flush], _, _}

    # the first capture of the minute is stored, the others are counted as dropped
    assert_received {[:ket, :scripts, :observe, :dropped], %{rows: 1},
                     %{table: "script-ctx", reason: :rate}}

    assert_received {[:ket, :scripts, :observe, :dropped], %{rows: 1},
                     %{table: "script-ctx", reason: :rate}}

    assert {:error, :insert_failed} = Writer.flush()
  end

  test "Redact.scrub and mask_pii" do
    s =
      Redact.scrub(
        ~s(Bearer abcdefgh12345678 {"password": "hunter22", "apiKey":"k-1234"} ket_sk_abcdefgh123 ) <>
          "sk_live_abcdefgh1234 eyJhbGciOi.eyJzdWIiOi.c2lnbmF0dXJl AKIAABCDEFGHIJKLMNOP " <>
          "https://ket-secret.invalid/stripe plain text"
      )

    for secret <-
          ~w(abcdefgh12345678 hunter22 k-1234 ket_sk_abcdefgh123 sk_live_abcdefgh1234 eyJhbGciOi AKIAABCDEFGHIJKLMNOP),
        do: refute(s =~ secret)

    assert s =~ "https://ket-secret.invalid/stripe plain text"

    assert Redact.mask_pii(%{"a" => [%{"email" => "x"}], "email" => nil, "b" => 1}, ["email"]) ==
             %{"a" => [%{"email" => "[pii]"}], "email" => nil, "b" => 1}

    assert Redact.mask_pii(%{"email" => "x"}, []) == %{"email" => "x"}
  end
end
