defmodule Ket.Repo.Migrations.CreateInstanceSettings do
  use Ecto.Migration

  # Ket.Config.Instance: instance-editable boot settings, the raw text an env var would hold (a set env var wins)
  def change do
    create table(:instance_settings, primary_key: false) do
      add :key, :text, primary_key: true
      add :value, :text, null: false
    end
  end
end
