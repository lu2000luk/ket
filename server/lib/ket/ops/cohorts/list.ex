defmodule Ket.Ops.Cohorts.List do
  @moduledoc "Op `cohorts.list` (02 §15)."

  alias Ket.Ops.Cohorts.Cohort
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsListInput",
      type: :object,
      properties:
        Map.put(Page.input(), :project_id, %Schema{
          type: :string,
          description: "Project id (`prj_...`)"
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsListOutput",
      type: :object,
      properties: %{cohorts: %Schema{type: :array, items: Cohort}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "cohorts.list",
    summary: "List cohorts",
    description: """
    Lists the project's cohorts, oldest first, `limit` per page (default 50); pass `next` as `after` for the
    following page. Static cohorts show `id_count` instead of their id list (cohorts.get returns it).
    """,
    permission: "cohorts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/cohorts"},
    risk: :read,
    toolset: :cohorts,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{
          cohorts: [
            %{
              id: "coh_01h455vb4pex5vsknk084sn02q",
              project_id: "prj_01h455vb4pex5vsknk084sn02q",
              name: "Beta testers",
              description: nil,
              kind: "static",
              definition: %{id_type: "app_user_id", id_count: 120},
              created_at: "2026-03-01T10:00:00.000Z",
              updated_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "all cohorts"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {cohorts, next}} <- Ket.Cohorts.page(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{cohorts: Enum.map(cohorts, &Cohort.render(&1, false)), next: next}}
  end
end
