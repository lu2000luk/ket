defmodule Ket.Ops.Experiments.Experiment do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Experiment",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`exp_` id"},
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      hypothesis: %Schema{type: :string, nullable: true},
      flag_id: %Schema{type: :string},
      flag_key: %Schema{type: :string},
      rule_id: %Schema{type: :string},
      layer_id: %Schema{type: :string, nullable: true},
      layer_range: %Schema{type: :array, items: %Schema{type: :integer}, nullable: true},
      holdout_opt_out: %Schema{type: :boolean},
      unit: %Schema{type: :string},
      control_variant: %Schema{type: :string},
      primary_metric_id: %Schema{type: :string},
      secondary_metric_ids: %Schema{type: :array, items: %Schema{type: :string}},
      guardrail_metric_ids: %Schema{type: :array, items: %Schema{type: :string}},
      analysis: %Schema{type: :object, description: "every setting, defaults filled"},
      stop_on_guardrail: %Schema{type: :boolean},
      status: %Schema{type: :string, enum: ~w(draft running stopped concluded archived)},
      gate: %Schema{
        description: "KIR prepended to the bound rule while running (layer range, holdouts)",
        nullable: true
      },
      frozen: %Schema{
        type: :object,
        nullable: true,
        description: "the rule's expr, rollout, split and salt at start"
      },
      started_at: %Schema{type: :string, format: :"date-time", nullable: true},
      stopped_at: %Schema{type: :string, format: :"date-time", nullable: true},
      stop_reason: %Schema{
        type: :string,
        nullable: true,
        enum: ["manual", "guardrail", "policy_deleted"],
        description:
          "why it stopped: experiments.stop, a breached guardrail with stop_on_guardrail, or its policy was " <>
            "deleted"
      },
      analyzed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      decision: %Schema{
        type: :object,
        nullable: true,
        description: "ship (variant), by, at, comment"
      },
      policy_id: %Schema{
        type: :string,
        nullable: true,
        description:
          "the behavior policy this experiment evaluates (05 §8.6.5; arms holdout / explore / policy, driven by " <>
            "the policy's lifecycle)"
      },
      icon: Icon.schema(),
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [
    :id,
    :project_id,
    :env_id,
    :key,
    :name,
    :hypothesis,
    :flag_id,
    :rule_id,
    :layer_id,
    :layer_range,
    :holdout_opt_out,
    :unit,
    :control_variant,
    :primary_metric_id,
    :secondary_metric_ids,
    :guardrail_metric_ids,
    :analysis,
    :stop_on_guardrail,
    :status,
    :gate,
    :frozen,
    :started_at,
    :stopped_at,
    :stop_reason,
    :analyzed_at,
    :decision,
    :policy_id,
    :icon
  ]

  @doc false
  def render(e) do
    key =
      case Ket.Repo.get(Ket.Flags.Flag, e.flag_id) do
        nil -> nil
        f -> f.key
      end

    e
    |> Map.take(@fields)
    |> Map.merge(%{flag_key: key, created_at: e.inserted_at, updated_at: e.updated_at})
  end

  @doc false
  def ref_properties,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      id: %Schema{type: :string, description: "`exp_` id or the experiment key"}
    }

  @doc false
  def analysis_schema,
    do: %Schema{
      type: :object,
      description: """
      Analysis settings (05 §8.4, OD-48), all optional: engine "frequentist" (default) | "bayesian", alpha (0.05),
      sequential (true: confidence sequences, safe to peek), n_star (5000, sequential tuning), cuped (true),
      cuped_days (14), window_hours (null = each metric's own), prior_sd (0.3 on relative lift; null = flat),
      prior_mean (0), correction "holm" (default) | "bh" | "none" (primary metric across arms), difference_type
      "relative" | "absolute", guardrail_alpha (0.05), srm_alpha (0.001).
      """
    }

  @doc false
  def example(status \\ "draft"),
    do: %{
      id: "exp_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      key: "checkout-v2",
      name: "Checkout v2",
      hypothesis: "A one-page checkout raises purchases",
      flag_id: "flg_01h455vb4pex5vsknk084sn02q",
      flag_key: "new-checkout",
      rule_id: "r0",
      layer_id: nil,
      layer_range: nil,
      holdout_opt_out: false,
      unit: "user",
      control_variant: "off",
      primary_metric_id: "met_01h455vb4pex5vsknk084sn02q",
      secondary_metric_ids: [],
      guardrail_metric_ids: [],
      analysis: example_analysis(),
      stop_on_guardrail: false,
      status: status,
      gate: nil,
      frozen:
        if(status == "draft",
          do: nil,
          else: %{
            expr: "true",
            rollout: 100_000,
            split: [["off", 50_000], ["on", 50_000]],
            salt: nil
          }
        ),
      started_at: if(status == "draft", do: nil, else: "2026-03-01T10:00:00.000Z"),
      stopped_at: if(status in ["stopped", "concluded"], do: "2026-03-15T10:00:00.000Z"),
      stop_reason: if(status == "stopped", do: "manual"),
      analyzed_at: nil,
      decision: nil,
      created_at: "2026-03-01T09:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }

  @doc false
  def example_analysis,
    do: %{
      engine: "frequentist",
      alpha: 0.05,
      sequential: true,
      n_star: 5000,
      cuped: true,
      cuped_days: 14,
      window_hours: nil,
      prior_sd: 0.3,
      prior_mean: 0.0,
      correction: "holm",
      difference_type: "relative",
      guardrail_alpha: 0.05,
      srm_alpha: 0.001
    }
end

defmodule Ket.Ops.Experiments.Metric do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ExperimentMetric",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`met_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      kind: %Schema{type: :string, enum: ~w(conversion mean ratio funnel quantile)},
      definition: %Schema{type: :object, description: "normalized, defaults filled"},
      direction: %Schema{type: :string, enum: ~w(increase decrease)},
      winsorize_pct: %Schema{type: :number, nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(m),
    do:
      m
      |> Map.take([
        :id,
        :project_id,
        :key,
        :name,
        :description,
        :kind,
        :definition,
        :direction,
        :winsorize_pct
      ])
      |> Map.merge(%{created_at: m.inserted_at, updated_at: m.updated_at})

  @doc false
  def ref_properties,
    do: %{
      project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      id: %Schema{type: :string, description: "`met_` id or the metric key"}
    }

  @doc false
  def definition_schema,
    do: %Schema{
      type: :object,
      description: """
      05 §8.2, by kind: conversion {event, filters?, window_hours (168)}; mean {event, agg "count"|"sum"|"avg",
      property (sum/avg), filters?, window_hours}; ratio {numerator: {event, agg "count"|"sum", property?,
      filters?}, denominator: {...}, window_hours (null = until the window end)}; funnel {steps: [{event,
      filters?}] (2..10), window_hours (24)}; quantile {event, property, quantile (0.5), window_hours}. `source`
      is an alias of `event` ($ai_request, $satisfaction, ...). filters are insight filters {scope, prop, op,
      value}.
      """
    }

  @doc false
  def example,
    do: %{
      id: "met_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      key: "purchase",
      name: "Purchase rate",
      description: nil,
      kind: "conversion",
      definition: %{kind: "conversion", event: "purchase", filters: [], window_hours: 168},
      direction: "increase",
      winsorize_pct: nil,
      created_at: "2026-03-01T10:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }
end

defmodule Ket.Ops.Experiments.Layer do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ExperimentLayer",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`lyr_` id"},
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string, nullable: true},
      kind: %Schema{type: :string, enum: ~w(layer holdout)},
      salt: %Schema{type: :string},
      holdout_pct: %Schema{type: :integer, nullable: true, description: "0..100000 (holdouts)"},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(l),
    do:
      l
      |> Map.take([:id, :project_id, :env_id, :key, :name, :kind, :salt, :holdout_pct])
      |> Map.merge(%{created_at: l.inserted_at, updated_at: l.updated_at})

  @doc false
  def ref_properties,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      id: %Schema{type: :string, description: "`lyr_` id or the layer key"}
    }

  @doc false
  def example,
    do: %{
      id: "lyr_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      key: "checkout",
      name: "Checkout experiments",
      kind: "layer",
      salt: "k3x9a0qz",
      holdout_pct: nil,
      created_at: "2026-03-01T10:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }
end

defmodule Ket.Ops.Experiments.Result do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ExperimentResult",
    type: :object,
    properties: %{
      experiment_id: %Schema{type: :string},
      computed_at: %Schema{type: :string, format: :"date-time"},
      window_end: %Schema{type: :string, format: :"date-time"},
      result: %Schema{
        type: :object,
        description: """
        05 §8.4: engine, sequential, alpha, control, srm {p, ok, units}, multi_exposed, trustworthy, guardrails
        {breached: [{metric, key, variant}], untested: [{metric, key, variant, error}]}, banners [{level
        error|warning|info, code srm_mismatch | guardrail_breached | stopped_on_guardrail | guardrail_untested |
        multi_exposed | low_sample | metric_error, message, metric?, key?, variant?}], metrics: [{metric, key, role, type, direction, exploratory, cuped,
        variants: [control {variant, n, mean, stddev, mean_cuped?}, treatments {variant, n, mean, stddev, effect,
        lift?, uplift {mean, stddev}, ci, p, cs?, p_sequential?, p_adjusted, significant, outcome
        win|loss|inconclusive, chance_to_win?, risk?, risk_control?, harm? {breached, p, bound, effect}, error}]}]
        """
      }
    }
  })

  @doc false
  def render(r),
    do:
      r
      |> Map.take([:experiment_id, :computed_at, :window_end, :result])
      |> Map.update!(:result, &backfill/1)

  # results stored before banners existed carry none; the declared shape always has the list
  defp backfill(%{} = res) when not is_map_key(res, :banners) and not is_map_key(res, "banners"),
    do: Map.put(res, "banners", [])

  defp backfill(res), do: res

  @doc false
  def example,
    do: %{
      experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
      computed_at: "2026-03-02T10:00:00.000Z",
      window_end: "2026-03-02T10:00:00.000Z",
      result: example_result()
    }

  @doc false
  def example_result,
    do: %{
      engine: "frequentist",
      sequential: true,
      alpha: 0.05,
      control: "off",
      srm: %{p: 0.41, ok: true, units: %{off: 50_211, on: 50_034}},
      multi_exposed: 124,
      trustworthy: true,
      guardrails: %{breached: []},
      banners: [],
      metrics: [
        %{
          metric: "met_01h455vb4pex5vsknk084sn02q",
          key: "purchase",
          role: "primary",
          type: "binomial",
          direction: "increase",
          exploratory: false,
          cuped: true,
          variants: [
            %{variant: "off", n: 50_211, mean: 0.0412, stddev: 0.198, mean_cuped: 0.0410},
            %{
              variant: "on",
              n: 50_034,
              mean: 0.0437,
              stddev: 0.204,
              mean_cuped: 0.0436,
              effect: 0.0607,
              lift: 0.0607,
              uplift: %{mean: 0.0607, stddev: 0.025},
              ci: [0.012, 0.110],
              p: 0.016,
              cs: [0.004, 0.118],
              p_sequential: 0.03,
              p_adjusted: 0.03,
              significant: true,
              outcome: "win",
              error: nil
            }
          ]
        }
      ]
    }
end
