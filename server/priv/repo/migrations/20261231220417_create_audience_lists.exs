defmodule Ket.Repo.Migrations.CreateAudienceLists do
  use Ecto.Migration
  import Ket.Migration

  # 22 §4.2, §23.2 (R-41, roadmap #417): broadcast audience lists (`aul_`, env level) from CSV/XLSX uploads or a
  # refreshed HTTPS CSV / Google Sheets URL. The members live on the analytics backend (`audience_list_members`, one
  # snapshot per import); `current_import` names the snapshot broadcasts read, `retired` the older imports deleted
  # after 7 days, `import` the latest import's state and counts (and its unmatched file while it is kept).
  def change do
    create table(:audience_lists) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      add :description, :text
      enum(:source, [:upload, :url], null: false)
      add :url, :text
      add :refresh_s, :integer
      add :next_refresh_at, :utc_datetime_usec
      add :id_column, :text
      enum(:id_kind, [:app_user_id, :email, :anonymous_id, :phone, :user_id], null: false)
      add :columns, :map, null: false, default: fragment("'[]'")
      add :parse, :map, null: false, default: fragment("'{}'")
      add :default_region, :text
      enum(:unmatched_policy, [:skip, :create_profiles], null: false)
      add :consent_basis, :text
      add :current_import, :text
      add :size, :integer, null: false, default: 0
      enum(:status, [:empty, :importing, :ready, :failed], null: false)
      add :import, :map
      add :retired, :map, null: false, default: fragment("'[]'")
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create index(:audience_lists, [:env_id, :name])
    create index(:audience_lists, [:source, :next_refresh_at])
  end
end
