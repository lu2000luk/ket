defmodule Ket.Legal.Jobs.Complete do
  @moduledoc "Finishes an envelope everybody has signed (`Ket.Legal.Completion`)."
  use Oban.Worker,
    queue: :default,
    max_attempts: 10,
    unique: [period: :infinity, states: :incomplete, keys: [:envelope_id]]

  alias Ket.Legal.Completion

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(10 * Integer.pow(2, n), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"envelope_id" => id}}), do: Completion.run(id)
end
