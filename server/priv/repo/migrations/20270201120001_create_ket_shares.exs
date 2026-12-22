defmodule Ket.Repo.Migrations.CreateKetShares do
  use Ecto.Migration
  import Ket.Migration

  # 21 §8, §11 (R-40, #411) `Ket.Peering`. Remote side: shares (`ksh_`) and pairing requests (`kpr_`); local side: the
  # peer behind each `ket` integration, its cached Op schemas and the pairings in progress; key kind `shr`
  # (`ket_shr_`) with `share_id`. The `api_keys.kind` CHECK is widened like 20261231235517 does for `krm`.
  @kinds ~w(pk sk vk pat sat mcp mcr agt krm)

  def up do
    create table(:ket_shares) do
      add :org_id, references(:orgs), null: false
      add :name, :text, null: false
      add :description, :text
      # null = every current and future project / environment
      add :projects, :map
      add :envs, :map
      add :data_kinds, :map, null: false, default: fragment("'[]'")
      add :row_filters, :map, null: false, default: fragment("'{}'")
      enum(:mode, ~w(read read_write), null: false, default: "read")
      # null = the read Ops of the data kinds
      add :ops, :map
      add :allow_destructive, :boolean, null: false, default: false
      add :push, :map, null: false, default: fragment("'{}'")
      enum(:pii, ~w(masked raw), null: false, default: "masked")
      add :sql, :boolean, null: false, default: false
      add :limits, :map, null: false, default: fragment("'{}'")
      add :ip_allow, :map, null: false, default: fragment("'[]'")
      add :expires_at, :utc_datetime_usec
      add :peer_instance_id, :text
      add :peer, :map, null: false, default: fragment("'{}'")
      add :peer_pinned_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :revoked_by, :text
      add :created_by, :text
      add :updated_by, :text
      timestamps()
    end

    create unique_index(:ket_shares, [:org_id, :name], where: "revoked_at IS NULL")
    create index(:ket_shares, [:org_id, :inserted_at])

    create table(:peering_requests) do
      # set by the org that decides; a pending request belongs to the instance
      add :org_id, references(:orgs)
      add :requester_instance_id, :text, null: false
      add :requester_name, :text, null: false
      add :requester_url, :text, null: false
      add :requester_version, :text
      add :requester_ip, :text
      add :public_key, :binary, null: false
      add :nonce, :binary, null: false
      add :code_hash, :binary, null: false
      add :poll_secret_hash, :binary, null: false
      add :requested, :map, null: false

      enum(:status, ~w(pending approved rejected expired claimed),
        null: false,
        default: "pending"
      )

      add :reason, :text
      add :share_id, references(:ket_shares, on_delete: :nilify_all)
      # the share key sealed to `public_key`, until the peer's first handshake or the expiry
      add :sealed, :map
      add :expires_at, :utc_datetime_usec, null: false
      add :decided_at, :utc_datetime_usec
      add :decided_by, :text
      timestamps()
    end

    create index(:peering_requests, [:status, :inserted_at])
    create index(:peering_requests, [:requester_ip, :inserted_at])
    create index(:peering_requests, [:code_hash])
    create index(:peering_requests, [:share_id])

    create table(:ket_peers, primary_key: false) do
      add :integration_id, references(:integrations, on_delete: :delete_all),
        primary_key: true,
        null: false

      add :instance_id, :text
      add :pinned_at, :utc_datetime_usec
      # an instance id other than the pinned one, until an admin confirms it
      add :seen_instance_id, :text
      add :name, :text
      add :hello, :map, null: false, default: fragment("'{}'")
      add :kinds_unsupported, :map, null: false, default: fragment("'[]'")
      add :ops_hash, :text
      add :schemas_at, :utc_datetime_usec
      add :last_handshake_at, :utc_datetime_usec
      add :error_code, :text
      add :error, :text
      timestamps()
    end

    create table(:ket_peer_schemas, primary_key: false) do
      add :integration_id, references(:integrations, on_delete: :delete_all),
        primary_key: true,
        null: false

      add :op, :text, primary_key: true, null: false
      add :schema_hash, :text, null: false
      add :ket_version, :text
      add :spec, :map, null: false
      timestamps(updated_at: false)
    end

    # the id is the remote's `kpr_`
    create table(:ket_pairings) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      add :remote_url, :text, null: false
      add :remote_name, :text
      add :remote_instance_id, :text
      add :code, :text, null: false
      add :requested, :map, null: false

      # Ket.Vault envelope: the X25519 private key and the poll secret; dropped when the pairing ends
      add :secrets_enc, :binary
      add :kid, :text

      enum(:status, ~w(pending connected rejected expired failed),
        null: false,
        default: "pending"
      )

      add :error, :text
      add :integration_id, references(:integrations, on_delete: :nilify_all)
      add :expires_at, :utc_datetime_usec, null: false
      add :created_by, :text
      timestamps()
    end

    create index(:ket_pairings, [:env_id, :inserted_at])

    alter table(:api_keys) do
      add :share_id, references(:ket_shares, on_delete: :delete_all)
    end

    create index(:api_keys, [:share_id])
    kind_check(@kinds, @kinds ++ ["shr"])
  end

  def down do
    execute("DELETE FROM api_keys WHERE kind = 'shr'")
    kind_check(@kinds ++ ["shr"], @kinds)
    drop index(:api_keys, [:share_id])

    alter table(:api_keys) do
      remove :share_id
    end

    drop table(:ket_pairings)
    drop table(:ket_peer_schemas)
    drop table(:ket_peers)
    drop table(:peering_requests)
    drop table(:ket_shares)
  end

  defp kind_check(from, to) do
    if Ket.Repo.dialect(repo()) == :postgres do
      execute("ALTER TABLE api_keys DROP CONSTRAINT api_keys_kind_check")
      execute("ALTER TABLE api_keys ADD CONSTRAINT api_keys_kind_check CHECK (#{in_list(to)})")
    else
      flush()
      %{rows: [[version]]} = repo().query!("PRAGMA schema_version")

      %{rows: [[sql]]} =
        repo().query!("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'api_keys'")

      unless String.contains?(sql, in_list(from)),
        do: raise("api_keys has no CHECK (#{in_list(from)})")

      repo().query!("PRAGMA writable_schema = ON")

      repo().query!(
        "UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = 'api_keys'",
        [
          String.replace(sql, in_list(from), in_list(to))
        ]
      )

      repo().query!("PRAGMA writable_schema = OFF")
      # other connections reload the schema when they see the new version
      repo().query!("PRAGMA schema_version = #{version + 1}")
    end
  end

  defp in_list(kinds), do: "kind IN (#{Enum.map_join(kinds, ", ", &"'#{&1}'")})"
end
