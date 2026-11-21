defmodule Ket.Ops.Cohorts.SizeHistory do
  @moduledoc "Op `cohorts.size_history` (02 §10.6, added): a cohort's size per materialization in one env."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsSizeHistoryInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`coh_` id"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsSizeHistoryOutput",
      type: :object,
      properties: %{
        points: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{materialized_at, size, version}], newest first"
        }
      }
    })
  end

  use Ket.Op,
    name: "cohorts.size_history",
    summary: "A cohort's size over time",
    description: """
    Lists the cohort's member count after each successful materialization in this environment (every 15 minutes
    and on save), newest first, kept for 400 days.
    """,
    permission: "cohorts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cohorts/:id/size_history"},
    risk: :read,
    toolset: :cohorts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "coh_01h455vb4pex5vsknk084sn02q"},
        output: %{
          points: [
            %{materialized_at: "2026-03-01T10:00:00.000Z", size: 1200, version: 3},
            %{materialized_at: "2026-03-01T09:45:00.000Z", size: 1187, version: 2}
          ]
        },
        note: "size chart"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, c} <- Ket.Cohorts.get(t.project_id, input.id) do
      points =
        for p <- Ket.Cohorts.size_history(t.env_id, c.id, input.limit || 100),
            do: Map.take(p, [:materialized_at, :size, :version])

      {:ok, %{points: points}}
    end
  end
end
