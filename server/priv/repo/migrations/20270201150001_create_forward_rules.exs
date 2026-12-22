defmodule Ket.Repo.Migrations.CreateForwardRules do
  use Ecto.Migration

  # 21 §5.2 (#402): collector forwarding. `forward_rules` (`fwr_`) are ordered per environment and destination (an
  # `int_` install with `telemetry_sink`); `signals`, `pii`, `attributes` and `batch` are JSON. `forward_rule_counts`
  # holds the items per rule, 5-minute bucket and outcome (`sent`, `sampled_out`, `dropped.<reason>`), 7 days.
  # `integrations.degraded_until` keeps an install `degraded` after a forwarder dropped data for it, whatever the
  # health check answers.
  def change do
    create table(:forward_rules) do
      add :env_id, references(:environments), null: false
      add :destination_id, references(:integrations), null: false
      add :position, :integer, null: false
      add :name, :text, null: false
      add :enabled, :boolean, null: false, default: true
      add :signals, :map, null: false, default: fragment("'[]'")
      add :filter, :text
      add :sample_pct, :float, null: false, default: 100.0
      add :keep_errors, :boolean, null: false, default: true
      add :include_pulled, :boolean, null: false, default: false
      add :pii, :map, null: false, default: fragment("'{}'")
      add :attributes, :map, null: false, default: fragment("'[]'")
      add :batch, :map, null: false, default: fragment("'{}'")
      add :last_error, :text
      add :last_error_at, :utc_datetime_usec
      add :created_by, :text
      timestamps()
    end

    create index(:forward_rules, [:env_id, :destination_id, :position])
    create index(:forward_rules, [:destination_id])

    create table(:forward_rule_counts, primary_key: false) do
      add :rule_id, references(:forward_rules, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :bucket, :utc_datetime_usec, null: false, primary_key: true
      add :outcome, :text, null: false, primary_key: true
      add :n, :bigint, null: false, default: 0
    end

    alter table(:integrations) do
      add :degraded_until, :utc_datetime_usec
      add :degraded_reason, :text
    end
  end
end
