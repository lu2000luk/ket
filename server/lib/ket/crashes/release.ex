defmodule Ket.Crashes.Release do
  @moduledoc """
  A release (`releases`, `rel_`, 06 §2.7.3): project-level, created implicitly on its first crash or session or by
  `releases.create`. `semver_sort` is the zero-padded sortable form of a semver version (nil otherwise).
  """
  use Ket.ID.Schema, prefix: "rel"

  @type t :: %__MODULE__{}

  schema "releases" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :version, :string
    field :semver_sort, :string
    field :first_seen_at, :utc_datetime_usec
    field :source, :string, default: "sdk"
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :external_url, :string
    field :commit_sha, :string
    field :notes, :string
    field :released_at, :utc_datetime_usec
    field :prerelease, :boolean, default: false
    field :commits_truncated, :boolean, default: false
    timestamps()
  end
end
