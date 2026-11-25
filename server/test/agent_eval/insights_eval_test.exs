Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AgentEval.InsightsTest do
  # #113 (07 §5.10, §8.4, §6): the NL → insight and explain-this-chart eval cases of bench/agent-evals/cases/insights,
  # replayed from their recorded cassettes (bench/agent-evals/cassettes/<id>.json) through Ket's AI proxy against
  # bench/mock-provider; the Ops run for real against the case's seeded catalog. Graders are deterministic: status,
  # spec subset, substitutions, escalation, number validation. ClickHouse is stubbed by an executor returning no rows.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Agent.{Explain, NLQ, Store}
  alias Ket.AI.Providers
  alias Ket.Events.{EventDefinition, PropertyDefinition}
  alias Ket.Tenancy.{Member, Membership}

  @cases Path.expand("../../../bench/agent-evals/cases/insights", __DIR__)
  @case_files @cases |> Path.join("*.json") |> Path.wildcard() |> Enum.sort()
  for f <- @case_files, do: @external_resource(f)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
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

    mem = Repo.insert!(%Member{email: "eval#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-eval"}

    %{org: org, prj: prj, env: env, admin: admin, up: up}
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
    plain = provider(c, "plain", %{})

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

  defp model_calls do
    receive do
      {:mock_request, %{path: "/v1/chat/completions"}} -> 1 + model_calls()
      {:mock_request, _} -> model_calls()
    after
      0 -> 0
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

  defp grade_summarize(out, expect) do
    if is_boolean(expect["validated"]),
      do: assert(out["validated"] == expect["validated"], out["summary"])

    if is_boolean(expect["fallback"]), do: assert(out["fallback"] == expect["fallback"])
    for s <- expect["summary_contains"] || [], do: assert(out["summary"] =~ s, out["summary"])

    if l = expect["leaders"],
      do: assert(Enum.map(out["facts"]["breakdown_leaders"], & &1["breakdown_value"]) == l)
  end

  for file <- @case_files do
    kase = file |> File.read!() |> Jason.decode!()
    @kase kase

    test "#{kase["category"]}: #{kase["id"]}", c do
      kase = @kase
      setup_case(c, kase)
      input = Map.put(kase["input"], "env_id", c.env.id)

      assert {:ok, out} = Ops.run(kase["op"], c.admin, input, executor: executor())
      out = Ops.Catalog.json(out)

      case kase["op"] do
        "insights.ask" -> grade_ask(out, kase["expect"])
        "insights.summarize" -> grade_summarize(out, kase["expect"])
      end

      if n = kase["expect"]["model_calls"], do: assert(model_calls() == n)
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

  test "an escalated question seeds an ask-mode Smart run with the attempt", c do
    kase = Jason.decode!(File.read!(Path.join(@cases, "nlq_outside_insightspec_escalates.json")))
    setup_case(c, kase)

    {:ok, %{run_id: run_id}} =
      Ops.run("insights.ask", c.admin, Map.put(kase["input"], "env_id", c.env.id))

    run = Store.get(run_id)
    assert run.mode == :ask and run.model_mode == :smart
    [%{payload: %{"text" => text}} | _] = Store.events(run_id, 0, 10)
    assert text =~ "median number of days" and text =~ "sql_query" and text =~ "low_confidence"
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

  test "nearest ranks a very long model-emitted name without blowing up" do
    long = String.duplicate("x", 8_000)
    assert {:unknown, [_]} = NLQ.nearest(long, %{"signup" => 1})
  end
end
