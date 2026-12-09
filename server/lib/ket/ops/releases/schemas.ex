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
      source: %Schema{
        type: :string,
        description:
          "how it was created: sdk (crash, session or releases.create) or forge (a release source)"
      },
      external_url: %Schema{
        type: :string,
        nullable: true,
        description: "the forge release or tag page"
      },
      commit_sha: %Schema{type: :string, nullable: true},
      notes: %Schema{
        type: :string,
        nullable: true,
        description: "the forge release notes (≤ 64 KiB)"
      },
      released_at: %Schema{type: :string, format: :"date-time", nullable: true},
      prerelease: %Schema{type: :boolean},
      commits_truncated: %Schema{
        type: :boolean,
        description: "releases.commits stops at 1000 commits"
      },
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
      source: r.source,
      external_url: r.external_url,
      commit_sha: r.commit_sha,
      notes: r.notes,
      released_at: r.released_at,
      prerelease: r.prerelease == true,
      commits_truncated: r.commits_truncated == true,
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
      source: "forge",
      external_url: "https://github.com/acme/web/releases/tag/v1.4.3",
      commit_sha: "6dcb09b5b57875f334f61aebed695e2e4193db5e",
      notes: "Fixes the checkout total.",
      released_at: "2026-11-20T09:55:00.000Z",
      prerelease: false,
      commits_truncated: false,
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
