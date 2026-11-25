defmodule Ket.Ops.Digests.List do
  @moduledoc "Op `digests.list` (07 §8.3): a project's weekly digests."

  alias Ket.Agent.Digests
  alias Ket.Ops.Digests.{Item, Reach}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DigestsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DigestsPage",
      type: :object,
      properties: %{digests: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "digests.list",
    summary: "List weekly digests",
    description: """
    Lists a project's weekly digests, newest first. Each has the 7-day period, the fact sheet (per production
    environment: DAU/WAU, top events, AI requests and spend, crashes and crash-free users, new and regressed
    issues, flag changes, script deploys, experiment changes, top findings, feedback topics, with week-over-week
    changes), the narrative (generated and number-validated, or the fact template), the validator result and the
    delivery results. Digests are in-app for every project member.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/digests"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{digests: [Item.example()], next: nil},
        note: "the latest digests"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Reach.check(actor, "insights:read", opts[:target]),
         {:ok, {rows, next}} <- Digests.list(opts[:target].project_id, Page.opts(input)) do
      {:ok, %{digests: Enum.map(rows, &Digests.view/1), next: next}}
    end
  end
end
