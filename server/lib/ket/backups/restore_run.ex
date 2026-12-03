defmodule Ket.Backups.RestoreRun do
  @moduledoc """
  A row of `restore_runs` (`rst_`, 13 §7.1, §8): what was restored (`source`: a catalog row, a destination URL or an
  upload), into which scope, in which mode (`dry_run`, `empty`, `replace`), its status and the report (per-table
  counts backup vs target, schema steps, warnings, verification).
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "rst", autogenerate: false}
  @type t :: %__MODULE__{}

  schema "restore_runs" do
    field :backup_id, Ket.ID.Type, prefix: "bkp"
    field :org_id, Ket.ID.Type, prefix: "org"
    field :source, Ket.Types.JSON
    field :target_scope, Ket.Types.JSON
    field :mode, :string
    field :status, :string
    field :stats, Ket.Types.JSON, default: %{}
    field :report, Ket.Types.JSON
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :error, :string
    field :created_by, :string
  end
end
