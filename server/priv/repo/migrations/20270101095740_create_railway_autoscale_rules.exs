defmodule Ket.Repo.Migrations.CreateRailwayAutoscaleRules do
  use Ecto.Migration
  import Ket.Migration

  # 27 §16 idea 7 (#574): Ket-driven horizontal autoscaling rules, keyed by their railway install and a name.
  def change do
    create table(:railway_autoscale_rules, primary_key: false) do
      add :integration_id, references(:integrations, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :name, :text, null: false, primary_key: true
      add :service_id, :text
      add :enabled, :boolean, null: false, default: false
      enum(:kind, ~w(metric schedule), null: false)
      add :metric, :map
      add :scale_out_above, :float
      add :scale_in_below, :float
      add :for_s, :integer, null: false
      add :schedule, :map
      add :min, :integer, null: false
      add :max, :integer
      add :step, :integer, null: false
      add :cooldown_s, :integer, null: false
      add :regions, :map
      add :last_action_at, :utc_datetime_usec
      id(:last_change_id)
      add :last_evaluation, :map
      add :created_by, :text
      timestamps()
    end
  end
end
