defmodule Ket.Repo.Migrations.ExperimentsOneRunningPerFlag do
  use Ecto.Migration

  # 05 §8.1: at most one running experiment per flag and env; backs the check in Ket.Experiments against two
  # concurrent experiments.start.
  def change do
    create unique_index(:experiments, [:env_id, :flag_id],
             where: "status = 'running'",
             name: :experiments_running_flag_index
           )
  end
end
