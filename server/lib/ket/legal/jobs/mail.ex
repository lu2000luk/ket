defmodule Ket.Legal.Jobs.Mail do
  @moduledoc """
  Sends one mail: to a signer or to the member who sent the envelope (`Ket.Legal.SignMail`), else one of
  `Ket.Legal.Mail`; one job per recipient, so a refused address stops nobody else's. The arguments name the row and the
  message, never an address or a secret: both are read and made when it runs.
  """
  use Oban.Worker, queue: :default, max_attempts: 8

  alias Ket.Legal.{Mail, SignMail}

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
  def perform(%Oban.Job{args: %{"signer_id" => id, "kind" => kind}}),
    do: SignMail.signer(id, kind)

  def perform(%Oban.Job{args: %{"envelope_id" => id, "member_id" => member, "kind" => kind}}),
    do: SignMail.sender(id, member, kind)

  def perform(%Oban.Job{args: args}), do: Mail.deliver(args)
end
