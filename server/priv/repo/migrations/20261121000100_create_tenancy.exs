defmodule Ket.Repo.Migrations.CreateTenancy do
  use Ecto.Migration
  import Ket.Migration

  def change do
    create table(:orgs) do
      add :slug, :text, null: false
      add :name, :text, null: false
      add :settings, :map, null: false, default: %{}
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:orgs, [:slug], where: "deleted_at IS NULL")

    create table(:projects) do
      add :org_id, references(:orgs), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      add :timezone, :text, null: false, default: "UTC"
      add :settings, :map, null: false, default: %{}
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:projects, [:org_id, :slug], where: "deleted_at IS NULL")

    create table(:environments) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      enum(:kind, [:production, :staging, :development, :custom], null: false)
      # bumped in every config-mutating transaction (01 §5.5)
      add :config_version, :bigint, null: false, default: 0
      add :retention_days, :integer, null: false, default: 365
      add :identity_link_env_id, references(:environments)
      # [%{kid, secret}], 01 §4.7; plaintext until Ket.Vault exists (01 §13)
      add :identity_secrets, :map, null: false, default: fragment("'[]'")
      add :settings, :map, null: false, default: %{}
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:environments, [:project_id, :slug], where: "deleted_at IS NULL")

    create table(:clients) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :platform, :text, null: false
      timestamps()
    end

    create unique_index(:clients, [:project_id, :slug])

    create table(:members) do
      add :email, :text, null: false
      add :name, :text
      add :password_hash, :text
      add :totp_secret, :binary
      timestamps()
      add :disabled_at, :utc_datetime_usec
    end

    create unique_index(:members, [:email])

    create table(:memberships, primary_key: false) do
      add :org_id, references(:orgs), null: false, primary_key: true
      add :member_id, references(:members), null: false, primary_key: true
      enum(:role, [:owner, :admin, :member, :viewer], null: false)
      timestamps(updated_at: false)
    end

    create table(:project_grants, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :member_id, references(:members), null: false, primary_key: true
      enum(:role, [:project_admin, :developer, :analyst, :viewer], null: false)
      timestamps(updated_at: false)
    end

    create table(:api_keys) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments)
      add :client_id, references(:clients)
      add :member_id, references(:members)
      enum(:kind, [:pk, :sk, :vk, :pat, :sat, :mcp, :mcr, :agt], null: false)
      add :name, :text, null: false
      add :display_prefix, :text, null: false
      add :token_hash, :binary, null: false
      add :scopes, :map, null: false, default: fragment("'[\"all\"]'")
      add :expires_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      id(:created_by)
      timestamps(updated_at: false)
    end

    create unique_index(:api_keys, [:token_hash])

    create table(:audit_entries) do
      id(:org_id, null: false)
      id(:project_id)
      id(:env_id)
      add :actor_kind, :text, null: false
      add :actor_id, :text, null: false
      add :on_behalf_of, :text
      add :op, :text, null: false
      add :resource_type, :text, null: false
      add :resource_id, :text
      add :changes, :map, null: false, default: %{}
      add :request_id, :text
      add :ip, :text
      add :user_agent, :text
      timestamps(updated_at: false)
    end

    create index(:audit_entries, [:org_id, :id])
  end
end
