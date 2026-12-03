defmodule Ket.Backups.Plan do
  @moduledoc """
  A backup plan (`bpl_`, 13 §7.1): scope, destination (`{kind: integration, integration_id}`, `{kind: download}`
  or `{kind: local, path}`), contents, compression, encryption (a passphrase of a scheduled plan is kept wrapped by
  the vault in `passphrase_enc`), cron schedule in `timezone`, GFS retention, verification and the TTL of a
  downloadable file. All scope ids nil = instance scope.
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "bpl", autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "backup_plans" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :scope, :string
    field :name, :string
    field :destination, Ket.Types.JSON
    field :include, Ket.Types.JSON, default: %{}
    field :compression, Ket.Types.JSON, default: %{"algo" => "zstd", "level" => 3}
    field :encryption, :string, default: "keyring"
    field :passphrase_enc, :binary, redact: true
    field :schedule, :string
    field :timezone, :string, default: "UTC"
    field :retention, Ket.Types.JSON
    field :verify, Ket.Types.JSON
    field :download_ttl_h, :integer, default: 24
    field :enabled, :boolean, default: true
    field :next_run_at, :utc_datetime_usec
    field :next_verify_at, :utc_datetime_usec
    field :created_by, :string
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end
end
