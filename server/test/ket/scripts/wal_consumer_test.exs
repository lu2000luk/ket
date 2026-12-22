defmodule Ket.Scripts.WalConsumerTest do
  # The edge's hook WAL consumer (03 §10.1) over a real WAL log, with a fake hook run function: durable event hooks
  # never hold ingest, failures go to Oban, over budget it spills to `scripts_spill`. The log, Oban and the
  # registry are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Ingest.WAL.Log
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Dispatch.WalConsumer
  alias Ket.Scripts.Runtime
  alias Oban.Job

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    env = Ket.ID.generate("env")

    :ok =
      Dispatch.install(env, %{
        version: 1,
        project_id: "prj_t",
        org_id: "org_t",
        hooks: hooks()
      })

    %{env: env, dir: dir}
  end

  defp hooks do
    %{
      "events.trigger.background:signup" => [
        h("a", %{durable: true}),
        h("b", %{durable: true}),
        # not durable: the call site runs it, not the consumer
        h("c")
      ],
      "events.trigger.background:login" => [h("d")]
    }
  end

  defp h(script, extra \\ %{}) do
    Map.merge(
      %{
        script: script,
        script_id: "scr_" <> script,
        priority: 0,
        stable: %{
          deployment_id: "dpl_" <> script,
          version_key: "scv_ok:" <> script,
          scv_id: "scv_" <> script,
          capabilities: []
        }
      },
      extra
    )
  end

  defp start_log(dir, opts \\ []) do
    opts =
      Keyword.merge(
        [
          dir: dir,
          disk_free: fn _ -> nil end,
          consumers: [:ch_fake, :scripts_hooks],
          budgeted: [scripts_hooks: 1_000_000]
        ],
        opts
      )

    start_supervised!(Supervisor.child_spec({Log, opts}, restart: :temporary))
  end

  # the fake hook: reports each attempt, then answers what the test sends
  defp consumer(opts \\ []) do
    test = self()

    run = fn args, attempt ->
      send(test, {:ran, self(), args, attempt})

      receive do
        {:answer, result} -> result
      end
    end

    start_supervised!(
      {WalConsumer, Keyword.merge([run: run, check_ms: :infinity], opts)},
      restart: :temporary
    )
  end

  defp answer(pid, result) do
    ref = Process.monitor(pid)
    send(pid, {:answer, result})
    # the task replied to the consumer before it exited
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  defp event(name, app, props \\ %{}) do
    uuid = Ecto.UUID.bingenerate()

    ev =
      {name, 1_763_600_000_000, "anon-" <> app, app, nil, nil, 0, uuid, Jason.encode!(props), nil,
       nil, [], [], true}

    {ev, %{received_at: DateTime.utc_now(), os: "iOS", device_id: "dev-1"}}
  end

  # appends and waits until the log has notified its subscribers
  defp append!(env, events) do
    assert {:ok, pos} = Log.append(env, events)
    _ = :sys.get_state(Log)
    pos
  end

  defp head do
    {:ok, head} = Log.subscribe(self())
    head
  end

  defp segs(dir), do: dir |> Path.join("*.seg") |> Path.wildcard() |> length()

  test "runs each durable handler of a WAL event off the ingest path, with the event ctx", c do
    start_log(c.dir)
    wc = consumer()
    {ev, _} = signup = event("signup", "u1", %{"plan" => "pro", "$script_data" => %{"k" => 1}})
    append!(c.env, [event("login", "u1"), signup, {:crash_raw, %{columns: %{}}}])

    assert_receive {:ran, pa, %{"script" => "a"} = a, 1}
    assert_receive {:ran, pb, %{"script" => "b"}, 1}
    refute_received {:ran, _, _, _}

    uuid = Ecto.UUID.load!(elem(ev, 7))
    user = Ket.ID.derive_user(c.env, :app_user, "u1")

    assert %{
             "hook" => "events.trigger.background:signup",
             "env" => env,
             "scr" => "scr_a",
             "dpl" => "dpl_a",
             "trigger" => ^uuid,
             "user" => ^user,
             "ctx" => %{
               "event" => %{
                 "name" => "signup",
                 "props" => %{"plan" => "pro"},
                 "context" => %{"os" => "iOS"}
               },
               "user" => %{"id" => ^user, "appId" => "u1", "verified" => true},
               "data" => %{"k" => 1},
               "userTriggerCount" => 0
             }
           } = a

    assert env == c.env
    assert a["key"] == Runtime.idempotency_key(a["hook"], uuid, "dpl_a")

    # the checkpoint waits for both invocations
    answer(pa, :ok)
    assert %{records: 1, inflight: 1} = WalConsumer.status(wc)
    answer(pb, :ok)
    head = head()
    assert %{checkpoint: ^head, records: 0, inflight: 0, lag_bytes: 0} = WalConsumer.check(wc)
    assert Log.checkpoints()[:scripts_hooks] == head
  end

  test "a failed first attempt goes to Oban with its attempt count; the checkpoint moves on", c do
    start_log(c.dir)
    wc = consumer()
    append!(c.env, [event("signup", "u2")])
    assert_receive {:ran, pa, %{"script" => "a"}, 1}
    assert_receive {:ran, pb, %{"script" => "b"}, 1}
    answer(pa, {:error, :timeout})
    answer(pb, {:cancel, :deployment_gone})

    head = head()
    assert %{checkpoint: ^head, retried: 1} = WalConsumer.check(wc)

    assert [%Job{queue: "scripts", state: "scheduled", args: %{"script" => "a", "a0" => 1}}] =
             Repo.all(Job)
  end

  test "a failed first attempt waits as long as the tool's Retry-After, at least one step", c do
    start_log(c.dir)
    wc = consumer()
    append!(c.env, [event("signup", "u3")])
    assert_receive {:ran, pa, %{"script" => "a"}, 1}
    assert_receive {:ran, pb, %{"script" => "b"}, 1}
    answer(pa, {:error, {:retry_after, :rejected, 1_800}})
    answer(pb, {:error, {:retry_after, :error, 0}})
    assert %{retried: 2} = WalConsumer.check(wc)

    wait =
      for j <- Repo.all(Job),
          into: %{},
          do: {j.args["script"], DateTime.diff(j.scheduled_at, DateTime.utc_now())}

    assert wait["a"] in 1_790..1_800
    assert wait["b"] in 1..10
  end

  test "a hook sleeping 15 minutes never holds ingest; over budget the backlog spills to scripts_spill",
       c do
    test = self()
    # a 503 gate the hook consumer's lag alone would cross
    start_log(c.dir, segment_bytes: 1, max_bytes: 4_000)

    sleepy = fn args, _attempt ->
      send(test, {:ran, self(), args, 1})
      Process.sleep(:timer.minutes(15))
    end

    wc =
      start_supervised!(
        {WalConsumer, run: sleepy, check_ms: :infinity, max_inflight: 2, max_bytes: 2_000},
        restart: :temporary
      )

    # ingest keeps acking and the batchers keep checkpointing while both invocation slots sleep
    for i <- 1..10 do
      append!(c.env, [event("signup", "u#{i}", %{"pad" => String.duplicate("x", 300)})])
      :ok = Log.checkpoint(:ch_fake, head())
      assert Log.pressure() == :ok
    end

    assert_receive {:ran, _, _, _}
    assert_receive {:ran, _, _, _}
    refute_received {:ran, _, _, _}
    assert %{inflight: 2} = WalConsumer.status(wc)
    assert Log.bytes_between({0, 0}) > 3_200
    assert segs(c.dir) == 10

    # 10 events x 2 durable handlers: the 2 running, the queued and the unread ones
    head = head()

    assert %{spilled: 20, inflight: 0, queued: 0, checkpoint: ^head, dropped: 0} =
             WalConsumer.check(wc)

    jobs = Repo.all(from j in Job, where: j.queue == "scripts_spill")
    assert length(jobs) == 20
    assert jobs |> Enum.map(& &1.args["trigger"]) |> Enum.uniq() |> length() == 10
    assert Enum.all?(jobs, &(&1.args["hook"] == "events.trigger.background:signup"))

    # the spilled range is released: only the open segment stays
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(c.dir) == 1

    # later events run again
    append!(c.env, [event("signup", "u11")])
    assert_receive {:ran, _, %{"ctx" => %{"user" => %{"appId" => "u11"}}}, 1}
  end

  test "a spill whose insert fails drops the invocations and still releases the WAL", c do
    start_log(c.dir)
    test = self()

    :telemetry.attach(
      "wal-consumer-drop",
      [:ket, :scripts, :hook, :dropped],
      fn _, m, meta, _ -> send(test, {:dropped, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("wal-consumer-drop") end)
    wc = consumer(max_inflight: 1, max_bytes: 1)
    append!(c.env, [event("signup", "u1")])
    assert_receive {:ran, _, _, 1}
    # the app DB is down
    stop_oban!()

    head = head()
    assert %{spilled: 0, dropped: 2, checkpoint: ^head} = WalConsumer.check(wc)
    assert_received {:dropped, %{count: 2}, %{env: env, reason: :insert_failed}}
    assert env == c.env
  end

  test "a restart resumes at the checkpoint and re-runs what had not finished", c do
    start_log(c.dir)
    wc = consumer()
    append!(c.env, [event("signup", "u1")])
    assert_receive {:ran, pa, %{"trigger" => trigger}, 1}
    assert_receive {:ran, _pb, _, 1}
    answer(pa, :ok)
    ckpt = WalConsumer.check(wc).checkpoint
    assert ckpt < head()
    assert Log.checkpoints()[:scripts_hooks] == ckpt

    stop_supervised!(WalConsumer)
    consumer()
    # at-least-once: both handlers of the unfinished record run again
    assert_receive {:ran, _, %{"trigger" => ^trigger, "script" => "a"}, 1}
    assert_receive {:ran, _, %{"trigger" => ^trigger, "script" => "b"}, 1}
  end

  test "records the log truncated past a stopped consumer are reported as lost", c do
    test = self()

    :telemetry.attach(
      "wal-consumer-lost",
      [:ket, :scripts, :wal_consumer, :lost],
      fn _, _, _, _ -> send(test, :lost) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("wal-consumer-lost") end)
    start_log(c.dir, segment_bytes: 1, budgeted: [scripts_hooks: 100])
    :ok = Log.checkpoint(:scripts_hooks, {0, 0})

    for i <- 1..3,
        do: append!(c.env, [event("login", "u#{i}", %{"pad" => String.duplicate("x", 200)})])

    :ok = Log.checkpoint(:ch_fake, head())
    :ok = Log.truncate_below_min_checkpoint()
    oldest = Log.oldest()
    assert oldest > {0, 0}

    wc = consumer()
    assert_received :lost
    assert WalConsumer.status(wc).checkpoint >= oldest
  end

  test "a restart before the registry's boot load holds the checkpoint, then runs the unread records",
       c do
    start_log(c.dir)
    wc = consumer()
    append!(c.env, [event("signup", "u1")])
    assert_receive {:ran, pa, %{"trigger" => trigger}, 1}
    assert_receive {:ran, pb, _, 1}
    answer(pa, :ok)
    answer(pb, :ok)
    ckpt = WalConsumer.check(wc).checkpoint
    stop_supervised!(WalConsumer)

    # unread while the node was down
    append!(c.env, [event("signup", "u2")])
    # the node restarts: its registry is empty until the boot load installs it
    :ok = Dispatch.Registry.clear(c.env)
    :ok = Dispatch.Registry.set_ready(false)
    on_exit(fn -> Dispatch.Registry.set_ready(true) end)

    wc = consumer()
    assert %{checkpoint: ^ckpt, lag_bytes: lag} = WalConsumer.check(wc)
    assert lag > 0
    refute_received {:ran, _, _, _}

    # over budget it still does not spill: nothing knows the range's hooks yet
    :sys.replace_state(wc, &%{&1 | max_bytes: 1})
    assert %{checkpoint: ^ckpt, spilled: 0, dropped: 0} = WalConsumer.check(wc)
    :sys.replace_state(wc, &%{&1 | max_bytes: 1_000_000})

    :ok =
      Dispatch.install(c.env, %{version: 1, project_id: "prj_t", org_id: "org_t", hooks: hooks()})

    :ok = Dispatch.Registry.set_ready(true)
    WalConsumer.check(wc)
    assert_receive {:ran, _, %{"ctx" => %{"user" => %{"appId" => "u2"}}} = a, 1}
    assert_receive {:ran, _, %{"ctx" => %{"user" => %{"appId" => "u2"}}}, 1}
    refute a["trigger"] == trigger
  end

  test "a failure whose Oban insert fails keeps its record and runs again; then it is handed over",
       c do
    start_log(c.dir)
    wc = consumer(retry_ms: :timer.hours(1))
    append!(c.env, [event("signup", "u1")])
    assert_receive {:ran, pa, %{"script" => "a"}, 1}
    assert_receive {:ran, pb, %{"script" => "b"}, 1}
    answer(pb, :ok)
    # the app DB is down
    stop_oban!()
    answer(pa, {:error, :db_down})

    head = head()

    assert %{waiting: 1, records: 1, dropped: 0, retried: 0, checkpoint: ckpt} =
             WalConsumer.check(wc)

    assert ckpt < head
    assert Log.checkpoints()[:scripts_hooks] == ckpt

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    send(wc, :retry)
    assert_receive {:ran, pa, %{"script" => "a"}, 1}
    answer(pa, {:error, :still_failing})

    assert %{waiting: 0, records: 0, retried: 1, checkpoint: ^head} = WalConsumer.check(wc)
    assert [%Job{queue: "scripts", args: %{"script" => "a", "a0" => 1}}] = Repo.all(Job)
  end

  test "an end user's verified event cannot forge a chain past a durable hook; $script_* stay out of props",
       c do
    start_log(c.dir)
    consumer()

    forged = %{
      "$script_depth" => 1,
      "$script_chain" => ["a|events.trigger:signup"],
      "plan" => "pro"
    }

    # verified (a pk event with a user token): the WAL has no key kind
    append!(c.env, [event("signup", "u1", forged)])
    assert_receive {:ran, pa, %{"script" => "a"} = a, 1}
    assert_receive {:ran, pb, %{"script" => "b"}, 1}
    assert a["ctx"]["event"]["props"] == %{"plan" => "pro"}
    assert a["depth"] == 0 and a["chain"] == []
    answer(pa, :ok)
    answer(pb, :ok)
  end

  test "clearing an env's registry forgets its durable event names; a lower version installs fresh ones",
       c do
    :ok =
      Dispatch.install(c.env, %{
        version: 5,
        project_id: "prj_t",
        org_id: "org_t",
        hooks: %{"events.trigger.background:signup" => [h("a", %{durable: true})]}
      })

    assert Dispatch.durable_events(c.env) == MapSet.new(["signup"])
    :ok = Dispatch.Registry.clear(c.env)
    assert Dispatch.durable_events(c.env) == nil

    :ok =
      Dispatch.install(c.env, %{
        version: 2,
        project_id: "prj_t",
        org_id: "org_t",
        hooks: %{"events.trigger.background:login" => [h("a", %{durable: true})]}
      })

    assert Dispatch.durable_events(c.env) == MapSet.new(["login"])
  end
end
