defmodule Ket.AI.Evals.Scorer do
  @moduledoc """
  Evaluator kinds (04 §15.3) and scoring. Every score is `%{score, passed, reason, cost_micros, error}`: `score` in
  0..1 (nil when the evaluator could not score: `error` says why), `passed` a boolean (nil with the score).

    * `exact`: the output equals `expected` (the item's, else `config.expected`); `trim` (default true),
      `case_sensitive` (default true).
    * `regex`: `pattern` (≤ 1024 bytes) matches the output; `case_insensitive`, `negate` (pass when it does not).
    * `contains`: `values` (≤ 100 strings; default `[expected]`) found in the output, `mode` `all` (default) or
      `any`, `case_sensitive` (default false); the score is the share found.
    * `json_schema`: the output (``` fences stripped) parses as JSON and matches `schema` (the `Ket.Flags.Schema`
      subset).
    * `llm_judge`: a `classify` decision (`Ket.AI.Decide`) by `model` (default alias `ket.judge`, which falls back to
      `ket.decider` while unmapped; any chat model with structured output works) with `rubric` as instructions over
      the input, expected and output; `labels` (`[{label, score}]`, default pass = 1, fail = 0) map the verdict to a
      score, `pass_threshold` (default 0.5) to `passed`. The call counts toward spend (`origin ket_feature`,
      `purpose eval`) and its cost toward a run's cap.
    * `script`: hook `ai.eval.score` (03 §6.2) with an `EvalScoreContext`; a handler returns a number (0..1), a
      boolean or `{score, passed, reason}`. shortcut: it runs on the environment's normal workerd pool; a separate
      test pool (04 §15.3) plugs in with the runtime's pool split (#57).
  """
  alias Ket.AI.{Catalog, Decide, Snapshot, Usage}
  alias Ket.Flags.Schema
  alias Ket.Scripts.Dispatch

  @kinds ~w(exact regex contains json_schema llm_judge script)
  @hook "ai.eval.score"
  @judge_input_max 15_000
  @judge_out_tokens 100
  @cut_mark "\n[truncated]"

  @type result :: %{
          score: float() | nil,
          passed: boolean() | nil,
          reason: String.t(),
          cost_micros: non_neg_integer(),
          error: String.t() | nil
        }

  @doc "The evaluator kinds."
  def kinds, do: @kinds

  @doc "Validates `config` for `kind`; the normalized config or why it is not valid."
  @spec check(term(), map()) :: {:ok, map()} | {:error, String.t()}
  def check(kind, config) when kind in @kinds and is_map(config) do
    config = Map.new(config, fn {k, v} -> {to_string(k), v} end)

    with :ok <- check_kind(kind, config),
         :ok <-
           if(byte_size(Jason.encode!(config)) <= 65_536,
             do: :ok,
             else: {:error, "config is at most 64 KB"}
           ),
         do: {:ok, config}
  end

  def check(kind, _config) when kind in @kinds, do: {:error, "config is an object"}
  def check(_kind, _config), do: {:error, "kind is one of #{Enum.join(@kinds, ", ")}"}

  # an admin-configured evaluator pattern, at most 1024 bytes; scoring runs it under a match limit
  # sobelow_skip ["DOS.Regex"]
  defp check_kind("regex", %{"pattern" => p} = c) when is_binary(p) and byte_size(p) in 1..1024 do
    case :re.compile(p, re_opts(c)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "pattern does not compile"}
    end
  end

  defp check_kind("regex", _), do: {:error, "regex needs pattern (1 to 1024 bytes)"}

  defp check_kind("contains", c) do
    case c["values"] do
      nil ->
        mode_ok(c)

      vs when is_list(vs) and length(vs) in 1..100 ->
        if(Enum.all?(vs, &is_binary/1), do: mode_ok(c), else: {:error, "values are strings"})

      _ ->
        {:error, "values lists 1 to 100 strings"}
    end
  end

  defp check_kind("json_schema", %{"schema" => s}) do
    case Schema.check(s) do
      :ok -> :ok
      {:error, {path, msg}} -> {:error, "schema#{path} #{msg}"}
    end
  end

  defp check_kind("json_schema", _), do: {:error, "json_schema needs schema"}

  defp check_kind("llm_judge", %{"rubric" => r} = c)
       when is_binary(r) and byte_size(r) in 1..8192 do
    cond do
      not model_ok?(c["model"]) ->
        {:error, "model is an alias or <provider>/<model>"}

      not labels_ok?(c["labels"]) ->
        {:error, "labels lists 2 to 10 {label, score} with scores in 0..1"}

      not threshold_ok?(c["pass_threshold"]) ->
        {:error, "pass_threshold is in 0..1"}

      true ->
        :ok
    end
  end

  defp check_kind("llm_judge", _), do: {:error, "llm_judge needs rubric (1 to 8192 bytes)"}
  defp check_kind(_kind, _c), do: :ok

  defp model_ok?(m), do: is_nil(m) or (is_binary(m) and byte_size(m) in 1..512)

  defp threshold_ok?(t), do: is_nil(t) or (is_number(t) and t >= 0 and t <= 1)

  defp mode_ok(%{"mode" => m}) when m not in [nil, "all", "any"],
    do: {:error, "mode is all or any"}

  defp mode_ok(_), do: :ok

  defp labels_ok?(nil), do: true

  defp labels_ok?(ls) when is_list(ls) and length(ls) in 2..10,
    do:
      Enum.all?(ls, fn
        %{"label" => l, "score" => s} when is_binary(l) and is_number(s) ->
          byte_size(l) in 1..200 and s >= 0 and s <= 1

        _ ->
          false
      end)

  defp labels_ok?(_), do: false

  @doc """
  Scores one output. `subject`: `output`, `expected`, `input` (`%{"messages", "variables"}`), `input_text`,
  `metadata`. `ctx`: `env_id`, `snap`, and for the script ctx and the request rows `run_id`, `online_eval_id`,
  `item_id`, `request_id`, `subject`.
  """
  @spec score(map(), map(), map()) :: result()
  def score(%{kind: kind, config: config} = evaluator, subject, ctx) do
    run(kind, config || %{}, subject, Map.put(ctx, :evaluator, evaluator))
  rescue
    e -> error("the evaluator failed: " <> Exception.message(e))
  end

  defp run("exact", c, s, _ctx) do
    case c["expected"] || s[:expected] do
      nil ->
        error("no expected output")

      exp ->
        same = norm(s.output, c, true) == norm(exp, c, true)

        verdict(
          same,
          if(same, do: "matches the expected output", else: "differs from the expected output")
        )
    end
  end

  # the pattern passed check_kind/2 (admin-configured, at most 1024 bytes) and runs under a match limit
  # sobelow_skip ["DOS.Regex"]
  defp run("regex", c, s, _ctx) do
    {:ok, re} = :re.compile(c["pattern"], re_opts(c))

    # report_errors: a hit match limit is an error, never "no match" (a negated pattern would pass)
    case :re.run(s.output, re, [:report_errors, {:match_limit, 1_000_000}, {:capture, :none}]) do
      {:error, _} ->
        error("the pattern hit its match limit")

      res ->
        hit = res == :match
        ok = if c["negate"] == true, do: not hit, else: hit
        verdict(ok, if(hit, do: "the pattern matches", else: "the pattern does not match"))
    end
  end

  defp run("contains", c, s, _ctx) do
    values = c["values"] || List.wrap(s[:expected])

    if values == [] do
      error("no values and no expected output")
    else
      out = norm(s.output, c, false)
      found = Enum.filter(values, &String.contains?(out, norm(&1, c, false)))
      share = length(found) / length(values)
      ok = if c["mode"] == "any", do: found != [], else: length(found) == length(values)

      %{
        score: share,
        passed: ok,
        reason: "#{length(found)} of #{length(values)} values found",
        cost_micros: 0,
        error: nil
      }
    end
  end

  defp run("json_schema", c, s, _ctx) do
    text =
      s.output
      |> String.trim()
      |> String.replace(~r/\A```(?:json)?\s*/, "")
      |> String.replace(~r/\s*```\z/, "")

    case Usage.decode(text) do
      nil ->
        verdict(false, "the output is not JSON")

      v ->
        case Schema.validate(c["schema"], nulls(v)) do
          :ok -> verdict(true, "matches the schema")
          {:error, {path, msg}} -> verdict(false, "value#{path} #{msg}")
        end
    end
  end

  defp run("llm_judge", c, s, ctx) do
    labels = labels(c)
    model = c["model"] || "ket.judge"

    args = %{
      "mode" => "classify",
      "labels" => Enum.map(labels, &elem(&1, 0)),
      "input" => judge_input(s),
      "instructions" => c["rubric"],
      "timeout_ms" => 10_000
    }

    {:ok, a} =
      Decide.run(ctx.env_id, args,
        snap: ctx.snap,
        alias: model,
        purpose: "eval",
        with_usage: true,
        parent_request_id: ctx[:request_id],
        meta:
          %{
            eval_run_id: ctx[:run_id],
            eval_item_id: ctx[:item_id],
            online_eval_id: ctx[:online_eval_id]
          }
          |> Map.reject(fn {_k, v} -> is_nil(v) end)
      )

    cost = a[:cost_micros] || 0

    case a do
      %{status: st, choice: label} when st in ["ok", "cached"] and is_binary(label) ->
        score = labels |> List.keyfind(label, 0, {label, 0}) |> elem(1) |> Kernel./(1)

        conf =
          if is_number(a.confidence),
            do: " (confidence #{Float.round(a.confidence / 1, 2)})",
            else: ""

        %{
          score: score,
          passed: score >= (c["pass_threshold"] || 0.5),
          reason: "judge: #{label}#{conf}",
          cost_micros: cost,
          error: nil
        }

      %{status: st} ->
        %{error("the judge gave no verdict (#{st})") | cost_micros: cost}
    end
  end

  defp run("script", c, s, ctx) do
    e = ctx.evaluator
    hook_ctx = fn -> script_ctx(e, c, s, ctx) end

    case Dispatch.run(ctx.env_id, @hook, hook_ctx,
           trigger_id: trigger_id(e, ctx),
           request_id: ctx[:request_id],
           inline: true
         ) do
      :none -> error("no ai.eval.score handler is deployed in this environment")
      {:ok, %{results: rs}} -> script_result(Enum.find(rs, &(&1 != nil)))
      {:error, %{message: m}} -> error("the ai.eval.score hook failed: #{m}")
      _ -> error("the ai.eval.score hook failed")
    end
  end

  defp script_ctx(e, c, s, ctx) do
    %{
      "evaluator" => %{"id" => e.id, "slug" => e.slug, "name" => e.name, "config" => c},
      "input" => s[:input] || %{},
      "inputText" => s[:input_text] || "",
      "output" => s.output,
      "expected" => s[:expected],
      "metadata" => s[:metadata] || %{},
      "runId" => ctx[:run_id],
      "onlineEvalId" => ctx[:online_eval_id],
      "itemId" => ctx[:item_id],
      "requestId" => ctx[:request_id],
      "subject" => ctx[:subject]
    }
  end

  defp trigger_id(e, ctx) do
    Enum.join(
      [
        ctx[:run_id] || ctx[:online_eval_id],
        ctx[:item_id] || ctx[:request_id],
        ctx[:subject],
        e.id
      ],
      ":"
    )
  end

  defp script_result(n) when is_number(n), do: number_score(n, nil, "scored by script")
  defp script_result(b) when is_boolean(b), do: verdict(b, "scored by script")

  defp script_result(%{"score" => n} = m) when is_number(n),
    do: number_score(n, m["passed"], m["reason"] || "scored by script")

  defp script_result(%{"passed" => b} = m) when is_boolean(b),
    do: verdict(b, m["reason"] || "scored by script")

  defp script_result(nil), do: error("the ai.eval.score handler returned no score")
  defp script_result(_), do: error("the ai.eval.score handler returned an invalid score")

  defp number_score(n, passed, reason) do
    s = n |> max(0) |> min(1) |> Kernel./(1)

    %{
      score: s,
      passed: if(is_boolean(passed), do: passed, else: s >= 0.5),
      reason: to_string(reason),
      cost_micros: 0,
      error: nil
    }
  end

  # labels best first, so a judge that answers the first enum value by default answers the best one
  defp labels(%{"labels" => ls}) when is_list(ls),
    do: ls |> Enum.map(&{&1["label"], &1["score"]}) |> Enum.sort_by(&(-elem(&1, 1)))

  defp labels(_), do: [{"pass", 1}, {"fail", 0}]

  # each section cut to a share of @judge_input_max bytes: the output being judged keeps all but up to 2 500 bytes
  # each for the others, then the expected output, then the input takes what is left
  @doc false
  def judge_input(s) do
    # headings, separators and truncation marks
    budget = @judge_input_max - 200

    [inp, exp, out] =
      Enum.map([s[:input_text], s[:expected], s.output], &if(is_binary(&1), do: &1, else: ""))

    out = head(out, budget - min(byte_size(exp), 2_500) - min(byte_size(inp), 2_500))
    exp = head(exp, budget - byte_size(out) - min(byte_size(inp), 2_500))
    inp = head(inp, budget - byte_size(out) - byte_size(exp))

    for {title, v} <- [{"Input", inp}, {"Expected output", exp}, {"Output to judge", out}],
        v != "",
        into: "",
        do: "## #{title}\n#{v}\n\n"
  end

  defp head(v, n) when byte_size(v) <= n, do: v

  defp head(v, n) do
    # a UTF-8-safe cut within n bytes, mark included: drop a character split at the boundary
    cut =
      case :unicode.characters_to_binary(binary_part(v, 0, max(n - byte_size(@cut_mark), 0))) do
        b when is_binary(b) -> b
        {_, good, _} -> good
      end

    cut <> @cut_mark
  end

  @doc "The micro-USD a judge call of this evaluator may cost on `subject` (0 for local kinds)."
  @spec estimate(map(), map(), map()) :: non_neg_integer()
  def estimate(%{kind: "llm_judge", config: c}, snap, input_bytes) do
    # the system prompt, labels and schema add about 1 KB to the judged text
    tokens = div(input_bytes + byte_size(c["rubric"] || "") + 1_200, 3)
    estimate_call(snap, c["model"] || "ket.judge", tokens, @judge_out_tokens)
  end

  def estimate(_evaluator, _snap, _input_bytes), do: 0

  @doc """
  The most a call to `model` with `in_tokens` and `out_tokens` costs at its first target's catalog price (0 when
  the price is unknown: the cap then holds on reported costs only).
  """
  @spec estimate_call(map(), String.t(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  def estimate_call(snap, model, in_tokens, out_tokens) do
    with {:ok, [t | _]} <- Snapshot.resolve(snap, model, :sk),
         %{data: d} <- Catalog.entry(t.provider, t.upstream_model, Map.get(snap, :overrides, %{})) do
      {c, _} = Catalog.cost(d, %{input: in_tokens, output: out_tokens})
      c
    else
      _ -> 0
    end
  end

  defp re_opts(c), do: [:unicode | if(c["case_insensitive"] == true, do: [:caseless], else: [])]

  defp norm(v, c, default_case) do
    v = to_string(v)
    v = if c["trim"] == false, do: v, else: String.trim(v)
    if Map.get(c, "case_sensitive", default_case), do: v, else: String.downcase(v)
  end

  defp verdict(ok, reason),
    do: %{
      score: if(ok, do: 1.0, else: 0.0),
      passed: ok,
      reason: reason,
      cost_micros: 0,
      error: nil
    }

  defp error(msg), do: %{score: nil, passed: nil, reason: "", cost_micros: 0, error: msg}

  defp nulls(:null), do: nil
  defp nulls(l) when is_list(l), do: Enum.map(l, &nulls/1)
  defp nulls(%{} = m), do: Map.new(m, fn {k, v} -> {k, nulls(v)} end)
  defp nulls(v), do: v
end
