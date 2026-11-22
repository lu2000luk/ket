defmodule Ket.Repo.Migrations.CreateAiRoutingRules do
  use Ecto.Migration

  # 04 §7.2, §17.1: env-level routing rules, evaluated in `position` order (first match wins)
  def change do
    create table(:ai_routing_rules) do
      add :env_id, references(:environments), null: false
      add :position, :integer, null: false
      add :name, :text, null: false
      add :when_expr, :text, null: false
      add :action, :map, null: false, default: %{}
      add :enabled, :boolean, null: false, default: true
      timestamps()
    end

    create index(:ai_routing_rules, [:env_id, :position])
  end
end
