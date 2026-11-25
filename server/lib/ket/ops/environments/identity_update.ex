defmodule Ket.Ops.Environments.IdentityUpdate do
  @moduledoc "Op `environments.identity_update`: the `require_verified_identity` env setting (01 §4.7, OD-19)."

  alias Ket.Ops.Environments.IdentityGet
  alias OpenApiSpex.Schema

  require Ket.Actor

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentIdentityUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        require_verified_identity: %Schema{type: :boolean}
      },
      required: [:env_id, :require_verified_identity],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "environments.identity_update",
    summary: "Turn verified identity on or off for an environment",
    description: """
    Sets `require_verified_identity` (default on). On: over a public key, per-user state (server flags, overrides,
    offers, verified-only KV and computed values) needs a valid Ket user token for that user. Off: the legacy trust
    model where any public-key caller may claim any user id. Events are always marked `identity_verified`.
    """,
    permission: "projects:admin",
    scope: :environment,
    input: Input,
    output: IdentityGet.Output,
    http: {:patch, "/api/v1/environments/:env_id/identity"},
    risk: :write,
    toolset: :projects,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", require_verified_identity: true},
        output: %{
          id: "env_01h455vb4pex5vsknk084sn02q",
          require_verified_identity: true,
          secrets: [%{kid: "k2", created_at: "2026-03-01T10:00:00.000Z"}]
        },
        note: "require verified identity"
      }
    ]

  @impl true
  # turning it off lets any pk caller claim any user (07 §4.7): a model needs a human approval in every env
  def run(actor, %{require_verified_identity: false}, _opts) when Ket.Actor.is_model(actor),
    do:
      {:error,
       Ket.Error.new(
         :confirmation_required,
         "turning verified identity off needs a human approval"
       )}

  def run(_actor, input, opts) do
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = env.settings["require_verified_identity"] != false

    with {:ok, env} <-
           Ket.Tenancy.set_require_verified_identity(env, input.require_verified_identity) do
      {:ok, IdentityGet.describe(env),
       %{"require_verified_identity" => [old, input.require_verified_identity]}}
    end
  end
end
