defmodule Ket.Messaging.Broadcasts.Decide do
  @moduledoc """
  The automatic A/B winner of a `test_then_winner` broadcast run (22 §5.2, #418; pure, no I/O).

  `decide/4` takes the block's `ab` settings, the variant keys (the first is the control), the test phase's outcomes
  per variant (`recipients`, `sent`, `delivered`, `opened`, `clicked`, `unsubscribed`, `complained`, `bounced`,
  `goals`, `revenue`, `revenue_sq`) and whether the deadline has passed:

    1. **min_per_variant**: every variant needs that many delivered recipients; until then `{:wait, decision}`
       (the caller re-checks hourly), after the deadline the fallback;
    2. **guardrails**: a variant whose guardrail rate (`unsubscribe_rate`, `complaint_rate` per delivered,
       `bounce_rate` per sent) is higher than the control's with probability ≥ 95 % is excluded (never the control);
    3. **probability to be best** of the metric among the rest: Beta(1 + successes, 1 + failures) posteriors for the
       rates (`open_rate`, `click_rate` per delivered, `goal_rate` per recipient), a normal posterior of the mean for
       `revenue_per_recipient` (the experiments engine's continuous path), integrated numerically
       (`prob_best/1`); the variant at or above `threshold` wins (`auto`);
    4. otherwise the `fallback`: `best_observed` (highest observed rate among the variants left), `control`, or
       `manual` (`{:manual, decision}`: the run waits for `broadcasts.select_winner`).

  Returns `{:winner, key, reason, decision}`, `{:wait, decision}` or `{:manual, decision}`; `decision` is the JSON
  the run stores (rates, probabilities, exclusions, reason).
  """
  alias Ket.Experiments.Stats.Dist

  @steps 2_000
  @guard_p 0.95
  @rates %{
    "open_rate" => {"opened", "delivered"},
    "click_rate" => {"clicked", "delivered"},
    "goal_rate" => {"goals", "recipients"},
    "unsubscribe_rate" => {"unsubscribed", "delivered"},
    "complaint_rate" => {"complained", "delivered"},
    "bounce_rate" => {"bounced", "sent"}
  }

  @doc "See the moduledoc."
  @spec decide(map(), [String.t()], %{String.t() => map()}, boolean()) ::
          {:winner, String.t(), String.t(), map()} | {:wait, map()} | {:manual, map()}
  def decide(ab, [control | _] = keys, outcomes, deadline?) do
    out = Map.new(keys, &{&1, Map.get(outcomes, &1, %{})})
    metric = ab["metric"] || "click_rate"
    enough? = Enum.all?(keys, &(num(out[&1], "delivered") >= num(ab, "min_per_variant")))
    excluded = for k <- keys, k != control, guard_breach?(ab, out[control], out[k]), do: k
    left = keys -- excluded
    probs = left |> Enum.map(&posterior(metric, out[&1])) |> prob_best()
    ranked = Enum.zip(left, probs)
    decision = decision(ab, metric, keys, excluded, out, Map.new(ranked))

    # control is never excluded, so `ranked` has at least one entry; the first of equals wins
    {best, p} = Enum.max_by(ranked, &elem(&1, 1))

    cond do
      not enough? and not deadline? ->
        {:wait, Map.put(decision, "waiting", "min_per_variant")}

      enough? and p >= (ab["threshold"] || 0.95) ->
        {:winner, best, "auto", Map.put(decision, "reason", "probability to be best #{r(p)}")}

      true ->
        fallback(ab["fallback"], metric, control, left, out, decision)
    end
  end

  defp decision(ab, metric, keys, excluded, out, by_key) do
    %{
      "metric" => metric,
      "threshold" => ab["threshold"],
      "excluded" => excluded,
      "variants" =>
        Map.new(keys, fn k ->
          {k,
           %{
             "rate" => observed(metric, out[k]),
             "recipients" => num(out[k], "recipients"),
             "delivered" => num(out[k], "delivered"),
             "prob_best" => by_key[k]
           }}
        end)
    }
  end

  defp fallback("manual", _metric, _control, _left, _out, d),
    do: {:manual, Map.put(d, "reason", "no winner: waiting for a manual pick")}

  defp fallback("control", _metric, control, _left, _out, d),
    do: {:winner, control, "fallback", Map.put(d, "reason", "no winner: the control")}

  defp fallback(_best_observed, metric, control, left, out, d) do
    # the first of equals (list order) wins a tie
    best = Enum.reduce(left, nil, fn k, b -> better(metric, out, k, b) end) || control
    {:winner, best, "fallback", Map.put(d, "reason", "no winner: the best observed rate")}
  end

  defp better(_metric, _out, k, nil), do: k

  defp better(metric, out, k, b),
    do: if(observed(metric, out[k]) > observed(metric, out[b]), do: k, else: b)

  defp guard_breach?(ab, control, v) do
    Enum.any?(List.wrap(ab["guardrails"]), fn g ->
      [_c, worse] = prob_best([posterior(g, control), posterior(g, v)])
      worse >= @guard_p
    end)
  end

  @doc "The observed value of `metric` in outcome `o` (a rate, or revenue per recipient)."
  @spec observed(String.t(), map()) :: float()
  def observed("revenue_per_recipient", o),
    do: safe_div(num(o, "revenue") * 1.0, num(o, "recipients"))

  def observed(metric, o) do
    {s, n} = Map.fetch!(@rates, metric)
    safe_div(num(o, s) * 1.0, num(o, n))
  end

  defp safe_div(_a, 0), do: 0.0
  defp safe_div(a, b), do: a / b

  @doc "The posterior of `metric` for outcome `o`: `{:beta, a, b}` or `{:normal, mean, sd}`."
  @spec posterior(String.t(), map()) :: {:beta, number(), number()} | {:normal, float(), float()}
  def posterior("revenue_per_recipient", o) do
    n = num(o, "recipients")
    sum = num(o, "revenue") * 1.0
    sq = num(o, "revenue_sq") * 1.0
    mean = safe_div(sum, n)
    var = if n > 1, do: max((sq - sum * sum / n) / (n - 1), 0.0), else: 0.0
    {:normal, mean, :math.sqrt(var / max(n, 1))}
  end

  def posterior(metric, o) do
    {s, n} = Map.fetch!(@rates, metric)
    succ = min(num(o, s), num(o, n))
    {:beta, 1 + succ, 1 + num(o, n) - succ}
  end

  defp num(o, k) do
    case o && o[k] do
      n when is_number(n) and n > 0 -> n
      _ -> 0
    end
  end

  @doc """
  The probability that each arm is the highest: `∫ f_i(x) Π_{j≠i} F_j(x) dx` by Simpson's rule over the arms' joint
  range, normalized to 1. Arms: `{:beta, a, b}` or `{:normal, mean, sd}` (sd 0: a point mass). Deterministic.
  """
  @spec prob_best([{:beta, number(), number()} | {:normal, float(), float()}]) :: [float()]
  def prob_best([]), do: []
  def prob_best([_]), do: [1.0]

  def prob_best(arms) do
    if Enum.any?(arms, &point?/1), do: point_best(arms), else: integrate(arms)
  end

  defp point?({:normal, _m, sd}), do: sd <= 0
  defp point?(_), do: false

  # some arm without spread: compare the means (ties share)
  defp point_best(arms) do
    means = Enum.map(arms, &mean/1)
    top = Enum.max(means)
    n = Enum.count(means, &(&1 == top))
    Enum.map(means, &if(&1 == top, do: 1.0 / n, else: 0.0))
  end

  defp integrate(arms) do
    {lo, hi} = range(arms)
    h = (hi - lo) / @steps

    sums =
      Enum.reduce(0..@steps, List.duplicate(0.0, length(arms)), fn i, acc ->
        Enum.zip_with(acc, terms(arms, lo + i * h, simpson_w(i)), &(&1 + &2))
      end)

    total = Enum.sum(sums)

    if total > 0,
      do: Enum.map(sums, &(&1 / total)),
      else: point_best(arms)
  end

  defp simpson_w(i) when i in [0, @steps], do: 1
  defp simpson_w(i) when rem(i, 2) == 1, do: 4
  defp simpson_w(_i), do: 2

  # w · f_i(x) · Π_{j≠i} F_j(x) for each arm i
  defp terms(arms, x, w) do
    cdfs = Enum.map(arms, &cdf(&1, x))

    for {a, j} <- Enum.with_index(arms) do
      others = cdfs |> List.delete_at(j) |> Enum.reduce(1.0, &(&1 * &2))
      w * pdf(a, x) * others
    end
  end

  defp range(arms) do
    spans = Enum.map(arms, fn a -> {mean(a) - 10 * sd(a), mean(a) + 10 * sd(a)} end)
    lo = spans |> Enum.map(&elem(&1, 0)) |> Enum.min()
    hi = spans |> Enum.map(&elem(&1, 1)) |> Enum.max()

    if Enum.all?(arms, &match?({:beta, _, _}, &1)),
      do: {max(lo, 1.0e-12), min(hi, 1 - 1.0e-12)},
      else: {lo, hi}
  end

  defp mean({:beta, a, b}), do: a / (a + b)
  defp mean({:normal, m, _}), do: m

  defp sd({:beta, a, b}), do: :math.sqrt(a * b / ((a + b) * (a + b) * (a + b + 1)))
  defp sd({:normal, _, s}), do: s

  defp pdf({:beta, a, b}, x) when x > 0 and x < 1 do
    lbeta = Dist.lgamma(a) + Dist.lgamma(b) - Dist.lgamma(a + b)
    :math.exp((a - 1) * :math.log(x) + (b - 1) * :math.log(1 - x) - lbeta)
  end

  defp pdf({:beta, _, _}, _x), do: 0.0
  defp pdf({:normal, m, s}, x), do: Dist.norm_pdf((x - m) / s) / s

  defp cdf({:beta, _, _}, x) when x <= 0, do: 0.0
  defp cdf({:beta, _, _}, x) when x >= 1, do: 1.0
  defp cdf({:beta, a, b}, x), do: Dist.beta_i(x, a, b)
  defp cdf({:normal, m, s}, x), do: Dist.norm_cdf((x - m) / s)

  defp r(p), do: :erlang.float_to_binary(p * 1.0, decimals: 3)
end
