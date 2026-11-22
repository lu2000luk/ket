defmodule Ket.AI.Satisfaction do
  @moduledoc """
  User message satisfaction estimation (04 §13): for each assistant message (`msg_`) the probability that its user
  would give positive feedback, before they give any, mapped to the configured sentiment options (06 §3.6).

  This module holds the pure parts; the pipeline is `Ket.AI.Satisfaction.Estimator` (provisional at the response,
  final at window close, updated on late signals), the store `Ket.AI.Satisfaction.Store` (CH
  `ai_satisfaction_estimates`), the learned model `Ket.AI.Satisfaction.Learn` and the judge `Ket.AI.Satisfaction.Judge`.

  Raw features (`features` of a row, numbers only, never text):

    * server, at the response: `finish_length`, `finish_filter`, `aborted`, `slow` (TTFT over twice the target's
      EWMA and over 2 s), `out_tokens`
    * follow-up, from the next request of the conversation (`followup/2`, on its request path): `srv_regenerate`,
      `srv_edit` (the same messages as the previous request are a regenerate, the same prefix with another last user
      message an edit),
      `similarity` (trigram Jaccard of the new user message and the previous one), `negativity`, `gratitude`
      (lexicons), `gap_ms` (since the previous response), `followed` = 1; or `ended` = 1 when the window closed by time
    * SDK (`$ai_interaction`): `copy`, `share`, `regenerate`, `edit`, `stop`, `abandon` (counts), `dwell_ms`
    * `judge`: the sampled LLM judge's 1..5, 0 when not judged

  `inputs/1` turns them into the model inputs (`input_names/0`): `dwell` is ≥ half the reading time of the output
  (200 ms per output token, at least 3 s), `rephrase` is similarity ≥ 0.6 on a plain follow-up, `quick_negative` a
  negative follow-up within 20 s, `judge` is `(judge - 3) / 2`. Explicit thumbs, ratings and sentiments are labels,
  never inputs (`label/2`).

  Model `heuristic-1` (`heuristic/0`): a logistic function over hand-set weights from the §13.1 priors; the learned
  per-project model has the same shape. `score/2` gives `score` (P(positive)), `confidence`
  (`(1 - 0.5^k) × (1 - H₂(score))`, `k` the informative inputs present, so conflicting or missing signals keep it
  low) and `top_factors` (the 3 largest |weight × input|).
  """

  @inputs ~w(copy share dwell gratitude regenerate edit stop aborted abandon rephrase negativity quick_negative
             finish_length finish_filter slow ended judge)

  @heuristic %{
    "version" => "heuristic-1",
    "bias" => 1.0,
    "weights" => %{
      "copy" => 1.2,
      "share" => 1.0,
      "dwell" => 0.5,
      "gratitude" => 1.8,
      "regenerate" => -2.0,
      "edit" => -1.4,
      "stop" => -1.2,
      "aborted" => -0.8,
      "abandon" => -0.5,
      "rephrase" => -1.2,
      "negativity" => -1.6,
      "quick_negative" => -0.6,
      "finish_length" => -0.7,
      "finish_filter" => -1.5,
      "slow" => -0.3,
      "ended" => 0.0,
      "judge" => 2.0
    }
  }

  # 06 §3.6 built-in default set
  @default_options [
    %{"value" => "negative", "label" => "Negative", "icon" => "thumbs-down", "score" => 0.0},
    %{"value" => "neutral", "label" => "Neutral", "score" => 0.5},
    %{"value" => "positive", "label" => "Positive", "icon" => "thumbs-up", "score" => 1.0}
  ]

  @max_text 1_024
  # follow-up lexicons (literal alternations: linear on the ≤ 1 KB prefix)
  @neg_re ~r/(?:^|[^\p{L}'])(?:no|nope|wrong|incorrect|useless|still|not\s+working|doesn't\s+work|does\s+not\s+work|didn't\s+work|that's\s+not|that\s+is\s+not|not\s+what\s+i|not\s+right|you\s+didn't|broken|worse|error|fails|failed|nein|falsch|faux|incorrecto|equivocado|sbagliato|errado|non\s+funziona|no\s+funciona)(?=$|[^\p{L}'])/iu
  @grat_re ~r/(?:^|[^\p{L}'])(?:thanks|thank\s+you|thx|perfect|great|awesome|excellent|brilliant|works\s+now|that\s+worked|it\s+works|helpful|nice|love\s+it|danke|merci|gracias|grazie|obrigado|perfetto|perfecto|parfait|genial)(?=$|[^\p{L}'])/iu

  @doc "The model input names, in order."
  def input_names, do: @inputs

  @doc ~s(Model `heuristic-1`: `%{"version", "bias", "weights"}`.)
  def heuristic, do: @heuristic

  @doc "The built-in sentiment option set (06 §3.6)."
  def default_options, do: @default_options

  # --- server features ----------------------------------------------------------------------------------------------

  @doc """
  Server features of a finished response: `status` (`:ok | :client_aborted | ...`), `finish_reason` (any format's
  spelling), `ttft_ms` and the target's TTFT EWMA (`ewma_ms`, nil when unknown), `out_tokens`.
  """
  @spec server_features(map()) :: map()
  def server_features(o) do
    finish = o[:finish_reason] |> to_string() |> String.downcase()
    ttft = o[:ttft_ms]
    ewma = o[:ewma_ms]

    %{
      "finish_length" => flag(finish in ["length", "max_tokens", "max_output_tokens"]),
      "finish_filter" =>
        flag(
          finish in ["content_filter", "safety", "refusal", "recitation", "prohibited_content"]
        ),
      "aborted" => flag(o[:status] == :client_aborted),
      "slow" =>
        flag(
          is_number(ttft) and is_number(ewma) and ewma > 0 and ttft > 2 * ewma and ttft > 2_000
        ),
      "out_tokens" => (is_integer(o[:out_tokens]) && o[:out_tokens]) || 0
    }
  end

  defp flag(true), do: 1
  defp flag(_), do: 0

  # --- follow-up (request path of the next request) -------------------------------------------------------------------

  @doc """
  What the next request of a conversation says about the previous assistant message, computed on its request path
  from the decoded body (≤ 1 KB per message, numbers only). `conv` is the router's conversation (`entry` as of the
  previous request). Returns nil for a body without a user message, else `%{features, changes, texts}`: `changes`
  the request's hashes to keep in the entry (`last_user_hash` of the last user message, `last_prefix_hash` of the
  messages before it, `last_full_hash` of all of them), `texts` `{prompt, answer, next}` for the sampled judge
  (never stored). `features` is nil for the first request of a conversation and for a continuation (the same last
  user message with more messages after it, e.g. a tool loop).

  Structure against the previous request (04 §13.1): the same messages again is a regenerate; the same non-empty
  prefix with a different last user message an edit; anything else (a grown history, a stateless request with only
  the new message, a sliding window) a plain follow-up.
  """
  @spec followup(map(), map() | nil, integer()) :: map() | nil
  def followup(req, conv, now_ms \\ System.os_time(:millisecond))
  def followup(_req, nil, _now), do: nil

  def followup(req, conv, now_ms) do
    msgs = messages(req[:body])
    users = for m <- msgs, user_message?(m), do: text(m)

    case List.last(users) do
      nil -> nil
      last -> followup_of(msgs, users, last, conv.entry, now_ms)
    end
  end

  # a user turn without text (an Anthropic tool_result) is not a user message here
  defp user_message?(m), do: role(m) == "user" and text(m) != ""

  defp followup_of(msgs, users, last, e, now_ms) do
    {after_last, upto} = msgs |> Enum.reverse() |> Enum.split_while(&(not user_message?(&1)))
    prefix = upto |> tl() |> Enum.reverse()

    changes = %{
      last_user_hash: hash([last]),
      last_prefix_hash: if(prefix != [], do: hash(Enum.map(prefix, &msg_io/1))),
      last_full_hash: hash(Enum.map(msgs, &msg_io/1))
    }

    if first_or_continuation?(e, after_last, changes) do
      %{features: nil, changes: changes, texts: nil}
    else
      %{
        features: follow_features(e, changes, users, last, now_ms),
        changes: changes,
        texts: texts(msgs, users)
      }
    end
  end

  defp first_or_continuation?(e, after_last, changes) do
    # the same user message with new messages after it: a tool loop step, not a reply to the answer
    e.turns == 0 or e[:last_message_id] == nil or
      (after_last != [] and changes.last_user_hash == e[:last_user_hash] and
         changes.last_full_hash != e[:last_full_hash])
  end

  defp msg_io(m), do: [role(m) || "", 0, text(m)]

  defp hash(iodata), do: :crypto.hash(:sha256, Enum.intersperse(iodata, 1)) |> binary_part(0, 8)

  defp follow_features(e, changes, users, last, now_ms) do
    base = %{
      "followed" => 1,
      "gap_ms" => max(now_ms - e.last_seen_ms, 0),
      "negativity" => flag(Regex.match?(@neg_re, last)),
      "gratitude" => flag(Regex.match?(@grat_re, last))
    }

    cond do
      changes.last_full_hash == e[:last_full_hash] ->
        Map.merge(base, %{"srv_regenerate" => 1, "negativity" => 0, "gratitude" => 0})

      changes.last_prefix_hash != nil and changes.last_prefix_hash == e[:last_prefix_hash] ->
        Map.put(base, "srv_edit", 1)

      true ->
        prev = users |> Enum.drop(-1) |> List.last()
        Map.put(base, "similarity", if(prev, do: Float.round(jaccard(prev, last), 3), else: 0.0))
    end
  end

  # the judge's view: the previous prompt, the answer it got, and this follow-up
  defp texts(msgs, users) do
    answer = msgs |> Enum.reverse() |> Enum.drop_while(&(role(&1) == "user")) |> List.first()

    case {users |> Enum.drop(-1) |> List.last(), answer} do
      {prompt, %{} = a} when is_binary(prompt) ->
        if role(a) in ["assistant", "model"], do: {prompt, text(a), List.last(users)}

      _ ->
        nil
    end
  end

  defp messages(%{"messages" => m}) when is_list(m), do: Enum.filter(m, &is_map/1)
  defp messages(%{"input" => m}) when is_list(m), do: Enum.filter(m, &is_map/1)
  defp messages(%{"input" => s}) when is_binary(s), do: [%{"role" => "user", "content" => s}]
  defp messages(%{"contents" => m}) when is_list(m), do: Enum.filter(m, &is_map/1)
  defp messages(_), do: []

  defp role(%{"role" => r}) when is_binary(r), do: r
  # Gemini contents without a role are user turns
  defp role(%{"parts" => _}), do: "user"
  defp role(_), do: nil

  defp text(%{"content" => c}), do: text(c)
  defp text(%{"parts" => p}), do: text(p)
  defp text(s) when is_binary(s), do: clip(s)

  defp text(parts) when is_list(parts),
    do:
      parts
      |> Enum.flat_map(fn
        %{"text" => t} when is_binary(t) -> [t]
        _ -> []
      end)
      |> Enum.join("\n")
      |> clip()

  defp text(_), do: ""

  defp clip(s) when byte_size(s) <= @max_text, do: s

  # a cut inside a multibyte character leaves partial bytes, and the /u lexicons raise on invalid UTF-8
  defp clip(s), do: s |> binary_part(0, @max_text) |> String.replace_invalid("")

  @doc "Trigram Jaccard similarity of two texts (lowercased, whitespace collapsed), 0.0..1.0."
  @spec jaccard(String.t(), String.t()) :: float()
  def jaccard(a, b) do
    {ta, tb} = {trigrams(a), trigrams(b)}

    case MapSet.size(MapSet.union(ta, tb)) do
      0 -> 0.0
      u -> MapSet.size(MapSet.intersection(ta, tb)) / u
    end
  end

  defp trigrams(s) do
    s = s |> String.downcase() |> String.split() |> Enum.join(" ")
    n = byte_size(s)
    if n < 3, do: MapSet.new([s]), else: MapSet.new(0..(n - 3), &binary_part(s, &1, 3))
  end

  # --- SDK signals and labels -----------------------------------------------------------------------------------------

  @doc """
  Features and the explicit label of a message's `$ai_interaction` events (`signals`: maps with `signal`, `value`,
  `chars`, `ms`, `ms_after_end`, `ts` (unix ms)), `options` the effective sentiment options. Returns
  `{features, label | nil}`; the label is the newest thumbs/rating/sentiment as a 0..1 score.
  """
  @spec sdk(list(map()), list(map())) :: {map(), float() | nil}
  def sdk(signals, options \\ @default_options) do
    feats =
      Enum.reduce(signals, %{}, fn s, acc ->
        case s["signal"] do
          sig when sig in ~w(copy share regenerate edit stop abandon) ->
            Map.update(acc, sig, 1, &(&1 + 1))

          "dwell" ->
            # client input: bounded per signal (0..1 h) so a sum can neither overflow nor go negative
            ms = s["ms"] |> num() |> max(0) |> min(3_600_000)
            Map.update(acc, "dwell_ms", ms, &(&1 + ms))

          _ ->
            acc
        end
      end)

    label =
      signals
      |> Enum.sort_by(&(&1["ts"] || 0))
      |> Enum.reduce(nil, fn s, acc ->
        case label(s, options) do
          nil -> acc
          l -> l
        end
      end)

    {feats, label}
  end

  @doc "The 0..1 label of one signal: thumbs up/down, a 1..5 rating (0..10 above 5), a configured sentiment value."
  @spec label(map(), list(map())) :: float() | nil
  def label(%{"signal" => "thumbs", "value" => v}, _o) when v in ["up", "down"],
    do: if(v == "up", do: 1.0, else: 0.0)

  def label(%{"signal" => "rating", "value" => v}, _o) when is_number(v) or is_binary(v) do
    # a value that is not a number is no label (num/1 would read it as 0, the worst rating)
    case if(is_binary(v), do: Float.parse(v), else: {v, ""}) do
      {r, _} -> rating_label(r)
      :error -> nil
    end
  end

  def label(%{"signal" => "sentiment", "value" => v}, options) when is_binary(v) do
    case Enum.find(options, &(&1["value"] == v)) do
      %{"score" => s} when is_number(s) -> s / 1
      _ -> nil
    end
  end

  def label(_, _), do: nil

  defp rating_label(r) do
    case r do
      r when r >= 1 and r <= 5 -> (r - 1) / 4
      r when r > 5 and r <= 10 -> r / 10
      r when r == 0 -> 0.0
      _ -> nil
    end
  end

  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> 0
    end
  end

  defp num(_), do: 0

  # --- model ---------------------------------------------------------------------------------------------------------

  @doc "The model inputs (`input_names/0`, 0/1 except `judge` in -1..1) of raw `features`."
  @spec inputs(map()) :: map()
  def inputs(f) do
    g = fn k -> num(f[k]) end
    reading = max(g.("out_tokens") * 200, 3_000)
    follow = g.("followed") > 0 and g.("srv_regenerate") == 0 and g.("srv_edit") == 0

    %{
      "copy" => flag(g.("copy") > 0),
      "share" => flag(g.("share") > 0),
      "dwell" => flag(g.("dwell_ms") >= reading / 2),
      "gratitude" => flag(g.("gratitude") > 0),
      "regenerate" => flag(g.("regenerate") > 0 or g.("srv_regenerate") > 0),
      "edit" => flag(g.("edit") > 0 or g.("srv_edit") > 0),
      "stop" => flag(g.("stop") > 0),
      "aborted" => flag(g.("aborted") > 0),
      "abandon" => flag(g.("abandon") > 0),
      "rephrase" => flag(follow and g.("similarity") >= 0.6),
      "negativity" => flag(g.("negativity") > 0),
      "quick_negative" => flag(g.("negativity") > 0 and follow and g.("gap_ms") < 20_000),
      "finish_length" => flag(g.("finish_length") > 0),
      "finish_filter" => flag(g.("finish_filter") > 0),
      "slow" => flag(g.("slow") > 0),
      "ended" => flag(g.("ended") > 0),
      "judge" => if(g.("judge") >= 1, do: (min(g.("judge"), 5) - 3) / 2, else: 0)
    }
  end

  @doc "The logit of `model` (`bias`, `weights`) on model inputs `x`."
  @spec logit(map(), map()) :: float()
  def logit(model, x) do
    w = model["weights"] || %{}
    Enum.reduce(x, (model["bias"] || 0) / 1, fn {k, v}, acc -> acc + num(w[k]) * v end)
  end

  @doc "The logistic function."
  @spec sigmoid(number()) :: float()
  def sigmoid(z) when z >= 0, do: 1 / (1 + :math.exp(-z))
  def sigmoid(z), do: :math.exp(z) / (1 + :math.exp(z))

  @doc "Scores raw `features` with `model`: `%{score, confidence, top_factors}`."
  @spec score(map(), map()) :: %{score: float(), confidence: float(), top_factors: map()}
  def score(model, features) do
    x = inputs(features)
    w = model["weights"] || %{}
    p = sigmoid(logit(model, x))

    contrib =
      Enum.flat_map(x, fn {name, v} ->
        c = num(w[name]) * v
        if c != 0, do: [{name, c}], else: []
      end)

    k = Enum.count(contrib, fn {_, c} -> abs(c) >= 0.1 end)
    coverage = 1 - :math.pow(0.5, k)

    top =
      contrib
      |> Enum.sort_by(fn {name, c} -> {-abs(c), name} end)
      |> Enum.take(3)
      |> Map.new(fn {name, c} -> {name, Float.round(c / 1, 3)} end)

    %{
      score: Float.round(p, 4),
      confidence: Float.round(coverage * (1 - entropy(p)), 4),
      top_factors: top
    }
  end

  defp entropy(p) when p <= 0 or p >= 1, do: 0.0
  defp entropy(p), do: -(p * :math.log2(p) + (1 - p) * :math.log2(1 - p))

  @doc "The legacy 1..5 view of a score (`round(1 + 4 × score)`)."
  @spec rating(number()) :: 1..5
  def rating(score), do: round(1 + 4 * min(max(score, 0), 1))

  @doc "The configured option (06 §3.6) whose `score` is nearest `score` (ties: the lower option)."
  @spec predicted_value(list(map()), number()) :: String.t() | nil
  def predicted_value(options, score) do
    case Enum.min_by(options, &{abs(num(&1["score"]) - score), num(&1["score"])}, fn -> nil end) do
      %{"value" => v} -> v
      _ -> nil
    end
  end
end
