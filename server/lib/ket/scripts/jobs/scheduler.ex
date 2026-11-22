defmodule Ket.Scripts.Jobs.Scheduler do
  @moduledoc """
  The per-minute scheduler of script cron schedules (03 §10.1, 01 §7.5: Oban OSS has no dynamic cron). One static
  `Oban.Cron` entry on the `jobs` leader runs `Ket.Scripts.Schedules.tick/2` over the registries this node holds,
  in its own queue `scripts_cron` (a busy `default` queue would make ticks late, and late occurrences are skipped);
  one tick at a time (unique while incomplete). Each tick first loads the registries of envs this node lacks
  (`Ket.Scripts.Deployments.reload_unloaded/0`): after a full restart no peer has them.
  """
  use Oban.Worker,
    queue: :scripts_cron,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Ket.Scripts.Deployments
  alias Ket.Scripts.Dispatch.Registry
  alias Ket.Scripts.Schedules

  @doc "The crontab entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl true
  def perform(%Oban.Job{}) do
    Deployments.reload_unloaded()
    run(DateTime.utc_now())
    :ok
  end

  @doc "A tick at `now` over every env in this node's registry, or only `env_ids`. Returns the jobs inserted."
  @spec run(DateTime.t(), [String.t()] | nil) :: non_neg_integer()
  def run(now, env_ids \\ nil) do
    registries =
      for env_id <- env_ids || Registry.envs(),
          {_v, compiled} <- [Registry.entry(env_id)],
          into: %{},
          do: {env_id, compiled}

    Schedules.tick(now, registries)
  end
end
