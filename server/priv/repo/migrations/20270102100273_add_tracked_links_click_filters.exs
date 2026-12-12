defmodule Ket.Repo.Migrations.AddTrackedLinksClickFilters do
  use Ecto.Migration

  # 05 §14.2: false makes a link count every visit, skipping the env's click filters (`link_filters` setting).
  def change do
    alter table(:tracked_links) do
      add :click_filters, :boolean, null: false, default: true
    end
  end
end
