defmodule Ket.Ops.Experiments.Results do
  @moduledoc "Op `experiments.results` (05 §8.4, §16)."

  alias Ket.Ops.Experiments.Result
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsResultsInput",
      type: :object,
      properties:
        Map.merge(Experiment.ref_properties(), %{
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 50,
            description: "analyses per page (default 1: the latest)"
          },
          after: %Schema{type: :string, description: "`next` of the previous page"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Result
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "ExperimentsResultsOutput",
      type: :object,
      properties: %{results: %Schema{type: :array, items: Result}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "experiments.results",
    summary: "Get an experiment's analyses",
    description: """
    Returns an experiment's analyses, newest first (default only the latest; `limit` up to 50 for the history).
    Each holds SRM (p < srm_alpha: results untrustworthy), multi-exposed units, and per metric and variant the
    means, the effect (relative lift by default), fixed-horizon CI and p, the always-valid confidence sequence and
    p when sequential (significance uses it, Holm-adjusted across arms for the primary metric, BH for
    secondaries), CUPED-adjusted means, Bayesian chance to win and risk, and guardrail harm tests.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/experiments/:id/results"},
    risk: :read,
    toolset: :experiments,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: %{results: [Result.example()], next: nil},
        note: "the latest analysis"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Experiments.get(opts[:target].env_id, input.id),
         {:ok, {rs, next}} <-
           Ket.Experiments.results(e.id, limit: input.limit || 1, after: input.after),
         do: {:ok, %{results: Enum.map(rs, &Result.render/1), next: next}}
  end
end

defmodule Ket.Ops.Experiments.Analyze do
  @moduledoc "Op `experiments.analyze` (05 §8.3, §16)."

  alias Ket.Ops.Experiments.Result

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsAnalyzeInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.analyze",
    summary: "Analyze an experiment now",
    description: """
    Runs an analysis now instead of waiting for the hourly one (at most once a minute per experiment, else
    rate_limited): exposure counts and per-variant sufficient statistics of every metric from ClickHouse, then the
    stats engine; stores and returns the result (experiments.results shape, with banners). New guardrail breaches
    and SRM failures fire their webhooks; a breach stops a running experiment with stop_on_guardrail. A concluded
    experiment takes one final analysis when none ran since it stopped, then is read-only (conflict).
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Result,
    http: {:post, "/api/v1/environments/:env_id/experiments/:id/analyze"},
    risk: :write,
    toolset: :experiments,
    long_running: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: Result.example(),
        note: "refresh"
      }
    ]

  # ClickHouse outside the transaction
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, c} <- Ket.Experiments.compute(opts[:target].env_id, input.id),
         do: {:ok, Keyword.put(opts, :computed, c)}
  end

  @impl true
  def run(_actor, input, opts) do
    computed =
      case opts[:computed] do
        nil -> Ket.Experiments.compute(opts[:target].env_id, input.id)
        c -> {:ok, c}
      end

    with {:ok, c} <- computed,
         {:ok, r} <- Ket.Experiments.save(c),
         do: {:ok, Result.render(r), %{computed_at: [nil, r.computed_at]}}
  end
end

