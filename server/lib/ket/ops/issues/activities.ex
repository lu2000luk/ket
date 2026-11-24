defmodule Ket.Ops.Issues.Activities do
  @moduledoc "Op `issues.activities` (06 §2.7.1): an issue's activity log."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Issues.Activity
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesActivitiesInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "`iss_` id"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesActivitiesOutput",
      type: :object,
      properties: %{activities: %Schema{type: :array, items: Activity}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "issues.activities",
    summary: "List a crash issue's activity",
    description: """
    Lists an issue's activity log oldest first: comments, status changes (resolve, ignore, unignore by condition),
    assignments, priority overrides, merges, regressions (with the regressing release) and tracker links, each with
    who did it (actor_kind system for the pipeline and jobs). Paged with limit/after.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/issues/:id/activities"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "iss_01h455vb4pex5vsknk084sn02q"},
        output: %{activities: [Activity.example()], next: nil},
        note: "the activity log"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    params = Ket.Op.params(input)

    with {:ok, {rows, next}} <- Issues.activities(opts[:target].env_id, input.id, params) do
      {:ok, %{activities: Enum.map(rows, &Issues.activity_view/1), next: next}}
    end
  end
end
