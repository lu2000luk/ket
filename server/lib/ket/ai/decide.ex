defmodule Ket.AI.Decide do
  @moduledoc """
  `utils.smartDecide` (04 §7.5): bridge op `ai.smart_decide` (`bridge/2`), Op `ai_decide.run` and `ket.auto`
  (`Ket.AI.Router`) all call `run/3`.

  Input (string keys): `mode` (`pickModel` | `classify` | `boolean`), `candidates` (alias slugs; default the
  deciding set: chat aliases with a `usage_description`), `labels` (classify), `question` (boolean), `input`,
  `instructions`, `timeout_ms` (default 300, at most 10 000, capped by the caller's deadline), `cache_ttl_ms`
  (default 10 min) and `min_confidence` (0..1; a lower answer counts as no decision).

  1. Cache: a per-node Cachex entry keyed by `sha256(env, mode, candidate-set version, normalized input,
     instructions, labels | question)`; a hit answers without a call.
  2. Miss: one non-streamed call to alias `ket.decider` (`Ket.AI.Snapshot.resolve/3`: its mapping, else the
     cheapest catalog model with `json_schema`), its targets tried in order until the deadline. A chat target gets
     structured output in its native format (OpenAI/OpenRouter `response_format` json_schema, Anthropic a forced
     `decide` tool, Gemini `responseSchema`) with `max_tokens` 50 (100 for the tool), `reasoning_effort: minimal`
     (`low` on Anthropic, sent only to models with the `reasoning` capability); the system prompt lists the
     candidates as `- <alias>: <usage_description> [cost: $|$$|$$$, caps: ...]` and is byte-stable per candidate
     set, so decision calls hit the provider prompt cache. A `decision`-kind target (OpenRouter Decisions, §7.5
     step 6) gets one `choice` question over the candidates or labels (criteria = usage descriptions) or a `noul`
     question; its probabilities fill `confidence`.
  3. The decision call is recorded (`Ket.AI.Internal.record/1`: its `ai_requests` row, spend, the
     `[:ket, :ai, :request]` event) with `origin: "ket_feature"`, `purpose: "decision"` and `parent_request_id`.

  Result: `%{choice, confidence, status}` with `status` `ok`, `cached`, `timeout`, `error`, `low_confidence` or
  `no_decider`; `choice` is nil unless `ok`/`cached` (the script then keeps the requested model). Invalid input is
  `invalid_input`.

  As built (Milestone D, #76): `min_confidence` is a per-call input until the env AI settings (`ai.settings.*`,
  `ai_decide_min_confidence`) exist.
  """
  alias Ket.AI.{Adapter, Attempt, Catalog, Internal, Snapshot, Usage}
  alias Ket.AI.Router.Health
  alias Ket.Error

  @cache :ket_ai_decide
  @max_entries 50_000
  @default_timeout_ms 300
  @max_timeout_ms 10_000
  @default_ttl_ms 600_000
  @max_input 16_384
  @max_labels 50
  @modes ~w(pickModel classify boolean)

  @doc false
  def child_spec(_) do
    import Cachex.Spec, only: [hook: 1]

    Supervisor.child_spec(
      {Cachex,
       [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@max_entries, [], []})]]]},
      id: @cache
    )
  end

  @doc """
  The bridge op `ai.smart_decide` (03 §5.4): the invocation's environment and deadline, the request id as the
  decision call's parent. A failed decision is `{:ok, %{choice: nil, ...}}` (the script keeps its model).
  """
  def bridge(call, args) when is_map(args) do
    run(call.env_id, args,
      deadline_mono_ms: call[:deadline_mono_ms],
      parent_request_id: call[:request_id]
    )
  end

  @doc """
  Runs one decision for `env_id`. Opts: `deadline_mono_ms` (cap), `parent_request_id`, `snap`; for other callers
  (eval judges, #168) `alias` (the deciding model, default `ket.decider`: any alias or `<provider>/<model>`),
  `purpose` (the request row's, default `decision`), `meta` (the caller's ids, the row's properties) and `with_usage` (the answer also carries `usage` and
  `cost_micros` at the target's catalog price; 0 on a cache hit).
  """
  @spec run(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(env_id, args, opts \\ []) do
    args = stringify(args)

    # the mode first: a malformed call never loads the snapshot
    with {:ok, _} <- mode(args["mode"]),
         snap = opts[:snap] || Snapshot.get(env_id),
         {:ok, q} <- question(snap, args) do
      q =
        Map.merge(q, %{
          overrides: Map.get(snap, :overrides, %{}),
          alias: opts[:alias] || "ket.decider"
        })

      {:ok, resolve(env_id, snap, q, opts)}
    end
  end

  defp resolve(env_id, snap, q, opts) do
    key = cache_key(env_id, q)

    case cached(key) do
      # the key leaves out min_confidence, so each caller's threshold applies to the cached answer
      {:ok, %{confidence: c}} when is_number(c) and c < q.min_confidence ->
        none("low_confidence")

      {:ok, hit} ->
        hit = Map.put(hit, :status, "cached")
        if opts[:with_usage], do: Map.merge(hit, %{usage: nil, cost_micros: 0}), else: hit

      :miss ->
        fresh(key, env_id, snap, q, opts)
    end
  end

  defp fresh(key, env_id, snap, q, opts) do
    timeout = timeout(q.timeout_ms, opts[:deadline_mono_ms])
    answer = if timeout > 0, do: call(snap, env_id, q, timeout, opts), else: none("timeout")
    # only a real answer is cached
    if match?(%{status: "ok"}, answer),
      do: put(key, Map.take(answer, [:choice, :confidence]), q.ttl_ms)

    answer
  end

  # --- input --------------------------------------------------------------------------------------------------------

  defp question(snap, a) do
    with {:ok, mode} <- mode(a["mode"]),
         {:ok, choices} <- choices(mode, snap, a),
         {:ok, input} <- text(a["input"], "input"),
         {:ok, instructions} <- text(a["instructions"], "instructions"),
         {:ok, min_conf} <- min_confidence(a["min_confidence"]) do
      {:ok,
       %{
         mode: mode,
         choices: choices,
         question: a["question"],
         input: input || "",
         instructions: instructions,
         timeout_ms: int(a["timeout_ms"], @default_timeout_ms),
         ttl_ms: int(a["cache_ttl_ms"], @default_ttl_ms),
         min_confidence: min_conf
       }}
    end
  end

  defp mode(m) when m in @modes, do: {:ok, m}
  defp mode(_), do: invalid("mode is pickModel, classify or boolean")

  # pickModel: [{slug, usage_description, line}]; classify: [{label, nil, line}]; boolean: []
  defp choices("pickModel", snap, a) do
    set = deciding_set(snap)

    picked =
      case a["candidates"] || a["models"] do
        nil -> set
        names when is_list(names) -> pick_names(set, Enum.map(names, &name/1))
        _ -> :bad
      end

    case picked do
      :bad -> invalid("candidates is a list of alias slugs")
      [] -> invalid("no candidate alias with a usage description in this environment")
      cs -> {:ok, cs}
    end
  end

  defp choices("classify", _snap, %{"labels" => [_ | _] = labels}) do
    if length(labels) <= @max_labels and
         Enum.all?(labels, &(is_binary(&1) and byte_size(&1) in 1..200)),
       do: {:ok, labels |> Enum.uniq() |> Enum.map(&{&1, nil, "- " <> &1})},
       else: invalid("labels are 1 to #{@max_labels} strings of at most 200 bytes")
  end

  defp choices("classify", _snap, _), do: invalid("classify needs labels")

  defp choices("boolean", _snap, %{"question" => q})
       when is_binary(q) and byte_size(q) in 1..4096,
       do: {:ok, []}

  defp choices("boolean", _snap, _), do: invalid("boolean needs a question (at most 4096 bytes)")

  defp pick_names(set, names), do: Enum.filter(set, fn {slug, _, _} -> slug in names end)

  defp name(%{"alias" => a}) when is_binary(a), do: a
  defp name(s), do: s

  @doc """
  The deciding set of `snap` (what `ctx.models.forDeciding()` and `ket.auto` offer): chat aliases with a usage
  description, mapped in the environment, `ket.*` excluded; `[{slug, usage_description, prompt line}]` by slug.
  """
  @spec deciding_set(map()) :: [{String.t(), String.t(), String.t()}]
  def deciding_set(snap) do
    for {slug, a} <- Map.get(snap, :aliases, %{}),
        a.kind == :chat,
        is_binary(a.usage_description) and a.usage_description != "",
        not String.starts_with?(slug, "ket."),
        a.mapping != nil do
      {slug, a.usage_description, line(snap, a)}
    end
    |> Enum.sort()
  end

  defp line(snap, a) do
    data = first_entry(snap, a)
    caps = (data && data["capabilities"]) || a.requires || []
    tier = cost_tier(data)

    "- #{a.slug}: #{a.usage_description} [" <>
      Enum.join(
        Enum.reject(
          [tier && "cost: " <> tier, caps != [] && "caps: " <> Enum.join(caps, ", ")],
          &(&1 in [nil, false])
        ),
        ", "
      ) <> "]"
  end

  defp first_entry(snap, %{mapping: %{targets: [t | _]}}) do
    case Enum.find(Map.values(snap.providers), &(&1.id == t["provider_id"])) do
      nil -> nil
      p -> with %{data: d} <- Catalog.entry(p, t["upstream_model"], snap.overrides), do: d
    end
  end

  defp first_entry(_snap, _a), do: nil

  # micro-USD per million input tokens
  defp cost_tier(%{"price_input" => p}) when is_integer(p) and p < 1_000_000, do: "$"
  defp cost_tier(%{"price_input" => p}) when is_integer(p) and p < 5_000_000, do: "$$"
  defp cost_tier(%{"price_input" => p}) when is_integer(p), do: "$$$"
  defp cost_tier(_), do: nil

  defp text(nil, _f), do: {:ok, nil}
  defp text(s, _f) when is_binary(s) and byte_size(s) <= @max_input, do: {:ok, s}

  defp text(_, f), do: invalid("#{f} is a string of at most #{@max_input} bytes")

  defp min_confidence(nil), do: {:ok, 0}
  defp min_confidence(c) when is_number(c) and c >= 0 and c <= 1, do: {:ok, c}
  defp min_confidence(_), do: invalid("min_confidence is between 0 and 1")

  defp int(n, _default) when is_integer(n) and n > 0, do: n
  defp int(_, default), do: default

  defp timeout(ms, deadline) do
    ms = min(ms, @max_timeout_ms)

    case deadline do
      d when is_integer(d) -> min(ms, d - System.monotonic_time(:millisecond))
      _ -> ms
    end
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  # --- cache --------------------------------------------------------------------------------------------------------

  defp cache_key(env_id, q) do
    set = Enum.map(q.choices, fn {c, d, _} -> {c, d} end)
    norm = q.input |> String.trim() |> String.replace(~r/\s+/u, " ")

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({env_id, q.mode, set, norm, q.instructions, q.question, q.alias})
    )
  end

  defp cached(key) do
    case Cachex.get(@cache, key) do
      {:ok, %{} = hit} -> {:ok, hit}
      _ -> :miss
    end
  rescue
    _ -> :miss
  end

  defp put(key, v, ttl) do
    Cachex.put(@cache, key, v, expire: ttl)
  rescue
    _ -> :ok
  end

  # --- the decision call --------------------------------------------------------------------------------------------

  defp call(snap, env_id, q, timeout, opts) do
    deadline = System.monotonic_time(:millisecond) + timeout

    case Snapshot.resolve(snap, q.alias, :sk) do
      {:ok, targets} -> try_targets(targets, env_id, q, deadline, opts)
      {:error, _} -> none("no_decider")
    end
  end

  defp try_targets([], _env_id, _q, _deadline, _opts), do: none("error")

  defp try_targets([t | rest], env_id, q, deadline, opts) do
    left = deadline - System.monotonic_time(:millisecond)
    hkey = Health.key(env_id, t)

    cond do
      left <= 0 ->
        none("timeout")

      not Health.admit?(hkey) ->
        try_targets(rest, env_id, q, deadline, opts)

      true ->
        t0 = System.monotonic_time(:microsecond)

        case once(t, q, left) do
          {{:ok, answer, usage, format}, bodies} ->
            Health.record(hkey, :ok, ttft_ms: div(System.monotonic_time(:microsecond) - t0, 1000))
            emit(env_id, t, {format, bodies}, usage, :ok, t0, opts)
            answer |> finish(q) |> with_usage(opts, t, usage, q)

          {{:error, :timeout, format}, bodies} ->
            Health.record(hkey, :error)
            emit(env_id, t, {format, bodies}, nil, :error, t0, opts)
            none("timeout")

          {{:error, _why, format}, bodies} ->
            Health.record(hkey, :error)
            emit(env_id, t, {format, bodies}, nil, :error, t0, opts)
            try_targets(rest, env_id, q, deadline, opts)
        end
    end
  end

  defp finish(%{choice: c} = a, q) do
    cond do
      not valid_choice?(c, q) -> none("error")
      is_number(a.confidence) and a.confidence < q.min_confidence -> none("low_confidence")
      true -> %{choice: c, confidence: a.confidence, status: "ok"}
    end
  end

  defp with_usage(a, opts, t, usage, q) do
    if opts[:with_usage] do
      data = with %{data: d} <- Catalog.entry(t.provider, t.upstream_model, q.overrides), do: d
      {cost, _} = Catalog.cost(data, usage || %{})
      Map.merge(a, %{usage: usage, cost_micros: cost})
    else
      a
    end
  end

  defp valid_choice?(c, %{mode: "boolean"}), do: is_boolean(c)
  defp valid_choice?(c, q), do: Enum.any?(q.choices, &(elem(&1, 0) == c))

  defp none(status), do: %{choice: nil, confidence: nil, status: status}

  defp once(t, q, left) do
    p = t.provider
    {format, body} = request(t, q)

    attempt = %Attempt{format: format, upstream_model: t.upstream_model, body: body}

    resp =
      with {:ok, adapter} <- Adapter.module(p) |> ok_or(:no_adapter),
           do: Internal.request(adapter, p, attempt, "", max(left, 1))

    {outcome(resp, format, q), Internal.bodies(body, resp)}
  end

  defp outcome({:ok, %{status: s, body: bin}}, format, q) when s in 200..299 do
    case parse(format, Usage.decode(bin), q) do
      {:ok, answer} ->
        {u, _} = Usage.extract(usage_format(format), bin)
        {:ok, answer, Usage.normalize(usage_format(format), u), format}

      :error ->
        {:error, :unparsable, format}
    end
  end

  defp outcome({:error, %Error{code: :upstream_timeout}}, format, _q),
    do: {:error, :timeout, format}

  defp outcome({:ok, %{status: _}}, format, _q), do: {:error, :status, format}
  defp outcome(_resp, format, _q), do: {:error, :failed, format}

  defp ok_or({:ok, v}, _), do: {:ok, v}
  defp ok_or(_, why), do: {:error, why}

  defp usage_format(:or_decision), do: :oa_chat
  defp usage_format(f), do: f

  @doc false
  # {egress format, body} for target `t`: decision kind, else the provider's native structured output
  def request(t, q) do
    cond do
      # the ket.decider alias is decision-kind whatever its targets are; the catalog says what the model is
      catalog_kind(t, q) == :decision ->
        {:or_decision, Map.put(decision_body(q), "model", t.upstream_model)}

      t.provider.api_type == :anthropic ->
        {:an_msg, anthropic_body(t, q)}

      t.provider.api_type == :google ->
        {:gm_gen, google_body(q)}

      true ->
        {:oa_chat, openai_body(t, q)}
    end
  end

  defp catalog_kind(t, q) do
    case Catalog.entry(t.provider, t.upstream_model, Map.get(q, :overrides, %{})) do
      %{data: d} -> Catalog.kind(d)
      _ -> nil
    end
  end

  defp reasoning?(t, q) do
    case Catalog.entry(t.provider, t.upstream_model, Map.get(q, :overrides, %{})) do
      %{data: d} -> "reasoning" in (d["capabilities"] || [])
      _ -> false
    end
  end

  @doc false
  def system_prompt(%{mode: "pickModel"} = q) do
    """
    Pick the model best suited to answer the user's message. Candidates:
    #{Enum.map_join(q.choices, "\n", &elem(&1, 2))}
    Answer with the candidate's name in "choice" and your confidence from 0 to 1 in "confidence".\
    """ <> extra(q)
  end

  def system_prompt(%{mode: "classify"} = q) do
    """
    Classify the user's message with exactly one label. Labels:
    #{Enum.map_join(q.choices, "\n", &elem(&1, 2))}
    Answer with the label in "choice" and your confidence from 0 to 1 in "confidence".\
    """ <> extra(q)
  end

  def system_prompt(%{mode: "boolean"} = q) do
    """
    Answer the question about the user's message with true or false: #{q.question}
    Answer in "choice" and your confidence from 0 to 1 in "confidence".\
    """ <> extra(q)
  end

  defp extra(%{instructions: i}) when is_binary(i) and i != "", do: "\n\n" <> i
  defp extra(_), do: ""

  defp choice_schema(%{mode: "boolean"}), do: %{"type" => "boolean"}
  defp choice_schema(q), do: %{"type" => "string", "enum" => Enum.map(q.choices, &elem(&1, 0))}

  defp schema(q),
    do: %{
      "type" => "object",
      "properties" => %{"choice" => choice_schema(q), "confidence" => %{"type" => "number"}},
      "required" => ["choice", "confidence"],
      "additionalProperties" => false
    }

  defp user_text(%{input: ""}), do: "(empty)"
  defp user_text(q), do: q.input

  defp openai_body(t, q) do
    body = %{
      "messages" => [
        %{"role" => "system", "content" => system_prompt(q)},
        %{"role" => "user", "content" => user_text(q)}
      ],
      "max_tokens" => 50,
      "response_format" => %{
        "type" => "json_schema",
        "json_schema" => %{"name" => "decision", "strict" => true, "schema" => schema(q)}
      }
    }

    if reasoning?(t, q), do: Map.put(body, "reasoning_effort", "minimal"), else: body
  end

  defp anthropic_body(t, q) do
    body = %{
      "max_tokens" => 100,
      "system" => system_prompt(q),
      "messages" => [%{"role" => "user", "content" => user_text(q)}],
      "tools" => [
        %{
          "name" => "decide",
          "description" => "Record the decision.",
          "input_schema" => Map.delete(schema(q), "additionalProperties")
        }
      ],
      "tool_choice" => %{"type" => "tool", "name" => "decide"}
    }

    # minimal is clamped to low on Anthropic (04 §5.3)
    if reasoning?(t, q), do: Map.put(body, "output_config", %{"effort" => "low"}), else: body
  end

  defp google_body(q) do
    choice =
      case choice_schema(q) do
        %{"type" => "boolean"} -> %{"type" => "BOOLEAN"}
        %{"enum" => e} -> %{"type" => "STRING", "enum" => e}
      end

    %{
      "systemInstruction" => %{"parts" => [%{"text" => system_prompt(q)}]},
      "contents" => [%{"role" => "user", "parts" => [%{"text" => user_text(q)}]}],
      "generationConfig" => %{
        "maxOutputTokens" => 50,
        "responseMimeType" => "application/json",
        "responseSchema" => %{
          "type" => "OBJECT",
          "properties" => %{"choice" => choice, "confidence" => %{"type" => "NUMBER"}},
          "required" => ["choice"]
        }
      }
    }
  end

  defp decision_body(%{mode: "boolean"} = q),
    do: %{
      "state" => [user_text(q)],
      "questions" => %{"decision" => %{"type" => "noul", "instructions" => q.question}}
    }

  defp decision_body(q),
    do: %{
      "state" => [user_text(q)],
      "questions" => %{
        "decision" => %{
          "type" => "choice",
          "instructions" => q.instructions || "Pick the best option for the input.",
          "criteria" => Map.new(q.choices, fn {c, d, _} -> {c, d || c} end)
        }
      }
    }

  # --- answers ------------------------------------------------------------------------------------------------------

  defp parse(:oa_chat, %{"choices" => [%{"message" => %{"content" => c}} | _]}, _q)
       when is_binary(c),
       do: json_answer(c)

  defp parse(:an_msg, %{"content" => parts}, _q) when is_list(parts) do
    case Enum.find(parts, &(&1["type"] == "tool_use")) do
      %{"input" => %{} = i} -> answer(i)
      _ -> :error
    end
  end

  defp parse(
         :gm_gen,
         %{"candidates" => [%{"content" => %{"parts" => [%{"text" => t} | _]}} | _]},
         _q
       )
       when is_binary(t),
       do: json_answer(t)

  defp parse(:or_decision, %{"decision" => %{"probabilities" => %{} = probs}}, q),
    do: decision_answer(probs, q)

  defp parse(_, _, _), do: :error

  defp json_answer(text) do
    case Usage.decode(strip_fences(text)) do
      %{} = m -> answer(m)
      _ -> :error
    end
  end

  defp strip_fences(t) do
    t
    |> String.trim()
    |> String.replace(~r/\A```(?:json)?\s*/, "")
    |> String.replace(~r/\s*```\z/, "")
  end

  defp answer(%{"choice" => c} = m) when is_binary(c) or is_boolean(c),
    do: {:ok, %{choice: c, confidence: conf(m["confidence"])}}

  defp answer(_), do: :error

  defp conf(c) when is_number(c), do: c / 1
  defp conf(_), do: nil

  # noul: probability of yes; choice: the most probable option
  defp decision_answer(probs, %{mode: "boolean"}) do
    yes = conf(probs["yes"]) || 0.0
    {:ok, %{choice: yes >= 0.5, confidence: max(yes, 1 - yes)}}
  end

  defp decision_answer(probs, _q) do
    case Enum.max_by(probs, fn {_, p} -> prob(p) end, fn -> nil end) do
      {c, p} when is_number(p) -> {:ok, %{choice: c, confidence: p / 1}}
      _ -> :error
    end
  end

  defp prob(p) when is_number(p), do: p
  defp prob(_), do: -1

  # --- telemetry ----------------------------------------------------------------------------------------------------

  # the decision call's request row (`Ket.AI.Internal.record/1`); the parent request and `meta` are its properties
  defp emit(env_id, t, {format, bodies}, usage, status, t0, opts) do
    bodies
    |> Map.merge(%{
      target: t,
      duration_us: System.monotonic_time(:microsecond) - t0,
      parent_request_id: opts[:parent_request_id],
      origin: "ket_feature",
      purpose: opts[:purpose] || "decision",
      org_id: t.provider.org_id,
      env_id: env_id,
      model: opts[:alias] || "ket.decider",
      ingress_format: format,
      egress_format: format,
      attempts: 1,
      usage: usage,
      usage_estimated: usage == nil,
      finish_reason: nil,
      status: status,
      error: if(status == :ok, do: nil, else: :upstream_error),
      properties:
        Map.merge(
          Keyword.get(opts, :meta, %{}),
          if(opts[:parent_request_id],
            do: %{parent_request_id: opts[:parent_request_id]},
            else: %{}
          )
        )
    })
    |> Internal.record()
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
end
