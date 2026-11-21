defmodule Ket.Ops.Users.Unmerge do
  @moduledoc "Op `users.unmerge` (02 §8.2, §15)."

  alias Ket.Users.Unmerge
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersUnmergeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{
          type: :string,
          description: "The merged-away user id (`usr_...`) to split off"
        }
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersUnmergeResult",
      type: :object,
      properties: %{
        user_id: %Schema{type: :string},
        merged_into: %Schema{type: :string, description: "The canonical user it was merged into"},
        events_restored: %Schema{
          type: :boolean,
          description:
            "Whether already squashed events are being rewritten back (false: id not derivable)"
        }
      }
    })
  end

  use Ket.Op,
    name: "users.unmerge",
    summary: "Split a merged user id off its canonical user",
    description: """
    Undoes a merge: the given user id (a merged-away anonymous or identified id) stops resolving to the user it was
    merged into. Queries see it as its own user within about a minute; events already rewritten by the daily squash
    are rewritten back in the background. Properties the squash already moved to the canonical user stay there
    (the split-off id starts without properties). Calling it again is safe.
    """,
    permission: "users:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/users/:user_id/unmerge"},
    risk: :destructive,
    confirm: :destructive,
    idempotent: true,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          merged_into: "usr_01h455vb4pex5vsknk084sn02r",
          events_restored: true
        },
        note: "split a wrongly merged device off a user"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Unmerge.unmerge(opts[:target].env_id, input.user_id, opts),
         do: {:ok, r, %{user_id: [nil, r.user_id], merged_into: [r.merged_into, nil]}}
  end
end
