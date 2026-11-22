defmodule Ket.Ops.Environments.IdentityRotate do
  @moduledoc "Op `environments.identity_rotate` (01 §4.7: `secrets:reveal` to rotate)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentIdentityRotateInput",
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
      title: "EnvironmentIdentitySecret",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        kid: %Schema{type: :string},
        secret: %Schema{type: :string, description: "HS256 key (its ASCII text); shown once"},
        created_at: %Schema{type: :string, format: :"date-time"},
        active_kids: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "environments.identity_rotate",
    summary: "Rotate an environment's identity secret",
    description: """
    Creates a new identity secret for signing Ket user tokens and returns it once. The previous secret stays valid
    until the next rotation (two active kids), so backends can switch over; older secrets stop verifying at once.
    """,
    permission: "secrets:reveal",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/identity/rotate"},
    risk: :write,
    secret_output: true,
    toolset: :projects,
    # the result is a secret: never handed to a model (07 §2.2)
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "env_01h455vb4pex5vsknk084sn02q",
          kid: "k3",
          secret: "c2VjcmV0LWV4YW1wbGU",
          created_at: "2026-03-01T10:00:00.000Z",
          active_kids: ["k3", "k2"]
        },
        note: "rotate"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    before = Enum.map(env.identity_secrets, & &1["kid"])

    with {:ok, env, secret} <- Ket.Tenancy.rotate_identity_secret(env) do
      kids = Enum.map(env.identity_secrets, & &1["kid"])

      {:ok,
       %{
         id: env.id,
         kid: secret["kid"],
         secret: secret["secret"],
         created_at: secret["created_at"],
         active_kids: kids
       }, %{"kids" => [before, kids]}}
    end
  end
end
