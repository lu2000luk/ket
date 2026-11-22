defmodule Ket.Ops.BehaviorSpaces.Create do
  @moduledoc "Op `behavior_spaces.create` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Space
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 64, description: "a-z, 0-9, _ and -"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        definition: Space.definition_schema()
      },
      required: [:project_id, :key, :name, :definition],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "behavior_spaces.create",
    summary: "Create a behavior space",
    description: """
    Creates a behavior space: the features (event rates, hashed long-tail events, property sums, session metrics,
    User Store values) every user of the project gets a vector of, the window, the normalization (log1p_zscore:
    z-scores of log rates, frozen per model version) and optional PCA and k-means clusters. Each environment then
    computes it in the background (nightly full, hourly for active users); behavior_spaces.status shows progress,
    behavior.vector_get a user's vector. Policies target vectors of a space.
    """,
    permission: "experiments:write",
    scope: :project,
    input: Input,
    output: Space,
    http: {:post, "/api/v1/projects/:project_id/behavior_spaces"},
    risk: :write,
    toolset: :experiments,
    undo: {:inverse, "behavior_spaces.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "core",
          name: "Core behavior",
          definition: %{
            features: [
              %{kind: "event_rate", event: "purchase"},
              %{kind: "event_hash", buckets: 2, exclude: ["$pageview"]},
              %{kind: "session", metric: "sessions_per_day"}
            ]
          }
        },
        output: Space.example(),
        note: "purchase rate, two long-tail buckets and sessions per day"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:project_id)

    with {:ok, s} <- Ket.Behavior.create(opts[:target].project_id, attrs) do
      {:ok, Space.render(s),
       %{key: [nil, s.key], name: [nil, s.name], definition: [nil, s.definition]}}
    end
  end
end
