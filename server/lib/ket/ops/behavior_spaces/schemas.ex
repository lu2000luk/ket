defmodule Ket.Ops.BehaviorSpaces.Space do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Behavior.Definition
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "BehaviorSpace",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`bsp_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      definition: %Schema{
        type: :object,
        description: "the normalized definition, defaults filled"
      },
      dims: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "input dim names in order (evt:, hash:, sum:, ses:, kv:)"
      },
      out_dims: %Schema{type: :integer, description: "vector length: the dims, or the PCA dims"},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(s) do
    s
    |> Map.take([:id, :project_id, :key, :name, :description, :definition])
    |> Map.merge(%{
      dims: Definition.names(s.definition),
      out_dims: Definition.out_dims(s.definition),
      created_at: s.inserted_at,
      updated_at: s.updated_at
    })
  end

  @doc false
  def definition_schema,
    do: %Schema{
      type: :object,
      description: """
      {"window_days": 1..365 (28), "features": [...] (≤ 256 dims): {"kind": "event_rate", "event"} (count per
      day), {"kind": "event_hash", "buckets": 1..256, "exclude": [events]} (other events by murmur3 bucket),
      {"kind": "property_sum", "event", "property"} (per day), {"kind": "session", "metric":
      "sessions_per_day"|"avg_duration_s"|"active_days"|"bounce_rate"}, {"kind": "kv", "key", "encode":
      "onehot", "values": [...]} or {"kind": "kv", "key", "encode": "number"} (User Store); "transform":
      "log1p_zscore" (default)|"log1p"|"tfidf_l2"; "reduce": {"kind": "none"}|{"kind": "pca", "dims": 1..64};
      "clusters": 0..64; "sample": 1000..100000; "min_events" (1); "seed" (0)}
      """
    }

  @doc false
  def ref_properties,
    do: %{
      project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      id: %Schema{type: :string, description: "`bsp_` id or the space key"}
    }

  @doc false
  def env_properties,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      id: %Schema{type: :string, description: "`bsp_` id or the space key"}
    }

  @doc false
  def example,
    do: %{
      id: "bsp_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      key: "core",
      name: "Core behavior",
      description: nil,
      definition: example_definition(),
      dims: ["evt:purchase", "hash:0", "hash:1", "ses:sessions_per_day"],
      out_dims: 4,
      created_at: "2026-03-01T10:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }

  @doc false
  def example_definition,
    do: %{
      window_days: 28,
      features: [
        %{kind: "event_rate", event: "purchase"},
        %{kind: "event_hash", buckets: 2, exclude: ["$pageview"]},
        %{kind: "session", metric: "sessions_per_day"}
      ],
      transform: "log1p_zscore",
      reduce: %{kind: "none"},
      clusters: 0,
      sample: 100_000,
      min_events: 1,
      seed: 0
    }
end

defmodule Ket.Ops.BehaviorSpaces.Model do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "BehaviorSpaceModel",
    type: :object,
    properties: %{
      model_version: %Schema{type: :integer},
      users: %Schema{type: :integer, description: "users in the statistics pass"},
      computed_at: %Schema{type: :string, format: :"date-time"},
      window_end: %Schema{type: :string, description: "exclusive end of the window it was fit on"},
      transform: %Schema{type: :string},
      dim_names: %Schema{type: :array, items: %Schema{type: :string}},
      feature_names: %Schema{type: :array, items: %Schema{type: :string}},
      mu: %Schema{type: :array, items: %Schema{type: :number}},
      sigma: %Schema{type: :array, items: %Schema{type: :number}},
      pca: %Schema{
        type: :object,
        nullable: true,
        description:
          "dims, explained (variance share per component), converged; components with artifacts"
      },
      clusters: %Schema{
        type: :object,
        nullable: true,
        description:
          "k, sizes (sample users per cluster), inertia, converged; centroids with artifacts"
      },
      sample_users: %Schema{type: :integer}
    }
  })

  @doc false
  def render(m, artifacts? \\ false) do
    st = m.stats
    d = st["definition"]

    %{
      model_version: m.model_version,
      users: m.users,
      computed_at: m.computed_at,
      window_end: st["window_end"],
      transform: d["transform"],
      dim_names: st["dim_names"],
      feature_names: st["feature_names"],
      mu: st["mu"],
      sigma: st["sigma"],
      pca: part(st["pca"], ["components", "mean", "eigenvalues"], artifacts?),
      clusters: part(st["clusters"], ["centroids"], artifacts?),
      sample_users: st["sample_users"]
    }
  end

  defp part(nil, _big, _artifacts?), do: nil
  defp part(m, _big, true), do: m
  defp part(m, big, false), do: Map.drop(m, big)

  @doc false
  def example,
    do: %{
      model_version: 2,
      users: 12_000,
      computed_at: "2026-03-01T02:23:00.000Z",
      window_end: "2026-03-02",
      transform: "log1p_zscore",
      dim_names: ["evt:purchase", "hash:0", "hash:1", "ses:sessions_per_day"],
      feature_names: ["evt:purchase", "hash:0", "hash:1", "ses:sessions_per_day"],
      mu: [0.02, 0.4, 0.31, 0.2],
      sigma: [0.05, 0.3, 0.28, 0.1],
      pca: nil,
      clusters: nil,
      sample_users: 0
    }
end

defmodule Ket.Ops.BehaviorSpaces.Vector do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "BehaviorVector",
    type: :object,
    properties: %{
      space_id: %Schema{type: :string},
      space_key: %Schema{type: :string},
      model_version: %Schema{type: :integer},
      current: %Schema{type: :boolean, description: "computed with the space's current model"},
      window_end: %Schema{type: :string},
      cluster: %Schema{type: :integer, description: "1-based; 0 when the space has no clusters"},
      dims: %Schema{type: :array, items: %Schema{type: :string}},
      vec: %Schema{type: :array, items: %Schema{type: :number}},
      top: %Schema{
        type: :array,
        description: "the 8 dims with the largest |value| (z-units for log1p_zscore)",
        items: %Schema{
          type: :object,
          properties: %{dim: %Schema{type: :string}, value: %Schema{type: :number}}
        }
      }
    }
  })

  @doc false
  def example,
    do: %{
      space_id: "bsp_01h455vb4pex5vsknk084sn02q",
      space_key: "core",
      model_version: 2,
      current: true,
      window_end: "2026-03-02",
      cluster: 0,
      dims: ["evt:purchase", "hash:0", "hash:1", "ses:sessions_per_day"],
      vec: [2.1, -0.4, 0.3, 1.2],
      top: [
        %{dim: "evt:purchase", value: 2.1},
        %{dim: "ses:sessions_per_day", value: 1.2},
        %{dim: "hash:0", value: -0.4},
        %{dim: "hash:1", value: 0.3}
      ]
    }
end
