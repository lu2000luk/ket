defmodule Ket.Repo.Migrations.CreateFlagTargetSets do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.1: large individual-target lists (one row per id), the uploads that stage them (chunked, then swapped in
  # by set_id), and the code references `ket flags scan` uploads (§7.2).
  def change do
    create table(:flag_target_sets, primary_key: false) do
      id(:set_id, null: false, primary_key: true)
      id(:env_id, null: false)
      add :value, :text, null: false, primary_key: true
    end

    create table(:flag_target_uploads, primary_key: false) do
      id(:set_id, null: false, primary_key: true)
      add :env_id, references(:environments), null: false
      add :flag_id, references(:flags), null: false
      add :variant, :text, null: false
      add :count, :integer, null: false, default: 0
      add :committed_at, :utc_datetime_usec
      timestamps(updated_at: false)
    end

    create index(:flag_target_uploads, [:env_id, :flag_id])

    create table(:flag_code_refs, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :repo, :text, null: false, primary_key: true
      add :branch, :text, null: false, primary_key: true
      add :flag_key, :text, null: false, primary_key: true
      add :path, :text, null: false, primary_key: true
      add :line, :integer, null: false, primary_key: true
      add :commit_sha, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:flag_code_refs, [:project_id, :flag_key])
  end
end
