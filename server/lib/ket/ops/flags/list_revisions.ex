defmodule Ket.Ops.Flags.ListRevisions do
  @moduledoc "Op `flags.list_revisions` (05 §1 revisions): a flag's revision log, newest first."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListRevisionsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        definition: %Schema{
          type: :boolean,
          description: "the project-level definition revisions instead of this env's states"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 200, description: "default 50"},
        before: %Schema{type: :integer, minimum: 1, description: "only versions below this one"},
        include_state: %Schema{type: :boolean, description: "include each revision's full state"}
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListRevisionsOutput",
      type: :object,
      properties: %{
        revisions: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              version: %Schema{type: :integer},
              env_id: %Schema{
                type: :string,
                nullable: true,
                description: "nil: a definition revision"
              },
              actor_kind: %Schema{type: :string},
              actor_id: %Schema{type: :string},
              comment: %Schema{type: :string, nullable: true},
              created_at: %Schema{type: :string, format: :"date-time"},
              state: %Schema{type: :object, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "flags.list_revisions",
    summary: "List a flag's revisions",
    description: """
    Lists the immutable revision log of a flag, newest first: every state version of this environment (or, with
    definition: true, every definition change) with who made it and when. A revision is named by its version;
    compare two with flags.diff and put one back with flags.restore_revision. Page with before.
    """,
    permission: "flags:read",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flags/:key/revisions"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
        output: %{
          revisions: [
            %{
              version: 7,
              env_id: "env_01h455vb4pex5vsknk084sn02q",
              actor_kind: "member",
              actor_id: "mem_01h455vb4pex5vsknk084sn02q",
              comment: nil,
              created_at: "2026-03-01T10:00:00.000Z",
              state: nil
            }
          ]
        },
        note: "latest 50"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    o = [definition: input.definition == true, limit: input.limit, before: input.before]

    with {:ok, revs} <- Store.revisions(opts[:target].env_id, input.key, o) do
      {:ok, %{revisions: Enum.map(revs, &render(&1, input.include_state == true))}}
    end
  end

  defp render(r, state?) do
    %{
      version: r.version,
      env_id: r.env_id,
      actor_kind: r.actor_kind,
      actor_id: r.actor_id,
      comment: r.comment,
      created_at: r.inserted_at,
      state: if(state?, do: r.state)
    }
  end
end
