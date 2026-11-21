defmodule Ket.Ops.Environments.IdentityGet do
  @moduledoc "Op `environments.identity_get`: identity secret metadata and the verification setting (01 §4.7)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentIdentityGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentIdentity",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        require_verified_identity: %Schema{type: :boolean},
        secrets: %Schema{
          type: :array,
          description: "active secrets, newest first; values are never returned here",
          items: %Schema{
            type: :object,
            properties: %{
              kid: %Schema{type: :string},
              created_at: %Schema{type: :string, format: :"date-time", nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "environments.identity_get",
    summary: "Show an environment's identity verification state",
    description: """
    Lists the active identity secret ids (`kid`, newest first, at most two) that sign Ket user tokens for this
    environment, and whether `require_verified_identity` is on. Secret values are never returned: rotate to get a
    new one.
    """,
    permission: "secrets:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/identity"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "env_01h455vb4pex5vsknk084sn02q",
          require_verified_identity: true,
          secrets: [%{kid: "k2", created_at: "2026-03-01T10:00:00.000Z"}]
        },
        note: "show the kids"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, describe(opts[:target].env)}

  @doc false
  def describe(env) do
    %{
      id: env.id,
      require_verified_identity: env.settings["require_verified_identity"] != false,
      secrets: for(s <- env.identity_secrets, do: %{kid: s["kid"], created_at: s["created_at"]})
    }
  end
end