defmodule Ket.Ops.Experiments.Power do
  @moduledoc "Op `experiments.power` (05 §8.4, §16)."

  alias Ket.Experiments.Stats
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExperimentsPowerInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        metric: %Schema{
          type: :string,
          description: "`met_` id or key: baseline mean and sd from its last `days` in ClickHouse"
        },
        days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 90,
          description: "baseline window (30)"
        },
        mean: %Schema{type: :number, description: "baseline mean (instead of a metric)"},
        sd: %Schema{type: :number, description: "baseline per-unit sd (rates: √(p(1 − p)))"},
        mde: %Schema{type: :number, description: "relative minimum detectable effect, e.g. 0.05"},
        n_per_arm: %Schema{
          type: :number,
          description: "units per arm: gives the MDE (and power at mde)"
        },
        alpha: %Schema{type: :number, minimum: 0, maximum: 0.5, exclusiveMinimum: true},
        power: %Schema{type: :number, minimum: 0.5, maximum: 1, exclusiveMaximum: true},
        arms: %Schema{
          type: :integer,
          minimum: 2,
          maximum: 20,
          description: "variants incl. control (2)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExperimentsPowerOutput",
      type: :object,
      properties: %{
        alpha: %Schema{type: :number},
        power: %Schema{type: :number},
        arms: %Schema{type: :integer},
        mean: %Schema{type: :number},
        sd: %Schema{type: :number},
        baseline_units: %Schema{
          type: :integer,
          nullable: true,
          description: "units in the baseline window"
        },
        mde: %Schema{type: :number, nullable: true},
        n_per_arm: %Schema{type: :number, nullable: true},
        n_total: %Schema{type: :number, nullable: true},
        n_given: %Schema{type: :number, nullable: true},
        mde_given: %Schema{type: :number, nullable: true},
        power_given: %Schema{type: :number, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "experiments.power",
    summary: "Size an experiment (power / MDE)",
    description: """
    Sample size and minimum detectable effect before starting (05 §8.4): n_per_arm = 2(z(1−α′/2) + z(power))² sd² /
    (mde·mean)², α′ = α/(arms − 1). Give a metric (its baseline mean and per-unit sd over the last `days` are read
    from ClickHouse) or mean and sd. With mde: units needed per arm; with n_per_arm: the detectable effect, and
    with both the power that sample has. Defaults alpha 0.05, power 0.8, arms 2. Sequential analyses need about
    20-30 % more units for the same power.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/experiments/power"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", mean: 0.04, sd: 0.196, mde: 0.05},
        output: %{
          alpha: 0.05,
          power: 0.8,
          arms: 2,
          mean: 0.04,
          sd: 0.196,
          mde: 0.05,
          n_per_arm: 150_731.4,
          n_total: 301_462.8
        },
        note: "a 4 % conversion rate, 5 % relative lift"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id

    with {:ok, base} <- baseline(env, input),
         {:ok, out} <-
           Stats.power(%{
             mean: base.mean,
             sd: base.sd,
             alpha: input.alpha,
             power: input.power,
             arms: input.arms,
             mde: input.mde,
             n_per_arm: input.n_per_arm
           }) do
      {:ok, if(base[:n], do: Map.put(out, :baseline_units, base.n), else: out)}
    else
      {:error, msg} when is_binary(msg) -> {:error, Ket.Error.new(:invalid_input, msg)}
      error -> error
    end
  end

  defp baseline(_env, %{metric: nil, mean: mean, sd: sd}), do: {:ok, %{mean: mean, sd: sd}}

  defp baseline(env, input) do
    with {:ok, e} <- env_project(env),
         {:ok, m} <- Ket.Experiments.get_metric(e.project_id, input.metric),
         {:ok, b} <- Ket.Experiments.baseline(env, m, days: input.days || 30) do
      {:ok, %{b | mean: input.mean || b.mean, sd: input.sd || b.sd}}
    end
  end

  defp env_project(env) do
    case Ket.Tenancy.get_environment(env) do
      nil -> {:error, Ket.Error.new(:not_found, "environment not found")}
      e -> {:ok, e}
    end
  end
end

defmodule Ket.Ops.Experiments.Compute do
  @moduledoc "Op `experiments.compute` (05 §8.4, §16)."

  alias Ket.Experiments.Stats
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    @stats %Schema{
      type: :object,
      properties: %{
        variant: %Schema{type: :string},
        n: %Schema{type: :integer, minimum: 0},
        sum_y: %Schema{type: :number},
        sum_y2: %Schema{type: :number},
        sum_x: %Schema{type: :number},
        sum_x2: %Schema{type: :number},
        sum_xy: %Schema{type: :number},
        x_pos: %Schema{type: :integer, minimum: 0},
        q_n: %Schema{type: :integer, minimum: 0},
        q_nstar: %Schema{type: :integer, minimum: 0},
        q: %Schema{type: :number},
        q_lower: %Schema{type: :number},
        q_upper: %Schema{type: :number}
      },
      required: [:variant, :n],
      additionalProperties: false
    }

    OpenApiSpex.schema(%{
      title: "ExperimentsComputeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        control: %Schema{type: :string, description: "the baseline variant"},
        variants: %Schema{
          type: :array,
          maxItems: 20,
          items: %Schema{
            type: :object,
            properties: %{variant: %Schema{type: :string}, n: %Schema{type: :integer, minimum: 0}},
            required: [:variant, :n],
            additionalProperties: false
          },
          description: "exposed units per variant (SRM)"
        },
        weights: %Schema{
          type: :object,
          description: "configured share per variant (default equal)"
        },
        multi_exposed: %Schema{type: :integer, minimum: 0},
        metrics: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{
            type: :object,
            properties: %{
              metric: %Schema{type: :string},
              role: %Schema{type: :string, enum: ~w(primary secondary guardrail)},
              type: %Schema{
                type: :string,
                enum: ~w(binomial mean ratio quantile_unit quantile_event)
              },
              direction: %Schema{type: :string, enum: ~w(increase decrease)},
              cuped: %Schema{type: :boolean},
              numerator: %Schema{type: :string, enum: ~w(count binomial)},
              denominator: %Schema{type: :string, enum: ~w(count binomial)},
              quantile: %Schema{
                type: :number,
                minimum: 0,
                maximum: 1,
                exclusiveMinimum: true,
                exclusiveMaximum: true
              },
              variants: %Schema{type: :array, maxItems: 20, items: @stats}
            },
            required: [:metric, :type, :variants],
            additionalProperties: false
          }
        },
        analysis: Experiment.analysis_schema()
      },
      required: [:env_id, :control, :variants, :metrics],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExperimentsComputeOutput",
      type: :object,
      properties: %{
        result: %Schema{type: :object, description: "the experiments.results `result` shape"}
      }
    })
  end

  use Ket.Op,
    name: "experiments.compute",
    summary: "Run the stats engine on given statistics",
    description: """
    Runs the experiment stats engine (05 §8.4) on sufficient statistics you pass, without an experiment or
    ClickHouse: per metric and variant n, Σy, Σy², and Σx, Σx², Σxy (the CUPED covariate or the ratio
    denominator), quantile metrics q_n, q, q_lower, q_upper. Same analysis settings and output as
    experiments.results (SRM, effects, CIs, sequential, CUPED, Bayesian, Holm/BH, guardrails). For analyses of
    data kept elsewhere, or what-if checks.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/experiments/compute"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          control: "off",
          variants: [%{variant: "off", n: 1000}, %{variant: "on", n: 1010}],
          metrics: [
            %{
              metric: "purchase",
              role: "primary",
              type: "binomial",
              variants: [
                %{variant: "off", n: 1000, sum_y: 40, sum_y2: 40},
                %{variant: "on", n: 1010, sum_y: 52, sum_y2: 52}
              ]
            }
          ],
          analysis: %{sequential: false, cuped: false}
        },
        output: %{result: %{engine: "frequentist", control: "off"}},
        note: "a conversion test"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with :ok <- check(input) do
      metrics = Enum.map(input.metrics, &metric/1)

      res =
        Stats.analyze(
          %{
            control: input.control,
            variants: Enum.map(input.variants, &Map.take(&1, [:variant, :n])),
            weights: input.weights,
            multi_exposed: input.multi_exposed,
            metrics: metrics
          },
          input.analysis
        )

      {:ok, %{result: res}}
    end
  end

  defp metric(m) do
    variants =
      Enum.map(m.variants, fn v ->
        v |> Map.new() |> Map.reject(fn {_, x} -> is_nil(x) end)
      end)

    m |> Map.new() |> Map.reject(fn {_, x} -> is_nil(x) end) |> Map.put(:variants, variants)
  end

  defp check(input) do
    names = Enum.map(input.variants, & &1.variant)

    cond do
      input.control not in names ->
        {:error, Ket.Error.new(:invalid_input, "control must be one of variants")}

      Enum.any?(
        input.metrics,
        &(&1.type in ~w(quantile_unit quantile_event) and not quantile?(&1))
      ) ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "quantile metrics need quantile and q_n, q, q_nstar, q_lower, q_upper"
         )}

      true ->
        case Ket.Experiments.analysis(input.analysis) do
          {:ok, _} -> :ok
          error -> error
        end
    end
  end

  # Map.get: absent optional fields must give invalid_input, not a KeyError (GB.statistic/2 reads all of them)
  defp quantile?(m),
    do:
      is_number(Map.get(m, :quantile)) and
        Enum.all?(m.variants, fn v ->
          is_integer(Map.get(v, :q_n)) and
            Enum.all?([:q, :q_nstar, :q_lower, :q_upper], &is_number(Map.get(v, &1)))
        end)
