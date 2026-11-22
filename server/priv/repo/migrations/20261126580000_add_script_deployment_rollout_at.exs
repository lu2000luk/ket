defmodule Ket.Repo.Migrations.AddScriptDeploymentRolloutAt do
  use Ecto.Migration

  # 03 §9.5 (#58): when a canary's rollout_bp last changed; the CanaryMonitor's step clock (null = inserted_at)
  def change do
    alter table(:script_deployments) do
      add :rollout_at, :utc_datetime_usec
    end
  end
end
