defmodule Ket.Ops.Releases.Deploys do
  @moduledoc "Op `releases.deploys` (06 §2.7.3): an environment's deploy markers."

  alias Ket.Crashes.Releases
  alias Ket.Ops.Page
  alias Ket.Ops.Releases.DeployView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesDeploysInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesDeploysOutput",
      type: :object,
      properties: %{deploys: %Schema{type: :array, items: DeployView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "releases.deploys",
    summary: "List deploy markers",
    description: """
    Lists the environment's deploy markers newest first (release version, time, URL), for chart annotations and
    "what shipped when". Paged with limit/after.
    """,
    permission: "releases:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/deploys"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{deploys: [DeployView.example()], next: nil},
        note: "the latest deploy"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Releases.env_deploys(opts[:target].env_id, Ket.Op.params(input)) do
      versions = Releases.versions(Enum.uniq(Enum.map(rows, & &1.release_id)))
      {:ok, %{deploys: Enum.map(rows, &DeployView.view(&1, versions[&1.release_id])), next: next}}
    end
  end
end
