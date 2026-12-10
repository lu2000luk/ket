defmodule Ket.Repo.Migrations.AddDashboardLive do
  use Ecto.Migration

  # 26 §16.2 (#558): a live board is a dashboard with `live` on, its tick `live_step` (1..60 s) and the window it
  # shows `live_window_s` (5 min..6 h).
  def change do
    alter table(:dashboards) do
      add :live, :boolean, null: false, default: false
      add :live_step, :integer, null: false, default: 5
      add :live_window_s, :integer, null: false, default: 900
    end
  end
end
