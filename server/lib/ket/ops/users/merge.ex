defmodule Ket.Ops.Users.Merge do
  @moduledoc "Op `users.merge` (02 §8.2, §15)."

  alias Ket.Error
  alias Ket.Users.Identity
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersMergeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from_user_id: %Schema{type: :string, description: "User merged away (`usr_...`)"},
        to_user_id: %Schema{type: :string, description: "User kept (`usr_...`)"}
      },
      required: [:env_id, :from_user_id, :to_user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersMergeOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ["merged", "exists"]},
        from_user_id: %Schema{type: :string, description: "canonical id that was merged"},
        to_user_id: %Schema{type: :string, description: "canonical id it now resolves to"}
      },
      required: [:status, :from_user_id, :to_user_id]
    })
  end

  use Ket.Op,
    name: "users.merge",
    summary: "Merge two users",
    description: """
    Merges the user `from_user_id` into `to_user_id`: both resolve to the canonical id of `to_user_id` from then on
    (queries within about 90 s), and the per-user state (counters, User Store keys; the target wins on conflict) moves
    over. Ids merged into `from_user_id` before follow it. `exists` when both already resolve to the same user.
    Undo with `users.unmerge`.
    """,
    permission: "users:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/users/merge"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :users,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          from_user_id: "usr_01h455vb4pex5vsknk084sn02q",
          to_user_id: "usr_01h455vb4pex5vsknk084sn02r"
        },
        output: %{
          status: "merged",
          from_user_id: "usr_01h455vb4pex5vsknk084sn02q",
          to_user_id: "usr_01h455vb4pex5vsknk084sn02r"
        },
        note: "merge a duplicate account into the main one"
      }
    ]

  @impl true
  def run(_actor, %{from_user_id: same, to_user_id: same}, _opts),
    do: {:error, Error.new(:invalid_input, "from_user_id and to_user_id must differ")}

  def run(_actor, input, opts) do
    with {:ok, r} <-
           Identity.merge(opts[:target].env_id, input.from_user_id, input.to_user_id) do
      {:ok, %{status: Atom.to_string(r.status), from_user_id: r.from, to_user_id: r.to},
       %{from_user_id: [nil, r.from], to_user_id: [nil, r.to]}}
    end
  end
end
