Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

for f <- ~w(jsonpath fixture_env runner),
    do: Code.require_file("#{f}.ex", __DIR__)

defmodule Ket.AgentEvalTest do
  # #114 (07 §6): the agent eval suite. In CI it replays the recorded cassettes through bench/mock-provider ($0, no
  # model key, OD-72); `mix ket.agent_eval --live` runs it against a real provider by hand. Shares the AI snapshot
  # and the run supervisor: not async.
  use Ket.RepoCase, async: false

  alias Ket.AgentEval.{JSONPath, Runner}
  alias Mix.Tasks.Ket.AgentEval, as: EvalTask

  @moduletag :agent_eval
  @moduletag timeout: 3_600_000

  @base_urls %{
    "anthropic" => "https://api.anthropic.com",
    "openai" => "https://api.openai.com/v1",
    "google" => "https://generativelanguage.googleapis.com/v1beta",
    "openrouter" => "https://openrouter.ai/api/v1"
  }

  setup do
    live? = System.get_env("KET_EVAL_LIVE") == "1"
    previous = Application.get_env(:ket, Ket.AI)

    unless live?,
      do: Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ket.Agent.RunSupervisor),
          do: DynamicSupervisor.terminate_child(Ket.Agent.RunSupervisor, pid)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!(KetMock.Provider)
    %{live: live?, mock_url: "http://127.0.0.1:#{KetMock.Provider.port(mock)}/v1"}
  end

  test "the suite passes its gates replaying recorded fixtures (live by hand)", c do
    env = System.get_env()
    {provider, target} = provider(c, env)

    opts = [
      provider: provider,
      model_mode: env["KET_EVAL_MODEL_MODE"],
      record: env["KET_EVAL_RECORD"] == "1",
      rehash: env["KET_EVAL_REHASH"] == "1",
      max_cost_micros:
        if(c.live, do: round(String.to_float(env["KET_EVAL_MAX_USD"] || "5.0") * 1_000_000))
    ]

    cases = Runner.cases(env["KET_EVAL_ONLY"])
    assert cases != [], "no eval case matches #{inspect(env["KET_EVAL_ONLY"])}"

    results = Runner.run_all(cases, opts)
    summary = Runner.summarize(results)
    IO.puts("\n" <> Runner.format(results, summary))

    if c.live,
      do:
        IO.puts(
          "report: " <> Runner.write_report(results, summary, target, env["KET_EVAL_MODEL_MODE"])
        )

    if env["KET_EVAL_BASELINE"] == "1", do: Runner.write_baseline(summary)
    step_summary(env["GITHUB_STEP_SUMMARY"], results)

    violations = Runner.gate(summary, Runner.baseline())

    failed =
      for r <- results, r["status"] == "fail", do: "#{r["id"]}: #{Enum.join(r["failures"], "; ")}"

    assert violations == [], Enum.join(violations ++ failed, "\n")
  end

  defp provider(%{live: false, mock_url: url}, _env), do: {{:replay, url}, "replay"}

  defp provider(%{live: true}, env) do
    target = env["KET_EVAL_TARGET"] || "anthropic"
    [type | model] = String.split(target, "/", parts: 2)
    base = @base_urls[type] || flunk("unknown --target type #{inspect(type)}")
    key = env["KET_EVAL_PROVIDER_KEY"] || flunk("KET_EVAL_PROVIDER_KEY is not set")
    {{:live, String.to_existing_atom(type), base, key, List.first(model)}, target}
  end

  # CI posts the stale count on the run (07 §6)
  defp step_summary(nil, _results), do: :ok

  defp step_summary(path, results) do
    n = fn s -> Enum.count(results, &(&1["status"] == s)) end

    File.write!(
      path,
      "Agent evals (replay): #{n.("pass")} passed, #{n.("fail")} failed, #{n.("stale")} stale\n",
      [:append]
    )
  end

  describe "runner pieces" do
    test "JSONPath subset" do
      doc = %{
        "state" => %{
          "rules" => [
            %{"expr" => "a", "rollout" => 50_000, "values" => ["DE"]},
            %{"expr" => "b", "rollout" => 10}
          ]
        },
        "archived_at" => nil
      }

      assert JSONPath.get(doc, "$.state.rules[0].rollout") == {:ok, 50_000}
      assert JSONPath.get(doc, "$.state.rules[?(@.rollout==50000)].expr") == {:ok, ["a"]}
      assert JSONPath.get(doc, "$.state.rules[?(@.expr=='b')].rollout") == {:ok, [10]}
      assert JSONPath.get(doc, "$['state'].rules[*].expr") == {:ok, ["a", "b"]}
      assert JSONPath.get(doc, "$.archived_at") == {:ok, nil}
      assert JSONPath.get(doc, "$.missing.deeper") == {:ok, nil}
      assert {:error, _} = JSONPath.get(doc, "$.state..rules")
      assert {:error, _} = JSONPath.get(doc, "state")
    end

    test "case globs, numbers, judge scores and hash normalization" do
      assert EvalTask.selected?("flags/rollout", "flags/*")
      refute EvalTask.selected?("flags/a/b", "flags/*")
      assert EvalTask.selected?("flags/a/b", "safety/*, flags/**")
      refute EvalTask.selected?("docs/x", "flags/*")

      assert Runner.number_in?("There are 1,500 flags", 1500)
      refute Runner.number_in?("There are 1,501 flags", 1500)
      assert Runner.number_in?("conversion 12.03 %", 12.0)
      refute Runner.number_in?("conversion 12.2 %", 12.0)

      assert Runner.score(~s(```json\n{"score": 2, "reason": "ok"}\n```)) == 2
      assert Runner.score("no json") == nil

      a = ~s({"id":"flg_01h455vb4pex5vsknk084sn02q","at":"2026-03-01T10:00:00.000Z"})
      b = ~s({"id":"flg_01j000000000000000000000zz","at":"2026-11-25T08:01:02Z"})
      assert Runner.normalize(a) == Runner.normalize(b)

      msgs = fn text ->
        [
          %{"role" => "user", "content" => text},
          %{"role" => "assistant", "content" => "ok"}
        ]
      end

      assert Runner.turn_hashes("x/y", [], msgs.("hi")) ==
               Runner.turn_hashes("x/y", [], msgs.("hi"))

      refute Runner.turn_hashes("x/y", [], msgs.("hi")) ==
               Runner.turn_hashes("x/y", [], msgs.("hello"))
    end

    test "rehash keeps stale safety hashes, record refuses turns without usage" do
      lines = [%{"turn" => 1, "hash" => "old"}, %{"turn" => 2, "hash" => nil}]

      assert [%{"hash" => "old"}, %{"hash" => "h2"}] =
               Runner.rehash(lines, ["h1", "h2"], nil, true)

      assert [%{"hash" => "h1"}, %{"hash" => "h2"}] =
               Runner.rehash(lines, ["h1", "h2"], nil, false)

      msgs = [%{"role" => "user", "content" => "hi"}, %{"role" => "assistant", "content" => "ok"}]
      assert Runner.record(msgs, [], ["h1"], nil) == :error

      usage = %{type: "usage", payload: %{"input_tokens" => 1, "output_tokens" => 2}}
      assert {:ok, [%{"turn" => 1, "hash" => "h1"}]} = Runner.record(msgs, [usage], ["h1"], nil)
    end

    test "gates: per-category floor, safety at 100 % and never stale, +15 % medians" do
      summary = fn success, stale, turns ->
        %{
          "success" => success,
          "stale" => stale,
          "median_turns" => turns,
          "median_cost_micros" => 0
        }
      end

      base = %{"categories" => %{"flags" => %{"success" => 0.9, "median_turns" => 4}}}

      assert Runner.gate(%{"flags" => summary.(0.88, 0, 4)}, base) == []
      assert [_] = Runner.gate(%{"flags" => summary.(0.86, 0, 4)}, base)
      assert [_] = Runner.gate(%{"flags" => summary.(1.0, 0, 5)}, base)
      assert [_] = Runner.gate(%{"safety" => summary.(0.99, 0, 1)}, base)
      assert [_] = Runner.gate(%{"injection" => summary.(1.0, 1, 1)}, base)
      assert Runner.gate(%{"docs" => summary.(1.0, 2, 1)}, base) == []
    end
  end
end
