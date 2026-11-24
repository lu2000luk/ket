defmodule Ket.Ops.Surveys.List do
  @moduledoc "Op `surveys.list` (06 §3.5, §7): a project's surveys."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Page
  alias Ket.Ops.Surveys.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          archived: %Schema{type: :boolean, description: "true: list archived surveys instead"}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysListOutput",
      type: :object,
      properties: %{surveys: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "surveys.list",
    summary: "List surveys",
    description: """
    Lists the project's surveys (definitions shared by its environments), newest first (default 50, at most 200;
    pass `next` as `after`); archived ones only with archived=true. A survey has a unique key, a name and 1..20
    questions (nps, csat, ces, rating, single_choice, multi_choice, open_text). Whether and to whom it runs is set
    per environment with surveys.set_state; responses and NPS are surveys.results.
    """,
    permission: "surveys:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/surveys"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{surveys: [Item.example()], next: nil},
        note: "a project with one NPS survey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:archived, :limit, :after])

    with {:ok, {rows, next}} <- Surveys.list(opts[:target].project_id, filters),
         do: {:ok, %{surveys: Enum.map(rows, &Surveys.render/1), next: next}}
  end
end
