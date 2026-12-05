defmodule Ket.Backups.Backup do
  @moduledoc """
  A row of the backup catalog `backups` (`bkp_`, 13 §7.1): a cache of what the destinations hold, with the parsed
  public header (never wrapped keys or passphrases).
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "bkp", autogenerate: false}
  @type t :: %__MODULE__{}

  schema "backups" do
    field :plan_id, Ket.ID.Type, prefix: "bpl"
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :scope, :string
    field :source, :string
    field :status, :string
    field :destination, Ket.Types.JSON
    field :location, :string
    field :processed_bytes, :integer
    field :raw_bytes, :integer
    field :processed_sha256, :binary
    field :raw_sha256, :binary
    field :header, Ket.Types.JSON
    field :consistency, :string
    field :cut_at, :utc_datetime_usec
    field :verified_at, :utc_datetime_usec
    field :verify_level, :string
    field :verify_status, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :error, :string
    field :created_by, :string
  end
end
