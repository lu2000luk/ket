defmodule Ket.Repo.Migrations.AddDashboardSidebar do
  use Ecto.Migration

  # 15 §5.1, §5.7 (#283): `sidebar` {"pinned", "position"} pins a shared dashboard in everyone's sidebar. Private
  # dashboards reuse `owner_id` (20261231130000) on rows without a `view_key`.
  def change do
    alter table(:dashboards) do
      add :sidebar, :map
    end
  end
end
