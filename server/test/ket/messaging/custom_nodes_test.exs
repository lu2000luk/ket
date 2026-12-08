defmodule Ket.Messaging.CustomNodesTest do
  # Custom journey nodes (roadmap #219, 05 §11.1.1, R-28) through a deployed Elixir hook module: the definition
  # in the manifest and the registry, the palette (`journeys.node_types`), publish checks (settings, bindings,
  # ports, output reads), sync runs routed by port with `nodes.<id>.output` and `setVar`, the error port and
  # `on_error`, durable runs in their own job with retries, the test-mode execution trace and `schema_mismatch`.
  # Oban, the loader and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Messaging.Enrollment
  alias Ket.Messaging.Jobs.Node, as: NodeJob
  alias Ket.Messaging.Journeys.{CustomNodes, Graph}
  alias Ket.Ops
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks, JourneyNode, Manifest}
  alias Ket.Scripts.ElixirHooks.Loader
  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir

  @hook """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        {"journeys.node:lead_score",
         node: %{
           name: "Lead score",
           icon: "gauge",
           input: %{
             type: "object",
             required: ["plan"],
             properties: %{plan: %{type: "string"}, min: %{type: "number", default: 50}}
           },
           outputs: ["hot", "cold", "error"],
           output: %{type: "object", properties: %{score: %{type: "number"}}},
           execution: "sync"
         }},
        {"journeys.node:strict",
         node: %{name: "Strict", output: %{type: "object", properties: %{n: %{type: "integer"}}}, execution: "sync"}},
        {"journeys.node:flaky", node: %{name: "Flaky", maxAttempts: 2}}
      ]

    @impl true
    def capabilities, do: []

    @impl true
    def handle("journeys.node:lead_score", ctx, _api) do
      send(:persistent_term.get({:ket_custom_nodes_test, :pid}), {:ran, ctx["input"], ctx["testMode"]})

      case ctx["input"]["plan"] do
        "boom" ->
          raise "scoring is down"

        "badport" ->
          {:ok, %{"port" => "warm"}, []}

        plan ->
          score = if plan == "pro", do: 90, else: 10
          port = if score >= ctx["input"]["min"], do: "hot", else: "cold"

          {:ok, %{"port" => port, "data" => %{"score" => score}},
           [%{"t" => "journeys.set_var", "key" => "tier", "value" => plan}]}
      end
    end

    def handle("journeys.node:strict", _ctx, _api), do: {:ok, %{"port" => "next", "data" => %{"n" => "x"}}, []}

    def handle("journeys.node:flaky", ctx, _api) do
      n = :ets.update_counter(:ket_custom_nodes_test, :attempts, 1, {:attempts, 0})
      send(:persistent_term.get({:ket_custom_nodes_test, :pid}), {:flaky, n, ctx["journey"]["node"]})
      if n == 1, do: raise("first attempt fails"), else: {:ok, %{"port" => "next", "data" => %{"n" => n}}, []}
    end
  end
  """

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    previous = Application.get_env(:ket, Ket.Messaging.Journeys)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    me = self()

    Application.put_env(:ket, Ket.Messaging.Journeys,
      profiles: fn _env, _usr -> %{props: %{"$email" => "u@example.com"}} end,
      emit: fn env, events -> send(me, {:emitted, env, events}) end
    )

    :persistent_term.put({:ket_custom_nodes_test, :pid}, me)

    if :ets.whereis(:ket_custom_nodes_test) == :undefined,
      do: :ets.new(:ket_custom_nodes_test, [:named_table, :public])

    :ets.delete_all_objects(:ket_custom_nodes_test)

    on_exit(fn ->
      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)

      if previous,
        do: Application.put_env(:ket, Ket.Messaging.Journeys, previous),
        else: Application.delete_env(:ket, Ket.Messaging.Journeys)

      for e <- Loader.entries(), e.kind == :version, do: Loader.unload(e.key)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    c = ConnectorsFixture.tenancy()
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    {:ok, v} =
      ElixirHooks.create(
        %{target | env_id: nil},
        %{slug: "scoring", files: %{"hooks.ex" => @hook}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(c.project, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_scoring"}, script: "scoring")

    :ok =
      Dispatch.install(c.env, %{version: 1, project_id: c.project, org_id: c.org, hooks: hooks})

    Map.merge(c, %{hooks: hooks, u1: Ket.ID.derive_user(c.env, :app_user, "u1")})
  end

  # --- helpers --------------------------------------------------------------------------------------------------------

  defp graph(start, nodes, extra \\ %{}),
    do:
      Map.merge(
        %{
          "schema" => 1,
          "trigger" => %{"type" => "api"},
          # one test user goes through a journey several times
          "entry" => %{"reentry" => "after_exit"},
          "start" => start,
          "nodes" => nodes
        },
        extra
      )

  defp score_graph(extra \\ %{}) do
    graph(
      "n1",
      %{
        "n1" => %{
          "type" => "custom",
          "node" => "lead_score",
          "settings" => %{"plan" => "{{ vars.plan }}"},
          "ports" => %{"hot" => "n2", "cold" => nil, "error" => "n3"}
        },
        "n2" => %{
          "type" => "branch",
          "cases" => [%{"if" => "nodes.n1.output.score > 50", "next" => "n4"}],
          "else" => nil
        },
        "n3" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "scoring_failed",
          "value" => true,
          "next" => nil
        },
        "n4" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "hot_lead",
          "value" => true,
          "next" => nil
        }
      },
      extra
    )
  end

  defp live!(c, key, g) do
    {:ok, _} =
      Ops.run("journeys.create", c.admin, %{env_id: c.env, key: key, name: key, draft: g})

    {:ok, %{version: %{version: 1}}} =
      Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: key})

    :ok
  end

  defp enroll!(c, key, vars) do
    {:ok, %{status: "enrolled", enrollment_id: id}} =
      Ops.run("journeys.enroll", c.admin, %{
        env_id: c.env,
        journey: key,
        user: %{app_id: "u1"},
        vars: vars
      })

    id
  end

  defp drain(scheduled? \\ false),
    do: Oban.drain_queue(queue: :messaging, with_scheduled: scheduled?, with_recursion: true)

  defp enr(id), do: Repo.get!(Enrollment, id)

  defp retry_now,
    do:
      Repo.update_all(from(j in Oban.Job, where: j.worker == ^inspect(NodeJob)),
        set: [state: "available", scheduled_at: DateTime.utc_now()]
      )

  defp kv(c, key) do
    case Ket.UserKV.get(c.env, c.u1, key) do
      {:ok, %{value: v}} -> v
      _ -> nil
    end
  end

  defp errors(c, g) do
    {_, errors, _} = Graph.check(%{id: c.env, project_id: c.project}, g)
    for e <- errors, do: {e["node"], e["field"]}
  end

  # --- definitions ----------------------------------------------------------------------------------------------------

  test "a definition is normalized with its defaults and hashed independently of key order" do
    assert {:ok, d} = JourneyNode.normalize(%{"name" => "X"})

    assert %{
             "outputs" => ["next"],
             "execution" => "durable",
             "timeoutMs" => 30_000,
             "maxAttempts" => 3,
             "icon" => "puzzle",
             "input" => %{"type" => "object", "properties" => %{}}
           } = d

    a = %{
      "type" => "object",
      "properties" => %{"a" => %{"type" => "string"}, "b" => %{"type" => "number"}}
    }

    b = %{
      "properties" => %{"b" => %{"type" => "number"}, "a" => %{"type" => "string"}},
      "type" => "object"
    }

    {:ok, da} = JourneyNode.normalize(%{"name" => "X", "input" => a})
    {:ok, db} = JourneyNode.normalize(%{"name" => "Y", "input" => b})
    assert JourneyNode.schema_hash(da) == JourneyNode.schema_hash(db)

    for {bad, msg} <- [
          {%{}, ~r/name/},
          {%{"name" => "X", "execution" => "sync", "maxAttempts" => 3}, ~r/maxAttempts/},
          {%{"name" => "X", "execution" => "sync", "timeoutMs" => 60_000}, ~r/timeoutMs/},
          {%{"name" => "X", "outputs" => ["a", "a"]}, ~r/unique/},
          {%{"name" => "X", "outputs" => []}, ~r/outputs/},
          {%{"name" => "X", "input" => %{"type" => "array"}}, ~r/type object/},
          {%{
             "name" => "X",
             "input" => %{"type" => "object", "properties" => %{"f" => %{"type" => "null"}}}
           }, ~r/input.f/},
          {%{"name" => "X", "colour" => "red"}, ~r/unknown/}
        ] do
      {:error, m} = JourneyNode.normalize(bad)
      assert m =~ msg
    end
  end

  test "the manifest stores the normalized definition, needs one, and refuses .background" do
    node = %{"name" => "Lead score", "execution" => "sync"}

    assert {:ok, m, [row], _} =
             Manifest.check(%{
               "hooks" => [%{"id" => "journeys.node:lead", "options" => %{"node" => node}}]
             })

    assert %{"node" => %{"timeoutMs" => 5_000, "maxAttempts" => 1}, "timeoutMs" => 5_000} =
             hd(m["hooks"])["options"]

    assert row.timeout_ms == 5_000

    for {hook, msg} <- [
          {%{"id" => "journeys.node:lead", "options" => %{}}, ~r/needs a node definition/},
          {%{"id" => "journeys.node:lead", "options" => %{"node" => %{"name" => ""}}},
           ~r/node: name/},
          {%{"id" => "journeys.node.background:lead", "options" => %{"node" => node}},
           ~r/background/},
          {%{"id" => "crash.report", "options" => %{"node" => node}},
           ~r/node is the journeys.node/}
        ] do
      assert {:error, [%{"message" => m} | _]} = Manifest.check(%{"hooks" => [hook]})
      assert m =~ msg
    end
  end

  test "the palette lists deployed custom nodes and the live journeys that use them", c do
    assert [lead] = Enum.filter(CustomNodes.list(c.env), &(&1.slug == "lead_score"))
    assert lead.script == "scoring" and lead.conflict == false

    :ok = live!(c, "score", score_graph())

    assert {:ok, %{node_types: types}} = Ops.run("journeys.node_types", c.admin, %{env_id: c.env})
    assert %{type: "wait", custom: false} = hd(types)
    custom = for %{custom: true} = t <- types, into: %{}, do: {t.node, t}
    assert Map.keys(custom) |> Enum.sort() == ~w(flaky lead_score strict)

    assert %{
             outputs: ["hot", "cold", "error"],
             fields: ["min", "plan"],
             execution: "sync",
             icon: "gauge",
             used_by: [%{journey_key: "score", node: "n1", version: 1, status: "current"}]
           } = custom["lead_score"]

    assert custom["flaky"].used_by == [] and custom["flaky"].max_attempts == 2
  end

  # --- publish checks -------------------------------------------------------------------------------------------------

  test "publish checks settings, bindings, ports and output reads", c do
    assert errors(c, score_graph()) == []

    bad = fn path, value -> put_in(score_graph(), ["nodes" | path], value) end

    assert {"n1", "ports.cold"} in errors(
             c,
             bad.(["n1", "ports"], %{"hot" => "n2", "error" => nil})
           )

    assert {"n1", "ports.warm"} in errors(c, bad.(["n1", "ports", "warm"], nil))
    assert {"n1", "settings.plan"} in errors(c, bad.(["n1", "settings"], %{}))
    assert {"n1", "settings.nope"} in errors(c, bad.(["n1", "settings", "nope"], 1))
    assert {"n1", "settings.min"} in errors(c, bad.(["n1", "settings", "min"], "many"))

    assert {"n1", "settings.plan"} in errors(
             c,
             bad.(["n1", "settings", "plan"], "{{ secrets.key }}")
           )

    assert {"n1", "settings.plan"} in errors(c, bad.(["n1", "settings", "plan"], "{{ vars.plan "))

    reads_missing = bad.(["n2", "cases"], [%{"if" => "nodes.n1.output.nope > 1", "next" => "n4"}])
    assert {"n2", "cases"} in errors(c, reads_missing)

    reads_builtin = bad.(["n2", "cases"], [%{"if" => "nodes.n3.output.x > 1", "next" => "n4"}])
    assert {"n2", "cases"} in errors(c, reads_builtin)

    assert {"n1", "node"} in errors(c, bad.(["n1", "node"], "nope"))

    # the compiled node pins the hash and the output fields later nodes read
    {compiled, [], _} = Graph.check(%{id: c.env, project_id: c.project}, score_graph())

    assert %{"used_fields" => ["score"], "schema_hash" => h, "execution" => "sync"} =
             compiled["nodes"]["n1"]

    assert h ==
             JourneyNode.schema_hash(
               hd(Enum.filter(CustomNodes.list(c.env), &(&1.slug == "lead_score"))).def
             )
  end

  # --- runs -------------------------------------------------------------------------------------------------------

  test "a sync node routes by port, stores its output and setVar, and a branch reads it", c do
    :ok = live!(c, "score", score_graph())
    id = enroll!(c, "score", %{"plan" => "pro"})
    drain()

    assert_received {:ran, %{"plan" => "pro", "min" => 50}, false}
    e = enr(id)
    assert e.state == "completed"
    assert e.vars["nodes"]["n1"] == %{"output" => %{"score" => 90}}
    assert e.vars["tier"] == "pro"
    assert kv(c, "hot_lead") == true

    assert_received {:emitted, _,
                     [
                       %{
                         "properties" => %{
                           "$node" => "n1",
                           "$port" => "hot",
                           "$node_type" => "custom"
                         }
                       }
                     ]}

    # cold ends the enrollment (port wired to null)
    id = enroll!(c, "score", %{"plan" => "free"})
    drain()

    assert %{state: "completed", vars: %{"nodes" => %{"n1" => %{"output" => %{"score" => 10}}}}} =
             enr(id)
  end

  test "a failed handler or an undeclared port takes the error port with the error in vars", c do
    :ok = live!(c, "score", score_graph())

    for {plan, code} <- [{"boom", "handler_failed"}, {"badport", "invalid_port"}] do
      id = enroll!(c, "score", %{"plan" => plan})
      drain()
      e = enr(id)
      assert e.state == "completed"
      assert %{"error" => %{"code" => ^code}} = e.vars["nodes"]["n1"]
    end

    assert kv(c, "scoring_failed") == true
  end

  test "without an error port the journey's on_error applies (data failing the output schema)",
       c do
    g =
      graph(
        "s",
        %{"s" => %{"type" => "custom", "node" => "strict", "ports" => %{"next" => nil}}},
        %{"on_error" => "exit"}
      )

    :ok = live!(c, "strict", g)
    id = enroll!(c, "strict", %{})
    drain()
    assert enr(id).state == "exited"
  end

  test "a durable node runs in its own job and is retried until it succeeds", c do
    g =
      graph("f", %{
        "f" => %{"type" => "custom", "node" => "flaky", "ports" => %{"next" => "done"}},
        "done" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "flaky_done",
          "value" => true,
          "next" => nil
        }
      })

    :ok = live!(c, "flaky", g)
    id = enroll!(c, "flaky", %{})

    # the step parks the enrollment on the node and queues the node job with the definition's attempts
    Oban.drain_queue(queue: :messaging, with_recursion: false)
    assert %{state: "waiting", waiting_for: "node:f", step_seq: seq} = enr(id)

    assert [%Oban.Job{max_attempts: 2, args: %{"step_seq" => ^seq, "node" => "f"}}] =
             Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(NodeJob)))

    # the watchdog step sits hours out; run only the node job's attempts
    assert %{next_at: %DateTime{}} = enr(id)
    drain()
    retry_now()
    drain()
    assert_received {:flaky, 1, "f"}
    assert_received {:flaky, 2, "f"}
    e = enr(id)
    assert e.state == "completed"
    assert e.vars["nodes"]["f"]["output"] == %{"n" => 2}
    assert kv(c, "flaky_done") == true
  end

  test "a durable node whose job is lost takes the error route at the watchdog deadline", c do
    g =
      graph("f", %{"f" => %{"type" => "custom", "node" => "flaky", "ports" => %{"next" => nil}}})

    :ok = live!(c, "lost", g)
    id = enroll!(c, "lost", %{})
    Oban.drain_queue(queue: :messaging, with_recursion: false)
    assert %{waiting_for: "node:f", next_at: deadline} = enr(id)
    assert DateTime.diff(deadline, DateTime.utc_now(), :hour) >= 4

    # the last attempt died with its node: the job is discarded without moving the enrollment
    Repo.delete_all(from(j in Oban.Job, where: j.worker == ^inspect(NodeJob)))
    drain(true)
    refute_received {:flaky, _, _}
    assert %{state: "failed", waiting_for: nil} = enr(id)
  end

  test "settings bindings evaluate only the flags they read" do
    settings = %{"a" => "{{ flags.max_discount }}", "b" => "{{ flags.tier | upcase }}", "c" => 3}
    assert Enum.sort(CustomNodes.flag_keys(settings)) == ["max_discount", "tier"]
    assert CustomNodes.flag_keys(%{"a" => "{{ vars.plan }}"}) == []
  end

  test "test mode records each custom node run for the execution view", c do
    {:ok, _} =
      Ops.run("journeys.create", c.admin, %{
        env_id: c.env,
        key: "t",
        name: "T",
        draft: score_graph()
      })

    assert {:ok, %{enrollment_id: id}} =
             Ops.run("journeys.test", c.admin, %{
               env_id: c.env,
               id: "t",
               user: %{app_id: "u1"},
               vars: %{"plan" => "pro"}
             })

    drain()
    assert_received {:ran, _, true}

    assert {:ok, %{state: "completed", trace: [run | _]}} =
             Ops.run("journeys.test_run", c.admin, %{env_id: c.env, id: id})

    assert %{
             "node" => "n1",
             "type" => "custom",
             "port" => "hot",
             "input" => %{"plan" => "pro", "min" => 50},
             "data" => %{"score" => 90}
           } = run

    assert is_integer(run["duration_ms"])
  end

  test "a redeploy that removes a wired port is a schema_mismatch on the error port", c do
    :ok = live!(c, "score", score_graph())

    [h] = c.hooks["journeys.node:lead_score"]
    changed = %{h.node | "outputs" => ["cold", "error"]}
    hooks = Map.put(c.hooks, "journeys.node:lead_score", [%{h | node: changed}])

    :ok =
      Dispatch.install(c.env, %{version: 2, project_id: c.project, org_id: c.org, hooks: hooks})

    {:ok, %{node_types: types}} = Ops.run("journeys.node_types", c.admin, %{env_id: c.env})
    assert [%{status: "mismatch"}] = Enum.find(types, &(&1[:node] == "lead_score")).used_by

    id = enroll!(c, "score", %{"plan" => "pro"})
    drain()
    refute_received {:ran, _, _}
    assert %{"error" => %{"code" => "schema_mismatch"}} = enr(id).vars["nodes"]["n1"]
  end

  test "the idempotency key is the step's, the same on every attempt" do
    e = %{id: "enr_1", step_seq: 4}
    expected = :sha256 |> :crypto.hash("enr_1|n7|4") |> Base.encode16(case: :lower)
    assert CustomNodes.idempotency_key(e, "n7") == expected

    refute CustomNodes.idempotency_key(e, "n7") ==
             CustomNodes.idempotency_key(%{e | step_seq: 5}, "n7")
  end

  test "bindings are coerced to the field type" do
    assert CustomNodes.coerce("42", %{"type" => "integer"}) == 42
    assert CustomNodes.coerce("4.5", %{"type" => "number"}) == 4.5
    assert CustomNodes.coerce("true", %{"type" => "boolean"}) == true
    assert CustomNodes.coerce(~s({"a":1}), %{"type" => "object"}) == %{"a" => 1}
    assert CustomNodes.coerce("x", %{"type" => "integer"}) == nil

    assert CustomNodes.refs("nodes.n7.output.score and {{ nodes.a-b.output.x }}") == [
             {"n7", "score"},
             {"a-b", "x"}
           ]
  end
end
