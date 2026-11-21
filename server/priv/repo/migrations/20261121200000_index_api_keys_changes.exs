defmodule Ket.Repo.Migrations.IndexApiKeysChanges do
  use Ecto.Migration

  # Ket.Keys.Cache anti-entropy reads max(inserted_at), max(revoked_at) every 10 s (01 §5.5): index lookups, not scans
  def change do
    create index(:api_keys, [:inserted_at])
    create index(:api_keys, [:revoked_at])
  end
end
