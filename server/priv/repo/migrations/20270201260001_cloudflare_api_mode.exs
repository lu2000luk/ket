defmodule Ket.Repo.Migrations.CloudflareApiMode do
  use Ecto.Migration
  import Ket.Migration

  # 28 §8.4, §9 (#581): destinations written through Cloudflare's API with both sides of their health, and the
  # workers whose export Ket turned on.
  def change do
    alter table(:cloudflare_destinations) do
      add :account_id, :text
      # the key a rotation at Cloudflare replaced, until the new one delivers
      id(:previous_key_id)
      add :silence_after_s, :integer
      add :cloudflare_last_complete, :utc_datetime_usec
      add :cloudflare_last_error, :utc_datetime_usec
      add :cloudflare_error, :text
      # what Ket found wrong with it there: deleted, turned off, another address
      add :cloudflare_problem, :text
      add :cloudflare_workers, :map
      add :cloudflare_checked_at, :utc_datetime_usec
    end

    create table(:cloudflare_worker_exports) do
      add :integration_id, references(:integrations, on_delete: :delete_all), null: false
      add :account_id, :text, null: false
      add :script, :text, null: false
      # signal -> names of the destinations Ket added
      add :destinations, :map, null: false
      # the observability block without Ket's names (what undo restores), and the one Ket wrote
      add :before, :map, null: false
      add :written, :map, null: false
      enum(:state, ~w(exporting removed gone), null: false, default: "exporting")
      add :removed_at, :utc_datetime_usec
      add :deployed_at, :text
      add :deployed_from, :text
      add :checked_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:cloudflare_worker_exports, [:integration_id, :account_id, :script])
  end
end
