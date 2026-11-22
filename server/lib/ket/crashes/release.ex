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
    timestamps()
  end
end
