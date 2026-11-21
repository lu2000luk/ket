defmodule Ket.Repo.Migrations.CreateInsights do
  use Ecto.Migration
  import Ket.Migration

  # 02 §10.9, §15: saved insights (`ins_`, project level). `query` is the insight AST or a SQL insight; a SQL insight
  # with `view_name` is a saved SQL view KetQL queries can read by name (unique among the project's live insights).
  # `sql_query_history`: the SQL editor's per-caller history (text only, never results).
  def change do
    create table(:insights) do
      add :project_id, references(:projects), null: false
      add :name, :text, null: false
      add :description, :text
      add :query, :map, null: false
      add :view_name, :text
      add :created_by, :text
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:insights, [:project_id])

    create unique_index(:insights, [:project_id, :view_name],
             where: "view_name IS NOT NULL AND deleted_at IS NULL"
           )

    create table(:sql_query_history) do
      add :env_id, references(:environments), null: false
      add :actor_kind, :text, null: false
      add :actor_id, :text, null: false
      add :query, :text, null: false
      add :dialect, :text, null: false
      enum(:status, [:ok, :error], null: false)
      add :error_code, :text
      add :duration_ms, :bigint
      add :rows, :bigint
      timestamps(updated_at: false)
    end

    create index(:sql_query_history, [:env_id, :actor_id, :inserted_at])
  end
end
