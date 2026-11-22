defmodule Ket.Ops.Flags.UpdateDefinition do
  @moduledoc "Op `flags.update_definition` (05 §16)."

  alias Ket.Flags.{Check, Store}
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUpdateDefinitionInput",
      type: :object,
      properties:
        Map.merge(Definition.properties(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          key: Definition.key_property(),
          new_key: %Schema{type: :string, description: "renames the flag (SDK code must follow)"},
          clear: %Schema{
            type: :array,
            items: %Schema{
              type: :string,
              enum: ~w(owner_member_id expires_on description value_schema)
            },
            description: "optional fields to unset"
          }
        }),
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.update_definition",
    summary: "Change a flag's definition",
    description: """
    Changes project-level fields of a flag: name, description, variants, enum_values, value_schema, lifecycle,
    owner, tags, expires_on, client_visible, or the key (new_key). value_type cannot change. Fields not passed are
    kept (clear unsets owner_member_id, expires_on, description or value_schema); variants replaces the whole list. A variant still served in an environment (off_variant, rules,
    targets) or required by another flag's prerequisite cannot be removed, and a flag that is another flag's
    prerequisite cannot be renamed.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :project,
    input: Input,
    output: Definition,
    http: {:patch, "/api/v1/projects/:project_id/flags/:key"},
    risk: :write,
    toolset: :flags,
    confirm: :destructive,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          lifecycle: "permanent"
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
          lifecycle: "permanent",
          owner_member_id: nil,
          tags: [],
          expires_on: nil,
          client_visible: false,
          archived_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "keep the flag"
      }
    ]

  @fields Check.def_fields()

  @impl true
  def run(actor, input, opts) do
    params = Ket.Op.params(input)

    attrs =
      params
      |> Map.drop([:project_id, :key, :new_key, :clear])
      |> Map.merge(Map.new(params[:clear] || [], &{clear_field(&1), nil}))
      |> Map.put(:key, params[:new_key] || input.key)

    project_id = opts[:target].project_id

    with {:ok, old} <- Store.get_definition(project_id, input.key),
         {:ok, flag} <- Store.update_definition(project_id, input.key, attrs, actor) do
      {:ok, Definition.render(flag), Definition.diff(old, flag, @fields)}
    end
  end

  defp clear_field("owner_member_id"), do: :owner_member_id
  defp clear_field("expires_on"), do: :expires_on
  defp clear_field("description"), do: :description
  defp clear_field("value_schema"), do: :value_schema
end
