defmodule Ket.Ops.Registries.List do
  @moduledoc "Op `registries.list` (01 §4.8)."

  alias Ket.Ops.Registries.Entry

  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RegistriesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          kind: %Schema{type: :string, enum: ["platform", "device_type", "feedback_source"]}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RegistriesListOutput",
      type: :object,
      properties: %{
        entries: %Schema{type: :array, items: Ket.Ops.Registries.Entry},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "registries.list",
    summary: "List a project's registry entries",
    description: """
    Lists the project's platforms, device types and feedback sources: built-in defaults plus project-defined entries,
    archived ones included (`archived_at` set), by kind, built-ins first, then key. Optionally only one `kind`.
    `limit` per page (default 50); pass `next` as `after` for the following page.
    """,
    permission: "projects:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/registries"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", kind: "platform"},
        output: %{
          entries: [
            %{
              project_id: "prj_01h455vb4pex5vsknk084sn02q",
              kind: "platform",
              key: "web",
              label: "Web",
              icon: "globe",
              category: nil,
              builtin: true,
              archived_at: nil
            }
          ],
          next: nil
        },
        note: "platforms"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {entries, next}} <-
           Ket.Tenancy.page_registries(
             opts[:target].project_id,
             [kind: input.kind] ++ Page.opts(input)
           ),
         do: {:ok, %{entries: Enum.map(entries, &Entry.render/1), next: next}}
  end
end
