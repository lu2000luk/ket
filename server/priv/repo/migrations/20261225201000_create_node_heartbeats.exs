defmodule Ket.Repo.Migrations.CreateNodeHeartbeats do
  use Ecto.Migration

  # Ket.Boot.Heartbeat: one row per running node, `ket migrate` refuses while one is fresh (11 §10.3)
  def change do
    create table(:ket_node_heartbeats, primary_key: false) do
      add :node, :text, primary_key: true
      add :seen_at, :bigint, null: false
    end
  end
end
