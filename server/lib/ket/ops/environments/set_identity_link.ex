defmodule Ket.Ops.Environments.SetIdentityLink do
  @moduledoc "Op `environments.set_identity_link` (02 §8.6, 01 §4.1, OD-31)."

  alias Ket.Ops.Environments.Create.Output, as: EnvOutput

  alias Ket.Error
  alias Ket.Users.Links
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentSetIdentityLinkInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "The environment that reads (`env_...`)"},
        link_env_id: %Schema{
          type: :string,
          nullable: true,
          description: "The environment whose users it reads (`env_...`); null removes the link"
        }
      },
      required: [:env_id, :link_env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "environments.set_identity_link",
    summary: "Link an environment read-only to another environment's users",
    description: """
    Opt-in, read-only identity link: the environment (for example staging) can then read the end users of another
    environment of the same project (for example production): profiles, properties and User Store keys, for scripts,
    flags and the dashboard. Every write stays in the environment itself. The target must not be linked itself and
    links cannot be chained. Pass null to remove the link. Needs project admin.
    """,
    permission: "projects:admin",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Environments.Create.Output,
    http: {:put, "/api/v1/environments/:env_id/identity_link"},
    risk: :write,
    # exposes the linked (production) env's end users: an agent always asks first (07 §4.7)
    confirm: :always,
    idempotent: true,
    toolset: :projects,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          link_env_id: "env_01h455vb4pex5vsknk084sn02r"
        },
        output: %{
          id: "env_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "staging",
          name: "Staging",
          kind: "staging",
          config_version: 0,
          retention_days: 365,
          identity_link_env_id: "env_01h455vb4pex5vsknk084sn02r",
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "staging reads production users"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    %{env: env} = target = opts[:target]
    link = input.link_env_id

    # 02 §8.6: admin on both environments (an env-restricted actor must reach the target too)
    if link && !Ket.Authz.can?(actor, "projects:admin", %{target | env_id: link}) do
      {:error,
       Error.new(:forbidden, "missing permission projects:admin on the linked environment")}
    else
      with {:ok, updated} <- Links.set(env, link),
           do:
             {:ok, EnvOutput.render(updated),
              %{identity_link_env_id: [env.identity_link_env_id, link]}}
    end
  end
end
