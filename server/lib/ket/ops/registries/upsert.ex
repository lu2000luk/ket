defmodule Ket.Ops.Registries.Upsert do
  @moduledoc "Op `registries.upsert` (01 §4.8)."

  alias Ket.Ops.Registries.Entry

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RegistriesUpsertInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        kind: %Schema{type: :string, enum: ["platform", "device_type", "feedback_source"]},
        key: %Schema{
          type: :string,
          pattern: "^[a-z][a-z0-9_]{0,31}$",
          description: "Never renamed"
        },
        label: %Schema{type: :string, minLength: 1, maxLength: 40},
        icon: %Schema{type: :string, maxLength: 16},
        category: %Schema{
          type: :string,
          maxLength: 32,
          description: "platform: client|server|other"
        }
      },
      required: [:project_id, :kind, :key, :label],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "registries.upsert",
    summary: "Add or update a registry entry",
    description: """
    Adds a project-defined platform, device type or feedback source, or updates the label, icon and category of an
    existing entry (built-ins included; their key is fixed). A custom platform defaults to category `other`; only
    `client` platforms can be bound to public keys. At most 64 entries per kind. Restores an archived entry.
    """,
    permission: "projects:write",
    scope: :project,
    input: Input,
    output: Ket.Ops.Registries.Entry,
    http: {:put, "/api/v1/projects/:project_id/registries"},
    risk: :write,
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          kind: "platform",
          key: "smart_tv",
          label: "Smart TV",
          category: "client"
        },
        output: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          kind: "platform",
          key: "smart_tv",
          label: "Smart TV",
          icon: nil,
          category: "client",
          builtin: false,
          archived_at: nil
        },
        note: "a custom client platform"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Tenancy.upsert_registry(opts[:target].project_id, Ket.Op.params(input)),
         do: {:ok, Entry.render(e)}
  end
end
