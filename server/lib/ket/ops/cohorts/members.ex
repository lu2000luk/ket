defmodule Ket.Ops.Cohorts.Members do
  @moduledoc "Op `cohorts.members` (02 §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsMembersInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`coh_` id"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        after: %Schema{type: :string, description: "`next` of the previous page"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsMembersOutput",
      type: :object,
      properties: %{
        members: %Schema{type: :array, items: %Schema{type: :string}},
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "cohorts.members",
    summary: "List a cohort's members",
    description: """
    Lists the members of the cohort's latest materialization in this environment as canonical `usr_` ids, in id
    order, `limit` per page; pass `next` as `after` for the following page (null at the end).
    """,
    permission: "cohorts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cohorts/:id/members"},
    risk: :read,
    toolset: :cohorts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "coh_01h455vb4pex5vsknk084sn02q"},
        output: %{
          members: ["usr_01h455vb4pex5vsknk084sn02q", "usr_01h455vb4pex5vsknk084sn02r"],
          next: "usr_01h455vb4pex5vsknk084sn02r"
        },
        note: "first page"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, c} <- Ket.Cohorts.get(target.project_id, input.id),
         do:
           Ket.Cohorts.members(target.env_id, c,
             limit: input.limit || 100,
             after: input.after,
             conn: opts[:conn]
           )
  end
end
