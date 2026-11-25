defmodule Ket.Ops.Flags.Create do
  @moduledoc "Op `flags.create` (05 §16)."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCreateInput",
      type: :object,
      properties:
        Map.merge(Definition.properties(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          value_type: %Schema{
            type: :string,
            enum: ["boolean", "string", "number", "integer", "enum", "json", "branch"],
            description: "fixed at create"
          }
        }),
      required: [:project_id, :key, :name, :value_type],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.create",
    summary: "Create a feature flag",
    description: """
    Creates a flag in the project, disabled in every environment (serving its first variant). value_type is
    boolean, string, number, integer (whole numbers within ±(2^53-1)), enum (one of enum_values) or json (remote
    config, values ≤ 32 KB, ≤ 512 KB per project). Boolean flags default to variants off=false, on=true; other
    types need variants, each value matching the type. Targeting and rollout are per environment: flags.update.
    branch flags route scripts to git branch deployments: branch_scope (selectors), a unique branch_priority,
    values null, a branch name or {base, scripts: {slug: branch}}; never client-visible; changing their state
    needs scripts:deploy too.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :project,
    input: Input,
    output: Definition,
    http: {:post, "/api/v1/projects/:project_id/flags"},
    risk: :write,
    toolset: :flags,
    core: true,
    undo: {:inverse, "flags.archive"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          name: "New checkout",
          value_type: "boolean"
        },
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
        note: "a boolean flag"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "plan-size",
          name: "Plan size",
          value_type: "enum",
          enum_values: ["small", "medium", "large"],
          variants: [%{key: "s", value: "small"}, %{key: "l", value: "large"}]
        },
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "plan-size",
          name: "Plan size",
          description: nil,
          value_type: "enum",
          variants: [%{key: "s", value: "small"}, %{key: "l", value: "large"}],
          value_schema: nil,
          enum_values: ["small", "medium", "large"],
          lifecycle: "temporary",
          owner_member_id: nil,
          tags: [],
          expires_on: nil,
          client_visible: false,
          archived_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "an enum flag"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.delete(Ket.Op.params(input), :project_id)

    with {:ok, flag} <- Store.create(opts[:target].project_id, attrs, actor),
         do: {:ok, Definition.render(flag)}
  end
end
