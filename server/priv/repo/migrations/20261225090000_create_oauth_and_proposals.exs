defmodule Ket.Repo.Migrations.CreateOAuthAndProposals do
  use Ecto.Migration
  import Ket.Migration

  # 07 §4.7, §4.10, §5.17 (#109): the OAuth 2.1 authorization server (clients, codes, grants) and the action
  # proposals behind MCP (and later agent) confirmations.
  def change do
    create table(:oauth_clients) do
      add :client_id, :text, null: false
      enum(:kind, [:cimd, :dcr, :preregistered], null: false)
      add :name, :text, null: false
      add :host, :text
      add :redirect_uris, :map, null: false
      add :application_type, :text, null: false, default: "native"
      add :token_endpoint_auth_method, :text, null: false, default: "none"
      add :secret_hash, :binary
      add :metadata, :map, null: false, default: fragment("'{}'")
      add :metadata_fetched_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec
      add :disabled_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:oauth_clients, [:client_id])

    create table(:oauth_codes, primary_key: false) do
      add :code_hash, :binary, primary_key: true
      add :client_id, references(:oauth_clients), null: false
      add :member_id, references(:members), null: false
      add :org_id, references(:orgs), null: false
      add :redirect_uri, :text, null: false
      add :code_challenge, :text, null: false
      add :scopes, :map, null: false
      add :restrictions, :map, null: false, default: fragment("'{}'")
      add :resource, :text, null: false
      # the grant family the code was exchanged for: a second use revokes it (RFC 6749 §4.1.2)
      id(:family_id)
      add :expires_at, :utc_datetime_usec, null: false
      add :used_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:oauth_codes, [:expires_at])

    create table(:oauth_grants) do
      add :client_id, references(:oauth_clients), null: false
      add :member_id, references(:members), null: false
      add :org_id, references(:orgs), null: false
      add :scopes, :map, null: false
      add :restrictions, :map, null: false, default: fragment("'{}'")
      add :resource, :text, null: false
      add :refresh_hash, :binary, null: false

      # rotation family = the grant a member sees and revokes; a reused (rotated) refresh token revokes it
      id(:family_id, null: false)
      add :expires_at, :utc_datetime_usec, null: false
      add :revoked_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:oauth_grants, [:refresh_hash])
    create index(:oauth_grants, [:member_id, :revoked_at])
    create index(:oauth_grants, [:org_id, :revoked_at])
    create index(:oauth_grants, [:family_id])

    # access tokens (kind mcp) point at their grant family
    alter table(:api_keys) do
      id(:oauth_grant_id)
    end

    create index(:api_keys, [:oauth_grant_id])

    create table(:action_proposals) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      enum(:source, [:agent, :mcp, :api], null: false)
      # the agent run and tool call (#110); no FK until agent_runs exists
      id(:run_id)
      add :call_id, :text
      add :actor_key_id, references(:api_keys)
      add :requested_for, references(:members)
      # the tool the client called (ops.call wraps the gated op) and the gated Op
      add :tool, :text, null: false
      add :op, :text, null: false
      add :input, :map, null: false
      add :input_digest, :binary, null: false
      add :dry_run, :map, null: false, default: fragment("'{}'")
      enum(:risk, [:read, :write, :destructive, :egress, :irreversible], null: false)
      enum(:policy, [:card, :card_typed, :form, :url, :second_member], null: false)

      enum(:status, [:pending, :approved, :applied, :failed, :rejected, :expired, :undone],
        null: false
      )

      add :decided_by, references(:members)
      add :decided_via, :text
      add :decision_note, :text
      add :decided_at, :utc_datetime_usec
      add :result, :map
      add :undo, :map
      id(:undo_of)
      add :expires_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create index(:action_proposals, [:requested_for, :status])
    create index(:action_proposals, [:org_id, :inserted_at])
    create index(:action_proposals, [:run_id])
  end
end
