defmodule Ket.Repo.Migrations.AddDashboardViews do
  use Ecto.Migration

  # 15 §5.1 (as built, Milestone F, owner item 3o): a view is a `dashboards` row with a `view_key` (`overview`, ...);
  # `owner_id` set = a member's personal variant, NULL = the project's shared layout; `base_version` the Ket default
  # layout version it was copied from. One live row per project, view and owner.
  def change do
    alter table(:dashboards) do
      add :view_key, :text
      add :owner_id, :text
      add :base_version, :integer
    end

    execute(
      """
      CREATE UNIQUE INDEX dashboards_view_key ON dashboards (project_id, view_key, coalesce(owner_id, ''))
      WHERE view_key IS NOT NULL AND deleted_at IS NULL
      """,
      "DROP INDEX dashboards_view_key"
    )
  end
end
