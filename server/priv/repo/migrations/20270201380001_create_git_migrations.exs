defmodule Ket.Repo.Migrations.CreateGitMigrations do
  use Ecto.Migration
  import Ket.Migration

  # 14 §7.6 (R-32, #270) `Ket.GitSource.Migration`: a project moving between Ket's repository and a forge.
  # `git_repos.frozen_until` is the freeze: every write that is not the migration's waits until then, so a run that
  # died with its node never blocks the project for longer than one step may take.
  def change do
    alter table(:git_repos) do
      add :frozen_until, :utc_datetime_usec
    end

    create table(:git_migrations) do
      add :project_id, references(:projects), null: false
      enum(:direction, ~w(to_forge to_ket), null: false)
      enum(:status, ~w(queued running done failed), null: false, default: "queued")
      add :repository, :text, null: false
      add :params, :map, null: false, default: fragment("'{}'")
      add :steps, :map, null: false, default: fragment("'[]'")
      add :refs_done, :integer, null: false, default: 0
      add :refs_total, :integer, null: false, default: 0
      add :error, :text
      add :lease_until, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :created_by, :text, null: false
      timestamps()
    end

    create index(:git_migrations, [:project_id, :inserted_at])

    create unique_index(:git_migrations, [:project_id],
             where: "status IN ('queued', 'running')",
             name: :git_migrations_running_index
           )
  end
end
