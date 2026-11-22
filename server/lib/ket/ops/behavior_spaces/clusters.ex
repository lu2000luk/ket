defmodule Ket.Ops.BehaviorSpaces.Clusters do
  @moduledoc "Op `behavior_spaces.clusters` (02 §9.6, 05 §8.6; added, #154)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesClustersInput",
      type: :object,
      properties:
        Space.env_properties()
        |> Map.put(:version, %Schema{
          type: :integer,
          minimum: 1,
          description: "a model version; default the current model"
        })
        |> Map.put(:vectors, %Schema{
          type: :boolean,
          default: true,
          description:
            "count the stored vectors per cluster (a ClickHouse scan); false answers `vectors: null`"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesClustersOutput",
      type: :object,
      properties: %{
        model_version: %Schema{type: :integer, nullable: true},
        k: %Schema{type: :integer, description: "0 when the space has no clusters"},
        inertia: %Schema{type: :number, nullable: true},
        converged: %Schema{type: :boolean, nullable: true},
        sample_users: %Schema{type: :integer, description: "users in the k-means fit sample"},
        clusters: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              cluster: %Schema{type: :integer, description: "1-based, as in the vectors"},
              sample_users: %Schema{type: :integer},
              share: %Schema{type: :number, description: "share of the fit sample"},
              vectors: %Schema{
                type: :integer,
                nullable: true,
                description: "stored vectors of this model in the cluster (null when unreadable)"
              },
              centroid: %Schema{type: :array, items: %Schema{type: :number}},
              top: %Schema{
                type: :array,
                description:
                  "input features with the largest |centroid value| (back-projected with PCA)",
                items: %Schema{
                  type: :object,
                  properties: %{dim: %Schema{type: :string}, value: %Schema{type: :number}}
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "behavior_spaces.clusters",
    summary: "Describe a behavior space's clusters",
    description: """
    Describes the k-means clusters of the space's model in this environment (the current model, or `version`): per
    cluster its share of the fit sample, the stored vectors in it, its centroid and the input features that define
    it (largest |value|, in z-units for log1p_zscore spaces, projected back through the PCA when the space reduces).
    Policies with `use_clusters` estimate a delta per cluster (shrunk toward the global one) and score each user with
    the deltas of their cluster. `k` is 0 when the space has no clusters. Pass `vectors: false` to skip the
    per-cluster vector count (a scan of the space's stored vectors) when polling.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/behavior_spaces/:id/clusters"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "core"},
        output: %{
          model_version: 2,
          k: 2,
          inertia: 812.4,
          converged: true,
          sample_users: 1000,
          clusters: [
            %{
              cluster: 1,
              sample_users: 700,
              share: 0.7,
              vectors: 6900,
              centroid: [-0.4, 0.1],
              top: [
                %{dim: "evt:purchase", value: -0.4},
                %{dim: "ses:sessions_per_day", value: 0.1}
              ]
            },
            %{
              cluster: 2,
              sample_users: 300,
              share: 0.3,
              vectors: 3100,
              centroid: [0.9, 1.4],
              top: [
                %{dim: "ses:sessions_per_day", value: 1.4},
                %{dim: "evt:purchase", value: 0.9}
              ]
            }
          ]
        },
        note: "two clusters"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, s} <- Ket.Behavior.get(target.project_id, input.id),
         {:ok, out} <-
           Ket.Behavior.clusters(target.env_id, s,
             version: input.version,
             counts: input.vectors != false
           ) do
      {:ok, out || none(Ket.Behavior.current_model(s.id, target.env_id), input.version)}
    end
  end

  defp none(m, version),
    do: %{
      model_version: version || (m && m.model_version),
      k: 0,
      inertia: nil,
      converged: nil,
      sample_users: 0,
      clusters: []
    }
end
