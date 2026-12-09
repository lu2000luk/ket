defmodule Ket.Forges.Source do
  @moduledoc """
  A project's forge source (`forge_sources`, `fsr_`, 14 §5–§6): `type` `release` (releases or tags into Ket
  releases, deploy markers, release commits) or `artifact` (release assets, CI artifacts and Downloads into debug
  artifacts), on forge integration `integration_id` and `repository` (`owner/name`, a GitLab path, Bitbucket
  `workspace/slug`, Data Center `PROJECT/slug`). One of each type per project. `cursor` holds the poll state
  (release list ETag, last CI run, fetched file keys, the day's bytes); `stats` the last run's counts and warnings.
  """
  use Ket.ID.Schema, prefix: "fsr"

  @type t :: %__MODULE__{}

  schema "forge_sources" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :type, Ecto.Enum, values: [:release, :artifact]
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :repository, :string
    field :config, Ket.Types.JSON, default: %{}
    field :cursor, Ket.Types.JSON, default: %{}
    field :enabled, :boolean, default: true
    field :status, Ecto.Enum, values: [:new, :ok, :error], default: :new
    field :last_error, :string
    field :stats, Ket.Types.JSON, default: %{}
    field :last_sync_at, :utc_datetime_usec
    field :next_sync_at, :utc_datetime_usec
    field :created_by, :string
    timestamps()
  end
end
