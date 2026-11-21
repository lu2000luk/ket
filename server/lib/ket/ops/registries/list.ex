defmodule Ket.Ops.Registries.List do
  @moduledoc "Op `registries.list` (01 §4.8)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RegistriesListInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        kind: %Schema{type: :string, enum: ["platform", "device_type", "feedback_source"]}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "registries.list",
    summary: "List a project's registry entries",
    description: """
    Lists the project's platforms, device types and feedback sources: built-in defaults plus project-defined entries,
    archived ones included (`archived_at` set). Optionally only one `kind`.
    """,
    permission: "projects:read",
    scope: :project,
    input: Input,
    output: Ket.Ops.Registries.Entry,
    http: {:get, "/api/v1/projects/:project_id/registries"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", kind: "platform"},
        note: "platforms"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: {:ok, Ket.Tenancy.list_registries(opts[:target].project_id, input.kind)}
end
