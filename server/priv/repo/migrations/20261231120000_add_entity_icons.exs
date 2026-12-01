defmodule Ket.Repo.Migrations.AddEntityIcons do
  use Ecto.Migration

  # 02 §15 (as built, Milestone F, owner item 3n): the optional icon of dashboards, insights, flags, experiments and
  # event definitions, `{type: emoji|icon|image, value, color?}` (`Ket.Types.Icon`).
  def change do
    for t <- [:dashboards, :insights, :flags, :experiments, :event_definitions] do
      alter table(t) do
        add :icon, :map
      end
    end
  end
end
