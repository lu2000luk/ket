defmodule Ket.Repo.Migrations.CreateAnalyticsFreezes do
  use Ecto.Migration

  # 11 §10.5: the analytics write freeze (`Ket.Analytics.Freeze`); a row means frozen, so a node that starts later
  # is frozen too.
  def change do
    create table(:analytics_freezes, primary_key: false) do
      add :scope, :text, null: false, primary_key: true
      add :frozen_by, :text, null: false
      add :frozen_at_ms, :bigint, null: false
    end
  end
end
