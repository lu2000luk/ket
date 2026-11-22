defmodule Ket.AI.Jobs.EvalRun do
  @moduledoc """
  Runs one eval run (04 §15.3, `Ket.AI.Evals.Runner.run/1`) on queue `ai_async`. One attempt: a retry would pay the
  provider calls again; a crash marks the run `failed`.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 1, unique: [keys: [:run_id], period: :infinity]

  alias Ket.AI.Evals.Runner

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => id}}), do: Runner.run(id)
end
