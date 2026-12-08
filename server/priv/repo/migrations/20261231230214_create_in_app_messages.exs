defmodule Ket.Repo.Migrations.CreateInAppMessages do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.3, §11.6 (roadmap #214): in-app messages (`iam_`, env level). As built: `compiled` holds the KIR of the
  # spec's `audience` and trigger `where` (compiled once at save, so serving never parses KEX).
  def change do
    create table(:in_app_messages) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :key, :text, null: false

      enum(:kind, [:banner, :modal, :slide_in, :tooltip, :fullscreen, :survey, :custom],
        null: false
      )

      enum(:status, [:draft, :live, :paused, :archived], null: false)
      add :spec, :map, null: false
      add :compiled, :map, null: false
      add :starts_at, :utc_datetime_usec
      add :ends_at, :utc_datetime_usec
      add :version, :integer, null: false, default: 1
      timestamps()
    end

    create unique_index(:in_app_messages, [:env_id, :key])
    create index(:in_app_messages, [:env_id, :status])
  end
end
