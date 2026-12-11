defmodule Ket.Repo.Migrations.CreateDocsBundles do
  use Ecto.Migration
  import Ket.Migration

  # 30 §14.3, §18 (#611): docs bundles downloaded into the instance (a download cache, never backed up).
  def change do
    create table(:docs_bundles) do
      add :version, :text, null: false
      add :commit, :text, null: false
      add :built_at, :utc_datetime_usec
      add :sha256, :text, null: false
      add :bytes, :bigint, null: false
      add :file_count, :integer, null: false, default: 0
      add :source_url, :text, null: false
      enum(:status, ~w(downloading ready active failed missing), null: false)
      add :error, :text
      add :fetched_at, :utc_datetime_usec
      add :activated_at, :utc_datetime_usec
      add :activated_by, :text
      timestamps()
    end

    create index(:docs_bundles, [:status])
  end
end
