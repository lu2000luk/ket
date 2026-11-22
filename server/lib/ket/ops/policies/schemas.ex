defmodule Ket.Ops.Policies.Policy do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Policies.Definition
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Policy",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`pol_` id"},
      env_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      status: %Schema{type: :string, enum: ~w(draft learning active paused halted)},
      definition: %Schema{
        type: :object,
        description: "the normalized definition, defaults filled"
      },
      preset: %Schema{
        type: :string,
        nullable: true,
        description:
          "conservative | balanced | aggressive when the shares match one, else null (custom)"
      },
      experiment_id: %Schema{type: :string, nullable: true},
      current_model: %Schema{
        type: :integer,
        nullable: true,
        description: "the model version serving uses"
      },
      halt_reason: %Schema{type: :object, nullable: true},
      fitted_at: %Schema{type: :string, format: :"date-time", nullable: true},
      assigned_model: %Schema{
        type: :integer,
        nullable: true,
        description:
          "the model version of the last completed assignment run (its age is what serving checks)"
      },
      assigned_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(p) do
    p
    |> Map.take([
      :id,
      :env_id,
      :key,
      :name,
      :definition,
      :experiment_id,
      :current_model,
      :halt_reason,
      :fitted_at,
      :assigned_model,
      :assigned_at
    ])
    |> Map.merge(%{
      status: to_string(p.status),
      preset: Definition.preset(p.definition),
      created_at: p.inserted_at,
      updated_at: p.updated_at
    })
  end

  @doc false
  def definition_schema,
    do: %Schema{
      type: :object,
      description: """
      {"space": bsp_ id or key, "candidates": [{"flag", "variants": [2..16], "control"? (default: the flag's off
      variant when listed, else the first), "cost"?: {variant: n}}] (1..8), "targets": [{"key", "weight",
      "kind": "conditioned" + "event", "lookback_days" | "cohort" + "cohort" | "manual" + "dims": {dim: z} |
      "script"}] (1..32), "dim_weights"?, "distance": "sq_euclidean"|"cosine", "exclude"? (KEX), "caps"?:
      {"flag.variant": share}, "delta_source": "randomized" (default) | "observational", "explore_bp" (1000),
      "holdout_bp" (500): 0..5000 each, sum <= 5000, one > 0; "preset"?: conservative | balanced | aggressive;
      "min_margin_z" (1), "min_dwell_days" (7), "hysteresis" (0.1), "use_clusters" (true),
      "max_model_age_days" (14), "refit": "daily" | "manual"}
      """
    }

  @doc false
  def ref_properties,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      id: %Schema{type: :string, description: "`pol_` id or the policy key"}
    }

  @doc false
  def example(status \\ "draft"),
    do: %{
      id: "pol_01h455vb4pex5vsknk084sn02q",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      key: "checkout",
      name: "Checkout personalization",
      status: status,
      definition: example_definition(),
      preset: "balanced",
      experiment_id: nil,
      current_model: if(status == "draft", do: nil, else: 3),
      fitted_at: if(status == "draft", do: nil, else: "2026-03-02T03:53:10.000Z"),
      assigned_model: if(status == "draft", do: nil, else: 3),
      assigned_at: if(status == "draft", do: nil, else: "2026-03-02T04:00:00.000Z"),
      halt_reason: if(status == "halted", do: %{"reason" => "manual", "note" => "refunds up"}),
      created_at: "2026-03-01T10:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }

  @doc false
  def example_definition,
    do: %{
      space: "bsp_01h455vb4pex5vsknk084sn02q",
      candidates: [
        %{
          flag: "discount-banner",
          variants: ["off", "ten", "twenty"],
          control: "off",
          cost: %{ten: 0.05}
        }
      ],
      targets: [
        %{key: "buyer", weight: 1.0, kind: "conditioned", event: "purchase", lookback_days: 7}
      ],
      dim_weights: %{},
      distance: "sq_euclidean",
      exclude: nil,
      caps: %{},
      delta_source: "randomized",
      explore_bp: 1000,
      holdout_bp: 500,
      min_margin_z: 1.0,
      min_dwell_days: 7,
      hysteresis: 0.1,
      use_clusters: true,
      max_model_age_days: 14,
      refit: "daily"
    }
end

defmodule Ket.Ops.Policies.Model do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @badge "possibly biased (observational)"

  OpenApiSpex.schema(%{
    title: "PolicyModel",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`plm_` id"},
      version: %Schema{type: :integer},
      space_model_version: %Schema{
        type: :integer,
        description: "the behavior space model the deltas are in"
      },
      delta_source: %Schema{type: :string, enum: ["randomized", "observational"]},
      biased: %Schema{type: :boolean, description: "a delta came from observational data"},
      badge: %Schema{
        type: :string,
        nullable: true,
        description: "\"#{@badge}\" when biased, else null"
      },
      state: %Schema{
        type: :string,
        enum: ["ready", "learning", "blocked"],
        description:
          "blocked: the explore arm failed SRM (not used); learning: no exploitable variant"
      },
      current: %Schema{type: :boolean, description: "the model serving uses"},
      fitted_at: %Schema{type: :string, format: :"date-time"},
      deltas: %Schema{
        type: :object,
        description:
          "{flag: {variant: {n, n_control, source, days, exploitable, delta (shrunk), raw, se, shrink, theta?, " <>
            "naive?, clusters?: {c: {n, n_control, delta, raw, se, w, exploitable}}}}} per space dim (models.get only)"
      },
      diagnostics: %Schema{
        type: :object,
        description:
          "state, controls, window, space, thresholds, srm, excluded, overlap, propensity, learning (per variant: " <>
            "reasons, needed, eta_days, mde), shrinkage, errors, scoring (distance, flags, controls, w, targets " <>
            "with t/m/n/skipped, clusters, assignments, reason) (models.get only)"
      },
      scorers: %Schema{
        type: :array,
        items: %Schema{type: :object},
        description:
          "05 §8.6.2: [{assignment, key, cluster, beta, c, sa, sb}] (cosine: delta, se, lambda) (models.get only)"
      }
    }
  })

  @doc false
  def render(m, policy, full?) do
    base = %{
      id: m.id,
      version: m.version,
      space_model_version: m.space_model_version,
      delta_source: to_string(m.delta_source),
      biased: m.biased,
      badge: if(m.biased, do: @badge),
      state: m.diagnostics["state"],
      current: policy.current_model == m.version,
      fitted_at: m.fitted_at
    }

    if full?,
      do: Map.merge(base, %{deltas: m.deltas, diagnostics: m.diagnostics, scorers: m.scorers}),
      else: base
  end

  @doc false
  def example(full? \\ false) do
    base = %{
      id: "plm_01h455vb4pex5vsknk084sn02q",
      version: 3,
      space_model_version: 2,
      delta_source: "observational",
      biased: true,
      badge: @badge,
      state: "ready",
      current: true,
      fitted_at: "2026-03-02T03:53:10.000Z"
    }

    if full?,
      do:
        Map.merge(base, %{
          deltas: %{
            "discount-banner" => %{
              "ten" => %{
                "n" => 4210,
                "n_control" => 39_877,
                "source" => "observational",
                "days" => 21,
                "exploitable" => true,
                "delta" => [0.081, -0.004],
                "raw" => [0.083, -0.012],
                "se" => [0.011, 0.014],
                "shrink" => [0.98, 0.31],
                "naive" => [0.142, 0.02]
              }
            }
          },
          diagnostics: %{
            "state" => "ready",
            "controls" => %{"discount-banner" => "off"},
            "srm" => %{"discount-banner" => %{"p" => 0.41, "ok" => true}}
          }
        }),
      else: base
  end
end
