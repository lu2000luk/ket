defmodule Ket.Repo.Migrations.BroadcastsAndUnsubscribes do
  use Ecto.Migration
  import Ket.Migration

  # 05 §11.2, §11.8, §12.3 (roadmap #118). Broadcast journeys keep their schedule on the journey: `next_run_at`
  # (the per-minute tick starts a run when it is due), `run_seq` (runs started; enrollment ids derive from it),
  # `cancelled_run` (runs up to this one are cancelled: their pending plan and chunk jobs do nothing) and
  # `last_run` (the latest run's state, counts and times). `user_unsubscribes` records a user's "unsubscribe from
  # all" (preference center, one-click unsubscribe, subscriptions.set_user): every marketing send is suppressed
  # until the user opts in to a topic again.
  def change do
    alter table(:journeys) do
      add :next_run_at, :utc_datetime_usec
      add :run_seq, :integer, null: false, default: 0
      add :cancelled_run, :integer, null: false, default: 0
      add :last_run, :map
    end

    create index(:journeys, [:kind, :status, :next_run_at])

    create table(:user_unsubscribes, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      id(:user_id, null: false, primary_key: true)
      add :source, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
