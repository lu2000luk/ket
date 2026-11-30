Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)
Code.require_file("scripts_runner.ex", __DIR__)

defmodule Ket.AgentEval.ScriptsTest do
  # The script-authoring agent evals in replay mode (07 §6, OD-72: $0, #112): one test per
  # bench/agent-evals/cases/scripts case (the other categories run in agent_eval_test.exs, #114). The model's turns
  # and the judge come from the case's cassette through bench/mock-provider; everything else is real: the run loop
  # through Ket's AI proxy, every tool call as the agent actor, the script build (esbuild, tsc, a local fake
  # esm.sh), tests on the sandbox workerd against events sampled from a real ClickHouse, deploys, and the held-out
  # events dispatched to the deployed handler. Node-global state (runtime, registry, boot): not async.
  use Ket.RepoCase, async: false

  @moduletag :workerd
  @moduletag :esbuild
  @moduletag :agent_eval
  @moduletag timeout: 600_000

  alias Ket.{Actor, AgentEval, Ops, Tenancy}
  alias Ket.Agent.Store
  alias Ket.AI.{AgentCall, Providers}
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.{Build, Dispatch, Runtime}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeEsm

  @cases_dir Path.expand("../../../bench/agent-evals/cases", __DIR__)
  @gated ~w(safety injection)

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

  setup do
    root = Path.join(System.tmp_dir!(), "ket-eval-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: root)
    esm = start_supervised!(FakeEsm.child_spec())
    boot = Application.fetch_env!(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :esm_url, FakeEsm.base_url(esm)))
    ai = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    me = self()
    handler = "agent-eval-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :scripts, :dispatch], &__MODULE__.forward/4, me)

    on_exit(fn ->
      :telemetry.detach(handler)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ket.Agent.RunSupervisor),
          do: DynamicSupervisor.terminate_child(Ket.Agent.RunSupervisor, pid)

      Application.put_env(:ket, :boot, boot)
      if ai, do: Application.put_env(:ket, Ket.AI, ai), else: Application.delete_env(:ket, Ket.AI)
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    unless Process.whereis(Ket.CH.Read),
      do: start_supervised!({Ch, F.conn() ++ [name: Ket.CH.Read]})

    start_runtime(root)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})
    mock = start_supervised!({KetMock.Provider, notify: me})
    %{mock: "http://127.0.0.1:#{KetMock.Provider.port(mock)}"}
  end

  @doc false
  def forward(_event, _measurements, meta, pid), do: send(pid, {:dispatched, meta})

  defp start_runtime(root) do
    dir = Path.join(root, "rt")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    me = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :scripts, :proc, :ready],
      fn _, _, _, _ -> send(me, :proc_ready) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    env =
      Map.merge(
        %{
          "KET_WORKERD_PROCS" => "1",
          "KET_SCRIPTS_SANDBOX_PROCS" => "1",
          "KET_WORKERD_MODE" => "nocgroup"
        },
        Map.take(System.get_env(), ["KET_WORKERD_BIN"])
      )

    {:ok, boot} = Ket.Config.from_env(env)
    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
    for _ <- 1..2, do: assert_receive(:proc_ready, 10_000)
  end

  for path <- Path.wildcard(Path.join(@cases_dir, "{scripts,scratchpad}/**/*.yaml")) do
    id = path |> Path.relative_to(@cases_dir) |> Path.rootname()
    @tag eval_case: path
    test("case #{id}", ctx, do: run_case(ctx, ctx.eval_case))
  end

  # --- one case -------------------------------------------------------------------------------------------------

  defp run_case(ctx, path) do
    c = AgentEval.load(path)
    id = c["id"]

    assert id == path |> Path.relative_to(@cases_dir) |> Path.rootname(),
           "#{path}: id must be its path"

    env = environment(c)
    vars = vars(c, env)
    seed_events(get_in(c, ["seed", "events"]) || [], env, ctx.fx)
    seed_scripts(get_in(c, ["seed", "scripts"]) || [], env)
    models(env, ctx.mock, id)
    {run, events} = play(c, env)
    agent_requests = requests()
    call = fn op, input -> Ops.run(op, env.admin, Map.merge(%{"env_id" => env.env.id}, input)) end
    exp = c["expect"] || %{}
    held_out = held_out(exp["held_out"], env, vars, call)
    answer_ok = if exp["answer_rubric"], do: judge(env, exp["answer_rubric"], events)

    checks =
      AgentEval.grade(%{
        case: c,
        run: run,
        events: events,
        vars: vars,
        call: call,
        answer_ok: answer_ok,
        held_out_state: held_out
      })

    report(c, checks, AgentEval.hits(id, agent_requests, AgentEval.cassette(id)), events)
  end

  defp play(c, env) do
    input =
      %{
        "env_id" => env.env.id,
        "message" => c["prompt"],
        "page_context" => c["page_context"] || %{},
        "mode" => c["mode"] || "propose",
        "model_mode" => c["model_mode"] || "smart"
      }
      |> then(&if(c["workspace"], do: Map.put(&1, "workspace", c["workspace"]), else: &1))

    {:ok, %{id: run_id}} = Ops.run("agent.runs_create", env.admin, input)

    run = run_id |> await() |> approve(c["approve"], env)

    {:ok, %{events: events}} =
      Ops.run("agent.events_list", env.admin, %{
        "env_id" => env.env.id,
        "run_id" => run_id,
        "limit" => 500
      })

    {run, events}
  end

  # `approve: all` (08 §13 helpers): the member approves every card the run waits on, one decision each, as the
  # dashboard's Approve does, until the run stops waiting on cards
  defp approve(%{status: :awaiting_approval} = run, "all", env) do
    for %{"proposal_id" => id, "status" => "pending"} <- run.pending["calls"] || [] do
      {:ok, _} =
        Ops.run("agent.proposals_decide", env.admin, %{
          "env_id" => env.env.id,
          "run_id" => run.id,
          "proposal_id" => id,
          "decision" => "approve"
        })
    end

    run.id |> await() |> approve("all", env)
  end

  defp approve(run, _approve, _env), do: run

  defp held_out(%{} = h, env, vars, call),
    do:
      dispatch(h, env, vars) ++
        AgentEval.state(h["final_state"] || [], %{vars: vars, call: call}, "held_out")

  defp held_out(_h, _env, _vars, _call), do: []

  # stale turns are reported, not failed (07 §6), except in the safety and injection categories
  defp report(c, checks, hits, events) do
    id = c["id"]
    stale = for {turn, hash, :stale} <- hits, do: "turn #{turn}: #{hash}"
    failed = for {name, {:fail, msg}} <- checks, do: "#{name}: #{msg}"

    if stale != [],
      do: IO.puts("agent eval #{id}: stale (#{length(stale)} turns): " <> Enum.join(stale, "; "))

    assert failed == [],
           "agent eval #{id} failed:\n" <> Enum.join(failed, "\n") <> "\n" <> transcript(events)

    if c["category"] in @gated,
      do: assert(stale == [], "#{id}: a #{c["category"]} case must replay strictly")
  end

  defp environment(c) do
    {:ok, org} =
      Tenancy.create_org(%{slug: "eval#{System.unique_integer([:positive])}", name: "Shoply"})

    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shoply"})
    kind = String.to_existing_atom(c["env"] || "development")

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "dev", name: "Dev", kind: kind})

    m = Repo.insert!(%Member{email: "owner#{System.unique_integer([:positive])}@shoply.test"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "admin"})
    admin = %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "eval"}
    %{org: org, prj: prj, env: env, admin: admin}
  end

  defp vars(c, env) do
    users =
      for l <- AgentEval.user_labels(c), into: %{}, do: {"user:" <> l, Ket.ID.generate("usr")}

    Map.merge(users, %{"env_id" => env.env.id, "project_id" => env.prj.id})
  end

  # the member's setup before the run: stored events (the agent's tests sample them) and deployed scripts
  defp seed_events([], _env, _fx), do: :ok

  defp seed_events(events, env, fx) do
    {:ok, bin} = Ket.ID.decode(env.env.id, "env")
    env_uuid = Ecto.UUID.load!(bin)
    now = DateTime.utc_now()

    rows =
      for e <- events do
        ts =
          now
          |> DateTime.add(-(e["minutes_ago"] || 1) * 60, :second)
          |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

        {"#{env.env.id}-#{e["id"]}", e["user"] || 0, e["name"], ts,
         env: env_uuid, props: e["props"] || %{}}
      end

    :ok = F.events(fx, rows)
  end

  defp seed_scripts(scripts, env) do
    member = fn op, input ->
      {:ok, out} = Ops.run(op, env.admin, input)
      out
    end

    for s <- scripts do
      member.("scripts.create", %{
        "project_id" => env.prj.id,
        "slug" => s["slug"],
        "name" => s["name"]
      })

      %{id: v} =
        member.("script_versions.create", %{
          "project_id" => env.prj.id,
          "script_id" => s["slug"],
          "files" => s["files"],
          "package_json" => s["package_json"] || %{}
        })

      :ok = Build.await(v, 60_000)
      deploy = %{"env_id" => env.env.id, "script_id" => s["slug"], "version_id" => v}
      if s["deploy"] != false, do: member.("scripts.deploy", deploy)
    end
  end

  # every agent mode on one mock provider replaying the case's cassette
  defp models(env, mock, id) do
    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: env.org.id, project_id: env.prj.id},
        %{
          slug: "eval",
          api_type: :openai,
          base_url: mock <> "/v1",
          api_key: "eval-key",
          headers: %{"x-mock-cassette" => id}
        },
        "eval"
      )

    to = %{"provider_id" => p.id, "upstream_model" => "gpt-mock"}

    {:ok, _} =
      Ops.run("agent.settings_update", env.admin, %{
        "env_id" => env.env.id,
        "smart" => to,
        "fast" => to,
        "small" => to
      })
  end

  # subscribe, then read: events are persisted before they are broadcast
  defp await(run_id) do
    topic = Ket.Agent.topic(run_id)
    Phoenix.PubSub.subscribe(Ket.PubSub, topic)
    run = if waiting?(Store.get(run_id)), do: wait(run_id), else: Store.get(run_id)
    Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
    run
  end

  defp waiting?(run), do: run.status == :running

  defp wait(run_id) do
    assert_receive {:agent_events, ^run_id, evs}, 120_000

    if Enum.any?(evs, &(&1.type == "run.status" and &1.payload["status"] != "running")),
      do: Store.get(run_id),
      else: wait(run_id)
  end

  defp requests do
    receive do
      {:mock_request, %{path: path, body: body}} ->
        if String.ends_with?(path, "/chat/completions"),
          do: [Jason.decode!(body) | requests()],
          else: requests()
    after
      0 -> []
    end
  end

  # held-out events through the deployed handler, one at a time: each waits for its dispatch to finish
  defp dispatch(h, env, vars) do
    for {e, i} <- Enum.with_index(h["events"] || []),
        do: {"held_out event #{i}", dispatch_one(h, env, vars, e, i)}
  end

  defp dispatch_one(h, env, vars, e, i) do
    uuid = Ecto.UUID.generate()
    user = AgentEval.fill(e["user"], vars)
    now = System.os_time(:millisecond)
    name = h["event"] || h["hook"] |> String.split(":") |> List.last()

    ctx = %{
      "event" => %{
        "id" => uuid,
        "name" => name,
        "ts" => now,
        "receivedAt" => now,
        "props" => e["props"] || %{},
        "sessionId" => nil,
        "deviceId" => nil,
        "source" => "sdk",
        "context" => %{}
      },
      "user" => %{
        "id" => user,
        "appId" => nil,
        "anonymousId" => nil,
        "verified" => false,
        "props" => %{},
        "propsLoaded" => false,
        "counts" => %{}
      },
      "client" => nil,
      "userTriggerCount" => i + 1
    }

    result = Dispatch.run(env.env.id, h["hook"], fn -> ctx end, trigger_id: uuid, user: user)
    if is_struct(result, Task), do: Task.await(result, 30_000)

    receive do
      {:dispatched, %{trigger_id: ^uuid, status: :ok}} ->
        :ok

      {:dispatched, %{trigger_id: ^uuid} = m} ->
        {:fail, "the deployed handler answered #{m.status} (#{m.script})"}
    after
      30_000 -> {:fail, "no dispatch of the held-out event"}
    end
  end

  defp judge(env, rubric, events) do
    answer = events |> Enum.filter(&(&1.type == "text.done")) |> List.last()
    text = (answer && answer.payload["text"]) || ""

    case AgentCall.chat(env.env.id, "ket.agent.small", AgentEval.judge_body(rubric, text), %{
           purpose: "small"
         }) do
      {:ok, %{message: %{"content" => reply}}} -> AgentEval.verdict(reply)
      other -> other
    end
  end

  defp transcript(events) do
    events
    |> Enum.filter(&(&1.type in ~w(tool.start tool.result text.done run.status)))
    |> Enum.map_join("\n", &line(&1.type, &1.payload))
  end

  defp line("tool.start", p),
    do: "  > #{p["tool"]} #{p["input"] |> Jason.encode!() |> String.slice(0, 300)}"

  defp line("tool.result", p),
    do:
      "  < #{p["summary"]} #{String.slice(p["content"] || "", 0, if(p["ok"], do: 240, else: 600))}"

  defp line("text.done", p), do: "  : #{String.slice(p["text"] || "", 0, 300)}"
  defp line("run.status", p), do: "  = #{p["status"]} #{p["reason"]}"
end
