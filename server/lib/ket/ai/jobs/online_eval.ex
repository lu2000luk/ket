defmodule Ket.AI.Jobs.OnlineEval do
  @moduledoc """
  Scores one sampled live request for an online eval (04 §15.3, `Ket.AI.Evals.Runner.online/1`) on queue
  `ai_async`. Args carry the request's text and response (cut to 32 KB each). One attempt: judge calls cost money.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Ket.AI.Evals.Runner.online(args)
end
