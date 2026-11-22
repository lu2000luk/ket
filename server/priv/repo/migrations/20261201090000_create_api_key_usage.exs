defmodule Ket.Repo.Migrations.CreateApiKeyUsage do
  use Ecto.Migration

  # #146 `keys.usage`: calls per key, hour, Op (or surface for git/sdk), surface and peer IP; counted in ETS by
  # `Ket.Keys.Cache` and added here every 60 s. "" stands for an unknown surface or IP (primary key columns).
  def change do
    create table(:api_key_usage, primary_key: false) do
      add :key_id, references(:api_keys, on_delete: :delete_all), null: false, primary_key: true
      add :hour, :utc_datetime_usec, null: false, primary_key: true
      add :op, :text, null: false, primary_key: true
      add :surface, :text, null: false, primary_key: true
      add :ip, :text, null: false, primary_key: true
      add :calls, :bigint, null: false, default: 0
      add :errors, :bigint, null: false, default: 0
      add :last_at, :utc_datetime_usec, null: false
    end

    create index(:api_key_usage, [:hour])
  end
end
