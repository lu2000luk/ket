defmodule Ket.Repo.Migrations.AddExperimentStopReason do
  use Ecto.Migration

  # 05 §8.4/§8.5 (#69): why a stopped experiment stopped: "manual" (experiments.stop) or "guardrail" (a breach with
  # stop_on_guardrail).
  def change do
    alter table(:experiments) do
      add :stop_reason, :text
    end
  end
end
