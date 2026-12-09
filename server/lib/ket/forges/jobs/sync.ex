defmodule Ket.Forges.Jobs.Sync do
  @moduledoc """
  One sync of a forge source (`Ket.Forges.sync/2`): one job per source at a time (unique while queued or running),
  so a burst of webhooks and the poll collapse into one run. Rate limits longer than a minute fail the run; the next
  poll retries it.
  """
  use Oban.Worker,
    queue: :forges,
    max_attempts: 3,
    unique: [keys: [:source_id], period: :infinity, states: [:available, :scheduled, :retryable]]

  @doc "Queues a sync of source `id`; `trigger` is `webhook`, `poll`, `manual`, `created` or `updated`."
  @spec enqueue(String.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(id, trigger), do: %{source_id: id, trigger: trigger} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => id} = args}) do
    case Ket.Forges.sync(id, args["trigger"] || "poll") do
      :ok -> :ok
      # the error is on the source and its run; retrying a forge refusal at once changes nothing
      {:error, _} -> :ok
    end
  end
end
