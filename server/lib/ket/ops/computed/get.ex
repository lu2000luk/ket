defmodule Ket.Ops.Computed.Get do
  @moduledoc "Op `computed.get` (02 §11.2, §15); `/c/v1` is its edge fast path."

  alias Ket.Ops.Computed.Entry
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedGetInput",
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

  use Ket.Op,
    name: "computed.get",
    summary: "Read a computed value",
    description: """
    Reads a computed value: the global value of `key`, or with `user_id` the user's value of a user-scoped key.
    `value` and `version` are null when the key is undefined, the value is missing or expired, or the scope does not
    match.
    """,
    permission: "computed:read",
    scope: :environment,
    input: Input,
    output: Entry,
    http: {:get, "/api/v1/environments/:env_id/computed/:key"},
    risk: :read,
    toolset: :computed,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "leaderboard"},
        output: %{
          key: "leaderboard",
          user_id: nil,
          value: %{"top" => ["u_1", "u_2"]},
          version: 12,
          updated_at: "2026-03-01T10:00:00.000Z",
          expires_at: nil
        },
        note: "a global value"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, entry} <- Ket.Computed.get(opts[:target].env_id, input.key, input.user_id),
         do: {:ok, entry || Entry.missing(input.key, input.user_id)}
  end
end
