defmodule Ket.Ops.Flags.Archive do
  @moduledoc "Op `flags.archive` (05 §16)."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsArchiveInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        key: Definition.key_property()
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.archive",
    summary: "Archive a flag",
    description: """
    Archives a flag: it leaves SDK payloads and flags.list (archived: true shows it) and cannot be changed until
    flags.restore. Refused while another live flag lists it as a prerequisite.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :project,
    input: Input,
    output: Definition,
    http: {:post, "/api/v1/projects/:project_id/flags/:key/archive"},
    risk: :write,
    toolset: :flags,
    confirm: :destructive,
    undo: {:inverse, "flags.restore"},
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          name: "New checkout",
          description: nil,
          value_type: "boolean",
          variants: [%{key: "on", value: true}, %{key: "off", value: false}],
          value_schema: nil,
          enum_values: nil,
          lifecycle: "temporary",
          owner_member_id: nil,
          tags: [],
          expires_on: nil,
          client_visible: false,
          archived_at: "2026-03-01T10:00:00.000Z",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "by key"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, flag} <- Store.archive(opts[:target].project_id, input.key, actor),
         do: {:ok, Definition.render(flag), %{archived_at: [nil, flag.archived_at]}}
  end
end
