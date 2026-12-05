defmodule Ket.Repo.Migrations.CreateJourneys do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.3, §11.1–§11.2 (R-28, roadmap #117): journeys (env level), their frozen versions, enrollments and, as
  # built, per-node counters. Enrollments add `app_user_id` (the distinct id of `$journey_step` events and User Store
  # actions), `event` (the trigger or last `wait_until` event, the templates' `event`), and the test-mode columns
  # `test`, `test_to` (the member's own address) and `trace` (per-node run records of `journeys.test_run`).
  # `journey_node_counts` holds entered/port/error counts per node, spread over 8 shards so a busy node is not one hot
  # row.
  def change do
    create table(:journeys) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :description, :text
      enum(:kind, [:triggered, :broadcast], null: false)
      enum(:status, [:draft, :live, :paused, :archived], null: false)
      add :live_version, :integer
      add :draft, :map, null: false
      add :draft_rev, :integer, null: false, default: 1
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:journeys, [:env_id, :key])

    create table(:journey_versions, primary_key: false) do
      add :journey_id, references(:journeys, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :version, :integer, null: false, primary_key: true
      add :graph, :map, null: false
      add :compiled, :map, null: false
      add :published_by, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:journey_enrollments) do
      add :env_id, references(:environments), null: false
      add :journey_id, references(:journeys, on_delete: :delete_all), null: false
      add :version, :integer, null: false
      id(:user_id, null: false)
      add :app_user_id, :text
      add :node, :text, null: false
      add :step_seq, :integer, null: false, default: 0

      enum(:state, [:active, :waiting, :completed, :exited, :failed], null: false)

      add :waiting_for, :text
      add :next_at, :utc_datetime_usec
      add :vars, :map, null: false, default: fragment("'{}'")
      add :event, :map
      add :goal_reached_at, :utc_datetime_usec
      add :test, :boolean, null: false, default: false
      add :test_to, :text
      add :trace, :map
      timestamps()
    end

    create index(:journey_enrollments, [:env_id, :user_id, :journey_id],
             name: :journey_enrollments_user
           )

    create index(:journey_enrollments, [:env_id, :waiting_for, :user_id],
             name: :journey_enrollments_wait
           )

    create index(:journey_enrollments, [:journey_id, :state, :node])

    create table(:journey_node_counts, primary_key: false) do
      add :journey_id, references(:journeys, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :version, :integer, null: false, primary_key: true
      add :node, :text, null: false, primary_key: true
      add :port, :text, null: false, primary_key: true
      add :status, :text, null: false, primary_key: true
      add :shard, :integer, null: false, primary_key: true
      add :count, :integer, null: false, default: 0
    end
  end
end
