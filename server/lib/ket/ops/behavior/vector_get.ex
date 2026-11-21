defmodule Ket.Ops.Behavior.VectorGet do
  @moduledoc "Op `behavior.vector_get` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Vector
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BehaviorVectorGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`); merged ids resolve"},
        space: %Schema{
          type: :string,
          description: "one space (`bsp_` id or key); default every space"
        }
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Vector

    OpenApiSpex.schema(%{
      title: "BehaviorVectorGetOutput",
      type: :object,
      properties: %{
        user_id: %Schema{type: :string},
        vectors: %Schema{
          type: :array,
          items: Vector,
          description: "one per space that has a vector for the user"
        }
      }
    })
  end

  use Ket.Op,
    name: "behavior.vector_get",
    summary: "A user's behavior vectors",
    description: """
    Returns the user's behavior vector in every behavior space of the project (or one `space`): the dim names and
    values, the 8 dims with the largest |value| (for log1p_zscore spaces these are z-scores against the
    environment's users: +2 means far above typical), the cluster, the model version and whether it is the space's
    current model, and the window end. A user without events in a space's window has no vector there.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/behavior"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{user_id: "usr_01h455vb4pex5vsknk084sn02q", vectors: [Vector.example()]},
        note: "every space"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, vs} <-
           Ket.Behavior.vectors_of(opts[:target].env_id, input.user_id, space: input.space),
         do: {:ok, %{user_id: input.user_id, vectors: vs}}
  end
end
