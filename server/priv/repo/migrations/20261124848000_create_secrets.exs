defmodule Ket.Repo.Migrations.CreateSecrets do
  use Ecto.Migration

  # 03 §11. A project secret has one value per environment; every rotation adds a version (the previous one stays
  # readable for 24 h, `revoked_at` in the future). `org_id` is set for org secrets (project_id NULL, env_id NULL),
  # which arrive with org-level AI providers (#73). The value is a Ket.Vault envelope; `fingerprint` (8 hex of
  # sha256) tells a changed value from an unchanged one without revealing it.
  def change do
    create table(:secrets) do
      add :org_id, references(:orgs)
      add :project_id, references(:projects)
      add :name, :text, null: false
      add :description, :text
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:secrets, [:project_id, :name], where: "deleted_at IS NULL")

    create table(:secret_values, primary_key: false) do
      add :secret_id, references(:secrets), null: false
      add :env_id, references(:environments)
      add :version, :integer, null: false
      add :ciphertext, :binary, null: false
      add :kid, :text, null: false
      add :fingerprint, :text, null: false
      add :created_by, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :revoked_at, :utc_datetime_usec
    end

    create unique_index(:secret_values, [:secret_id, :env_id, :version])
  end
end
