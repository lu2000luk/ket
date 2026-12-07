defmodule Ket.Repo.Migrations.CreateUiPreviewLinks do
  use Ecto.Migration

  # 19 §4.3, §13.6 (R-38, roadmap #375): preview links of UI Kit versions (`uip_`), one env, version and variant,
  # until they expire (24 h at most); the SDK shows the version in place when a page opens with ?ket_ui_preview=.
  def change do
    create table(:ui_preview_links) do
      add :env_id, references(:environments, on_delete: :delete_all), null: false
      add :version_id, references(:ui_versions, on_delete: :delete_all), null: false
      add :variant, :text
      add :created_by, :text, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create index(:ui_preview_links, [:env_id, :expires_at])
  end
end
