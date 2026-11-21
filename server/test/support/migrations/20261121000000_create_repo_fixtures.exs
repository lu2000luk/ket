defmodule Ket.Repo.Migrations.CreateRepoFixtures do
  # Test-only table exercising every 01 §5.3 rule; real tables live in priv/repo/migrations.
  use Ecto.Migration
  import Ket.Migration

  def change do
    create table(:repo_fixtures) do
      add :parent_id, references(:repo_fixtures)
      id(:ref_id)
      add :slug, :text, null: false
      enum(:kind, [:a, :b], null: false)
      add :active, :boolean, null: false, default: false
      add :settings, :map, null: false, default: %{}
      add :tags, :map
      add :cost_micros, :bigint
      timestamps()
    end

    create unique_index(:repo_fixtures, [:slug])
  end
end
