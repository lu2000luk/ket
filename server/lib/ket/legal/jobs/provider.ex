defmodule Ket.Legal.Jobs.Provider do
  @moduledoc """
  One call to the e-sign vendor of an envelope (`Ket.Legal.Provider`): `create` sends it, `sync` reads its state and
  fetches the signed PDF, `remind` mails a signer again, `void` withdraws it there.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 6,
    # a callback during a running sync needs another one
    unique: [
      period: :infinity,
      keys: [:envelope_id, :action, :signer_id],
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.Legal.Provider

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(15 * Integer.pow(2, n), 3_600)

  # a create that fails must not leave the document waiting
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"envelope_id" => id, "action" => "create"}} = job),
    do: Provider.create(id, job.attempt >= job.max_attempts)

  def perform(%Oban.Job{args: %{"envelope_id" => id, "action" => "sync"}}), do: Provider.sync(id)
  def perform(%Oban.Job{args: %{"envelope_id" => id, "action" => "void"}}), do: Provider.void(id)

  def perform(%Oban.Job{
        args: %{"envelope_id" => id, "action" => "remind", "signer_id" => signer}
      }),
      do: Provider.remind(id, signer)
end
