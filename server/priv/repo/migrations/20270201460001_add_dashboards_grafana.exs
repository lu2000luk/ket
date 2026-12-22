defmodule Ket.Repo.Migrations.AddDashboardsGrafana do
  use Ecto.Migration

  # 26 §19 (#560): the parts of an imported Grafana dashboard Ket has no field for, and the panels its tiles came from.
  def change do
    alter table(:dashboards) do
      add :grafana, :map
    end
  end
end
