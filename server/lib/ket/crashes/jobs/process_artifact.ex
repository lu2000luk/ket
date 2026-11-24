defmodule Ket.Crashes.Jobs.ProcessArtifact do
  @moduledoc """
  Builds the symbolication caches of one finalized debug artifact upload (06 §2.5.4, `Ket.Crashes.Artifacts.process/1`)
  on a `jobs` node (Oban `symbolicate` queue, unique per upload). An unavailable sidecar retries with backoff; after
  the last attempt the upload is `failed`.
  """
  use Oban.Worker,
    queue: :symbolicate,
    max_attempts: 5,
    unique: [period: 3600, keys: [:upload_id]]

  alias Ket.Crashes.Artifacts

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"upload_id" => id}, attempt: attempt, max_attempts: max}) do
    case Artifacts.process(id) do
      :ok -> :ok
      {:error, e} when attempt >= max -> Artifacts.fail(id, e.message)
      {:error, e} -> {:error, e.message}
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)
end
