defmodule Ket.Repo.Migrations.CreateDashboards do
  use Ecto.Migration

  # 02 §10.9 "Tiles and views", §15 `dashboards.*`: saved dashboards (`dsh_`, project level). `tiles` is the ordered
  # tile list (`insight`, `text`, `stat`, `view`; width/height in grid units), `variables` the dashboard-level
  # variables every tile gets (date range, interval, filters, SQL params).
  def change do
    create table(:dashboards) do
      add :project_id, references(:projects), null: false
      add :name, :text, null: false
      add :description, :text
      add :tiles, :map, null: false, default: fragment("'[]'")
      add :variables, :map, null: false, default: fragment("'{}'")
      add :created_by, :text
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:dashboards, [:project_id])
  end
end
