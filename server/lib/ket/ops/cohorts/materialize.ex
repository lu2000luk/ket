defmodule Ket.Ops.Cohorts.Materialize do
  @moduledoc "Op `cohorts.materialize` (02 §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsMaterializeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`coh_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsMaterializeOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        queued: %Schema{type: :boolean}
      }
    })
  end

  use Ket.Op,
    name: "cohorts.materialize",
    summary: "Refresh a cohort now",
    description: """
    Queues a materialization of the cohort in this environment now instead of at the next 15-minute refresh. It runs
    in the background; cohorts.get shows when it finished (materialized_at) or why it failed (last_error).
    """,
    permission: "cohorts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/cohorts/:id/materialize"},
    risk: :write,
    toolset: :cohorts,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "coh_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "coh_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          queued: true
        },
        note: "refresh now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, c} <- Ket.Cohorts.get(target.project_id, input.id) do
      :ok = Ket.Cohorts.enqueue(c, [target.env_id])
      {:ok, %{id: c.id, env_id: target.env_id, queued: true}, %{}}
    end
  end
end
