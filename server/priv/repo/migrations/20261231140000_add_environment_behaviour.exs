defmodule Ket.Repo.Migrations.AddEnvironmentBehaviour do
  use Ecto.Migration

  # Owner request (environment kinds): the behaviour switches an environment sets explicitly (confirm_changes,
  # production_warnings, agent_auto_mode, deploy_elsewhere_first, bridge_read_only, lock_secret_redaction;
  # `Ket.Tenancy.EnvBehaviour`). A missing switch follows the environment's kind, so existing environments
  # keep their behaviour.
  def change do
    alter table(:environments) do
      add :behaviour, :map, null: false, default: %{}
    end
  end
end
