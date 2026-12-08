defmodule Ket.Repo.Migrations.CreateBroadcastRuns do
  use Ecto.Migration
  import Ket.Migration

  # 22 §3, §5, §7, §23.2 (R-41, roadmap #418): one `broadcast_runs` row (`bcr_`) per occurrence of a broadcast whose
  # graph is the `send_broadcast` shortcut. Its recipients are a snapshot on the analytics backend
  # (`broadcast_recipients`); the row keeps the status, the block it sends (`config`: the compiled block with the
  # reused winner applied), counts per phase and variant, the send cursors per phase (`progress`), the winner and the
  # decision. `message_deliveries` gains `run_id` and `variant`, so a run's outcomes per variant are one query.
  def change do
    create table(:broadcast_runs) do
      add :env_id, references(:environments), null: false
      id(:journey_id, null: false)
      add :run, :integer, null: false
      add :version, :integer, null: false

      enum(
        :status,
        [
          :planning,
          :scheduled,
          :sending,
          :deciding,
          :waiting_for_winner,
          :paused,
          :completed,
          :cancelled,
          :failed,
          :empty
        ],
        null: false
      )

      add :paused_from, :text
      add :at, :utc_datetime_usec, null: false
      add :config, :map, null: false
      add :counts, :map, null: false, default: fragment("'{}'")
      add :progress, :map, null: false, default: fragment("'{}'")
      add :winner, :text
      add :winner_reason, :text
      add :decision, :map
      add :error, :text
      add :planned_at, :utc_datetime_usec
      add :test_sent_at, :utc_datetime_usec
      add :decide_at, :utc_datetime_usec
      add :completed_at, :utc_datetime_usec
      add :cancelled_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:broadcast_runs, [:journey_id, :run])
    create index(:broadcast_runs, [:env_id, :status])

    alter table(:message_deliveries) do
      id(:run_id)
      add :variant, :text
    end

    create index(:message_deliveries, [:run_id])
  end
end
