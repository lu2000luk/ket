defmodule Ket.Ops.Computed.Define do
  @moduledoc "Op `computed.define` (02 §11.1, §15)."

  alias Ket.Ops.Computed.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedDefineInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        key: %Schema{type: :string, pattern: "^[A-Za-z0-9_.:-]{1,200}$"},
        scope: %Schema{type: :string, enum: ["global", "user"], description: "fixed once defined"},
        visibility: %Schema{type: :string, enum: ["secret", "public_verified", "public"]},
        ttl_seconds: %Schema{type: :integer, minimum: 1, nullable: true, maximum: 315_360_000},
        value_schema: %Schema{type: :object, nullable: true, description: "JSON Schema (stored)"},
        description: %Schema{type: :string, maxLength: 1000, nullable: true},
        webhook: %Schema{
          type: :boolean,
          description: "emit computed.updated to outbound webhooks"
        }
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "computed.define",
    summary: "Create or update a computed key",
    description: """
    Defines a computed key of the project: `scope` global (one value per environment) or user (one per end user;
    fixed once defined), `visibility` for public-key reads over /c/v1 (`secret`: secret key only, the default;
    `public`: any public key; `public_verified`: a public key with a valid ket-user-token for that user),
    `ttl_seconds` (default value lifetime), `webhook` (send computed.updated). Updating keeps fields not passed.
    """,
    permission: "computed:write",
    scope: :project,
    input: Input,
    output: Definition,
    http: {:put, "/api/v1/projects/:project_id/computed/:key"},
    risk: :write,
    toolset: :computed,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "pricing:discount",
          scope: "user",
          visibility: "public_verified"
        },
        output: %{
          id: "cmp_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "pricing:discount",
          scope: "user",
          visibility: "public_verified",
          ttl_seconds: nil,
          value_schema: nil,
          description: nil,
          webhook: false
        },
        note: "a per-user value the app reads with a user token"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:project_id)

    with {:ok, d} <- Ket.Computed.define(opts[:target].project_id, attrs),
         do: {:ok, Definition.render(d)}
  end
end
