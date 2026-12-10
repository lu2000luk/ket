defmodule Ket.Repo.Migrations.SsoAndTwoFactor do
  use Ecto.Migration
  import Ket.Migration

  # 08 §2.8, §9.3 (#126): TOTP 2FA with recovery codes, OIDC SSO connections and verified domains.
  # `members.totp_secret` (since #3) now holds the Ket.Vault envelope of the TOTP key (AAD "ket-totp:<member id>");
  # `totp_last_step` is the last accepted 30 s step (replay protection). `member_sessions.auth_method` is how the
  # session signed in (`password` or `sso`), so enforced SSO also ends password sessions.
  def change do
    alter table(:members) do
      add :totp_last_step, :bigint
      add :totp_enabled_at, :utc_datetime_usec
    end

    alter table(:member_sessions) do
      add :auth_method, :text
    end

    create table(:member_recovery_codes, primary_key: false) do
      id(:member_id, null: false, primary_key: true)
      add :code_hash, :text, null: false, primary_key: true
      add :used_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:sso_connections) do
      id(:org_id, null: false)
      add :name, :text, null: false
      enum(:protocol, ~w(oidc saml), null: false)
      add :config, :map, null: false
      add :secret_enc, :binary
      add :secret_kid, :text
      add :jit_enabled, :boolean, null: false, default: true
      add :default_role, :text, null: false, default: "member"
      add :enforced, :boolean, null: false, default: false
      add :enabled, :boolean, null: false, default: true
      add :last_login_at, :utc_datetime_usec
      timestamps()
    end

    create index(:sso_connections, [:org_id])

    create table(:verified_domains) do
      id(:org_id, null: false)
      add :domain, :text, null: false
      add :token, :text, null: false
      add :verified_at, :utc_datetime_usec
      add :checked_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:verified_domains, [:domain])
    create index(:verified_domains, [:org_id])
  end
end
