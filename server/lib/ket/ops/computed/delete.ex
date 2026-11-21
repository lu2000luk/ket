defmodule Ket.Ops.Computed.Delete do
  @moduledoc "Op `computed.delete` (02 §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedDeleteInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200},
        user_id: %Schema{type: :string, description: "`usr_` id, for a user-scoped key"}
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedDeleteOutput",
      type: :object,
      properties: %{
        key: %Schema{type: :string},
        deleted: %Schema{type: :boolean, description: "false when there was no value"}
      }
    })
  end

  use Ket.Op,
    name: "computed.delete",
    summary: "Delete a computed value",
    description: """
    Deletes a computed value (global, or with `user_id` one user's); the key definition stays. A missing value is not
    an error (`deleted: false`).
    """,
    permission: "computed:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/environments/:env_id/computed/:key"},
    risk: :write,
    toolset: :computed,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "leaderboard"},
        output: %{key: "leaderboard", deleted: true},
        note: "a global value"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, deleted} <-
           Ket.Computed.delete(actor, opts[:target].env_id, input.key, user_id: input.user_id),
         do: {:ok, %{key: input.key, deleted: deleted}, %{input.key => [deleted, nil]}}
  end
end
