defmodule Ket.Compliance.Jobs.EraseStore do
  @moduledoc """
  06 §5.6.3: one store's erasure. Args `{"dsr_id", "store", "sweep"}` erase an immediate (app-DB) store at once
  (`Ket.Compliance.DSR.erase_store/3`); `{"env_id", "flush"}` is the env's delete batch window
  (`Ket.Compliance.DeleteBatcher.flush/2`, `"now"` when the batch is full). Queue `compliance` (its concurrency
  bounds the concurrent DSR mutations); a failed store retries with backoff.
  """
  use Oban.Worker,
    queue: :compliance,
    max_attempts: 20,
    unique: [
      period: :infinity,
      keys: [:dsr_id, :store, :sweep, :env_id, :flush, :now],
      states: [:available, :scheduled]
    ]

  alias Ket.Compliance.{DeleteBatcher, DSR}

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(30 * Integer.pow(2, attempt), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env_id, "flush" => true}}) do
    with {:ok, _} <- DeleteBatcher.flush(env_id), do: :ok
  end

  def perform(%Oban.Job{args: %{"dsr_id" => id, "store" => store} = args}),
    do: DSR.erase_store(id, store, if(args["sweep"], do: [sweep: true], else: []))
end
