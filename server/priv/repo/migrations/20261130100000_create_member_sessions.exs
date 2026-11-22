defmodule Ket.Repo.Migrations.CreateMemberSessions do
  use Ecto.Migration

  # 01 §4.4: dashboard sessions (cookie `ket_session`). `token_hash` is the hex SHA-256 of the cookie value;
  # `sudo_at` is the last re-authentication (08 §2.8 sudo mode). Revoking deletes the row.
  def change do
    create table(:member_sessions) do
      add :member_id, references(:members), null: false
      add :token_hash, :text, null: false
      add :ip, :text
      add :user_agent, :text
      add :sudo_at, :utc_datetime_usec
      add :last_seen_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:member_sessions, [:token_hash])
    create index(:member_sessions, [:member_id, :inserted_at])
  end
end
