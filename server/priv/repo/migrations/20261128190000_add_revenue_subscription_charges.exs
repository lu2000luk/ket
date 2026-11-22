defmodule Ket.Repo.Migrations.AddRevenueSubscriptionCharges do
  use Ecto.Migration

  # a Play token's charges by time (ms string => micros), so a void prices the same in any processing order
  def change do
    alter table(:revenue_subscriptions) do
      add :charges, :map, null: false, default: %{}
    end
  end
end
