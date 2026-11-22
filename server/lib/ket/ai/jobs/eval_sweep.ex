defmodule Ket.AI.Jobs.EvalSweep do
  @moduledoc """
  Every 10 minutes, eval runs left `running` by a lost worker (one-attempt `Ket.AI.Jobs.EvalRun`, a node restart)
  are marked `failed` (`Ket.AI.Evals.Runner.fail_stale/1`), so they stop holding their cap and can be rerun.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 540]

  alias Ket.AI.Evals.Runner

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/10 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    _ = Runner.fail_stale()
    :ok
  end
end
