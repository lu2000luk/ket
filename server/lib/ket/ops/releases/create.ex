defmodule Ket.Ops.Releases.Create do
  @moduledoc "Op `releases.create` (06 §2.7.3): create a project release."

  alias Ket.Crashes.Releases
  alias Ket.Ops.Releases.ReleaseView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        version: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description: "e.g. web@1.4.2"
        }
      },
      required: [:project_id, :version],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "releases.create",
    summary: "Create a release",
    description: """
    Creates a release of the project (or returns the existing one with that version). Releases are also created
    implicitly by the first crash or session that names them. Versions like pkg@1.2.3 or 1.2.3-beta.1 are ordered
    by semver for regressions and lists; other versions by first-seen time. The CLI calls this from CI (ket
    releases new), then releases.deploy.
    """,
    permission: "releases:write",
    scope: :project,
    input: Input,
    output: ReleaseView,
    http: {:post, "/api/v1/projects/:project_id/releases"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", version: "web@1.4.3"},
        output: Map.put(ReleaseView.example(), :deploys, []),
        note: "a new release"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    new? = Releases.first_seen(t.project_id, [input.version]) == %{}

    with {:ok, r} <- Releases.create(t.project_id, input.version) do
      view = ReleaseView.view(r)
      # 22 §19: a new release is an automatic `release` annotation
      if new?, do: :ok = Ket.Webhooks.enqueue_org("release.created", t.org_id, actor, view)
      {:ok, view, %{version: [nil, r.version]}}
    end
  end
end
