defmodule Ket.Repo.Migrations.CreateFindingsDigests do
  use Ecto.Migration
  import Ket.Migration

  # #115 (07 §8.2, §8.3): anomaly findings (`fnd_`) and weekly digests (`dig_`). `series` is `family:metric key`, the
  # part of the dedup key a re-fire within 24 h matches on (the dedup key adds the first window's start).
  def change do
    create table(:findings) do
      add :env_id, references(:environments, on_delete: :delete_all), null: false

      enum(:family, ~w(event_volume dau crash new_issues ai_cost ai_errors script_errors srm),
        null: false
      )

      add :metric, :map, null: false
      add :series, :text, null: false
      add :window_start, :utc_datetime_usec, null: false
      add :window_end, :utc_datetime_usec, null: false
      add :observed, :float, null: false
      add :baseline, :float, null: false
      add :score, :float, null: false
      enum(:severity, ~w(info warning critical), null: false)
      add :facts, :map, null: false, default: fragment("'{}'")
      add :summary, :text
      enum(:status, ~w(open acknowledged dismissed resolved), null: false, default: "open")
      add :dedup_key, :text, null: false
      add :notified_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:findings, [:env_id, :dedup_key])
    create index(:findings, [:env_id, :id])
    create index(:findings, [:env_id, :series, :updated_at])

    create table(:digests) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :period_start, :utc_datetime_usec, null: false
      add :period_end, :utc_datetime_usec, null: false
      add :facts, :map, null: false, default: fragment("'{}'")
      add :narrative, :text, null: false
      add :validator, :map, null: false, default: fragment("'{}'")
      add :delivered, :map, null: false, default: fragment("'{}'")
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:digests, [:project_id, :period_start])
    create index(:digests, [:project_id, :id])
  end
end