end

defmodule Ket.Ops.Experiments.Readout do
  @moduledoc "Op `experiments.readout` (07 §3.6, 05 §8.4)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsReadoutInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExperimentsReadoutOutput",
      type: :object,
      properties: %{
        experiment_id: %Schema{type: :string},
        key: %Schema{type: :string},
        status: %Schema{type: :string},
        computed_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "the analysis the readout is from"
        },
        verdict: %Schema{
          type: :string,
          enum: ~w(no_data untrustworthy guardrail_breached ship keep_control inconclusive)
        },
        recommended_variant: %Schema{type: :string, nullable: true},
        shipped_variant: %Schema{
          type: :string,
          nullable: true,
          description: "the concluded decision"
        },
        summary: %Schema{type: :string, description: "plain-text narrative, one line per point"},
        facts: %Schema{
          type: :array,
          description:
            "per metric and treatment: metric, key, role, variant, n, effect, relative, interval, p, " <>
              "chance_to_win, significant, outcome, harmed",
          items: %Schema{type: :object}
        },
        banners: %Schema{
          type: :array,
          description:
            "the result's banners: {level error|warning|info, code, message, metric?, variant?}",
          items: %Schema{type: :object}
        }
      }
    })
  end

  use Ket.Op,
    name: "experiments.readout",
    summary: "Read out an experiment",
    description: """
    Turns an experiment's latest analysis into a verdict: no_data, untrustworthy (sample ratio mismatch),
    guardrail_breached (keep control), ship (the primary metric's best significant winner), keep_control (every
    treatment loses) or inconclusive; the recommended variant, the facts (effect, interval, p, significance,
    outcome, guardrail harm per metric and variant), the result's banners and a plain-text summary built from the
    same facts, so it never contradicts a significance flag. Run experiments.analyze first for fresh numbers.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/experiments/:id/readout"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: %{
          experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
          key: "checkout-v2",
          status: "running",
          computed_at: "2026-03-02T10:00:00.000Z",
          verdict: "ship",
          recommended_variant: "on",
          shipped_variant: nil,
          summary:
            "Checkout v2 (running): 50211 in off, 50034 in on.\n" <>
              "Primary metric purchase: on vs off +6.07 % (95 % confidence sequence +0.40 % to +11.80 %), " <>
              "significant win.\nRecommendation: ship on.",
          facts: [
            %{
              metric: "met_01h455vb4pex5vsknk084sn02q",
              key: "purchase",
              role: "primary",
              variant: "on",
              n: 50_034,
              effect: 0.0607,
              relative: true,
              interval: [0.004, 0.118],
              p: 0.03,
              chance_to_win: nil,
              significant: true,
              outcome: "win",
              harmed: false
            }
          ],
          banners: []
        },
        note: "a clear winner"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Ket.Experiments.readout(opts[:target].env_id, input.id)
end
