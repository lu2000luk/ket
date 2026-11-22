defmodule Ket.AI.Decisions do
  @moduledoc """
  Decision requests (04 §24.7, #144): `POST /ai/v1/decisions` in OpenRouter's Decisions shape,
  `{model, state, questions, assets?}`.

    * `validate/1` checks the body at the trust boundary: `state` a string or 1 to 64 items (strings, or
      `{type: "image_url" | "input_audio" | "video_url", …}`), `questions` 1 to 32 named questions
      (`{type: "choice" | "noul" | "score" | "box", instructions?, criteria?}`; names 1 to 64 bytes, `criteria` a map
      of option → description), `assets` optional. Everything else passes through to the provider.
    * A decision-kind model (OpenRouter's `/api/alpha/decisions`) gets the body unchanged.
    * A decision alias may target a chat model with `json_schema` (owner ruling, Milestone D). `chat_body/3` turns
      the questions into structured output in the target's native chat format (OpenAI/OpenRouter `response_format`
      json_schema, an Anthropic forced `answer` tool, Gemini `responseSchema`), the state into the user message
      (text, and images where the format takes them). `from_chat/3` maps the answer back: per question
      `{type, answer, confidence, probabilities}` (`choice`: the answer gets `confidence`, the other options share
      the rest; `noul`: `yes`/`no`), `score` a `score` from 0 to 1, `box` a `box` of `x_min, y_min, x_max, y_max`
      fractions; `usage` as `prompt_tokens`, `completion_tokens` (with `prompt_tokens_details` /
      `completion_tokens_details` when there are cache or reasoning tokens) and `cost` (USD) of the chat call.
      Question names are 1 to 64 of `[a-zA-Z0-9_.-]` and not `usage`; `stream` is refused.

  shortcut: a chat model's `confidence` is self-reported, not calibrated like a decision model's; the translated
  answer's field names follow the mock's Decisions answers and are **[verify]**d against OpenRouter by the live
  smoke.
  """
  alias Ket.AI.Usage
  alias Ket.Error

  @max_state 64
  @max_questions 32
  @max_criteria 100
  @types ~w(choice noul score box)
  @media ~w(image_url input_audio video_url)
  @chat_formats [:oa_chat, :an_msg, :gm_gen]
  @gemini_thinking 128

  @doc "The chat formats a translated decision can use, in preference order."
  @spec chat_formats() :: [atom()]
  def chat_formats, do: @chat_formats

  @doc "Validates a decoded decisions body; `{:ok, question count}` or `invalid_input`."
  @spec validate(map()) :: {:ok, pos_integer()} | {:error, Error.t()}
  def validate(b) do
    with :ok <- state(b["state"]),
         :ok <- no_stream(b["stream"]) do
      questions(b["questions"])
    end
  end

  # the Decisions answer is one JSON object; a streamed (SSE) reply would be read as a whole body
  defp no_stream(s) when s in [nil, false, :null], do: :ok
  defp no_stream(_), do: bad("decisions do not stream; leave stream out or false")

  defp state(s) when is_binary(s), do: :ok

  defp state([_ | _] = items) when length(items) <= @max_state do
    if Enum.all?(items, &item?/1),
      do: :ok,
      else:
        bad("state items are strings or {type: image_url | input_audio | video_url, ...} objects")
  end

  defp state(_), do: bad("state is a string or a list of 1 to #{@max_state} items")

  defp item?(s) when is_binary(s), do: true
  defp item?(%{"type" => "text", "text" => t}) when is_binary(t), do: true
  defp item?(%{"type" => t}) when t in @media, do: true
  defp item?(_), do: false

  defp questions(%{} = qs) when map_size(qs) in 1..@max_questions do
    case Enum.find(qs, fn {name, q} -> not question?(name, q) end) do
      nil ->
        {:ok, map_size(qs)}

      {name, _} ->
        bad(
          "question #{String.slice(name, 0, 64)}: a name of 1 to 64 letters, digits, _ . - (not usage) and " <>
            "{type: choice | noul | score | box, instructions?: string, criteria?: {option: description}}"
        )
    end
  end

  defp questions(_), do: bad("questions is an object of 1 to #{@max_questions} named questions")

  # `usage` is the answer envelope's own key; the charset is what Anthropic tool schemas accept
  defp question?(name, %{"type" => t} = q) when t in @types and name != "usage",
    do:
      Regex.match?(~r/\A[a-zA-Z0-9_.-]{1,64}\z/, name) and
        (q["instructions"] in [nil, :null] or is_binary(q["instructions"])) and
        criteria?(q["criteria"])

  defp question?(_, _), do: false

  defp criteria?(c) when c in [nil, :null], do: true

  defp criteria?(%{} = c) when map_size(c) in 1..@max_criteria,
    do: Enum.all?(c, fn {k, v} -> byte_size(k) in 1..200 and (is_binary(v) or v == :null) end)

  defp criteria?(_), do: false

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  # --- decision → chat structured output --------------------------------------------------------------------------

  @doc """
  The chat body asking target format `egress` (`:oa_chat`, `:an_msg` or `:gm_gen`) the questions of decisions body
  `b`; `reasoning?` sends the lowest effort to reasoning models. `unsupported_feature` for state media the format
  does not take.
  """
  @spec chat_body(atom(), map(), boolean()) :: {:ok, map()} | {:error, Error.t()}
  def chat_body(egress, b, reasoning?) do
    qs = sorted(b["questions"])
    max_tokens = min(64 * length(qs) + 64, 4096)

    with {:ok, parts} <- parts(egress, List.wrap(b["state"])) do
      {:ok, body(egress, system_prompt(qs), parts, qs, max_tokens, reasoning?)}
    end
  end

  defp sorted(qs), do: Enum.sort_by(qs, &elem(&1, 0))

  defp body(:oa_chat, system, parts, qs, max_tokens, reasoning?) do
    b = %{
      "messages" => [
        %{"role" => "system", "content" => system},
        %{"role" => "user", "content" => parts}
      ],
      "max_tokens" => max_tokens,
      "response_format" => %{
        "type" => "json_schema",
        "json_schema" => %{"name" => "decisions", "strict" => true, "schema" => schema(qs)}
      }
    }

    if reasoning?, do: Map.put(b, "reasoning_effort", "minimal"), else: b
  end

  defp body(:an_msg, system, parts, qs, max_tokens, reasoning?) do
    b = %{
      "max_tokens" => max_tokens,
      "system" => system,
      "messages" => [%{"role" => "user", "content" => parts}],
      "tools" => [
        %{
          "name" => "answer",
          "description" => "Record the answers to every question.",
          "input_schema" => schema(qs)
        }
      ],
      "tool_choice" => %{"type" => "tool", "name" => "answer"}
    }

    # minimal is clamped to low on Anthropic (04 §5.3)
    if reasoning?, do: Map.put(b, "output_config", %{"effort" => "low"}), else: b
  end

  # Gemini counts thoughts in maxOutputTokens: a small thinking budget on top, so the answer is not cut off
  defp body(:gm_gen, system, parts, qs, max_tokens, reasoning?) do
    config = %{
      "maxOutputTokens" => max_tokens,
      "responseMimeType" => "application/json",
      "responseSchema" => gemini(schema(qs))
    }

    config =
      if reasoning?,
        do:
          Map.merge(config, %{
            "maxOutputTokens" => max_tokens + @gemini_thinking,
            "thinkingConfig" => %{"thinkingBudget" => @gemini_thinking}
          }),
        else: config

    %{
      "systemInstruction" => %{"parts" => [%{"text" => system}]},
      "contents" => [%{"role" => "user", "parts" => parts}],
      "generationConfig" => config
    }
  end

  @doc false
  # byte-stable per question set, so repeated decisions hit the provider's prompt cache
  def system_prompt(qs) do
    "Answer every question about the user's input. Questions:\n" <>
      Enum.map_join(qs, "\n", &question_line/1) <>
      ~s(\nFor each question give "answer" and your confidence from 0 to 1 in "confidence". ) <>
      "A noul question is answered true for yes; a score question with a number from 0 (lowest) to 1 " <>
      "(highest); a box question with the bounding box as fractions of the image (x_min, y_min, x_max, y_max)."
  end

  defp question_line({name, q}) do
    head = "- #{name} (#{q["type"]})" <> instructions(q["instructions"])

    case options(q) do
      [] -> head
      opts -> head <> "\n" <> Enum.map_join(opts, "\n", fn {k, d} -> "  - #{k}: #{d}" end)
    end
  end

  defp instructions(i) when is_binary(i) and i != "", do: ": " <> i
  defp instructions(_), do: ""

  defp options(%{"criteria" => %{} = c}),
    do: c |> Enum.map(fn {k, v} -> {k, if(is_binary(v), do: v, else: k)} end) |> Enum.sort()

  defp options(_), do: []

  defp schema(qs),
    do: %{
      "type" => "object",
      "properties" => Map.new(qs, fn {name, q} -> {name, answer_schema(q)} end),
      "required" => Enum.map(qs, &elem(&1, 0)),
      "additionalProperties" => false
    }

  defp answer_schema(q),
    do: %{
      "type" => "object",
      "properties" => %{"answer" => answer_type(q), "confidence" => %{"type" => "number"}},
      "required" => ["answer", "confidence"],
      "additionalProperties" => false
    }

  defp answer_type(%{"type" => "noul"}), do: %{"type" => "boolean"}
  defp answer_type(%{"type" => "score"}), do: %{"type" => "number"}

  defp answer_type(%{"type" => "box"}),
    do: %{
      "type" => "object",
      "properties" => Map.new(~w(x_min y_min x_max y_max), &{&1, %{"type" => "number"}}),
      "required" => ~w(x_min y_min x_max y_max),
      "additionalProperties" => false
    }

  defp answer_type(q) do
    case options(q) do
      [] -> %{"type" => "string"}
      opts -> %{"type" => "string", "enum" => Enum.map(opts, &elem(&1, 0))}
    end
  end

  # Gemini's OpenAPI subset: upper-case types, no additionalProperties
  defp gemini(%{} = s) do
    s
    |> Map.delete("additionalProperties")
    |> Map.new(fn
      {"type", t} -> {"type", String.upcase(t)}
      {"properties", ps} -> {"properties", Map.new(ps, fn {k, v} -> {k, gemini(v)} end)}
      kv -> kv
    end)
  end

  # the state as the user message's content parts
  defp parts(egress, items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case part(egress, item) do
        {:ok, p} -> {:cont, {:ok, [p | acc]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, ps} -> {:ok, Enum.reverse(ps)}
      e -> e
    end
  end

  defp part(egress, s) when is_binary(s), do: {:ok, text(egress, s)}
  defp part(egress, %{"type" => "text", "text" => s}), do: {:ok, text(egress, s)}

  defp part(egress, %{"type" => "image_url"} = item) do
    case {egress, url(item["image_url"]), data_url(url(item["image_url"]))} do
      {_, nil, _} ->
        unsupported("an image_url item needs a url")

      {:oa_chat, u, _} ->
        {:ok, %{"type" => "image_url", "image_url" => %{"url" => u}}}

      {:an_msg, _, {mime, data}} ->
        {:ok,
         %{
           "type" => "image",
           "source" => %{"type" => "base64", "media_type" => mime, "data" => data}
         }}

      {:an_msg, u, nil} ->
        {:ok, %{"type" => "image", "source" => %{"type" => "url", "url" => u}}}

      {:gm_gen, _, {mime, data}} ->
        {:ok, %{"inlineData" => %{"mimeType" => mime, "data" => data}}}

      {:gm_gen, _, nil} ->
        unsupported("a Gemini chat model takes state images as data: URLs only")
    end
  end

  defp part(:oa_chat, %{"type" => "input_audio", "input_audio" => %{} = a}),
    do: {:ok, %{"type" => "input_audio", "input_audio" => a}}

  defp part(_egress, %{"type" => t}),
    do: unsupported("a chat model behind a decision alias does not take #{t} state items")

  defp text(:gm_gen, s), do: %{"text" => s}
  defp text(_, s), do: %{"type" => "text", "text" => s}

  defp url(u) when is_binary(u), do: u
  defp url(%{"url" => u}) when is_binary(u), do: u
  defp url(_), do: nil

  defp data_url("data:" <> rest) do
    case String.split(rest, ";base64,", parts: 2) do
      [mime, data] when byte_size(mime) in 1..100 -> {mime, data}
      _ -> nil
    end
  end

  defp data_url(_), do: nil

  defp unsupported(msg), do: {:error, Error.new(:unsupported_feature, msg)}

  # --- chat answer → decisions answer -----------------------------------------------------------------------------

  @doc """
  The decisions-shaped body of chat answer `bin` (format `egress`) to decisions body `b`: `{body, usage}` with
  `usage` the chat call's normalized `Ket.AI.Usage` (nil when it reported none; Gemini thoughts counted as output),
  or `{:error, upstream_error, usage}` when the model did not answer in the schema (the tokens were still spent).
  """
  @spec from_chat(atom(), binary(), map()) ::
          {binary(), Usage.t() | nil} | {:error, Error.t(), Usage.t() | nil}
  def from_chat(egress, bin, b) do
    decoded = Usage.decode(bin)
    n = spent(egress, bin)

    with %{} = answers <- answers(egress, decoded),
         {:ok, out} <- map_answers(sorted(b["questions"]), answers) do
      out = if n, do: Map.put(out, "usage", client_usage(n)), else: out
      {:json.encode(out) |> IO.iodata_to_binary(), n}
    else
      _ ->
        {:error,
         Error.new(:upstream_error, "the model did not answer the questions in the schema"), n}
    end
  end

  # Gemini reports thoughts apart from candidates; both are billed as output
  defp spent(egress, bin) do
    {u, _} = Usage.extract(egress, bin)

    case Usage.normalize(egress, u) do
      %{} = n when egress == :gm_gen -> %{n | output: n.output + n.reasoning}
      n -> n
    end
  end

  # OpenAI-shaped, with the cache and reasoning detail when there is any
  defp client_usage(n) do
    %{
      "prompt_tokens" => n.input + n.cache_read + n.cache_write_5m + n.cache_write_1h,
      "completion_tokens" => n.output
    }
    |> put_if(n.cache_read + n.cache_write_5m + n.cache_write_1h > 0, "prompt_tokens_details", %{
      "cached_tokens" => n.cache_read,
      "cache_write_tokens" => n.cache_write_5m + n.cache_write_1h
    })
    |> put_if(n.reasoning > 0, "completion_tokens_details", %{"reasoning_tokens" => n.reasoning})
    |> put_if(
      is_integer(n.upstream_cost_micros),
      "cost",
      (n.upstream_cost_micros || 0) / 1_000_000
    )
  end

  defp put_if(m, true, k, v), do: Map.put(m, k, v)
  defp put_if(m, false, _k, _v), do: m

  defp answers(:oa_chat, %{"choices" => [%{"message" => %{"content" => c}} | _]})
       when is_binary(c),
       do: json(c)

  defp answers(:an_msg, %{"content" => parts}) when is_list(parts) do
    case Enum.find(parts, &(is_map(&1) and &1["type"] == "tool_use")) do
      %{"input" => %{} = i} -> i
      _ -> nil
    end
  end

  defp answers(:gm_gen, %{
         "candidates" => [%{"content" => %{"parts" => [%{"text" => t} | _]}} | _]
       })
       when is_binary(t),
       do: json(t)

  defp answers(_, _), do: nil

  defp json(text) do
    text
    |> String.trim()
    |> String.replace_prefix("```json", "")
    |> String.replace_prefix("```", "")
    |> String.replace_suffix("```", "")
    |> String.trim()
    |> Usage.decode()
  end

  defp map_answers(qs, answers) do
    Enum.reduce_while(qs, {:ok, %{}}, fn {name, q}, {:ok, acc} ->
      case answer(q, answers[name]) do
        {:ok, a} -> {:cont, {:ok, Map.put(acc, name, a)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp answer(q, %{"answer" => a} = m) do
    c = confidence(m["confidence"])
    base = %{"type" => q["type"], "answer" => a, "confidence" => c}
    typed(q, a, c, base)
  end

  defp answer(_q, _), do: :error

  defp typed(%{"type" => "noul"}, a, c, base) when is_boolean(a) do
    yes = if a, do: c, else: 1 - c
    {:ok, Map.put(base, "probabilities", %{"yes" => yes, "no" => 1 - yes})}
  end

  defp typed(%{"type" => "score"}, a, _c, base) when is_number(a),
    do: {:ok, base |> Map.delete("answer") |> Map.put("score", clamp(a))}

  defp typed(%{"type" => "box"}, %{} = a, _c, base) do
    keys = ~w(x_min y_min x_max y_max)

    if Enum.all?(keys, &is_number(a[&1])),
      do:
        {:ok, base |> Map.delete("answer") |> Map.put("box", Map.new(keys, &{&1, clamp(a[&1])}))},
      else: :error
  end

  defp typed(%{"type" => "choice"} = q, a, c, base) when is_binary(a) do
    case Enum.map(options(q), &elem(&1, 0)) do
      [] ->
        {:ok, Map.put(base, "probabilities", %{a => c})}

      keys ->
        if a in keys, do: {:ok, Map.put(base, "probabilities", spread(keys, a, c))}, else: :error
    end
  end

  defp typed(_q, _a, _c, _base), do: :error

  # the chosen option gets the confidence, the others share the rest evenly
  defp spread(keys, a, c) do
    rest = if length(keys) > 1, do: (1 - c) / (length(keys) - 1), else: 0.0
    Map.new(keys, &{&1, if(&1 == a, do: c, else: rest)})
  end

  defp confidence(c) when is_number(c), do: clamp(c)
  defp confidence(_), do: 0.5

  # clamped before the float conversion: a 400-digit integer from the model would overflow `/`
  defp clamp(x), do: x |> max(0.0) |> min(1.0) |> Kernel./(1)
end
