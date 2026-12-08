defmodule Ket.Repo.Migrations.CreateUiKit do
  use Ecto.Migration

  # 19 §4.3 (R-38, roadmap #373): UI Kit items of the project repo (`ui/<kind>/<name>`, `templates/<key>/email.tsx`),
  # one version per distinct item tree (with its imported components and kit), what each env's deployed commit runs,
  # and the env bindings of slots to items. Preview links (`uip_`) arrive with #375.
  def change do
    create table(:ui_items) do
      add :project_id, references(:projects), null: false
      add :kind, :text, null: false
      add :path, :text, null: false
      add :title, :text
      timestamps()
    end

    create unique_index(:ui_items, [:project_id, :path])

    create table(:ui_versions) do
      add :item_id, references(:ui_items, on_delete: :delete_all), null: false
      add :tree_sha, :text, null: false
      add :commit_sha, :text, null: false
      add :status, :text, null: false
      add :runtime, :text
      add :output, :map, null: false
      add :diagnostics, :map, null: false, default: fragment("'[]'")
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:ui_versions, [:item_id, :tree_sha])

    create table(:ui_env_versions, primary_key: false) do
      add :env_id, references(:environments, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :item_id, references(:ui_items, on_delete: :delete_all), null: false, primary_key: true
      add :version_id, references(:ui_versions, on_delete: :delete_all), null: false
      add :commit_sha, :text, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:ui_bindings, primary_key: false) do
      add :env_id, references(:environments, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :slot, :text, null: false, primary_key: true
      add :item_id, references(:ui_items, on_delete: :delete_all), null: false
      add :variants, :map
      add :updated_by, :text
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:ui_bindings, [:item_id])
  end
end
