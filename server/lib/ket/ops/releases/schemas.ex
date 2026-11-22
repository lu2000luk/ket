defmodule Ket.Ops.Releases.ReleaseView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Releases.DeployView
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CrashRelease",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`rel_` id"},
      project_id: %Schema{type: :string},
      version: %Schema{type: :string},
      semver: %Schema{type: :boolean, description: "the version parses as semver (ordering)"},
      first_seen_at: %Schema{type: :string, format: :"date-time"},
      deploys: %Schema{type: :array, items: DeployView}
    }
  })

  @doc false
  def view(r, deploys \\ []),
    do: %{
      id: r.id,
      project_id: r.project_id,
      version: r.version,
      semver: r.semver_sort != nil,
      first_seen_at: r.first_seen_at,
      deploys: Enum.map(deploys, &DeployView.view(&1, r.version))
    }

  @doc false
  def example,
    do: %{
      id: "rel_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      version: "web@1.4.3",
      semver: true,
      first_seen_at: "2026-11-20T10:00:00.000Z",
      deploys: [DeployView.example()]
    }
end

defmodule Ket.Ops.Releases.DeployView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CrashReleaseDeploy",
    type: :object,
    properties: %{
      id: %Schema{type: :string},
      release_id: %Schema{type: :string},
      version: %Schema{type: :string, nullable: true},
      env_id: %Schema{type: :string},
      deployed_at: %Schema{type: :string, format: :"date-time"},
      url: %Schema{type: :string, nullable: true}
    }
  })

  @doc false
  def view(d, version),
    do: %{
      id: d.id,
      release_id: d.release_id,
      version: version,
      env_id: d.env_id,
      deployed_at: d.deployed_at,
      url: d.url
    }

  @doc false
  def example,
    do: %{
      id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
      release_id: "rel_01h455vb4pex5vsknk084sn02q",
      version: "web@1.4.3",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      deployed_at: "2026-11-21T08:00:00.000Z",
      url: "https://app.example.com"
    }
end
