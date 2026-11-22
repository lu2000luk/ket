defmodule Ket.AI.Jobs.OnlineEval do
  @moduledoc """
  Scores one sampled live request for an online eval (04 §15.3, `Ket.AI.Evals.Runner.online/1`) on its own queue
  `ai_online`, so samples never wait behind hours-long eval runs on `ai_async`. Args carry the request's text and
  response (cut to 32 KB each). One attempt: judge calls cost money.
  """
  use Oban.Worker, queue: :ai_online, max_attempts: 1

  alias Ket.AI.Evals.Runner

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Runner.online(args)
end
