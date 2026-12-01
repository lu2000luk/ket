defmodule Ket.AI.Jobs.EvalSweep do
  @moduledoc """
  Every 10 minutes, eval runs left `running` by a lost worker (one-attempt `Ket.AI.Jobs.EvalRun`, a node restart)
  are marked `failed` (`Ket.AI.Evals.Runner.fail_stale/1`), so they stop holding their cap and can be rerun; dataset
  jobs (Hugging Face imports, preprocess copies) left `queued` or `running` likewise
  (`Ket.AI.Evals.Datasets.fail_stale/1`), so the dataset takes a new job.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 540]

  alias Ket.AI.Evals.{Datasets, Runner}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/10 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    _ = Runner.fail_stale()
    _ = Datasets.fail_stale()
    :ok
  end
end
