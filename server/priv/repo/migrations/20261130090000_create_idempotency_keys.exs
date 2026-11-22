defmodule Ket.Repo.Migrations.CreateIdempotencyKeys do
  use Ecto.Migration

  # 01 §9.4: `Idempotency-Key` on /api/v1 writes, kept 24 h. `scope` is the caller (credential), `status` is null
  # while the first request runs; `body` is the stored response.
  def change do
    create table(:idempotency_keys, primary_key: false) do
      add :scope, :text, primary_key: true
      add :key, :text, primary_key: true
      add :request_hash, :binary, null: false
      add :status, :integer
      add :body, :binary
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:idempotency_keys, [:inserted_at])
  end
end
