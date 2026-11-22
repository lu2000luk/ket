defmodule Ket.AI.Satisfaction.Jobs.Estimate do
  @moduledoc """
  Window close by the next user message (04 §13.3): estimates a batch of one env's messages
  (`%{"env_id", "items" => [%{"id", "followup", "judge"}]}`), inserted by `Ket.AI.Satisfaction.Writer` 10 s after
  the follow-up arrived. Queue `ai_async`. Re-running it is harmless (`Estimator.estimate/3` skips messages without
  new input).
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 5

  alias Ket.AI.Satisfaction.Estimator

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env_id, "items" => items}}) when is_list(items) do
    case Estimator.estimate(env_id, items, []) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.message}
    end
  end
end
