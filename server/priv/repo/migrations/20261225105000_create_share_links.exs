defmodule Ket.Repo.Migrations.CreateShareLinks do
  use Ecto.Migration

  # 08 §2.14 (OD-15): public read-only links and iframe embeds of a dashboard or insight (`shl_`). The token is
  # stored as its SHA-256 only; `embed_secret_enc` is the Ket.Vault envelope of a signed embed's HMAC key.
  # `org_id`/`project_id` are denormalized from the environment for the org-wide list.
  def change do
    create table(:share_links) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :target_type, :text, null: false
      add :target_id, :text, null: false
      add :mode, :text, null: false
      add :token_hash, :binary, null: false
      add :token_hint, :text, null: false
      add :embed_secret_enc, :binary
      add :allowed_origins, :map, null: false, default: fragment("'[]'")
      add :locked_filters, :map, null: false, default: fragment("'[]'")
      add :max_range_days, :integer, null: false, default: 90
      add :label, :text
      add :expires_at, :utc_datetime_usec, null: false
      add :revoked_at, :utc_datetime_usec
      add :created_by, :text, null: false
      add :last_viewed_at, :utc_datetime_usec
      timestamps(updated_at: false)
    end

    create unique_index(:share_links, [:token_hash])
    create index(:share_links, [:org_id])
    create index(:share_links, [:target_id])
  end
end
