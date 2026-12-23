defmodule Ket.Repo.Migrations.CreateDsrTombstones do
  use Ecto.Migration

  # 21 §9.2 (#412): the erased subjects of an environment for the Ket instances that synced it (`peering.dsr_log`):
  # salted hashes of their distinct ids and when, kept `KET_PEERING_DSR_LOG_DAYS`. `origin` is the reference of the
  # request, `peer:<int_ id>` for an erasure that came from that peer (never sent back to it).
  def change do
    create table(:dsr_tombstones, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :subject_hash, :text, null: false, primary_key: true
      add :erased_ms, :bigint, null: false
      add :origin, :text
    end

    create index(:dsr_tombstones, [:env_id, :erased_ms, :subject_hash])
    create index(:dsr_tombstones, [:erased_ms])
  end
end
