defmodule Ket.Ops.Flags.Restore do
  @moduledoc "Op `flags.restore` (05 §16)."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsRestoreInput",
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
    name: "flags.restore",
    summary: "Restore an archived flag",
    description: """
    Restores an archived flag with its definition and environment states as they were when it was archived.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :project,
    input: Input,
    output: Definition,
    http: {:post, "/api/v1/projects/:project_id/flags/:key/restore"},
    risk: :write,
    toolset: :flags,
    confirm: :destructive,
    undo: {:inverse, "flags.archive"},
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
          archived_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "by key"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, old} <- Store.get_definition(opts[:target].project_id, input.key),
         {:ok, flag} <- Store.restore(opts[:target].project_id, input.key, actor),
         do: {:ok, Definition.render(flag), %{archived_at: [old.archived_at, nil]}}
  end
end
