defmodule Ket.Repo.Migrations.CreateBackupPlans do
  use Ecto.Migration
  import Ket.Migration

  # 13 §7.1 (#252): backup plans (`bpl_`): what, where, when, how long to keep, how to verify. `next_run_at` and
  # `next_verify_at` are the next cron fires of `schedule` and `verify.deep_cron` (the minute tick advances them).
  def change do
    create table(:backup_plans) do
      add :org_id, references(:orgs)
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      enum(:scope, ~w(instance org project env), null: false)
      add :name, :text, null: false
      add :destination, :map, null: false
      add :include, :map, null: false, default: fragment("'{}'")
      add :compression, :map, null: false, default: fragment(~s('{"algo":"zstd","level":3}'))

      enum(:encryption, ~w(none keyring passphrase keyring+passphrase),
        null: false,
        default: "keyring"
      )

      add :passphrase_enc, :binary
      add :schedule, :text
      add :timezone, :text, null: false, default: "UTC"

      add :retention, :map,
        null: false,
        default: fragment(~s('{"keep_last":3,"daily":7,"weekly":4,"monthly":6,"yearly":0}'))

      add :verify, :map,
        null: false,
        default: fragment(~s('{"after_upload":"header","deep_cron":"0 4 * * 0"}'))

      add :download_ttl_h, :integer, null: false, default: 24
      add :enabled, :boolean, null: false, default: true
      add :next_run_at, :utc_datetime_usec
      add :next_verify_at, :utc_datetime_usec
      add :created_by, :text, null: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:backup_plans, [:org_id])
    create index(:backup_plans, [:next_run_at])
    create index(:backups, [:plan_id, :started_at])
  end
end
