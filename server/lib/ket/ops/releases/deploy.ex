defmodule Ket.Ops.Releases.Deploy do
  @moduledoc "Op `releases.deploy` (06 §2.7.3): record a deploy marker."

  alias Ket.Crashes.Releases
  alias Ket.Ops.Releases.{DeployView, ReleaseView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesDeployInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        version: %Schema{type: :string, minLength: 1, maxLength: 200},
        deployed_at: %Schema{type: :string, format: :"date-time", description: "default now"},
        url: %Schema{type: :string, maxLength: 2000, description: "where it was deployed"}
      },
      required: [:env_id, :version],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "releases.deploy",
    summary: "Record a deploy of a release",
    description: """
    Records that a release (created if new) was deployed to this environment at deployed_at (default now), with an
    optional URL. Deploy markers show on crash and release-health charts. The CLI calls it from CI (ket releases
    deploy --env production).
    """,
    permission: "releases:write",
    scope: :environment,
    input: Input,
    output: DeployView,
    http: {:post, "/api/v1/environments/:env_id/deploys"},
    risk: :write,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          version: "web@1.4.3",
          url: "https://app.example.com"
        },
        output: DeployView.example(),
        note: "a production deploy"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    attrs = Map.take(Ket.Op.params(input), [:deployed_at, :url])
    new? = Releases.first_seen(target.project_id, [input.version]) == %{}

    with {:ok, {d, r}} <- Releases.deploy(target.project_id, target.env_id, input.version, attrs) do
      view = DeployView.view(d, r.version)
      # 22 §19: deploys (and the release a deploy creates) are automatic annotations
      :ok = Ket.Webhooks.enqueue("release.deployed", target.env_id, actor, view)

      if new?,
        do:
          :ok =
            Ket.Webhooks.enqueue_org(
              "release.created",
              target.org_id,
              actor,
              ReleaseView.view(r)
            )

      {:ok, view, %{version: [nil, r.version]}}
    end
  end
end
