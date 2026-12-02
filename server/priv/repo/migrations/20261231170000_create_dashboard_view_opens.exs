defmodule Ket.Repo.Migrations.CreateDashboardViewOpens do
  use Ecto.Migration
  import Ket.Migration

  # 15 §5.8 (#284): when a view was last opened in an environment (`dashboards.run`), so the warm-up job refreshes
  # the shared views of envs where one was opened in the last 7 days. One row per env and view key.
  def change do
    create table(:dashboard_view_opens, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      add :view_key, :text, null: false, primary_key: true
      id(:project_id, null: false)
      add :opened_at, :utc_datetime_usec, null: false
    end

    create index(:dashboard_view_opens, [:opened_at])
  end
end
