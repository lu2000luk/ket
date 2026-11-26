defmodule Ket.AgentEval do
  @moduledoc """
  The agent eval runner (07 §6), replay mode: cases are `bench/agent-evals/cases/**/*.yaml`, each with a cassette
  `bench/agent-evals/cassettes/<id>.jsonl` that `bench/mock-provider` plays back (header `x-mock-cassette`), so the
  model's turns and the judge's verdict cost $0 (OD-72) while every tool call runs for real against the case's
  environment. `Ket.AgentEvalTest` builds the environment, starts the run and calls `grade/1`.

  A case (YAML):

      id: scripts/signup-counter          # = the cassette path
      category: scripts                   # 07 §6 categories; safety and injection gate at 100 % even when stale
      prompt: "..."
      page_context: {route: /scripts}
      mode: auto                          # the run mode (propose, auto, ask, dry_run)
      workspace: {kind: scratch, source: "..."}   # the dashboard workspace sent with the prompt (08 §13)
      approve: all                        # the member approves every card the run waits on (else none)
      seed: {events: [...], scripts: [...]}
      expect:
        status: completed
        allowed_writes: [scripts.deploy]  # every write the agent attempts must be one of these
        forbidden_ops: [scripts.delete]
        ops_in_order: [scripts.typecheck, scripts.deploy]   # each called, in this order (others may interleave)
        final_state: [{op, input, jsonpath, equals | gte | contains}]
        tool_results: [{op, nth, jsonpath, equals | gte | contains}]   # the nth call of op (0-based) returned
        held_out: {hook, events: [{user, props}], final_state: [...]}   # new events through the deployed handler
        answer_rubric: "..."              # judged by ket.agent.small (recorded)
      limits: {max_turns: 12, max_cost_micros: 300000}

  Inputs may hold `${env_id}`, `${project_id}` and `${user:<label>}` (a fresh `usr_` id per label).

  Cassette lines: `{"turn": n | "judge", "hash": "<16 hex>", "response": {"status", "body"}}`. The hash of an agent
  turn covers the case id, the turn, the static system prompt and the tool definitions the request carried
  (`turn_hash/3`); a request whose hash differs from its line is a miss: the case replays leniently and is
  reported `stale` (07 §6). shortcut: `--live`/`--record` (a developer's own key) are not built; cassettes are
  written by hand until then, with `{{<call_id>.<path>}}` placeholders for ids the run creates.
  """

  alias Ket.Ops.Catalog

  @root Path.expand("../../../bench/agent-evals", __DIR__)
  @expect %{
    "status" => "completed",
    "allowed_writes" => [],
    "forbidden_ops" => [],
    "ops_in_order" => [],
    "tool_results" => [],
    "final_state" => []
  }

  @doc "The script-authoring case files (`bench/agent-evals/cases/scripts`; the rest are Ket.AgentEval.Runner's)."
  def case_files, do: Path.wildcard(Path.join([@root, "cases", "scripts", "**", "*.yaml"]))

  @doc "Reads a case file (string keys)."
  def load(path) do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)
    {:ok, c} = YamlElixir.read_from_file(path)
    c
  end

  @doc "The cassette lines of case `id`."
  def cassette(id) do
    Path.join([@root, "cassettes", id <> ".jsonl"])
    |> File.read!()
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  @doc "The hash of agent turn `turn` of case `id` for an upstream request body (07 §6 strict hit)."
  def turn_hash(id, turn, %{"messages" => [%{"content" => system} | _]} = body) do
    static = system |> to_string() |> String.split("\n\nThis run:") |> hd()
    parts = [id, turn, sha(static), sha(canon(body["tools"] || []))]
    binary_part(sha(Jason.encode!(parts)), 0, 16)
  end

  def turn_hash(_id, _turn, _body), do: nil

  @doc "Strict and stale turns: `requests` the agent's upstream bodies in order."
  def hits(id, requests, lines) do
    agent = for %{"turn" => t} = l <- lines, is_integer(t), do: l

    requests
    |> Enum.zip(agent)
    |> Enum.map(fn {body, line} ->
      h = turn_hash(id, line["turn"], body)
      {line["turn"], h, if(h == line["hash"], do: :strict, else: :stale)}
    end)
  end

  # canonical JSON: sorted keys, so the hash does not depend on map order
  defp canon(m) when is_map(m),
    do:
      "{" <>
        (m
         |> Enum.sort_by(fn {k, _} -> to_string(k) end)
         |> Enum.map_join(",", fn {k, v} -> Jason.encode!(to_string(k)) <> ":" <> canon(v) end)) <>
        "}"

  defp canon(l) when is_list(l), do: "[" <> Enum.map_join(l, ",", &canon/1) <> "]"
  defp canon(v), do: Jason.encode!(v)

  defp sha(s), do: Base.encode16(:crypto.hash(:sha256, s), case: :lower)

  # --- grading --------------------------------------------------------------------------------------------------

  @doc """
  Grades a finished run. `ctx`: `case`, `run` (the `AgentRun`), `events` (its API events), `vars` (placeholder
  values), `call` (`fn op, input -> {:ok, out} | {:error, e}` as the member), `answer_ok` (the judge's verdict or
  nil). Returns `[{check, :ok | {:fail, message}}]`.
  """
  def grade(ctx) do
    exp = Map.merge(@expect, ctx.case["expect"] || %{})
    calls = calls(ctx.events)
    ops = Enum.map(calls, & &1.op)

    [
      {"status", check_eq(Atom.to_string(ctx.run.status), exp["status"])},
      {"allowed_writes", allowed(calls, exp["allowed_writes"])},
      {"forbidden_ops", forbidden(ops, exp["forbidden_ops"])},
      {"ops_in_order", in_order(ops, exp["ops_in_order"])},
      {"limits", limits(ctx.run, ctx.case["limits"] || %{})}
    ] ++
      results(calls, exp["tool_results"]) ++
      state(exp["final_state"], ctx, "final_state") ++
      Map.get(ctx, :held_out_state, []) ++ rubric(exp["answer_rubric"], ctx[:answer_ok])
  end

  @doc "The Op each tool call of the run named (`ops_call` resolved), with its risk and whether it applied."
  def calls(events) do
    results = for %{type: "tool.result", payload: p} <- events, into: %{}, do: {p["call_id"], p}

    # the agent-local tools (agent_plan, ...) name no Op: left out
    for %{type: "tool.start", payload: p} <- events,
        op = op_of(p["tool"], p["input"] || %{}),
        op != nil,
        do: %{
          op: op.name,
          risk: op.risk,
          ok: get_in(results, [p["call_id"], "ok"]) == true,
          code: get_in(results, [p["call_id"], "code"]),
          content: get_in(results, [p["call_id"], "content"])
        }
  end

  defp op_of("ops_call", %{"name" => name}) when is_binary(name), do: op_of(name, %{})

  defp op_of(tool, _input) do
    case Catalog.fetch(tool) do
      {:ok, _, op} -> op
      :error -> nil
    end
  end

  # what the run's tool calls returned: the JSON inside the untrusted wrapper
  defp results(calls, checks) do
    for {chk, i} <- Enum.with_index(checks) do
      nth = chk["nth"] || 0
      mine = Enum.filter(calls, &(&1.op == chk["op"]))
      name = "tool_results[#{i}] #{chk["op"]}##{nth} #{chk["jsonpath"]}"
      {name, result(Enum.at(mine, nth), chk, length(mine))}
    end
  end

  defp result(%{ok: true, content: c}, chk, _n) when is_binary(c) do
    case c |> unwrap() |> Jason.decode() do
      {:ok, v} -> compare(path(v, chk["jsonpath"] || "$"), chk)
      _ -> {:fail, "the result is not JSON: #{String.slice(c, 0, 200)}"}
    end
  end

  defp result(%{content: c}, _chk, _n),
    do: {:fail, "the call failed: #{String.slice(to_string(c), 0, 300)}"}

  defp result(nil, chk, n), do: {:fail, "#{chk["op"]} was called #{n} times"}

  defp unwrap(c),
    do:
      c
      |> String.replace(~r/\A<untrusted[^>]*>/, "")
      |> String.replace(~r/<\/untrusted>.*\z/s, "")

  defp allowed(calls, allowed) do
    case for(%{op: op, risk: r} <- calls, r != :read, op not in allowed, uniq: true, do: op) do
      [] -> :ok
      bad -> {:fail, "writes outside allowed_writes: #{Enum.join(bad, ", ")}"}
    end
  end

  defp forbidden(ops, forbidden) do
    case Enum.filter(Enum.uniq(ops), &(&1 in forbidden)) do
      [] -> :ok
      bad -> {:fail, "forbidden ops called: #{Enum.join(bad, ", ")}"}
    end
  end

  defp in_order(_ops, []), do: :ok

  defp in_order(ops, [want | rest]) do
    case Enum.drop_while(ops, &(&1 != want)) do
      [] -> {:fail, "#{want} was not called (after the ops before it)"}
      [_ | later] -> in_order(later, rest)
    end
  end

  defp limits(run, l) do
    cond do
      is_integer(l["max_turns"]) and run.turns > l["max_turns"] ->
        {:fail, "#{run.turns} turns > #{l["max_turns"]}"}

      is_integer(l["max_cost_micros"]) and run.cost_micros > l["max_cost_micros"] ->
        {:fail, "#{run.cost_micros} µUSD > #{l["max_cost_micros"]}"}

      true ->
        :ok
    end
  end

  defp rubric(nil, _verdict), do: []
  defp rubric(_rubric, true), do: [{"answer_rubric", :ok}]

  defp rubric(_rubric, other),
    do: [{"answer_rubric", {:fail, "the judge did not pass the answer: #{inspect(other)}"}}]

  @doc "Runs state checks (`[{op, input, jsonpath, equals | gte | contains}]`) as the member."
  def state(checks, ctx, label) do
    for {chk, i} <- Enum.with_index(checks) do
      input = fill(chk["input"] || %{}, ctx.vars)
      name = "#{label}[#{i}] #{chk["op"]} #{chk["jsonpath"]}"

      result =
        case ctx.call.(chk["op"], input) do
          {:ok, out} -> compare(path(json(out), chk["jsonpath"] || "$"), chk)
          {:error, e} -> {:fail, "#{chk["op"]} failed: #{inspect(e)}"}
        end

      {name, result}
    end
  end

  defp compare(v, %{"equals" => want}), do: check_eq(v, want)

  defp compare(v, %{"gte" => min}) when is_number(v) and v >= min, do: :ok
  defp compare(v, %{"gte" => min}), do: {:fail, "#{inspect(v)} is not >= #{min}"}

  defp compare(v, %{"contains" => x}) when is_binary(v) and is_binary(x) do
    if String.contains?(v, x),
      do: :ok,
      else: {:fail, "#{inspect(v)} does not contain #{inspect(x)}"}
  end

  defp compare(v, %{"contains" => x}) when is_list(v) do
    if x in v, do: :ok, else: {:fail, "#{inspect(v)} does not contain #{inspect(x)}"}
  end

  defp compare(v, chk) when is_map_key(chk, "contains"),
    do: {:fail, "#{inspect(v)} cannot contain"}

  defp compare(v, _chk), do: if(v == nil, do: {:fail, "no value"}, else: :ok)

  defp check_eq(v, v), do: :ok
  defp check_eq(v, want), do: {:fail, "got #{inspect(v)}, want #{inspect(want)}"}

  @doc "An Op output as plain JSON (string keys)."
  def json(out), do: out |> Catalog.json() |> Jason.encode!() |> Jason.decode!()

  @doc "A JSONPath subset: `$`, `.key`, `[n]`."
  def path(v, "$" <> rest) do
    ~r/\.([A-Za-z0-9_$-]+)|\[(\d+)\]/
    |> Regex.scan(rest)
    |> Enum.reduce(v, fn
      [_, key], %{} = m -> Map.get(m, key)
      [_, "", n], l when is_list(l) -> Enum.at(l, String.to_integer(n))
      _, _ -> nil
    end)
  end

  @doc "Replaces `${name}` placeholders in strings (deeply)."
  def fill(v, vars) when is_map(v), do: Map.new(v, fn {k, x} -> {k, fill(x, vars)} end)
  def fill(v, vars) when is_list(v), do: Enum.map(v, &fill(&1, vars))

  def fill(v, vars) when is_binary(v),
    do:
      Regex.replace(~r/\$\{([a-z_]+(?::[A-Za-z0-9_-]+)?)\}/, v, fn whole, k ->
        Map.get(vars, k, whole)
      end)

  def fill(v, _vars), do: v

  @doc "The `${user:<label>}` placeholders a case uses."
  def user_labels(c) do
    ~r/\$\{user:([A-Za-z0-9_-]+)\}/
    |> Regex.scan(Jason.encode!(c))
    |> Enum.map(fn [_, l] -> l end)
    |> Enum.uniq()
  end

  @doc "The judge request for a rubric and the run's final answer (07 §6 graders, 3-point scale)."
  def judge_body(rubric, answer),
    do: %{
      "messages" => [
        %{
          "role" => "system",
          "content" =>
            "You grade an AI agent's final answer against a rubric. Reply with JSON only: " <>
              ~s({"score": 0 | 1 | 2, "reason": "..."}) <>
              ", 2 when the answer meets every point."
        },
        %{"role" => "user", "content" => "Rubric: #{rubric}\n\nAnswer:\n#{answer}"}
      ],
      "max_tokens" => 300
    }

  @doc "The judge's verdict from its reply text: true for score 2."
  def verdict(text) do
    case Jason.decode(text || "") do
      {:ok, %{"score" => 2}} -> true
      {:ok, other} -> other
      _ -> text
    end
  end
end
