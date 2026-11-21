defmodule Ket.Ops.Registries.Archive do
  @moduledoc "Op `registries.archive` (01 §4.8)."

  alias Ket.Ops.Registries.Entry

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RegistriesArchiveInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        kind: %Schema{type: :string, enum: ["platform", "device_type", "feedback_source"]},
        key: %Schema{type: :string}
      },
      required: [:project_id, :kind, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "registries.archive",
    summary: "Archive a custom registry entry",
    description: """
    Archives a project-defined registry entry (hidden from pickers, existing data keeps the value). Built-in entries
    cannot be archived. `registries.upsert` restores it.
    """,
    permission: "projects:write",
    scope: :project,
    input: Input,
    output: Ket.Ops.Registries.Entry,
    http: {:delete, "/api/v1/projects/:project_id/registries"},
    risk: :write,
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", kind: "platform", key: "smart_tv"},
        output: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          kind: "platform",
          key: "smart_tv",
          label: "Smart TV",
          icon: nil,
          category: "client",
          builtin: false,
          archived_at: "2026-03-01T10:00:00.000Z"
        },
        note: "retire a custom platform"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    case Ket.Tenancy.archive_registry(opts[:target].project_id, input.kind, input.key) do
      nil -> {:error, Ket.Error.new(:not_found, "registry entry not found")}
      {:ok, e} -> {:ok, Entry.render(e)}
      error -> error
    end
  end
end
