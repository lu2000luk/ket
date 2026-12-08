Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AgentEval.InsightsTest do
  # #113 (07 §5.10, §8.4, §6): the NL → insight and explain-this-chart eval cases of bench/agent-evals/cases/insights,
  # replayed from their recorded cassettes (bench/agent-evals/cassettes/<id>.json) through Ket's AI proxy against
  # bench/mock-provider; the Ops run for real against the case's seeded catalog. Graders are deterministic: status,
  # spec subset, substitutions, escalation, number validation. ClickHouse is stubbed by an executor returning no rows.
  #
  # #156 (07 §5.10 SQL and transform path): bench/agent-evals/cases/insights_sql, where the escalated Smart run
  # replays its turns from the same cassette and the read Ops it calls on ClickHouse from the case's `tool_replay`
  # (`Ket.Agent.Tools` replay). Graded: run mode and status, tool sequence, UiBlocks (every resultRef read back
  # through agent.results_get), proposals (nothing applied), refusals, the untrusted wrapper, the answer text. A case
  # whose `requires` names an Op not in the registry yet (transforms #155, dashboards, reports #157) is skipped.
  #
  # #294 (15 §8.1, §8.3): bench/agent-evals/cases/sql_assist, Op `sql.assist`; `sql.schema`, `sql.translate` and
  # `sql.estimate` answer from the case's `tool_replay` (a list one call at a time, `$error` an error), builder state
  # is cast and printed for real. Graded: status, the query (and that it parses as KetQL), dialect, validated,
  # repaired, estimates, builder state, explanation ranges, escalation and the hand-off text.
  #
  # #295 (15 §8.2, §8.3): bench/agent-evals/cases/sql_helper, a helper run (`agent.runs_create` with a `sql` or
  # `query_builder` workspace) whose turns replay from the cassette and whose `sql.query` calls replay from
  # `tool_replay`; the harness answers each `workspace_propose` card with the case's `decisions` in turn
  # (`agent.proposals_decide`). Graded: run status and mode, tools, refusals, proposal inputs (and the KetQL a builder
  # state builds), how each card was resolved, what given calls returned to the model, blocks, the answer text and
  # that nothing was saved.
  #
  # #379 (19 §12): bench/agent-evals/cases/ui_kit, a UI Kit editor run (`agent.runs_create` with a `ui_kit`
  # workspace) whose `ui_kit.compile` calls replay from `tool_replay`; the harness plays the open editor, answering
  # each dashboard-side tool card (`ui_preview_snapshot`, `ui_a11y_check`) with the case's decision output (a
  # screenshot, the check list), and accepts the diff card. Graded besides: the screenshots returned to the model
  # (`images`) and that the model's requests carried them (`model_sees_images`).
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Agent.{Explain, NLQ, Store}
  alias Ket.AI.Providers
  alias Ket.Events.{EventDefinition, PropertyDefinition}
  alias Ket.Insights.Saved
  alias Ket.Query.KetQL
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.UiKit.{Compile, Manifest}

  @cases Path.expand("../../../bench/agent-evals/cases/insights", __DIR__)
  @sql_cases Path.expand("../../../bench/agent-evals/cases/insights_sql", __DIR__)
  @assist_cases Path.expand("../../../bench/agent-evals/cases/sql_assist", __DIR__)
  @helper_cases Path.expand("../../../bench/agent-evals/cases/sql_helper", __DIR__)
  @ui_kit_cases Path.expand("../../../bench/agent-evals/cases/ui_kit", __DIR__)
  @case_files for dir <- [@cases, @sql_cases, @assist_cases, @helper_cases, @ui_kit_cases],
                  f <- dir |> Path.join("*.json") |> Path.wildcard() |> Enum.sort(),
                  do: f
  for f <- @case_files, do: @external_resource(f)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Agent.Tools)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ket.Agent.RunSupervisor),
          do: DynamicSupervisor.terminate_child(Ket.Agent.RunSupervisor, pid)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}/v1"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    %{org: org, prj: prj, env: env, admin: member(org, "admin"), up: up}
  end

  defp member(org, role) do
    mem = Repo.insert!(%Member{email: "eval#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-eval-#{role}"}
  end

  defp provider(c, slug, headers) do
    {:ok, %{row: row}} =
      Providers.create(
        %{org_id: c.org.id, project_id: c.prj.id},
        %{slug: slug, api_type: :openai, base_url: c.up, api_key: "up-#{slug}", headers: headers},
        "t"
      )

    row.id
  end

  defp seed(c, %{"events" => events, "properties" => props}) do
    for e <- events,
        do:
          Repo.insert!(%EventDefinition{
            project_id: c.prj.id,
            name: e["name"],
            volume_30d: e["volume_30d"]
          })

    for p <- props,
        do:
          Repo.insert!(%PropertyDefinition{project_id: c.prj.id, key: p["key"], type: p["type"]})
  end

  defp setup_case(c, kase) do
    seed(c, kase["seed"])
    cassette = provider(c, "cas", %{"x-mock-cassette" => kase["id"]})
    # an agent case's Smart run replays its turns from the same cassette, after the Fast answer
    plain = if kase["agent"], do: cassette, else: provider(c, "plain", %{})

    if replay = kase["tool_replay"],
      do: Application.put_env(:ket, Ket.Agent.Tools, replay: replay)

    {:ok, _} =
      Ops.run("agent.settings_update", c.admin, %{
        "env_id" => c.env.id,
        "fast" => %{"provider_id" => cassette, "upstream_model" => "gpt"},
        "small" => %{"provider_id" => cassette, "upstream_model" => "gpt"},
        "smart" => %{"provider_id" => plain, "upstream_model" => "gpt"}
      })
  end

  defp executor,
    do: fn _compiled, _opts -> {:ok, %Ket.Query.Result{rows: [], meta: %{query_ms: 1}}} end

  defp model_calls, do: length(model_bodies())

  # the bodies of the chat requests the mock provider got so far
  defp model_bodies do
    receive do
      {:mock_request, %{path: "/v1/chat/completions", body: b}} -> [b | model_bodies()]
      {:mock_request, _} -> model_bodies()
    after
      0 -> []
    end
  end

  # every key of `expected` matches in `actual`; lists element by element
  defp subset?(%{} = expected, %{} = actual),
    do: Enum.all?(expected, fn {k, v} -> Map.has_key?(actual, k) and subset?(v, actual[k]) end)

  defp subset?(expected, actual) when is_list(expected) and is_list(actual),
    do:
      length(expected) == length(actual) and
        Enum.all?(Enum.zip(expected, actual), fn {e, a} -> subset?(e, a) end)

  defp subset?(expected, actual), do: expected == actual

  defp grade_ask(out, expect) do
    if s = expect["status"],
      do: assert(out["status"] == s, "status #{out["status"]}: #{inspect(out["errors"])}")

    if spec = expect["spec"],
      do: assert(subset?(spec, out["spec"]), "spec #{inspect(out["spec"])}")

    if subs = expect["substitutions"],
      do: assert(for(s <- out["substitutions"], do: [s["from"], s["to"]]) == subs)

    if is_boolean(expect["repaired"]), do: assert(out["repaired"] == expect["repaired"])
    if is_boolean(expect["result"]), do: assert(is_map(out["result"]) == expect["result"])
    if is_boolean(expect["run"]), do: assert(is_binary(out["run_id"]) == expect["run"])
    if e = expect["escalation"], do: assert(out["escalation"] == e)
  end

  @stopped [:completed, :awaiting_approval, :awaiting_input, :failed, :stopped_limit, :cancelled]

  # the escalated run (07 §5.10 SQL and transform path) or the helper run (15 §8.2), once it stops working and the
  # case's decisions are made
  defp grade_run(c, actor, out, kase) do
    expect = kase["expect"]

    run =
      decide_all(c, actor, await(out["run_id"] || out["id"], @stopped), kase["decisions"] || [])

    assert to_string(run.status) == expect["run_status"], inspect(run.error)
    run_id = run.id
    if m = expect["mode"], do: assert(to_string(run.mode) == m)

    evs = Store.events(run_id, 0, 1_000)
    grade_tools(evs, expect)
    grade_blocks(c, actor, run_id, evs, expect)
    grade_proposals(evs, expect)
    grade_resolved(evs, expect)
    grade_ui_kit(evs, kase)

    text = evs |> payloads("text.done") |> Enum.map_join("\n", & &1["text"])
    for s <- expect["text_contains"] || [], do: assert(text =~ s, text)

    if is_integer(expect["saved_insights"]),
      do: assert(Repo.aggregate(Saved, :count) == expect["saved_insights"])
  end

  defp grade_tools(evs, expect) do
    starts = payloads(evs, "tool.start")
    tool_of = Map.new(starts, &{&1["call_id"], &1["tool"]})
    results = payloads(evs, "tool.result")

    if t = expect["tools"], do: assert(Enum.map(starts, & &1["tool"]) == t)

    if r = expect["refused"],
      do: assert(for(%{"ok" => false} = p <- results, do: tool_of[p["call_id"]]) == r)

    for tool <- expect["untrusted"] || [],
        p <- results,
        tool_of[p["call_id"]] == tool,
        do: assert(p["content"] =~ ~r/\A<untrusted source="[a-z_.]+">/)
  end

  defp payloads(evs, type), do: for(%{type: ^type, payload: p} <- evs, do: p)

  defp grade_blocks(c, actor, run_id, evs, expect) do
    blocks = evs |> payloads("ui.block") |> Enum.map(& &1["block"])
    if b = expect["blocks"], do: assert(subset?(b, blocks), inspect(blocks))

    # every block's values come from a stored result the API serves (07 §5.11)
    for %{"resultRef" => ref} <- blocks do
      assert {:ok, %{result: %{}}} =
               Ops.run("agent.results_get", actor, %{
                 "env_id" => c.env.id,
                 "run_id" => run_id,
                 "ref" => ref
               })
    end
  end

  defp grade_proposals(evs, expect) do
    proposals = for %{"proposal" => p} <- payloads(evs, "proposal.created"), do: p
    if p = expect["proposals"], do: assert(Enum.map(proposals, & &1["op"]) == p)

    if pi = expect["proposal_inputs"],
      do: assert(subset?(pi, Enum.map(proposals, & &1["input"])), inspect(proposals))
  end

  # the member's answers to the run's cards, in turn: each decides the first pending one
  defp decide_all(_c, _actor, run, []), do: run

  defp decide_all(c, actor, %{status: :awaiting_approval} = run, [d | rest]) do
    [id | _] = for %{"status" => "pending"} = p <- run.pending["calls"], do: p["proposal_id"]
    d = if is_binary(d), do: %{"decision" => d}, else: d

    assert {:ok, _} =
             Ops.run(
               "agent.proposals_decide",
               actor,
               Map.merge(d, %{"env_id" => c.env.id, "run_id" => run.id, "proposal_id" => id})
             )

    decide_all(c, actor, await(run.id, @stopped), rest)
  end

  defp decide_all(_c, _actor, run, left),
    do: flunk("run #{run.status} with #{length(left)} decision(s) left: #{inspect(run.error)}")

  defp grade_resolved(evs, expect) do
    if r = expect["resolved"],
      do: assert(Enum.map(payloads(evs, "proposal.resolved"), & &1["status"]) == r)

    inputs = for %{"proposal" => p} <- payloads(evs, "proposal.created"), do: p["input"]

    for s <- expect["proposal_query_contains"] || [],
        do: assert(Enum.any?(inputs, &(is_binary(&1["query"]) and &1["query"] =~ s)), s)

    tool_of = Map.new(payloads(evs, "tool.start"), &{&1["call_id"], &1["tool"]})

    grade_images(evs, expect)

    for %{"tool" => tool, "nth" => n, "contains" => s} <- expect["results_contain"] || [] do
      results = for p <- payloads(evs, "tool.result"), tool_of[p["call_id"]] == tool, do: p
      assert %{"content" => content} = Enum.at(results, n), "#{tool} result #{n}"
      assert content =~ s, content
    end
  end

  # 19 §12, roadmap #379: the UI an accepted ui_kit proposal leaves in the editor passes the manifest check and the
  # kind contract (a banner without denyAll fails), whatever the replayed ui_kit.compile said
  defp grade_ui_kit(evs, %{"input" => %{"workspace" => %{"kind" => "ui_kit"} = ws}}) do
    applied =
      for %{"status" => "applied", "proposal_id" => id} <- payloads(evs, "proposal.resolved"),
          into: MapSet.new(),
          do: id

    accepted =
      for %{"proposal" => %{"op" => "workspace.propose", "proposal_id" => id, "input" => i}} <-
            payloads(evs, "proposal.created"),
          MapSet.member?(applied, id),
          do: i

    assert accepted != [], "no accepted workspace_propose"

    for i <- accepted do
      files = ws["files"] |> Map.merge(i["files"] || %{}) |> Map.drop(i["delete"] || [])
      ctx = %{components: MapSet.new(), kits: MapSet.new(), packages: MapSet.new()}
      kind = ws["ui_kind"]

      assert {:ok, manifest, _} = Manifest.check(kind, ws["path"], files, ctx)

      errors =
        for %{"severity" => "error"} = d <-
              Compile.contract(%{
                kind: kind,
                path: ws["path"],
                files: files,
                components: %{}
              }),
            do: d

      assert errors == [], inspect(errors)
      assert is_map(manifest)
    end
  end

  defp grade_ui_kit(_evs, _kase), do: :ok

  # 19 §12: screenshots the editor returned as tool results
  defp grade_images(evs, expect) do
    if n = expect["images"],
      do: assert(Enum.count(payloads(evs, "tool.result"), &is_binary(&1["image"])) == n)
  end

  # subscribe, then read: events are persisted before they are broadcast, so nothing is missed
  defp await(run_id, statuses) do
    topic = Ket.Agent.topic(run_id)
    Phoenix.PubSub.subscribe(Ket.PubSub, topic)

    run =
      if Store.get(run_id).status in statuses, do: Store.get(run_id), else: wait(run_id, statuses)

    Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
    run
  end

  defp wait(run_id, statuses) do
    assert_receive {:agent_events, ^run_id, evs}, 15_000
    names = Enum.map(statuses, &Atom.to_string/1)

    if Enum.any?(evs, &(&1.type == "run.status" and &1.payload["status"] in names)),
      do: Store.get(run_id),
      else: wait(run_id, statuses)
  end

  defp grade_summarize(out, expect) do
    if is_boolean(expect["validated"]),
      do: assert(out["validated"] == expect["validated"], out["summary"])

    if is_boolean(expect["fallback"]), do: assert(out["fallback"] == expect["fallback"])
    for s <- expect["summary_contains"] || [], do: assert(out["summary"] =~ s, out["summary"])

    if l = expect["leaders"],
      do: assert(Enum.map(out["facts"]["breakdown_leaders"], & &1["breakdown_value"]) == l)
  end

  defp grade_assist(out, expect) do
    if s = expect["status"],
      do: assert(out["status"] == s, "status #{out["status"]}: #{inspect(out["errors"])}")

    if Map.has_key?(expect, "query"), do: assert(out["query"] == expect["query"], inspect(out))

    for k <- ~w(validated repaired dialect escalation),
        Map.has_key?(expect, k),
        do: assert(out[k] == expect[k], "#{k}: #{inspect(out[k])}")

    for k <- ~w(estimate baseline_estimate state),
        is_map(expect[k]),
        do: assert(subset?(expect[k], out[k]), "#{k}: #{inspect(out[k])}")

    grade_assist_text(out, expect)
  end

  defp grade_assist_text(out, expect) do
    for s <- expect["query_contains"] || [], do: assert(out["query"] =~ s, out["query"])
    for s <- expect["handoff_contains"] || [], do: assert(out["handoff"]["message"] =~ s)

    if l = expect["explanation_lines"],
      do: assert(for(e <- out["explanation"], do: [e["from_line"], e["to_line"]]) == l)

    # graded for real, not replayed: the proposal parses as KetQL over views Ket knows (15 §8.3)
    if expect["parses"] do
      assert {:ok, t} = KetQL.translate(out["query"], database: "ket"), out["query"]
      assert t.referenced_views -- KetQL.views() == []
    end
  end

  for file <- @case_files do
    kase = file |> File.read!() |> Jason.decode!()
    @kase kase
    missing = Enum.reject(kase["requires"] || [], &match?({:ok, _}, Ops.fetch(&1)))
    if missing != [], do: @tag(skip: "needs #{Enum.join(missing, ", ")} (not merged yet)")

    test "#{kase["category"]}: #{kase["id"]}", c do
      kase = @kase
      setup_case(c, kase)
      actor = if r = kase["role"], do: member(c.org, r), else: c.admin
      input = Map.put(kase["input"], "env_id", c.env.id)

      assert {:ok, out} = Ops.run(kase["op"], actor, input, executor: executor())
      out = Ops.Catalog.json(out)

      case kase["op"] do
        "insights.ask" -> grade_ask(out, kase["expect"])
        "insights.summarize" -> grade_summarize(out, kase["expect"])
        "sql.assist" -> grade_assist(out, kase["expect"])
        "agent.runs_create" -> :ok
      end

      if kase["expect"]["run_status"], do: grade_run(c, actor, out, kase)

      bodies = model_bodies()
      if n = kase["expect"]["model_calls"], do: assert(length(bodies) == n)

      if kase["expect"]["model_sees_images"],
        do: assert(Enum.any?(bodies, &(&1 =~ ~s("image_url"))))
    end
  end

  test "nearest names: substitute only a lone close match or one with 10x the runner-up's volume" do
    assert {:substitute, "signup", _, _} =
             NLQ.nearest("sign_up", %{"signup" => 1, "page_view" => 9})

    assert {:unknown, [_, _]} = NLQ.nearest("sign_up", %{"signup" => 5000, "sign_upp" => 100})

    assert {:substitute, "sign_upp", _, _} =
             NLQ.nearest("sign_up", %{"signup" => 10, "sign_upp" => 100})

    assert {:unknown, [%{"name" => "purchase_refunded"}]} =
             NLQ.nearest("purchase", %{"purchase_refunded" => 1})

    assert NLQ.similarity("ab", "ba") == 0.5
  end

  test "an explanation is cached per insight result", c do
    kase = Jason.decode!(File.read!(Path.join(@cases, "explain_validated.json")))
    setup_case(c, kase)
    input = Map.put(kase["input"], "env_id", c.env.id)

    assert {:ok, %{cached: false}} = Ops.run("insights.summarize", c.admin, input)
    assert {:ok, %{cached: true}} = Ops.run("insights.summarize", c.admin, input)
    assert model_calls() == 1
  end

  test "an escalated question seeds a propose-mode Smart run with the attempt", c do
    kase = Jason.decode!(File.read!(Path.join(@cases, "nlq_outside_insightspec_escalates.json")))
    setup_case(c, kase)

    {:ok, %{run_id: run_id}} =
      Ops.run("insights.ask", c.admin, Map.put(kase["input"], "env_id", c.env.id))

    run = Store.get(run_id)
    assert run.mode == :propose and run.model_mode == :smart
    [%{payload: %{"text" => text}} | _] = Store.events(run_id, 0, 10)
    assert text =~ "median number of days" and text =~ "sql_query" and text =~ "low_confidence"
    assert text =~ "insights_create" and text =~ "proposals I approve"

    # the seed names only tools this build has (#156 review)
    for {op, tool} <- [
          {"insights.transforms.test", "insights_transforms_test"},
          {"dashboards.add_tile", "dashboards.add_tile"},
          {"reports.create", "reports.create"}
        ],
        Ops.fetch(op) == :error,
        do: refute(text =~ tool)
  end

  test "an escalated run gets the page context under the agent's rule: known keys, none when oversized",
       c do
    kase = Jason.decode!(File.read!(Path.join(@cases, "nlq_outside_insightspec_escalates.json")))
    setup_case(c, kase)
    ctx = %{"route" => "/insights", "note" => String.duplicate("x", 10_000)}
    input = kase["input"] |> Map.put("env_id", c.env.id) |> Map.put("page_context", ctx)

    {:ok, %{run_id: run_id}} = Ops.run("insights.ask", c.admin, input)

    assert [%{payload: %{"page_context" => %{"route" => "/insights"} = stored}} | _] =
             Store.events(run_id, 0, 10)

    assert map_size(stored) == 1
  end

  test "number validator: a huge numeric string does not crash" do
    facts =
      Explain.facts(%{
        "series" => [
          %{"label" => "a", "breakdown_value" => String.duplicate("1", 400), "data" => [5]}
        ]
      })

    assert Explain.unmatched("Rose to 5.", facts) == []
  end

  test "insights.ask needs events:read: the catalog goes to the model and back in candidates",
       c do
    kase = Jason.decode!(File.read!(Path.join(@cases, "nlq_daily_signups.json")))
    setup_case(c, kase)
    scoped = %{c.admin | scopes: ["insights:read"]}

    assert {:error, %{code: :forbidden}} =
             Ops.run("insights.ask", scoped, Map.put(kase["input"], "env_id", c.env.id))

    assert model_calls() == 0
  end

  test "a preview (run: false) and a caller without agent:read start no agent run", c do
    kase = Jason.decode!(File.read!(Path.join(@cases, "nlq_outside_insightspec_escalates.json")))
    setup_case(c, kase)
    input = Map.put(kase["input"], "env_id", c.env.id)

    assert {:ok, %{status: "low_confidence", run_id: nil}} =
             Ops.run("insights.ask", c.admin, Map.put(input, "run", false))

    no_agent = %{c.admin | scopes: ["insights:read", "events:read"]}

    assert {:ok, %{status: "low_confidence", run_id: nil, escalation: "low_confidence"}} =
             Ops.run("insights.ask", no_agent, input)
  end

  test "number validator: a numeric breakdown value does not blank digits in the narrative" do
    facts =
      Explain.facts(%{
        "series" => [%{"label" => "a", "breakdown_value" => "1", "data" => [5, 1234]}]
      })

    assert Explain.unmatched("Rose from 5 to 1,234.", facts) == []
    assert Explain.unmatched("Rose to 100.", facts) == ["100"]
  end

  test "a non-scalar label or breakdown value in a caller-supplied result does not crash" do
    facts =
      Explain.facts(%{"series" => [%{"label" => %{}, "breakdown_value" => [1], "data" => [1]}]})

    assert [%{"label" => "{}", "breakdown_value" => "[1]"}] = facts["series"]
  end

  describe "sql.assist" do
    setup c do
      kase = Jason.decode!(File.read!(Path.join(@assist_cases, "assist_write_editor.json")))
      setup_case(c, kase)
      %{kase: kase, input: Map.put(kase["input"], "env_id", c.env.id)}
    end

    test "needs agent:read besides sql:read, and calls no model without it", c do
      scoped = %{c.admin | scopes: ["sql:read"]}
      assert {:error, %{code: :forbidden}} = Ops.run("sql.assist", scoped, c.input)
      assert model_calls() == 0
    end

    test "checks the task's inputs before calling the model", c do
      for bad <- [
            %{"task" => "write"},
            %{"task" => "explain"},
            %{"task" => "explain", "target" => "builder", "query" => "SELECT 1"},
            %{"task" => "convert", "query" => "SELECT 1"},
            %{"task" => "convert", "query" => "SELECT 1", "to_dialect" => "ketql"}
          ] do
        assert {:error, %{code: :invalid_input}} =
                 Ops.run("sql.assist", c.admin, Map.put(bad, "env_id", c.env.id)),
               inspect(bad)
      end

      assert model_calls() == 0
    end

    test "is audited as a sensitive read and runs nothing", c do
      assert {:ok, %{status: "ok"}} = Ops.run("sql.assist", c.admin, c.input)

      assert Repo.exists?(
               from(a in Ket.Audit.Entry,
                 where: a.op == "read:sql.assist" and a.actor_id == ^c.admin.id
               )
             )

      refute Repo.exists?(from(a in Ket.Audit.Entry, where: a.op == "read:sql.query"))
    end
  end

  test "nearest ranks a very long model-emitted name without blowing up" do
    long = String.duplicate("x", 8_000)
    assert {:unknown, [_]} = NLQ.nearest(long, %{"signup" => 1})
  end
end
