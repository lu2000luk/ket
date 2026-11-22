defmodule Ket.Scripts.Jobs.SyncRemote do
  @moduledoc """
  One sync of a linked git remote (03 §21.6): `Ket.Scripts.GitRemotes.sync/2` for `%{"rmt" => id, "trigger"}`,
  queue `default`. Unique per link while it waits (`available`, `scheduled`, `retryable`), so a burst of webhook
  deliveries is one sync; a delivery during a running sync queues the next one, which snoozes while that sync holds
  the link's lock (`GitRemotes.sync/2` answers `busy`). Failures are recorded in the link's
  `state` (the poll retries), so the job itself does not retry.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [keys: [:rmt], period: :infinity, states: [:available, :scheduled, :retryable]]

  alias Ket.Scripts.GitRemotes

  @doc "Queues a sync of link `id` (`trigger`: `webhook`, `poll`, `manual`)."
  @spec enqueue(String.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(id, trigger), do: %{rmt: id, trigger: trigger} |> new() |> Oban.insert()

  @impl true
  def timeout(_job), do: :timer.minutes(10)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"rmt" => id} = args}) do
    case GitRemotes.sync(id, args["trigger"] || "poll") do
      # another sync of the link runs: try again after it (the remote may have moved since it listed refs)
      {:ok, %{status: "busy"}} -> {:snooze, 15}
      {:ok, _} -> :ok
      # the link was deleted meanwhile
      {:error, _} -> :ok
    end
  end
end
