defmodule Ket.Repo.Migrations.AddApiKeyGrants do
  use Ecto.Migration
  import Ket.Migration

  # R-19 fine-grained keys (01 §4.3, §4.5, §4.6): grants, IP allowlist, rotation chain, and the authenticating key
  # and surface on audit rows. `rotated_from` has no foreign key: SQLite cannot add one to an existing table.
  def change do
    alter table(:api_keys) do
      add :grants, :map
      add :ip_allow, :map, null: false, default: fragment("'[]'")
      id(:family_id)
      id(:rotated_from)
      add :description, :text
      add :last_used_ip, :text
      # keys.update / keys.rotate bump it so the cache's anti-entropy fingerprint sees them
      add :updated_at, :utc_datetime_usec
    end

    create index(:api_keys, [:updated_at])
    create index(:api_keys, [:org_id, :inserted_at])

    alter table(:audit_entries) do
      id(:key_id)
      add :via, :text
    end

    # the `sdk` surface (edge endpoints) is new: secret keys keep working there, as before
    execute(
      ~s(UPDATE api_keys SET surfaces = '["rest","mcp","git","sdk"]' WHERE kind = 'sk'),
      "SELECT 1"
    )
  end
end
