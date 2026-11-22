defmodule Ket.Ops.BehaviorSpaces.Vectors do
  @moduledoc "Op `behavior_spaces.vectors` (02 §9.6; added, Milestone B)."

  alias Ket.Ops.BehaviorSpaces.Space
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesVectorsInput",
      type: :object,
      properties:
        Map.merge(Space.env_properties(), %{
          limit: %Schema{type: :integer, minimum: 1, maximum: 1000, description: "default 100"},
          after: %Schema{type: :string, description: "`next` of the previous page (a `usr_` id)"},
          cluster: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 65_535,
            description: "only this cluster"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesVectorsOutput",
      type: :object,
      properties: %{
        vectors: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              user_id: %Schema{type: :string},
              model_version: %Schema{type: :integer},
              window_end: %Schema{type: :string},
              cluster: %Schema{type: :integer},
              vec: %Schema{type: :array, items: %Schema{type: :number}}
            }
          }
        },
        next: %Schema{
          type: :string,
          nullable: true,
          description: "pass as `after`; null on the last page"
        }
      }
    })
  end

  use Ket.Op,
    name: "behavior_spaces.vectors",
    summary: "List the users' behavior vectors of a space",
    description: """
    Pages through the stored behavior vectors of a space in this environment by canonical user id (`limit`
    default 100, up to 1000; `next` as `after`), optionally one cluster only. Each row has the model version it
    was computed with and its window end; dim names are in behavior_spaces.status. For one user's vectors in
    every space use behavior.vector_get; for ad-hoc analysis the SQL editor's behavior_vectors view.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/behavior_spaces/:id/vectors"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "core", limit: 1},
        output: %{
          vectors: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              model_version: 2,
              window_end: "2026-03-02",
              cluster: 0,
              vec: [2.1, -0.4, 0.3, 1.2]
            }
          ],
          next: "usr_01h455vb4pex5vsknk084sn02q"
        },
        note: "first page"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, s} <- Ket.Behavior.get(target.project_id, input.id) do
      Ket.Behavior.vectors(target.env_id, s,
        limit: input.limit,
        after: input.after,
        cluster: input.cluster
      )
    end
  end
end
