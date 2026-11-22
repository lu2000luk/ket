defmodule Ket.Scripts.SchedulesTest do
  # Script cron schedules (03 §6.2 schedules.cron, §10.1): the minute tick under a controlled clock, restarts,
  # missed runs, time zones, the Ops and the Cron job against a stand-in workerd. Oban, the registry and the
  # dispatcher are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Scripts.{Bridge, DeadLetters, Dispatch, Runtime, Schedules}
  alias Ket.Scripts.Jobs.{Cron, Scheduler}
  alias Ket.Scripts.Schedules.Schedule
  alias Ket.Tenancy.{Member, Membership}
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
      [idem] = get_req_header(conn, "ket-idempotency-key")
      seen = %{key: key, hook: hook, idem: idem, ctx: Jason.decode!(body)["ctx"]}
      send(Application.fetch_env!(:ket, :schedules_test_pid), {:invoked, seen})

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

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    start_oban()
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    %{
      org: org,
      prj: prj,
      env: env.id,
      admin: member.("a@b.c", "admin"),
      viewer: member.("v@b.c", "viewer")
    }
  end

  defp start_oban do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
  end

  defp handler(script, schedule, key \\ nil),
    do: %{
      script: script,
      script_id: "scr_" <> script,
      priority: 0,
      schedule: schedule,
      stable: %{
        deployment_id: "dpl_" <> script,
        version_key: key || "scv_ok:" <> script,
        scv_id: "scv_" <> script,
        capabilities: []
      }
    }

  defp install(c, v, hooks),
    do:
      Dispatch.install(c.env, %{version: v, project_id: c.prj.id, org_id: c.org.id, hooks: hooks})

  defp every5(c, opts \\ %{}),
    do:
      :ok =
        install(c, 1, %{
          "schedules.cron:digest" => [handler("a", Map.merge(%{cron: "*/5 * * * *"}, opts))]
        })

  defp tick(c, at), do: Scheduler.run(at, [c.env])

  defp row(c, script \\ "scr_a", name \\ "digest"),
    do: Repo.get_by!(Schedule, env_id: c.env, script_id: script, name: name)

  defp cron_jobs,
    do: Repo.all(from(j in Job, where: j.worker == ^inspect(Cron), order_by: j.id))

  defp ats, do: Enum.map(cron_jobs(), &DateTime.from_unix!(&1.args["at"], :millisecond))

  describe "expressions" do
    test "next occurrences in UTC and in a time zone, across DST gaps and repeated hours" do
      {:ok, e5} = Schedules.parse("*/5 * * * *")

      assert Schedules.next_after(e5, "Etc/UTC", ~U[2026-11-23 10:02:31Z]) ==
               ~U[2026-11-23 10:05:00.000000Z]

      assert Schedules.next_after(e5, "Etc/UTC", ~U[2026-11-23 10:05:00Z]) ==
               ~U[2026-11-23 10:10:00.000000Z]

      {:ok, nine} = Schedules.parse("0 9 * * *")
      # Rome is UTC+1 in winter, +2 in summer
      assert Schedules.next_after(nine, "Europe/Rome", ~U[2026-11-23 10:00:00Z]) ==
               ~U[2026-11-24 08:00:00.000000Z]

      assert Schedules.next_after(nine, "Europe/Rome", ~U[2026-07-01 00:00:00Z]) ==
               ~U[2026-07-01 07:00:00.000000Z]

      # 02:30 does not exist on 2026-03-08 in New York: the first instant after the gap (03:00 EDT)
      {:ok, gap} = Schedules.parse("30 2 * * *")

      assert Schedules.next_after(gap, "America/New_York", ~U[2026-03-08 05:00:00Z]) ==
               ~U[2026-03-08 07:00:00.000000Z]

      # 01:30 happens twice on 2026-11-01: once, at the first (EDT); then the next day (EST)
      {:ok, amb} = Schedules.parse("30 1 * * *")
      first = Schedules.next_after(amb, "America/New_York", ~U[2026-11-01 04:00:00Z])
      assert first == ~U[2026-11-01 05:30:00.000000Z]

      assert Schedules.next_after(amb, "America/New_York", first) ==
               ~U[2026-11-02 06:30:00.000000Z]

      # from inside the second 01:xx hour, the next minute is not the (past) first occurrence
      {:ok, e1} = Schedules.parse("* * * * *")

      # nor its second instant: 01:11 already ran in the first pass, the next new wall minute is 01:00 EST + 1 h
      assert Schedules.next_after(e1, "America/New_York", ~U[2026-11-01 06:10:00Z]) ==
               ~U[2026-11-01 07:00:00.000000Z]
    end

    test "invalid expressions, zones and cron handlers are rejected at install", c do
      for bad <- ["@reboot", "0 0 31 2 *", "61 * * * *", "nope", 5, String.duplicate("*", 300)],
          do: assert({:error, %Ket.Error{code: :invalid_input}} = Schedules.parse(bad))

      assert {:ok, _} = Schedules.parse("@hourly")
      assert {:error, %{code: :invalid_input}} = Schedules.timezone("Mars/Olympus")

      assert {:error, %{code: :invalid_input, message: "schedules.cron:x: " <> _}} =
               install(c, 1, %{"schedules.cron:x" => [handler("a", %{cron: "0 0 31 2 *"})]})

      assert {:error, %{code: :invalid_input}} =
               install(c, 1, %{"schedules.cron:x" => [Map.delete(handler("a", nil), :schedule)]})

      assert {:error, %{code: :invalid_input}} =
               install(c, 1, %{
                 "schedules.cron.background:x" => [
                   handler("a", %{cron: "* * * * *", timezone: "X/Y"})
                 ]
               })

      assert Dispatch.installed(c.env) == nil
    end
  end

  describe "the minute tick" do
    test "fires each occurrence once, on schedule", c do
      every5(c)
      assert tick(c, ~U[2026-11-23 10:02:00Z]) == 0
      assert %{cron: "*/5 * * * *", timezone: "Etc/UTC", enabled: true, script: "a"} = r = row(c)
      assert r.next_run_at == ~U[2026-11-23 10:05:00.000000Z]

      assert tick(c, ~U[2026-11-23 10:04:59Z]) == 0
      assert tick(c, ~U[2026-11-23 10:05:02Z]) == 1
      # the same minute again, and a second scheduler: nothing new
      assert tick(c, ~U[2026-11-23 10:05:40Z]) == 0
      assert tick(c, ~U[2026-11-23 10:10:01Z]) == 1

      assert ats() == [~U[2026-11-23 10:05:00.000Z], ~U[2026-11-23 10:10:00.000Z]]
      [j | _] = cron_jobs()

      assert %{
               "env" => env,
               "scr" => "scr_a",
               "script" => "a",
               "name" => "digest",
               "hook" => "schedules.cron:digest",
               "key" => key
             } = j.args

      assert env == c.env and key == "#{c.env}:scr_a:digest:2026-11-23T10:05:00.000000Z"
      assert j.queue == "scripts" and j.max_attempts == 5
      assert row(c).last_run_at == ~U[2026-11-23 10:10:00.000000Z]
      assert row(c).next_run_at == ~U[2026-11-23 10:15:00.000000Z]
    end

    test "keeps firing across restarts without duplicates", c do
      every5(c)
      tick(c, ~U[2026-11-23 10:02:00Z])
      assert tick(c, ~U[2026-11-23 10:05:01Z]) == 1

      # restart: the registry and Oban go away; schedules and jobs are in the app DB
      stop_supervised!(Oban)
      # a cold node: its registry row is gone until a reload
      :ets.delete(:ket_scripts_cfg, {:scripts, c.env})
      # before the registry is reloaded nothing fires and nothing is lost
      assert tick(c, ~U[2026-11-23 10:10:01Z]) == 0
      assert row(c).next_run_at == ~U[2026-11-23 10:10:00.000000Z]

      start_oban()
      every5(c)
      assert tick(c, ~U[2026-11-23 10:10:30Z]) == 1

      # a crash after the insert, before next_run_at advanced: the next tick re-inserts the same key, deduped
      Repo.update_all(Schedule, set: [next_run_at: ~U[2026-11-23 10:10:00.000000Z]])
      assert tick(c, ~U[2026-11-23 10:10:50Z]) == 0
      assert ats() == [~U[2026-11-23 10:05:00.000Z], ~U[2026-11-23 10:10:00.000Z]]
    end

    test "missed runs are skipped unless catchUp, which backfills them", c do
      every5(c)
      tick(c, ~U[2026-11-23 10:02:00Z])
      # down from 10:03 to 10:31: 10:05 … 10:25 are missed; 10:30 is a minute late, so on time
      assert tick(c, ~U[2026-11-23 10:31:00Z]) == 1
      assert ats() == [~U[2026-11-23 10:30:00.000Z]]
      assert row(c).next_run_at == ~U[2026-11-23 10:35:00.000000Z]

      :ok =
        install(c, 2, %{
          "schedules.cron:digest" => [handler("a", %{cron: "*/5 * * * *", catch_up: true})]
        })

      tick(c, ~U[2026-11-23 10:32:00Z])
      assert row(c).catch_up
      assert tick(c, ~U[2026-11-23 10:56:00Z]) == 5

      assert Enum.drop(ats(), 1) == [
               ~U[2026-11-23 10:35:00.000Z],
               ~U[2026-11-23 10:40:00.000Z],
               ~U[2026-11-23 10:45:00.000Z],
               ~U[2026-11-23 10:50:00.000Z],
               ~U[2026-11-23 10:55:00.000Z]
             ]
    end

    test "catchUp backfills at most 100 occurrences per tick and continues on the next", c do
      :ok =
        install(c, 1, %{
          "schedules.cron:digest" => [handler("a", %{cron: "* * * * *", catch_up: true})]
        })

      tick(c, ~U[2026-11-23 10:00:30Z])
      assert tick(c, ~U[2026-11-23 13:00:30Z]) == 100
      assert row(c).next_run_at == ~U[2026-11-23 11:41:00.000000Z]
      assert tick(c, ~U[2026-11-23 13:00:40Z]) == 80
      assert row(c).next_run_at == ~U[2026-11-23 13:01:00.000000Z]
    end

    test "the rows follow the registry: added, changed, removed; the enabled toggle survives",
         c do
      every5(c)
      tick(c, ~U[2026-11-23 10:02:00Z])
      {:ok, _} = Schedules.set_enabled(c.env, "scr_a", "digest", false)

      :ok =
        install(c, 2, %{
          "schedules.cron:digest" => [handler("a", %{cron: "0 * * * *", timezone: "Asia/Tokyo"})],
          "schedules.cron.background:nightly" => [
            handler("b", %{cron: "0 3 * * *"}),
            handler("c", %{cron: "0 4 * * *"})
          ]
        })

      tick(c, ~U[2026-11-23 10:03:00Z])
      r = row(c)
      assert {r.cron, r.timezone, r.enabled} == {"0 * * * *", "Asia/Tokyo", false}
      assert r.next_run_at == ~U[2026-11-23 11:00:00.000000Z]
      assert row(c, "scr_b", "nightly").next_run_at == ~U[2026-11-24 03:00:00.000000Z]
      assert row(c, "scr_c", "nightly").cron == "0 4 * * *"

      # disabled: nothing fires
      assert tick(c, ~U[2026-11-23 11:00:10Z]) == 0

      :ok = install(c, 3, %{"schedules.cron:digest" => [handler("a", %{cron: "0 * * * *"})]})
      tick(c, ~U[2026-11-23 11:01:00Z])
      assert Repo.aggregate(Schedule, :count) == 1

      :ok = install(c, 4, %{})
      tick(c, ~U[2026-11-23 11:02:00Z])
      assert Repo.aggregate(Schedule, :count) == 0
    end

    test "turning on a schedule whose stored cron no longer parses is an error, not a crash", c do
      Repo.insert!(%Schedule{
        env_id: c.env,
        script_id: "scr_a",
        name: "digest",
        script: "a",
        cron: "@reboot",
        timezone: "Etc/UTC",
        enabled: false,
        next_run_at: ~U[2026-11-23 10:00:00.000000Z]
      })

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Schedules.set_enabled(c.env, "scr_a", "digest", true)

      refute row(c).enabled
    end

    test "the crontab entry and the scheduler on its own" do
      assert {"* * * * *", Scheduler} in Ket.Scripts.jobs()[:crontab]
      assert Scheduler.run(DateTime.utc_now(), []) == 0
    end
  end

  describe "Ops" do
    test "list, pause and resume, run now; authz and audit", c do
      :ok =
        install(c, 1, %{
          "schedules.cron:digest" => [handler("a", %{cron: "*/5 * * * *"})],
          "schedules.cron:other" => [
            handler("b", %{cron: "0 9 * * 1-5", timezone: "Europe/Rome"})
          ]
        })

      tick(c, DateTime.utc_now())

      assert {:ok, %{schedules: [first], next: next}} =
               Ops.run("script_schedules.list", c.viewer, %{env_id: c.env, limit: 1})

      assert %{script_id: "scr_a", name: "digest", enabled: true} = first

      assert {:ok, %{schedules: [%{script_id: "scr_b", timezone: "Europe/Rome"}], next: nil}} =
               Ops.run("script_schedules.list", c.viewer, %{env_id: c.env, after: next})

      key = %{env_id: c.env, script_id: "scr_a", name: "digest"}

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("script_schedules.update", c.viewer, Map.put(key, :enabled, false))

      assert {:ok, %{enabled: false}} =
               Ops.run("script_schedules.update", c.admin, Map.put(key, :enabled, false))

      # resumed long after: the missed runs do not fire
      Repo.update_all(Schedule, set: [next_run_at: ~U[2026-01-01 00:00:00.000000Z]])

      assert {:ok, %{enabled: true, next_run_at: at}} =
               Ops.run("script_schedules.update", c.admin, Map.put(key, :enabled, true))

      assert DateTime.compare(at, DateTime.utc_now()) == :gt

      assert {:ok, %{job_id: id, key: k}} = Ops.run("script_schedules.run", c.admin, key)
      assert %Job{worker: "Ket.Scripts.Jobs.Cron", args: %{"key" => ^k}} = Repo.get!(Job, id)
      assert k =~ ":manual:inv_"

      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("script_schedules.run", c.admin, %{key | name: "nope"})

      assert Repo.exists?(from(e in Ket.Audit.Entry, where: e.op == "script_schedules.update"))
    end
  end

  describe "the Cron job" do
    setup do
      start_supervised!(Runtime.Watchdog)
      dir = Path.join(System.tmp_dir!(), "ket-sch-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)
      start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
      wd = Path.join(dir, "wd.sock")
      start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
      start_supervised!({Finch, name: Runtime.Finch})
      :persistent_term.put({Runtime, :max_inflight}, 64)
      :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
      Application.put_env(:ket, :schedules_test_pid, self())
      on_exit(fn -> Application.delete_env(:ket, :schedules_test_pid) end)
      :ok
    end

    defp drain,
      do: Oban.drain_queue(queue: :scripts, with_scheduled: true, with_recursion: true)

    test "runs only its script's handlers with the schedule ctx and the schedule key", c do
      :ok =
        install(c, 1, %{
          "schedules.cron:digest" => [handler("a", %{cron: "*/5 * * * *"})],
          "schedules.cron.background:digest" => [handler("b", %{cron: "*/5 * * * *"})]
        })

      tick(c, ~U[2026-11-23 10:02:00Z])
      assert tick(c, ~U[2026-11-23 10:05:00Z]) == 2
      assert %{success: 2} = drain()

      seen =
        for _ <- 1..2 do
          assert_receive {:invoked, s}
          s
        end

      refute_receive {:invoked, _}, 50

      assert seen |> Enum.map(&{&1.key, &1.hook}) |> Enum.sort() == [
               {"scv_ok:a", "schedules.cron:digest"},
               {"scv_ok:b", "schedules.cron.background:digest"}
             ]

      for s <- seen do
        assert %{
                 "user" => nil,
                 "schedule" => %{"name" => "digest", "cron" => "*/5 * * * *", "scheduledAt" => at},
                 "invocation" => %{"attempt" => 1}
               } = s.ctx

        assert at == DateTime.to_unix(~U[2026-11-23 10:05:00Z], :millisecond)
        script = String.last(s.key)
        assert s.idem == "#{c.env}:scr_#{script}:digest:2026-11-23T10:05:00.000000Z"
      end
    end

    test "a failing handler is retried, then dead-lettered; a gone handler completes", c do
      :ok =
        install(c, 1, %{
          "schedules.cron:digest" => [handler("f", %{cron: "* * * * *"}, "scv_fail:f")]
        })

      tick(c, ~U[2026-11-23 10:00:30Z])
      assert tick(c, ~U[2026-11-23 10:01:00Z]) == 1
      ExUnit.CaptureLog.capture_log(fn -> drain() end)
      assert [%Job{state: "discarded", attempt: 5}] = cron_jobs()

      assert {:ok, %{dead_letters: [%{hook: "schedules.cron:digest"}]}} =
               DeadLetters.list(c.env)

      {:ok, _} = Schedules.run_now(c.env, "scr_f", "digest")
      :ok = install(c, 2, %{})
      flush()
      assert %{success: 1} = drain()
      refute_receive {:invoked, _}, 50
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end
