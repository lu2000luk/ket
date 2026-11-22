defmodule Ket.Repo.Migrations.PolicyAssignmentState do
  use Ecto.Migration

  # 05 §8.6.2 (#152): the last completed assignment run of a policy. assigned_model is the model version it used
  # (serving checks that model's age), assigned_at its ClickHouse run time (rows of later, unfinished runs are
  # ignored), assign_watermark the newest behavior vector version it scored (the hourly run scores only newer ones).
  def change do
    alter table(:policies) do
      add :assigned_model, :integer
      add :assigned_at, :utc_datetime_usec
      add :assign_watermark, :bigint
    end
  end
end
