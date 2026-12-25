Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIEvalsTest do
  # AI evals end to end (04 §15.3, §25.8, #168) against bench/mock-provider and a fresh ClickHouse database: a run
  # over a fixture dataset scored by every evaluator kind (the script kind as a deployed Elixir hook) within its cost
  # cap, prompt version comparison, and online sampling through the real AI listener writing ai_eval_results rows.
  # Shares the AI snapshot, Oban and the hook registry: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Catalog, Providers}
  alias Ket.Analytics.CH.Migrator
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Tenancy.{Member, Membership}

  @path Path.expand("../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @ch [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :a168_ch

  @hook """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"ai.eval.score", []}]

    @impl true
    def capabilities, do: []

    # longer answers score 1, short ones 0.5
    @impl true
    def handle("ai.eval.score", ctx, _api) do
      n = String.length(ctx["output"] || "")
      {:ok, %{"score" => if(n > 4, do: 1, else: 0.5), "reason" => "length \#{n}"}, []}
    end
  end
  """

  setup_all do
    db = "a168_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, c} = Ch.start_link(@ch)

    Migrator.run(c,
      database: db,
      path: @path,
      canon_fn: "ket_canon_#{db}",
      dict_user: "ket",
      dict_password: "ket"
    )

    GenServer.stop(c)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(@ch)
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
      Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}")
    end)

    %{db: db}
  end

  setup %{db: db} do
    start_supervised!(
      {Ch, @ch ++ [name: @pool, database: db, settings: [async_insert: 0, wait_end_of_query: 1]]}
    )

    previous = Application.get_env(:ket, Ket.AI)
    previous_evals = Application.get_env(:ket, Ket.AI.Evals)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    Application.put_env(:ket, Ket.AI.Evals, write_conn: @pool, read_conn: @pool)
    Catalog.invalidate()
    test_pid = self()
    handler = "ai-evals-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)
      Catalog.invalidate()

      for {k, v} <- [{Ket.AI, previous}, {Ket.AI.Evals, previous_evals}] do
        if v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k)
      end
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    target = %{org_id: org.id, project_id: prj.id}

    {:ok, %{row: oai}} =
      Providers.create(
        target,
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "k"},
        "t"
      )

    # 1 micro-USD per token in and out
    for m <- ["gpt;echo=1", "judge"] do
      {:ok, _} = Providers.set_direct(env.id, oai.id, m, true, :cancel)

      {:ok, _} =
        Catalog.override(prj.id, oai.id, m, %{
          "kind" => "chat",
          "price_input" => 1_000_000,
          "price_output" => 1_000_000
        })
    end

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    %{
      org: org.id,
      prj: prj.id,
      env: env.id,
      port: port,
      sk: sk,
      target: target,
      actor: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    }
  end

  @doc false
  def forward_event(_event, _m, meta, pid), do: send(pid, {:ai, meta})

  defp run(c, op, params) do
    {:ok, out} = Ops.run(op, c.actor, params)
    out
  end

  defp deploy_hook(c) do
    {:ok, v} =
      ElixirHooks.create(c.target, %{slug: "scorer", files: %{"hooks.ex" => @hook}}, "mem_t")

    {:ok, _} = ElixirHooks.load(c.prj, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_eval"})
    :ok = Dispatch.install(c.env, %{version: 1, project_id: c.prj, org_id: c.org, hooks: hooks})
  end

  defp evaluators(c) do
    schema = %{
      "type" => "object",
      "properties" => %{"n" => %{"type" => "integer"}},
      "required" => ["n"]
    }

    for {slug, kind, config} <- [
          {"exact", "exact", %{}},
          {"has-a", "regex", %{"pattern" => "a"}},
          {"says-a", "contains", %{"values" => ["a"]}},
          {"json", "json_schema", %{"schema" => schema}},
          {"judge", "llm_judge", %{"rubric" => "Pass when it answers.", "model" => "oai/judge"}},
          {"script", "script", %{"min" => 4}}
        ] do
      run(c, "ai_evaluators.create", %{
        "project_id" => c.prj,
        "slug" => slug,
        "kind" => kind,
        "config" => config
      })
    end
  end

  defp start_run(c, extra) do
    r =
      run(
        c,
        "ai_eval_runs.create",
        Map.merge(
          %{
            "env_id" => c.env,
            "dataset" => "fixtures",
            "subjects" => [%{"model" => "oai/gpt;echo=1"}],
            "evaluators" => ~w(exact has-a says-a json judge script),
            "params" => %{"max_tokens" => 8},
            "cost_cap_micros" => 1_000_000
          },
          extra
        )
      )

    assert %{success: 1} = Oban.drain_queue(queue: :ai_async)
    run(c, "ai_eval_runs.get", %{"env_id" => c.env, "id" => r.id})
  end

  defp results(c, filter) do
    run(c, "ai_eval_results.list", Map.merge(%{"env_id" => c.env, "limit" => 200}, filter)).results
  end

  defp drain_events(acc \\ []) do
    receive do
      {:ai, meta} -> drain_events([meta | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a run over a fixture dataset scores with every evaluator kind within its cost cap", c do
    deploy_hook(c)
    es = evaluators(c)
    ids = Map.new(es, &{&1.slug, &1.id})

    # the echo model answers the last user message: expected = input
    items =
      for text <- ["alpha", "beta", ~s({"n": 1}), "dark"],
          do: %{"input" => text, "expected" => text}

    run(c, "ai_eval_datasets.create", %{
      "project_id" => c.prj,
      "slug" => "fixtures",
      "items" => items
    })

    r = start_run(c, %{})
    assert r.status == "completed" and r.items_done == 4 and r.items_total == 4
    assert r.cost_micros > 0 and r.cost_micros <= r.cost_cap_micros
    s = r.summary["0"]

    for {slug, id} <- ids, do: assert(s[id]["scored"] == 4, "#{slug} scored every item")
    assert s[ids["exact"]]["passed"] == 4
    assert s[ids["has-a"]]["passed"] == 3
    assert s[ids["says-a"]]["passed"] == 3
    assert s[ids["json"]]["passed"] == 1
    assert s[ids["judge"]]["passed"] == 4
    # the hook scores outputs over 4 characters 1 (alpha, the JSON item), the others 0.5
    assert s[ids["script"]]["mean"] == 0.75

    rows = results(c, %{"run_id" => r.id})
    assert length(rows) == 24
    judge = Enum.find(rows, &(&1.evaluator_kind == "llm_judge"))

    assert judge.reason =~ "judge: pass" and judge.eval_cost_micros > 0 and
             judge.subject_cost_micros > 0

    assert Enum.find(rows, &(&1.evaluator_kind == "script")).reason =~ "length"
    assert Enum.all?(rows, &(&1.subject == "oai/gpt;echo=1" and &1.item_id =~ "dsi_"))

    # subject and judge calls are request rows of origin ket_feature, purpose eval
    events = drain_events()
    assert Enum.count(events, &(&1.purpose == "eval")) == 8

    # the same run capped at what the whole run cost: the reservation stops it early, never over the cap
    capped = start_run(c, %{"cost_cap_micros" => r.cost_micros})
    assert capped.status == "capped"
    assert capped.items_done in 1..3
    assert capped.cost_micros <= r.cost_micros
    assert length(results(c, %{"run_id" => capped.id})) == capped.items_done * 6

    # a page of results
    page = run(c, "ai_eval_results.list", %{"env_id" => c.env, "run_id" => r.id, "limit" => 10})
    assert length(page.results) == 10 and is_binary(page.next)

    page2 =
      run(c, "ai_eval_results.list", %{
        "env_id" => c.env,
        "run_id" => r.id,
        "limit" => 20,
        "after" => page.next
      })

    assert length(page2.results) == 14 and page2.next == nil
  end

  test "prompt v2 vs v1 on one dataset", c do
    run(c, "ai_evaluators.create", %{
      "project_id" => c.prj,
      "slug" => "exact",
      "kind" => "exact",
      "config" => %{}
    })

    run(c, "ai_prompts.create", %{
      "project_id" => c.prj,
      "slug" => "echo",
      "template" => [%{"role" => "user", "content" => "Q: {{q}}"}],
      "model" => "oai/gpt;echo=1"
    })

    run(c, "ai_prompts.create_version", %{
      "project_id" => c.prj,
      "prompt" => "echo",
      "template" => [%{"role" => "user", "content" => "{{q}}"}],
      "model" => "oai/gpt;echo=1"
    })

    items = for q <- ["x", "y"], do: %{"variables" => %{"q" => q}, "expected" => q}

    run(c, "ai_eval_datasets.create", %{
      "project_id" => c.prj,
      "slug" => "fixtures",
      "items" => items
    })

    r =
      start_run(c, %{
        "subjects" => [
          %{"prompt" => "echo", "version" => 2},
          %{"prompt" => "echo", "version" => 1}
        ],
        "evaluators" => ["exact"]
      })

    assert r.status == "completed" and r.items_done == 4
    [e] = r.evaluator_ids
    assert r.summary["0"][e]["passed"] == 2 and r.summary["0"][e]["mean"] == 1.0
    assert r.summary["1"][e]["passed"] == 0

    subjects =
      c |> results(%{"run_id" => r.id}) |> Enum.map(& &1.subject) |> Enum.uniq() |> Enum.sort()

    assert subjects == ["ket/prompt:echo@v1", "ket/prompt:echo@v2"]
  end

  defp chat(c, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}],
        JSON.encode!(body)
      )

    collect(conn, ref, %{status: nil, body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:data, ^ref, x}, {a, d} -> {%{a | body: a.body <> x}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, ad -> ad
      end)

    if done, do: Mint.HTTP.close(conn) && acc, else: collect(conn, ref, acc)
  end

  test "online evals score sampled live requests asynchronously", c do
    deploy_hook(c)

    run(c, "ai_evaluators.create", %{
      "project_id" => c.prj,
      "slug" => "greets",
      "kind" => "contains",
      "config" => %{"values" => ["hi"]}
    })

    run(c, "ai_evaluators.create", %{
      "project_id" => c.prj,
      "slug" => "script",
      "kind" => "script",
      "config" => %{}
    })

    o =
      run(c, "ai_online_evals.create", %{
        "env_id" => c.env,
        "name" => "all",
        "evaluators" => ["greets", "script"],
        "sample_rate" => 1
      })

    other =
      run(c, "ai_online_evals.create", %{
        "env_id" => c.env,
        "name" => "only judge",
        "evaluators" => ["greets"],
        "sample_rate" => 1,
        "models" => ["oai/judge"]
      })

    r = chat(c, %{model: "oai/gpt;echo=1", messages: [%{role: "user", content: "hi there"}]})
    assert r.status == 200

    r =
      chat(c, %{
        model: "oai/gpt;echo=1",
        stream: true,
        messages: [%{role: "user", content: "bye"}]
      })

    assert r.status == 200 and r.body =~ "data:"

    # one job per sampled request; the model filter of the other online eval matched neither
    # (they are queued after the response is sent)
    jobs =
      Enum.find_value(1..100, fn _ ->
        jobs = Repo.all(Oban.Job)
        if length(jobs) >= 2, do: jobs, else: Process.sleep(50) && nil
      end)

    assert jobs && length(jobs) == 2

    assert Enum.all?(
             jobs,
             &(&1.worker == "Ket.AI.Jobs.OnlineEval" and &1.args["online_eval_id"] == o.id)
           )

    assert %{success: 2} = Oban.drain_queue(queue: :ai_online)

    rows = results(c, %{"online_eval_id" => o.id})
    assert length(rows) == 4

    assert Enum.all?(
             rows,
             &(&1.run_id == nil and &1.request_id != nil and &1.subject == "oai/gpt;echo=1")
           )

    greets =
      rows
      |> Enum.filter(&(&1.evaluator_kind == "contains"))
      |> Enum.map(&{&1.output, &1.passed})
      |> Enum.sort()

    assert greets == [{"bye", false}, {"hi there", true}]
    assert results(c, %{"online_eval_id" => other.id}) == []

    # live responses are end-user content: a viewer (ai:read, no pii:read) sees them masked
    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org, member_id: viewer.id, role: "viewer"})
    va = %Actor{kind: :member, id: viewer.id, org_id: c.org, request_id: "req-v"}

    assert {:ok, %{results: masked}} =
             Ops.run("ai_eval_results.list", va, %{"env_id" => c.env, "online_eval_id" => o.id})

    assert length(masked) == 4 and Enum.all?(masked, &(&1.output == "[pii]"))
  end

  test "a run without max_tokens sends the 1024-token output cap it reserved", c do
    run(c, "ai_evaluators.create", %{
      "project_id" => c.prj,
      "slug" => "exact",
      "kind" => "exact",
      "config" => %{}
    })

    run(c, "ai_eval_datasets.create", %{
      "project_id" => c.prj,
      "slug" => "fixtures",
      "items" => [%{"input" => "alpha", "expected" => "alpha"}]
    })

    r = start_run(c, %{"params" => %{}, "evaluators" => ["exact"]})
    assert r.status == "completed"
    assert_received {:mock_request, %{body: body}}
    assert Jason.decode!(body)["max_tokens"] == 1024
  end
end
