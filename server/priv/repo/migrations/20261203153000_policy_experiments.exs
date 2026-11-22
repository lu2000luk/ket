defmodule Ket.Repo.Migrations.PolicyExperiments do
  use Ecto.Migration
  import Ket.Migration

  # 05 §8.6.5 (#153): the experiment `policies.start` creates for a policy (arms holdout / explore / policy by the
  # policy's bucket) carries its policy. It binds no flag rule, so it is left out of "one running experiment per
  # flag": a regular experiment may run on a policy's flag next to it. No foreign key: policies.experiment_id
  # already points the other way.
  def up do
    alter table(:experiments) do
      id(:policy_id)
    end

    running_index("status = 'running' AND policy_id IS NULL")
  end

  def down do
    running_index("status = 'running'")

    alter table(:experiments) do
      remove :policy_id
    end
  end

  defp running_index(where) do
    drop index(:experiments, [:env_id, :flag_id], name: :experiments_running_flag_index)

    create unique_index(:experiments, [:env_id, :flag_id],
             where: where,
             name: :experiments_running_flag_index
           )
  end
end
