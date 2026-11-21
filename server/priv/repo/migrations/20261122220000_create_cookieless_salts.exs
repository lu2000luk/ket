defmodule Ket.Repo.Migrations.CreateCookielessSalts do
  use Ecto.Migration
  import Ket.Migration

  # Daily cookieless salts (06 §5.3.4): one row per env per UTC day (`YYYY-MM-DD`), created insert-if-absent by the
  # first node that needs it and deleted after 48 h, so cookieless ids cannot be recomputed later.
  def change do
    create table(:cookieless_salts, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      add :day, :text, null: false, primary_key: true
      add :salt, :binary, null: false
      timestamps(updated_at: false)
    end
  end
end
