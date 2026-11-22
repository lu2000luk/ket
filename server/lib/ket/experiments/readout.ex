defmodule Ket.Experiments.Readout do
  @moduledoc """
  The experiment readout (07 §3.6 `experiments.readout`, 05 §8.4): a verdict, a recommended variant, the facts
  behind them and a plain-text narrative, all derived from the latest stored result, so the narrative can never
  contradict a significance flag (07 §8.6). Pure; works on stored (string-keyed) results.

  Verdicts, first match wins: `no_data` (no analysis yet), `untrustworthy` (SRM failed), `guardrail_breached`
  (recommends control), `ship` (the primary metric's best significant winner, unless a guardrail is untested:
  then `inconclusive`), `keep_control` (every treatment a significant loss on the primary metric), `inconclusive`.

  shortcut: the narrative is a template; an LLM-written one (`Ket.Experiments.AI`, 07 §8.6) plugs in here when the
  agent lands, validated against these facts.
  """

  @doc "The readout of experiment `e` (an `Ket.Experiments.Experiment`) from its latest result (nil before any)."
  @spec build(map, map | nil) :: map
  def build(e, nil) do
    %{
      experiment_id: e.id,
      key: e.key,
      status: to_string(e.status),
      computed_at: nil,
      verdict: "no_data",
      recommended_variant: nil,
      shipped_variant: shipped(e),
      summary:
        "#{e.name}: no analysis yet." <>
          if(e.status == :running, do: " The first one runs within the hour.", else: ""),
      facts: [],
      banners: []
    }
  end

  def build(e, %{result: res, computed_at: at}) do
    res = stringify(res)
    control = res["control"]
    metrics = res["metrics"] || []
    breached = get_in(res, ["guardrails", "breached"]) || []
    untested = get_in(res, ["guardrails", "untested"]) || []
    primary = Enum.find(metrics, &(&1["role"] == "primary"))

    {verdict, variant} =
      case verdict(res, primary, breached, control) do
        # a guardrail that could not be tested while moving toward harm blocks a ship call
        {"ship", _} when untested != [] -> {"inconclusive", nil}
        v -> v
      end

    facts = for m <- metrics, v <- tl(m["variants"] || [nil]), v, do: fact(m, v)

    %{
      experiment_id: e.id,
      key: e.key,
      status: to_string(e.status),
      computed_at: at,
      verdict: verdict,
      recommended_variant: variant,
      shipped_variant: shipped(e),
      summary: summary(e, res, metrics, {breached, untested}, verdict, variant),
      facts: facts,
      banners: res["banners"] || []
    }
  end

  defp shipped(%{decision: %{"ship" => v}}), do: v
  defp shipped(_), do: nil

  defp verdict(%{"trustworthy" => false}, _primary, _breached, _control),
    do: {"untrustworthy", nil}

  defp verdict(_res, _primary, [_ | _], control), do: {"guardrail_breached", control}

  defp verdict(_res, primary, [], control) do
    treatments = treatments(primary)
    outcomes = Enum.map(treatments, & &1["outcome"])
    sign = if primary["direction"] == "decrease", do: -1, else: 1

    cond do
      "win" in outcomes ->
        best =
          treatments
          |> Enum.filter(&(&1["outcome"] == "win"))
          |> Enum.max_by(&(sign * (&1["effect"] || 0)))

        {"ship", best["variant"]}

      outcomes != [] and Enum.all?(outcomes, &(&1 == "loss")) ->
        {"keep_control", control}

      true ->
        {"inconclusive", nil}
    end
  end

  defp treatments(%{"variants" => [_ | ts]}), do: Enum.reject(ts, &is_nil/1)
  defp treatments(_), do: []

  defp fact(m, v) do
    %{
      metric: m["metric"],
      key: m["key"],
      role: m["role"],
      variant: v["variant"],
      n: v["n"],
      effect: v["effect"],
      relative: Map.has_key?(v, "lift"),
      interval: v["cs"] || v["ci"],
      p: v["p_adjusted"] || v["p"],
      chance_to_win: v["chance_to_win"],
      significant: v["significant"] == true,
      outcome: v["outcome"],
      harmed: get_in(v, ["harm", "breached"]) == true
    }
  end

  # ---- narrative ----

  defp summary(e, res, metrics, guards, verdict, variant) do
    units =
      (get_in(res, ["srm", "units"]) || %{})
      |> Enum.sort()
      |> Enum.map_join(", ", fn {v, n} -> "#{n} in #{v}" end)

    level = round((1 - (res["alpha"] || 0.05)) * 100)

    lines =
      ["#{e.name} (#{e.status}): #{if units == "", do: "no exposed units", else: units}."] ++
        if(res["trustworthy"] == false,
          do: [
            "Sample ratio mismatch (p = #{num(get_in(res, ["srm", "p"]))}): do not trust these numbers."
          ],
          else: []
        ) ++
        for(m <- metrics, m["role"] == "primary", do: metric_line(m, res, level)) ++
        guardrail_lines(metrics, guards) ++
        for(m <- metrics, m["role"] == "secondary", do: metric_line(m, res, level)) ++
        [recommendation(verdict, variant, res["control"])]

    Enum.join(lines, "\n")
  end

  defp metric_line(m, res, level) do
    label =
      if m["role"] == "primary", do: "Primary metric", else: "Secondary metric (exploratory)"

    control = res["control"]

    parts =
      for v <- tl(m["variants"] || [nil]), v do
        "#{v["variant"]} vs #{control} #{effect(v)}#{interval(v, res, level)}, #{call(v)}"
      end

    "#{label} #{m["key"] || m["metric"]}: " <>
      if(parts == [], do: "no treatment data.", else: Enum.join(parts, "; ") <> ".")
  end

  defp guardrail_lines(metrics, {breached, untested}) do
    guards = Enum.filter(metrics, &(&1["role"] == "guardrail"))

    cond do
      breached != [] or untested != [] ->
        for(
          b <- breached,
          do: "Guardrail #{metric_name(b)}: harm detected in #{b["variant"]}."
        ) ++
          for(
            u <- untested,
            do:
              "Guardrail #{metric_name(u)}: moves toward harm in #{u["variant"]} but could not be " <>
                "tested (#{u["error"]}); harm is not ruled out."
          )

      guards == [] ->
        []

      true ->
        [
          "Guardrails (#{Enum.map_join(guards, ", ", &metric_name/1)}): no harm detected."
        ]
    end
  end

  defp metric_name(m), do: m["key"] || m["metric"]

  defp effect(%{"lift" => l}) when is_number(l), do: signed(l * 100) <> " %"
  defp effect(%{"effect" => d}) when is_number(d), do: signed(d)
  defp effect(_), do: "n/a"

  defp interval(%{"chance_to_win" => c}, _res, _level) when is_number(c),
    do: " (chance to win #{num(c * 100)} %)"

  defp interval(v, _res, level) do
    pct? = Map.has_key?(v, "lift")
    kind = if v["cs"], do: "confidence sequence", else: "CI"

    case v["cs"] || v["ci"] do
      [lo, hi] when is_number(lo) and is_number(hi) ->
        f = if pct?, do: &(signed(&1 * 100) <> " %"), else: &signed/1
        " (#{level} % #{kind} #{f.(lo)} to #{f.(hi)})"

      _ ->
        ""
    end
  end

  defp call(%{"outcome" => "win"}), do: "significant win"
  defp call(%{"outcome" => "loss"}), do: "significant loss"
  defp call(%{"error" => err}) when is_binary(err) and err != "", do: "not computed (#{err})"
  defp call(_), do: "not significant"

  defp recommendation("untrustworthy", _, _),
    do: "Recommendation: fix the sample ratio mismatch before deciding."

  defp recommendation("guardrail_breached", _, control),
    do: "Recommendation: keep #{control}; a guardrail is harmed."

  defp recommendation("ship", v, _), do: "Recommendation: ship #{v}."

  defp recommendation("keep_control", _, control),
    do: "Recommendation: keep #{control}; every treatment loses."

  defp recommendation(_, _, _),
    do: "Recommendation: no significant difference yet; keep collecting data."

  defp signed(x) when is_number(x) and x >= 0, do: "+" <> num(x)
  defp signed(x) when is_number(x), do: num(x)

  defp num(x) when is_float(x), do: :erlang.float_to_binary(x, [{:decimals, 2}])
  defp num(x) when is_integer(x), do: num(x * 1.0)
  defp num(x), do: to_string(x)

  defp stringify(m), do: m |> Jason.encode!() |> Jason.decode!()
end
