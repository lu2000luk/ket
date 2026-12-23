defmodule Ket.Repo.Migrations.CloudflareDeliveryWatch do
  use Ecto.Migration

  # 28 §18.2 (#586): the delivery state cloudflare.deliveryChanged last reported, and when a Logpush job is silent
  def change do
    alter table(:cloudflare_destinations) do
      add :watch_state, :text
    end

    alter table(:cloudflare_logpush_jobs) do
      add :watch_state, :text
      add :silence_after_s, :integer
    end
  end
end
