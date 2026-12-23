defmodule Ket.Legal.Jobs.Mail do
  @moduledoc "Sends one mail of `Ket.Legal.Mail`; one job per recipient, so a refused address stops nobody else's."
  use Oban.Worker, queue: :default, max_attempts: 8

  alias Ket.Legal.Mail

  @doc "Queues the mail of `args`; call it in the transaction of what it is about."
  @spec enqueue(map()) :: :ok
  def enqueue(args) do
    # every node runs an Oban instance; only a bare test has nobody to send
    if Oban.whereis(Oban), do: {:ok, _} = Oban.insert(new(args))
    :ok
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(15 * Integer.pow(2, n), 1_800)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Mail.deliver(args)
end
