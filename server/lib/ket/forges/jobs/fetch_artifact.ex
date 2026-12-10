defmodule Ket.Forges.Jobs.FetchArtifact do
  @moduledoc """
  One forge file into the debug artifact pipeline (14 §6.1, queue `symbolicate`): download (a CI artifact URL is
  valid about a minute, so it is fetched at once), size and daily caps, SHA-256 dedupe, then
  `Ket.Crashes.Artifacts` upload + finalize (`Ket.Forges.Artifacts.fetch/1`). Unique per source and file key.
  """
  use Oban.Worker,
    queue: :symbolicate,
    max_attempts: 3,
    unique: [keys: [:source_id, :key], period: 86_400]

  alias Ket.Forges.Artifacts

  @doc "Queues one file (`Ket.Forges.Artifacts` args)."
  @spec enqueue(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(args), do: args |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Artifacts.fetch(args)
end
